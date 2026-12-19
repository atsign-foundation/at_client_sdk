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

import '../test_utils/fake_at_server.dart';
import '../test_utils/hive_store.dart';
import '../test_utils/ml_dsa_keyfile.dart';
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
  });

  /// Catalogue: features/at_client/grants_held_by.feature
  test('Keys that record no grants, in the typed keyfile shape', () async {
    atServerHolds({'sshnp': 'rw'});

    final grants = await held(await typedKeyfile(atSign, enrollmentId: 'e-1'));

    expect(grants.isPrimary, isFalse);
    expect(grants.namespaces, {'sshnp': 'rw'});
    expect(built, 1);
    verifyOneFetchAndClosed();
  });

  /// Catalogue: features/at_client/grants_held_by.feature
  group('Nothing is stored on the device', () {
    test('a read touches no file or directory', () async {
      atServerHolds({'sshnp': 'rw'});
      final keys = InMemoryAtKeysIo.holding(atSign, keysAs('e-1'));

      final touched = await _filesTouchedBy(() => held(keys));

      expect(touched, isEmpty);
    });

    test('the recorder sees a file the work opens', () async {
      final touched =
          await _filesTouchedBy(() async => File('${dir.path}/control'));

      expect(touched, ['${dir.path}/control']);
    });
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
  test('A connection lost during the fetch is thrown as it is', () async {
    when(() => lookUp.executeCommand(any(), auth: any(named: 'auth')))
        .thenThrow(const SocketException('Broken pipe'));

    await expectLater(held(InMemoryAtKeysIo.holding(atSign, keysAs('e-1'))),
        throwsA(isA<SocketException>()));
    verify(() => lookUp.close()).called(1);
  });

  /// Catalogue: features/at_client/grants_held_by.feature
  group('The connection is closed', () {
    final keys = InMemoryAtKeysIo.holding(atSign, keysAs('e-1'));

    test('after the fetch, whatever it answers', () async {
      atServerHolds({'sshnp': 'rw'});

      await held(keys);

      verifyInOrder([
        () => lookUp.executeCommand(fetch, auth: true),
        () => lookUp.close(),
      ]);
    });

    test('when the fetch fails', () async {
      when(() => lookUp.executeCommand(fetch, auth: true))
          .thenThrow(AtTimeoutException('no answer from the atServer'));

      await expectLater(held(keys), throwsA(isA<AtTimeoutException>()));
      verify(() => lookUp.close()).called(1);
    });

    test('when the credential is refused', () async {
      when(() => lookUp.pkamAuthenticate()).thenAnswer((_) async => false);

      await expectLater(
          held(keys), throwsA(isA<AtCredentialRefusedException>()));
      verify(() => lookUp.close()).called(1);
    });

    test('and a close that throws leaves the answer as it was', () async {
      atServerHolds({'sshnp': 'rw'});
      when(() => lookUp.close()).thenThrow(StateError('socket already gone'));

      final grants = await held(keys);

      expect(grants.namespaces, {'sshnp': 'rw'});
      verify(() => lookUp.close()).called(1);
    });

    test('and a close that throws leaves the fetch\'s error as it was',
        () async {
      when(() => lookUp.executeCommand(fetch, auth: true))
          .thenThrow(AtTimeoutException('no answer from the atServer'));
      when(() => lookUp.close()).thenThrow(StateError('socket already gone'));

      await expectLater(held(keys), throwsA(isA<AtTimeoutException>()));
      verify(() => lookUp.close()).called(1);
    });
  });

  /// Catalogue: features/at_client/grants_held_by.feature
  group('A failure of the fetch itself is an AtException', () {
    final keys = InMemoryAtKeysIo.holding(atSign, keysAs('e-1'));

    Matcher failsAs(Matcher type, String code) => throwsA(allOf(
        type,
        isNot(isA<AtLookUpException>()),
        isA<AtException>().having(
            (e) => e.originalError,
            'originalError',
            isA<AtLookUpException>()
                .having((e) => e.errorCode, 'code', code))));

    test('an error reply names its code', () async {
      when(() => lookUp.executeCommand(fetch, auth: true))
          .thenThrow(AtLookUpException.errorReply('AT0003', 'Invalid syntax'));

      await expectLater(
          held(keys), failsAs(isA<InvalidSyntaxException>(), 'AT0003'));
      verify(() => lookUp.close()).called(1);
    });

    test('an empty reply, which at_lookup throws as AT0014', () async {
      when(() => lookUp.executeCommand(fetch, auth: true))
          .thenThrow(AtLookUpException('AT0014', 'Request timed out'));

      await expectLater(held(keys), failsAs(isA<AtException>(), 'AT0014'));
      verify(() => lookUp.close()).called(1);
    });

    test('an error reply over a real connection', () async {
      final server = FakeAtServer(atSign: atSign, runsClientAuthenticator: true)
        ..answerVerb = (command) =>
            command.startsWith('enroll:fetch') ? 'error:AT0003-Invalid' : null;

      await expectLater(
          Atsign(atSign).grantsHeldBy(
              keys: InMemoryAtKeysIo.holding(atSign, keysAs('e-1')),
              rootDomain: rootDomain,
              lookUps: server.lookUps,
              secondaryAddressFinder: server.addressFinder),
          failsAs(isA<InvalidSyntaxException>(), 'AT0003'));
    });

    test('a refusal on the fetch is a refusal of the credential', () async {
      final refusals = <String, Object>{
        'a re-authentication the atServer refuses': AtAuthErrorReplyException(
            'the atServer refused the PKAM: AT0027',
            errorCode: 'AT0027'),
        'an error reply that names the enrollment revoked':
            AtLookUpException.errorReply('AT0027', 'enrollment e-1 is revoked'),
      };
      for (final MapEntry(key: name, value: error) in refusals.entries) {
        when(() => lookUp.executeCommand(fetch, auth: true)).thenThrow(error);

        await expectLater(
            held(keys),
            throwsA(isA<AtCredentialRefusedException>().having(
                (e) => e.state.cause, 'cause', AtConnectionCause.revoked)),
            reason: name);
      }
    });
  });

  /// Catalogue: features/at_client/grants_held_by.feature
  group('The connection names the app', () {
    const prefix = 'from:$atSign:clientConfig:';

    Future<Map<String, dynamic>> configSentWith(
        AtClientParticulars? particulars) async {
      final server = FakeAtServer(atSign: atSign, runsClientAuthenticator: true)
        ..answerVerb = (command) =>
            command.startsWith('enroll:fetch') ? record({'sshnp': 'rw'}) : null;

      await Atsign(atSign).grantsHeldBy(
          keys: InMemoryAtKeysIo.holding(atSign, keysAs('e-1')),
          rootDomain: rootDomain,
          lookUps: server.lookUps,
          secondaryAddressFinder: server.addressFinder,
          particulars: particulars);

      expect(server.froms, hasLength(1),
          reason: 'the control: one connection authenticated');
      expect(server.froms.single, startsWith(prefix));
      return jsonDecode(server.froms.single.substring(prefix.length).trim())
          as Map<String, dynamic>;
    }

    test('in the from: of the connection', () async {
      final config = await configSentWith(AtClientParticulars()
        ..appName = 'acme_chat'
        ..appVersion = '2.3.1');

      expect(config['appName'], 'acme_chat');
      expect(config['appVersion'], '2.3.1');
    });
  });

  /// Catalogue: features/at_client/grants_held_by.feature
  test('The keys are read once on the fetch path', () async {
    final keys = _CountingAtKeysIo();
    await keys.write(atSign, keysAs('e-1'));
    final server = FakeAtServer(atSign: atSign, runsClientAuthenticator: true)
      ..answerVerb = (command) =>
          command.startsWith('enroll:fetch') ? record({'sshnp': 'rw'}) : null;
    keys.reads = 0;

    await Atsign(atSign).grantsHeldBy(
        keys: keys,
        rootDomain: rootDomain,
        lookUps: server.lookUps,
        secondaryAddressFinder: server.addressFinder);

    expect(server.froms, hasLength(1),
        reason: 'the control: the authenticator ran against the keys');
    expect(keys.reads, 1);
  });

  /// Catalogue: features/at_client/grants_held_by.feature
  group('A record that cannot be read as grants is an AtEnrollmentException',
      () {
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

/// Keys that count the writes made to them after they were loaded, and the
/// reads made of them.
class _CountingAtKeysIo extends InMemoryAtKeysIo {
  int writes = 0;
  int reads = 0;

  @override
  FutureOr<AtKeys> read(String atsign) {
    reads++;
    return super.read(atsign);
  }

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

/// The paths of every file, directory or link [work] makes the platform
/// build, in order.
Future<List<String>> _filesTouchedBy(Future<void> Function() work) async {
  final overrides = _RecordingIO();
  await IOOverrides.runWithIOOverrides(work, overrides);
  return overrides.touched;
}

base class _RecordingIO extends IOOverrides {
  final List<String> touched = [];

  @override
  File createFile(String path) {
    touched.add(path);
    return super.createFile(path);
  }

  @override
  Directory createDirectory(String path) {
    touched.add(path);
    return super.createDirectory(path);
  }

  @override
  Link createLink(String path) {
    touched.add(path);
    return super.createLink(path);
  }
}
