import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:at_auth/at_auth.dart';
import 'package:at_client/at_client_io.dart';
import 'package:at_commons/at_builders.dart' show VerbBuilder;
import 'package:at_demo_data/at_demo_data.dart' as demo;
import 'package:at_lookup/at_lookup.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../test_utils/hive_store.dart';
import '../test_utils/mocks.dart';
import '../test_utils/transport.dart';

/// `Atsign.grantsHeldBy`: the grants of the credential some keys hold, read
/// without a client, from the keys when they record them and from one
/// authenticated `enroll:fetch` when they do not.
///
/// Catalogue: features/at_client/grants_held_by.feature
void main() {
  const atSign = '@alice🛠';
  const rootDomain = AtRootDomain('127.0.0.1', 1);
  final finder = FixedSecondaryAddressFinder('127.0.0.1', 6464);
  const fetch = 'enroll:fetch:{"enrollmentId":"e-1"}\n';

  late MockAtLookupImpl lookUp;
  late int built;
  late Directory dir;

  void stubLookUp() {
    when(() => lookUp.close()).thenAnswer((_) async {});
    when(() => lookUp.stop()).thenAnswer((_) async {});
    when(() => lookUp.pkamAuthenticate()).thenAnswer((_) async => true);
  }

  setUpAll(() => registerFallbackValue(_FakeVerbBuilder()));

  setUp(() {
    lookUp = MockAtLookupImpl();
    built = 0;
    dir = Directory.systemTemp.createTempSync('grants_held_by_');
    stubLookUp();
  });

  tearDown(() async {
    for (final client
        in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
      await client.stop();
    }
    AtClientImpl.atClientInstanceMap.clear();
    dir.deleteSync(recursive: true);
  });

  /// A legacy keyfile, enrolled as [enrollmentId] when one is given, and
  /// recording [grants] for it when they are given.
  AtKeys keysAs([String? enrollmentId, Map<String, String>? grants]) {
    final keys = AtKeys()
      // ignore: deprecated_member_use
      ..apkamPublicKey = AtBytes.fromString(demo.pkamPublicKeyMap[atSign]!)
      // ignore: deprecated_member_use
      ..apkamPrivateKey = AtBytes.fromString(demo.pkamPrivateKeyMap[atSign]!)
      // ignore: deprecated_member_use
      ..defaultEncryptionPublicKey =
          AtBytes.fromString(demo.encryptionPublicKeyMap[atSign]!)
      // ignore: deprecated_member_use
      ..defaultEncryptionPrivateKey =
          AtBytes.fromString(demo.encryptionPrivateKeyMap[atSign]!)
      // ignore: deprecated_member_use
      ..defaultSelfEncryptionKey = AtBytes.fromString(demo.aesKeyMap[atSign]!)
      // ignore: deprecated_member_use
      ..enrollmentId = enrollmentId;
    if (grants != null) {
      keys.recordEnrollmentSnapshot(enrollmentId!,
          namespaces: grants, appName: 'buzz', deviceName: 'pixel');
    }
    return keys;
  }

  /// Keys holding only a pending enrollment request.
  AtKeys pendingKeys() => AtKeys()
    ..addKey(CryptographicMaterial(
        keyId: 'apkam:e-1:1',
        enrollmentId: 'e-1',
        role: CryptographicMaterialRole.privateAuthentication,
        algorithm: CryptographicMaterialAlgorithm.mlDsa65,
        bytes: AtBytes(Uint8List.fromList(List<int>.filled(32, 3))),
        createdAt: DateTime.now().toUtc(),
        status: CryptographicMaterialStatus.pending));

  /// Counts the connections it is asked to build, and hands back [lookUp].
  AtLookupMuxable lookUps(
      {required String atSign,
      required AtRootDomain rootDomain,
      required AtAuthenticator? authenticator,
      SecondaryAddressFinder? secondaryAddressFinder}) {
    built++;
    return lookUp;
  }

  String record(Object? namespace) => 'data:${jsonEncode({
            'appName': 'buzz',
            'deviceName': 'pixel',
            'namespace': namespace,
            'status': 'approved',
          })}';

  void atServerHolds(Object? namespace) =>
      when(() => lookUp.executeCommand(fetch, auth: true))
          .thenAnswer((_) async => record(namespace));

  Future<({bool isPrimary, Map<String, String> namespaces})> held(
          AtKeysIo keys) =>
      Atsign(atSign).grantsHeldBy(
          keys: keys,
          rootDomain: rootDomain,
          lookUps: lookUps,
          secondaryAddressFinder: finder);

  List<String> entries(Map<String, String> grants) =>
      [for (final e in grants.entries) '${e.key}: ${e.value}'];

  void verifyOneFetchAndClosed() {
    verify(() => lookUp.pkamAuthenticate()).called(1);
    final commands = verify(
            () => lookUp.executeCommand(captureAny(), auth: any(named: 'auth')))
        .captured;
    expect(commands, [fetch], reason: 'the one request is the fetch');
    verify(() => lookUp.close()).called(1);
  }

  /// A client opened on [keys], whose connection is [lookUp].
  Future<AtClient> clientOn(AtKeysIo keys) async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    final pref = AtClientPreference()
      ..rootDomain = InternetAddress.loopbackIPv4.address
      ..rootPort = port
      ..hiveStoragePath = '${dir.path}/storage'
      ..namespace = 'lifecycle';
    when(() => lookUp.isConnectionAvailable()).thenReturn(false);
    return Atsign(atSign).open(
        keys: keys,
        preference: pref,
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: atDirectoryOf(pref),
        atLookUp: lookUp,
        storage: hiveStoreFor(atSign, pref));
  }

  /// Catalogue: features/at_client/grants_held_by.feature
  test('Primary keys', () async {
    atServerHolds({'other': 'rw'});
    for (final id in [null, 'primary']) {
      final grants = await held(InMemoryAtKeysIo.holding(atSign, keysAs(id)));

      expect(built, 0, reason: 'no connection was built, enrollment id $id');
      expect(grants.isPrimary, isTrue, reason: 'enrollment id $id');
      expect(grants.namespaces, {'*': 'rw', '__manage': 'rw'});
    }
  });

  /// Catalogue: features/at_client/grants_held_by.feature
  test('Keys that record their grants', () async {
    atServerHolds({'other': 'rw'});

    final grants = await held(InMemoryAtKeysIo.holding(
        atSign, keysAs('e-1', {'sshrvd': 'r', 'sshnp': 'rw'})));

    expect(built, 0, reason: 'no connection was built');
    expect(grants.isPrimary, isFalse);
    expect(entries(grants.namespaces), ['sshrvd: r', 'sshnp: rw']);
  });

  /// Catalogue: features/at_client/grants_held_by.feature
  test('Keys that record no grants', () async {
    final keys = keysAs('e-1');
    final writes = await _CountingAtKeysIo.holding(atSign, keys);
    final before = jsonEncode(keys.toJson());
    atServerHolds({'sshnp': 'rw'});

    final grants = await held(writes);

    expect(grants.isPrimary, isFalse);
    expect(grants.namespaces, {'sshnp': 'rw'});
    expect(built, 1);
    verifyOneFetchAndClosed();
    verifyNever(() => lookUp.executeVerb(any()));
    expect(jsonEncode((await writes.read(atSign)).toJson()), before,
        reason: 'the keys document is unchanged');
    expect(writes.writes, 0, reason: 'nothing was written to the keys');
    expect(Directory(dir.path).listSync(), isEmpty,
        reason: 'nothing was stored on the device');
  });

  /// Catalogue: features/at_client/grants_held_by.feature
  test('The same answer as a client gives', () async {
    final kinds = <String, AtKeys>{
      'primary': keysAs(),
      'recorded': keysAs('e-1', {'sshrvd': 'r', 'sshnp': 'rw'}),
      'not recorded': keysAs('e-1'),
    };
    for (final MapEntry(key: kind, value: keys) in kinds.entries) {
      atServerHolds({'sshrvd': 'r', 'sshnp': 'rw'});
      final io = InMemoryAtKeysIo.holding(atSign, keys);

      final heldBy = await held(io);
      final client = await clientOn(io);
      final own = await client.ownGrants();

      expect(heldBy.isPrimary, own.isPrimary, reason: kind);
      expect(entries(heldBy.namespaces), entries(own.namespaces), reason: kind);
      expect(own.namespaces, isNotEmpty, reason: 'the fixture discriminates');
      await client.stop();
      AtClientImpl.atClientInstanceMap.clear();
      reset(lookUp);
      stubLookUp();
    }
  });

  /// Catalogue: features/at_client/grants_held_by.feature
  test('Keys for an enrollment still awaiting approval', () async {
    await expectLater(
        held(InMemoryAtKeysIo.holding(atSign, pendingKeys())),
        throwsA(isA<AtEnrollmentPendingException>()
            .having((e) => e.pendingEnrollmentIds, 'pending', ['e-1']).having(
                (e) => e.cause,
                'cause',
                AtKeysUnusableCause.pendingEnrollment)));
    expect(built, 0, reason: 'no connection was built');
  });

  /// Catalogue: features/at_client/grants_held_by.feature
  test('Keys with no credential for the Atsign', () async {
    await expectLater(held(InMemoryAtKeysIo.holding(atSign, AtKeys())),
        throwsA(isA<AtNoCredentialException>()));
    await expectLater(
        held(InMemoryAtKeysIo()),
        throwsA(isA<AtKeysUnusableException>()
            .having((e) => e.cause, 'cause', AtKeysUnusableCause.absent)));
    expect(built, 0, reason: 'no connection was built');
  });

  /// Catalogue: features/at_client/grants_held_by.feature
  test('The atServer refuses the credential', () async {
    final refusals = <String, Future<bool> Function()>{
      'the PKAM is refused': () async => false,
      'revoked': () async =>
          throw AtLookUpException('AT0027', 'enrollment e-1 is revoked'),
      'expired': () async =>
          throw AtLookUpException('AT0029', 'enrollment e-1 is expired'),
      'denied': () async =>
          throw AtLookUpException('AT0025', 'enrollment e-1 was denied'),
    };
    final causes = <String, AtConnectionCause>{
      'the PKAM is refused': AtConnectionCause.unauthenticated,
      'revoked': AtConnectionCause.revoked,
      'expired': AtConnectionCause.invalidEnrollment,
      'denied': AtConnectionCause.enrollmentDenied,
    };
    for (final MapEntry(key: name, value: pkam) in refusals.entries) {
      when(() => lookUp.pkamAuthenticate()).thenAnswer((_) => pkam());

      await expectLater(
          held(InMemoryAtKeysIo.holding(atSign, keysAs('e-1'))),
          throwsA(isA<AtCredentialRefusedException>()
              .having((e) => e.state.cause, 'cause', causes[name])
              .having((e) => e.message, 'message', contains('e-1'))),
          reason: name);
    }
    verifyNever(() => lookUp.executeCommand(any(), auth: any(named: 'auth')));
  });

  /// Catalogue: features/at_client/grants_held_by.feature
  test('The atServer cannot be reached', () async {
    when(() => lookUp.pkamAuthenticate())
        .thenThrow(AtConnectException('no route to the atServer'));

    await expectLater(held(InMemoryAtKeysIo.holding(atSign, keysAs('e-1'))),
        throwsA(isA<AtConnectException>()));
  });

  /// Catalogue: features/at_client/grants_held_by.feature
  test('The connection is closed when the fetch fails', () async {
    when(() => lookUp.executeCommand(fetch, auth: true))
        .thenThrow(AtTimeoutException('no answer from the atServer'));

    await expectLater(held(InMemoryAtKeysIo.holding(atSign, keysAs('e-1'))),
        throwsA(isA<AtTimeoutException>()));
    verify(() => lookUp.close()).called(1);
  });

  /// Catalogue: features/at_client/own_grants.feature
  group(
      'A record that cannot be read as grants is an AtException, as it is '
      'for a client', () {
    final cases = <String, ({String? answer, String cause})>{
      'no namespaces': (answer: record(null), cause: 'holds no namespaces'),
      'an access that is not text': (
        answer: record({'sshnp': 5}),
        cause: 'not text'
      ),
      'an answer that is not JSON': (
        answer: 'data:not-json',
        cause: 'FormatException'
      ),
      'no answer': (answer: null, cause: 'holds no namespaces'),
    };
    for (final MapEntry(key: name, value: (:answer, :cause)) in cases.entries) {
      test(name, () async {
        when(() => lookUp.executeCommand(fetch, auth: true))
            .thenAnswer((_) async => answer);

        await expectLater(
            held(InMemoryAtKeysIo.holding(atSign, keysAs('e-1'))),
            throwsA(isA<AtEnrollmentException>()
                .having((e) => e.message, 'message', contains('e-1'))
                .having((e) => e.message, 'message', contains(cause))));
        verify(() => lookUp.close()).called(1);
      });
    }
  });
}

class _FakeVerbBuilder extends Fake implements VerbBuilder {}

/// Keys that count the writes made to them after they were loaded.
class _CountingAtKeysIo extends InMemoryAtKeysIo {
  int writes = 0;

  static Future<_CountingAtKeysIo> holding(String atSign, AtKeys keys) async {
    final io = _CountingAtKeysIo();
    await io.write(atSign, keys);
    io.writes = 0;
    return io;
  }

  @override
  Future<void> write(String atsign, AtKeys atKeys) {
    writes++;
    return super.write(atsign, atKeys);
  }

  @override
  FutureOr<void> flush(Atsign atsign, AtKeys atKeys) {
    writes++;
    return super.flush(atsign, atKeys);
  }
}
