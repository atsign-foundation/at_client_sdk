import 'dart:convert';

import 'package:at_client/at_client_io.dart';
import 'package:at_client/memory.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show AtData, AtMetaData;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/fake_at_server.dart';
import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/mocks.dart';
import 'test_utils/no_keys.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/test_keypairs.dart';
import 'test_utils/transport.dart';

const _alice = '@alice';
const _bob = '@bob';

const _self = 'phone.wavi@alice';
const _public = 'public:phone.wavi@alice';
const _cached = 'cached:@alice:phone.wavi@bob';
const _withBob = '@bob:phone.wavi@alice';
const _withBobby = '@bobby:phone.wavi@alice';
// The atServer may answer with the recipient in other letters; the device
// holds one key for both spellings, so only an atServer answer carries it.
const _withBobCapitals = '@Bob:phone.wavi@alice';
const _everyKey = [_self, _public, _cached, _withBob, _withBobby];

/// A listing with `sharedWith` holds the keys shared with that Atsign and no
/// other's.
///
/// Catalogue: features/at_client/keys_shared_with_listing.feature
void main() {
  final logs = RecordedLogs();

  /// The scans sent to an atServer since the last client was built.
  final scans = <Object>[];

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(ScanVerbBuilder());
  });

  /// A client of [atSign] holding [onDevice], whose atServer answers every
  /// scan with [atServer] and throws on anything that is not a scan.
  Future<AtClient> clientFor(
    String atSign, {
    List<String> onDevice = const [],
    List<String> atServer = const [],
  }) async {
    final remote = MockRemoteSecondary();
    final answer = 'data:${jsonEncode(atServer)}';
    when(() => remote.executeVerb(any())).thenAnswer((invocation) async {
      final verb = invocation.positionalArguments.first;
      if (verb is! ScanVerbBuilder) {
        throw StateError(
            'the atServer was sent ${verb.runtimeType}, not a scan');
      }
      scans.add(verb);
      return answer;
    });
    when(() => remote.executeCommand(any(), auth: any(named: 'auth')))
        .thenAnswer((invocation) async {
      final command = invocation.positionalArguments.first as String;
      if (!command.startsWith('scan')) {
        throw StateError('the atServer was sent a command that is not a scan');
      }
      scans.add(command);
      return answer;
    });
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
    scans.clear();
    return client;
  }

  /// A client of @alice whose atServer refuses every scan as invalid syntax.
  Future<AtClient> clientRefusedEveryScan() async {
    final server = FakeAtServer(atSign: _alice, runsClientAuthenticator: true);
    final client = await buildAtClient(
        atSign: _alice,
        namespace: 'wavi',
        preference: AtClientPreference(posture: PqPosture.legacy)
          ..namespace = 'wavi'
          ..monitorAutoStart = false,
        secondaryAddressFinder: defaultAtDirectory,
        atKeysIo: keysHoldingApkam(_alice, null, pkamKeyPairFor(_alice, null)),
        lookUps: server.lookUps,
        storage: InMemoryAtClientStorage(atSign: _alice, closedByClient: true));
    addTearDown(client.stop);
    server.answerVerb = (command) {
      if (!command.startsWith('scan')) return null;
      scans.add(command);
      return 'error:AT0003-Invalid syntax';
    };
    return client;
  }

  /// Lists by each route, and expects one scan of [scan] to be refused.
  Future<void> expectRefusedScan(AtClient client,
      {required String sharedBy,
      required String sharedWith,
      required String scan}) async {
    for (final useRemoteAtServer in [false, true]) {
      logs.records.clear();
      scans.clear();
      final reason = 'sharedBy ${jsonEncode(sharedBy)}, sharedWith '
          '${jsonEncode(sharedWith)}, from the atServer: $useRemoteAtServer';

      await expectLater(
          client.getKeys(
              sharedBy: sharedBy,
              sharedWith: sharedWith,
              useRemoteAtServer: useRemoteAtServer),
          throwsA(isA<InvalidSyntaxException>()),
          reason: reason);
      expect(scans, [scan], reason: reason);
      expect(
          logs
              .at('WARNING')
              .where((m) => m.contains('sharedWith is not an Atsign')),
          isEmpty,
          reason: reason);
    }
  }

  test(
      'Given sharedBy is empty or text that is not an Atsign, when keys are '
      'listed with sharedWith @bob, then the scan is sent with that sharedBy as '
      'given and the atServer\'s refusal reaches the caller', () async {
    final client = await clientRefusedEveryScan();

    for (final (sharedBy, scan) in const [
      ('', 'scan:@\n'),
      ('not an atsign', 'scan:@not an atsign\n'),
    ]) {
      await expectRefusedScan(client,
          sharedBy: sharedBy, sharedWith: _bob, scan: scan);
    }
  });

  test(
      'Given sharedBy and sharedWith are both text that is not an Atsign, when '
      'keys are listed, then the scan is sent and no sharedWith warning is '
      'logged', () async {
    final client = await clientRefusedEveryScan();

    await expectRefusedScan(client,
        sharedBy: 'not an atsign',
        sharedWith: '@bob:',
        scan: 'scan:@not an atsign\n');
  });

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
      'Given the atServer answers a scan with a key shared with @Bob and one '
      'shared with @bobby, when she lists the keys shared with @bob from the '
      'atServer, then only the @Bob key is listed', () async {
    final client =
        await clientFor(_alice, atServer: [_withBobCapitals, _withBobby]);

    expect(await client.getKeys(sharedWith: _bob, useRemoteAtServer: true),
        [_withBobCapitals]);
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
    expect(scans, hasLength(3));
  });

  test(
      'Given @alice has shared records with @bob, when @bob lists the keys '
      'shared by @alice with @carol, then none is listed and no scan is sent',
      () async {
    final client = await clientFor(_bob,
        atServer: const ['phone.wavi@alice', 'location.wavi@alice']);
    logs.records.clear();

    for (final useRemoteAtServer in [false, true]) {
      expect(
          await client.getKeys(
              sharedBy: _alice,
              sharedWith: '@carol',
              useRemoteAtServer: useRemoteAtServer),
          isEmpty);
    }
    expect(scans, isEmpty, reason: 'no scan is sent');
    expect(logs.at('WARNING'), isEmpty);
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
      'Given text that is not an Atsign as sharedWith, when keys are listed '
      'from the atServer, with sharedBy naming another Atsign, from the device '
      'or by a scan of local storage without sharedBy, then nothing is listed, '
      'nothing is thrown, one warning is logged and no scan is sent to an '
      'atServer', () async {
    final client =
        await clientFor(_alice, onDevice: _everyKey, atServer: _everyKey);
    final routes = {
      'from the atServer': (String text) =>
          client.getKeys(sharedWith: text, useRemoteAtServer: true),
      'shared by @bob': (String text) =>
          client.getKeys(sharedBy: _bob, sharedWith: text),
      'from the device': (String text) => client.getKeys(sharedWith: text),
      'by a scan of local storage': (String text) async => jsonDecode(
          (await client
              .getLocalSecondary()!
              .executeVerb(ScanVerbBuilder()..sharedWith = text))!),
    };

    for (final MapEntry(key: route, value: list) in routes.entries) {
      for (final text in ['bob\nforged line', '@bob:']) {
        logs.records.clear();
        scans.clear();
        final reason = '${jsonEncode(text)}, $route';

        expect(await list(text), isEmpty, reason: reason);
        expect(scans, isEmpty, reason: 'no scan is sent: $reason');
        final warnings = logs
            .at('WARNING')
            .where((m) => m.contains('sharedWith is not an Atsign'));
        expect(warnings, hasLength(1), reason: reason);
        expect(warnings.single, isNot(contains('forged')), reason: reason);
      }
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
