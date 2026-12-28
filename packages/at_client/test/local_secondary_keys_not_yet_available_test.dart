import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/sqlite.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart';
import 'package:at_persistence_secondary_server/hive.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/hive_store.dart';
import 'test_utils/local_secondary_over.dart';
import 'test_utils/memory_sync_queue.dart';
import 'test_utils/mocks.dart';

/// Listing the keys of the records local storage holds that are not yet
/// available.
void main() {
  const atSign = '@alice';
  const enrollmentId = 'enroll-1';

  MockAtClient client() {
    final client = MockAtClient();
    when(() => client.getCurrentAtSign()).thenReturn(atSign);
    when(() => client.enrollmentId).thenReturn(null);
    return client;
  }

  final backends = <String, AtClientStorage Function(Directory)>{
    'an in-memory': (_) => InMemoryAtClientStorage(atSign: atSign),
    'a Hive': (directory) => hiveStoreAt(atSign, directory.path),
    'a SQLite': (_) => SqliteAtClientStorage(
        atSign: atSign, dbPath: SqliteAtClientStorage.inMemoryPath),
  };

  for (final MapEntry(key: backend, value: open) in backends.entries) {
    group('Given $backend local store', () {
      late Directory directory;
      late AtClientStorage storage;
      late LocalSecondary local;

      LocalSecondary secondaryFor({String? enrollment}) =>
          localSecondaryAlone(atSign,
              enrollmentId: () => enrollment,
              syncQueue: memorySyncQueue(),
              keyStore: storage.keyStore);

      setUp(() async {
        directory = Directory.systemTemp.createTempSync('keys_not_yet');
        storage = open(directory);
        await storage.attach(client());
        local = secondaryFor();
      });

      tearDown(() async {
        await storage.close();
        await HiveInstances.closeAll();
        directory.deleteSync(recursive: true);
      });

      final anHourAgo = DateTime.timestamp().subtract(const Duration(hours: 1));
      final anHourHence = DateTime.timestamp().add(const Duration(hours: 1));

      Future<void> hold(String key,
              {DateTime? availableAt, DateTime? expiresAt}) =>
          storage.keyStore.restore(
              key,
              AtData()
                ..data = 'held'
                ..metaData = (AtMetaData()
                  ..createdAt = anHourAgo
                  ..updatedAt = anHourAgo
                  ..availableAt = availableAt
                  ..expiresAt = expiresAt));

      Future<List<String>> waiting(LocalSecondary from,
              {String regex = '.*'}) async =>
          [
            for (final key in await from.keysNotYetAvailable(regex))
              key.toString()
          ];

      Future<List<dynamic>> listed({String? regex}) async => jsonDecode(
          (await local.executeVerb(ScanVerbBuilder()..regex = regex))!);

      test(
          'when it holds an available record, one not yet available and an '
          'expired one, then only the one not yet available is returned',
          () async {
        await hold('now.wavi@alice', expiresAt: anHourHence);
        await hold('later.wavi@alice',
            availableAt: anHourHence, expiresAt: anHourHence);
        await hold('old.wavi@alice', expiresAt: anHourAgo);

        expect(await listed(regex: r'\.wavi@'), ['now.wavi@alice'],
            reason: 'the control: a listing shows only the available one');
        expect(await waiting(local, regex: r'\.wavi@'), ['later.wavi@alice']);
      });

      test(
          'when a record becomes available a year from now, then it is '
          'returned', () async {
        await hold('later.wavi@alice',
            availableAt: DateTime.timestamp().add(const Duration(days: 365)));

        expect(await waiting(local), ['later.wavi@alice']);
      });

      test('when a record does not match the regex, then it is left out',
          () async {
        await hold('later.wavi@alice', availableAt: anHourHence);
        await hold('later.buzz@alice', availableAt: anHourHence);

        expect(await waiting(local, regex: r'\.wavi@'), ['later.wavi@alice']);
      });

      test(
          'when records not yet available have the shapes of a shared copy, a '
          'cached copy and a hidden key, then each is returned or left out as '
          'a listing does the same key once available', () async {
        const shown = ['@bob:w.wavi@alice', 'cached:@alice:w.wavi@bob'];
        const hidden = ['public:__w.wavi@alice', '_w.wavi@alice'];
        for (final key in [...shown, ...hidden]) {
          await hold(key);
        }
        expect(await listed(), unorderedEquals(shown));

        for (final key in [...shown, ...hidden]) {
          await hold(key, availableAt: anHourHence);
        }
        expect(await listed(), isEmpty,
            reason: 'the control: none of them is available now');
        expect(await waiting(local), unorderedEquals(shown));
      });

      test(
          'when the enrollment does not cover a record\'s namespace, then it '
          'is left out', () async {
        await hold('later.wavi@alice', availableAt: anHourHence);
        await hold('later.buzz@alice', availableAt: anHourHence);
        final enrolled = secondaryFor(enrollment: enrollmentId)
          ..enrollment = (Enrollment()
            ..enrollmentId = enrollmentId
            ..namespace = {'wavi': 'rw'});

        expect(await waiting(enrolled), ['later.wavi@alice']);
        expect(await waiting(local),
            unorderedEquals(['later.wavi@alice', 'later.buzz@alice']),
            reason: 'the control: without the enrollment both are returned');
      });

      test('when the client has stopped, then it throws', () async {
        await local.release();

        await expectLater(
            local.keysNotYetAvailable('.*'), throwsA(isA<StoppedException>()));
      });
    });
  }
}
