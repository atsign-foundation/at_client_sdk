import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:test/test.dart';

import 'test_utils/fake_at_server.dart';
import 'test_utils/no_keys.dart';
import 'test_utils/transport.dart';

/// Catalogue: features/at_client/stopped_client.feature
void main() {
  Future<AtClient> openClient(String atSign) => buildAtClient(
      atSign: atSign,
      namespace: 'wavi',
      preference: AtClientPreference()
        ..namespace = 'wavi'
        ..monitorAutoStart = false,
      secondaryAddressFinder: defaultAtDirectory,
      atKeysIo: noKeysFor(atSign),
      lookUps: FakeAtServer(atSign: atSign).lookUps,
      storage: InMemoryAtClientStorage(atSign: atSign, closedByClient: true));

  final stopped = throwsA(isA<StoppedException>());

  test('collection() on a stopped client throws StoppedException', () async {
    final client = await openClient('@collection');
    await client.collection<String>('notes.wavi', const Duration(days: 1));

    await client.stop();

    await expectLater(
        client.collection<String>('notes.wavi', const Duration(days: 1)),
        stopped,
        reason: 'a collection obtained before the stop is not handed back');
    await expectLater(
        client.collection<String>('other.wavi', const Duration(days: 1)),
        stopped);
  });

  test("A stopped client's services throw StoppedException", () async {
    final client = await openClient('@services');
    expect(client.syncService, isNotNull, reason: 'the premise');
    expect(client.notificationService, isNotNull, reason: 'the premise');
    expect(client.enrollmentService, isNotNull, reason: 'the premise');

    await client.stop();

    expect(() => client.syncService, stopped);
    expect(() => client.notificationService, stopped);
    expect(() => client.enrollmentService, stopped);
    await expectLater(
        () => client.notificationService
            .send(to: '@bob'.toAtsign(), idAndNamespace: 'hi.wavi', body: 'x'),
        stopped);
    expect(() => client.notificationService.subscribe(regex: 'wavi'), stopped);
    expect(() => client.syncService.sync(), stopped);
    await expectLater(() => client.syncService.isInSync(), stopped);
    await expectLater(() => client.enrollments.pending(), stopped);
  });

  test('A stopped client refuses a listing it would answer without a scan',
      () async {
    final client = await openClient('@listing');
    final listings = {
      'shared by another Atsign with a third': () =>
          client.getKeys(sharedBy: '@bob', sharedWith: '@carol'),
      'shared with text that is not an Atsign': () =>
          client.getKeys(sharedWith: '@bob:'),
      'as AtKeys': () =>
          client.getAtKeys(sharedBy: '@bob', sharedWith: '@carol'),
    };
    for (final MapEntry(key: listing, value: list) in listings.entries) {
      expect(await list(), isEmpty, reason: 'the premise: $listing');
    }

    await client.stop();

    for (final MapEntry(key: listing, value: list) in listings.entries) {
      await expectLater(list(), stopped, reason: listing);
    }
  });
}
