import 'dart:convert';

import 'package:at_client/at_client_io.dart';
import 'package:at_client/memory.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show AtData, AtMetaData;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/no_keys.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/transport.dart';

const _alice = '@alice';
const _bob = '@bob';

const _self = 'phone.wavi@alice';
const _public = 'public:phone.wavi@alice';
const _cached = 'cached:@alice:phone.wavi@bob';
const _withBob = '@bob:phone.wavi@alice';
const _withBobby = '@bobby:phone.wavi@alice';
const _everyKey = [_self, _public, _cached, _withBob, _withBobby];

/// A listing with `sharedWith` holds the keys shared with that Atsign and no
/// other's.
void main() {
  final logs = RecordedLogs();

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(ScanVerbBuilder());
  });

  /// A client of [atSign] holding [onDevice], whose atServer answers every
  /// scan with [atServer].
  Future<AtClient> clientFor(
    String atSign, {
    List<String> onDevice = const [],
    List<String> atServer = const [],
  }) async {
    final remote = MockRemoteSecondary();
    final answer = 'data:${jsonEncode(atServer)}';
    when(() => remote.executeVerb(any())).thenAnswer((_) async => answer);
    when(() => remote.executeCommand(any(), auth: any(named: 'auth')))
        .thenAnswer((_) async => answer);
    final client = await AtClientImpl.create(
        atSign, 'wavi', AtClientPreference(posture: PqPosture.legacy),
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        atKeysIo: noKeysFor(atSign),
        remoteSecondary: remote,
        storage: InMemoryAtClientStorage(atSign: atSign, closedByClient: true));
    addTearDown(client.stop);
    for (final key in onDevice) {
      await client.getLocalSecondary()!.keyStore!.put(
          key,
          AtData()
            ..data = 'a value'
            ..metaData = AtMetaData());
    }
    return client;
  }

  test(
      'Given @alice has shared records with @bob and with @bobby, when she '
      'lists the keys shared with @bob from the device, then only @bob\'s are '
      'listed', () async {
    final client = await clientFor(_alice, onDevice: _everyKey);

    expect(await client.getKeys(sharedWith: _bob), [_withBob]);
    expect(await client.getKeys(sharedWith: 'bob'), [_withBob]);
    expect((await client.getAtKeys(sharedWith: _bob)).map((k) => k.toString()),
        [_withBob]);
  });

  test(
      'Given the atServer answers a scan with a self key, a public key, a '
      'cached key, a key shared with @bob and one shared with @bobby, when she '
      'lists the keys shared with @bob from the atServer, then only @bob\'s is '
      'listed', () async {
    final client = await clientFor(_alice, atServer: _everyKey);

    expect(await client.getKeys(sharedWith: _bob, useRemoteAtServer: true),
        [_withBob]);
  });

  test(
      'Given the atServer of @alice answers @bob\'s scan with names that carry '
      'no recipient, when @bob lists the keys shared by @alice with @bob, then '
      'they are all listed', () async {
    const names = ['phone.wavi@alice', 'location.wavi@alice'];
    final client = await clientFor(_bob, atServer: names);

    expect(await client.getKeys(sharedBy: _alice, sharedWith: _bob), names);
    expect(
        await client.getKeys(
            sharedBy: _alice, sharedWith: _bob, useRemoteAtServer: true),
        names);
    expect(await client.getKeys(sharedBy: _alice, sharedWith: 'bob'), names);
  });

  test(
      'Given @alice has shared records with @bob, when @bob lists the keys '
      'shared by @alice with @carol, then none is listed', () async {
    final client = await clientFor(_bob,
        atServer: const ['phone.wavi@alice', 'location.wavi@alice']);

    expect(
        await client.getKeys(sharedBy: _alice, sharedWith: '@carol'), isEmpty);
  });

  test(
      'Given a listing answer from the atServer that holds a name whose '
      'recipient is spelt in upper case, when the keys shared with that Atsign '
      'are listed, then it is listed', () async {
    const upperCase = '@BOB:phone.wavi@alice';
    final client = await clientFor(_alice, atServer: const [_self, upperCase]);

    expect(await client.getKeys(sharedWith: _bob, useRemoteAtServer: true),
        [upperCase]);
  });

  test(
      'Given @alice has shared records with @bob and with @bobby, when she '
      'lists keys with sharedBy her own Atsign and sharedWith @bob, then only '
      '@bob\'s are listed', () async {
    final client =
        await clientFor(_alice, atServer: const [_self, _withBob, _withBobby]);

    expect(
        await client.getKeys(sharedBy: _alice, sharedWith: _bob), [_withBob]);
    expect(
        await client.getKeys(sharedBy: 'alice', sharedWith: _bob), [_withBob]);
  });

  test(
      'When the shared-with text is not an Atsign, then nothing is listed, '
      'nothing is thrown and one warning names the text, whether or not there '
      'is anything to list', () async {
    for (final held in [_everyKey, const <String>[]]) {
      final client = await clientFor(_alice, onDevice: held, atServer: held);
      final routes = {
        'from the device': (String text) => client.getKeys(sharedWith: text),
        'from the atServer': (String text) =>
            client.getKeys(sharedWith: text, useRemoteAtServer: true),
        'shared by @bob': (String text) =>
            client.getKeys(sharedBy: _bob, sharedWith: text),
      };

      for (final MapEntry(key: route, value: list) in routes.entries) {
        for (final text in ['@', '@bob:']) {
          logs.records.clear();
          final reason = '"$text", $route, ${held.length} keys held';

          expect(await list(text), isEmpty, reason: reason);
          expect(logs.at('WARNING').where((m) => m.contains('"$text"')),
              hasLength(1),
              reason: reason);
        }
      }
      await client.stop();
    }
  });

  test(
      'When the shared-with text is empty, then every key is listed as with '
      'none given', () async {
    final client =
        await clientFor(_alice, onDevice: _everyKey, atServer: _everyKey);

    for (final fromAtServer in [false, true]) {
      expect(
          await client.getKeys(sharedWith: '', useRemoteAtServer: fromAtServer),
          unorderedEquals(_everyKey),
          reason: 'from the atServer: $fromAtServer');
      expect(await client.getKeys(useRemoteAtServer: fromAtServer),
          unorderedEquals(_everyKey),
          reason: 'from the atServer: $fromAtServer');
    }
  });

  test(
      'Given @alice has shared records with @bob and with @bobby, when a scan '
      'for the keys shared with @bob is run on local storage, then only '
      '@bob\'s are listed', () async {
    final client = await clientFor(_alice, onDevice: _everyKey);

    final answer = await client
        .getLocalSecondary()!
        .executeVerb(ScanVerbBuilder()..sharedWith = _bob);

    expect(jsonDecode(answer!), [_withBob]);
  });
}
