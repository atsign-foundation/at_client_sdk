import 'dart:async';
import 'dart:convert';

import 'package:at_auth/at_auth.dart'
    show CryptographicMaterialAlgorithm, publicKeyKidOfBase64;
import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart' as barrel;
import 'package:at_client/at_client_io.dart';
import 'package:at_client/at_client_mixins.dart' show rememberOwnLinkedKids;
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/pq_client_bootstrap.dart';
import 'package:at_client/src/enroll/privilege_resolver.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_demo_data/at_demo_data.dart' as demo;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/recording_remote.dart';
import 'test_utils/transport.dart';
import 'test_utils/unreadable_keys_io.dart';

class _MockAtClient extends Mock implements AtClient {}

class _FakeVerbBuilder extends Fake implements VerbBuilder {}

class _FakePrivilege implements EnrollmentPrivilegeResolver {
  int calls = 0;

  @override
  Future<bool> isFullyPrivileged() async {
    calls++;
    return true;
  }

  @override
  Future<bool> isEnrollmentFullyPrivileged(String enrollmentId) async => true;
}

/// A program can tell what post-quantum start-up did: the report a client's
/// start-up completes with, and the retrofit outcome readable as it opens.
///
/// Catalogue: features/at_client/pq_startup_report.feature
void main() {
  const atSign = '@alice';
  const enrollmentId = 'e-1';
  const bound = Duration(seconds: 20);
  final logs = RecordedLogs();

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(_FakeVerbBuilder());
    registerFallbackValue(FakeLookupVerbBuilder());
    registerFallbackValue(AtKey());
  });

  setUp(logs.records.clear);

  tearDown(() async {
    for (final client
        in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
      await client.stop();
    }
    AtClientImpl.atClientInstanceMap.clear();
  });

  /// Awaits [bootstrap]'s report, asserting that it and `startupComplete`
  /// complete together: each one's listener finds the other complete a
  /// single microtask later, which it would not had either waited on
  /// anything.
  Future<PqStartupReport> reportOf(PqClientBootstrap bootstrap) async {
    var completeDone = false;
    var reportDone = false;
    bool? reportSeenFromComplete;
    bool? completeSeenFromReport;
    unawaited(bootstrap.startupComplete.then((_) {
      completeDone = true;
      scheduleMicrotask(() => reportSeenFromComplete = reportDone);
    }));
    unawaited(bootstrap.startupReport.then((_) {
      reportDone = true;
      scheduleMicrotask(() => completeSeenFromReport = completeDone);
    }));
    final report = await bootstrap.startupReport.timeout(bound,
        onTimeout: () => fail('the report did not complete within $bound'));
    await bootstrap.startupComplete.timeout(bound,
        onTimeout: () =>
            fail('startupComplete did not complete within $bound'));
    await Future<void>(() {});
    expect(reportSeenFromComplete, isTrue,
        reason: 'startupComplete completed while the report had not');
    expect(completeSeenFromReport, isTrue,
        reason: 'the report completed while startupComplete had not');
    return report;
  }

  /// A keyfile whose [enrollmentId] authenticates with ML-DSA-65, as pqActive
  /// asks, holding real atSign encryption keys and, unless [signingKey] is
  /// false, an ML-DSA-65 client data signing key.
  Future<InMemoryAtKeysIo> pqKeyfile({bool signingKey = true}) async {
    final io = await typedKeyfile(atSign,
        enrollmentId: enrollmentId, withAtSignKeys: false);
    await keyfileHolding(atSign,
        io: io,
        encryptionKeyPair: RsaKeyPair.generate(),
        selfEncryptionKey: AESKey.generate(32).key);
    if (signingKey) {
      final pair = await MlDsa65PureDartAlgo().generateKeyPair();
      await io.update(atSign.toAtsign(), (keys) {
        keys.fileSigningMaterial(
            enrollmentId: enrollmentId,
            algorithm: CryptographicMaterialAlgorithm.mlDsa65,
            publicKey: base64Encode(pair.publicKey),
            privateKey: base64Encode(pair.secretKey));
        return true;
      });
    }
    return io;
  }

  /// A legacy keys store enrolled as [enrollmentId], which authenticates with
  /// RSA-2048, so a pqActive start is due a retrofit; it records the app and
  /// device a retrofit carries over.
  Future<InMemoryAtKeysIo> legacyKeyfile() async {
    const demoAtSign = '@alice\u{1F6E0}';
    final keys = AtKeys.legacy(
      apkamPublicKey: demo.pkamPublicKeyMap[demoAtSign],
      apkamPrivateKey: demo.pkamPrivateKeyMap[demoAtSign],
      encryptionPublicKey: demo.encryptionPublicKeyMap[demoAtSign],
      encryptionPrivateKey: demo.encryptionPrivateKeyMap[demoAtSign],
      selfEncryptionKey: demo.aesKeyMap[demoAtSign],
      enrollmentId: enrollmentId,
    )..recordEnrollmentSnapshot(enrollmentId,
        namespaces: {'buzz': 'rw'}, appName: 'buzz', deviceName: 'laptop');
    final io = InMemoryAtKeysIo();
    await io.write(atSign, keys);
    return io;
  }

  /// An atServer holding nothing for this client, whose connection answers
  /// an `enroll:request` with [enrollRequest] and refuses every other command.
  MockRemoteSecondary quietAtServer(
      {String enrollRequest = 'error:AT0011-Internal server exception'}) {
    final lookUp = MockAtLookupImpl();
    when(() => lookUp.executeCommand(any(), auth: any(named: 'auth')))
        .thenAnswer((invocation) async =>
            (invocation.positionalArguments.first as String)
                    .startsWith('enroll:request:')
                ? enrollRequest
                : 'error:AT0011-Internal server exception');
    when(() => lookUp.close()).thenAnswer((_) async {});
    final remote = MockRemoteSecondary();
    when(() => remote.atLookUp).thenReturn(lookUp);
    when(() => remote.executeVerb(any())).thenAnswer((invocation) async =>
        invocation.positionalArguments.first is ScanVerbBuilder
            ? 'data:[]'
            : 'data:null');
    when(() => remote.executeCommand(any(that: startsWith('enroll:fetch')),
            auth: any(named: 'auth')))
        .thenAnswer((_) async => throw AtKeyNotFoundException('not held'));
    when(() => remote.executeCommand(any(that: startsWith('enroll:listns')),
        auth: any(named: 'auth'))).thenAnswer((_) async => 'data:[]');
    return remote;
  }

  /// An atServer on which [enrollmentId] holds `*:rw` and `__manage:rw` and
  /// the atSign publishes no signing root, logging every wire operation into
  /// the returned list.
  ({MockRemoteSecondary remote, List<String> events}) recordingAtServer() {
    final events = <String>[];
    final remote = buildRecordingRemote(
        events: events,
        remoteData: {},
        remoteMeta: {},
        atSign: atSign,
        enrollments: {
          '$enrollmentId.new.enrollments.__manage$atSign': {
            'appName': 'buzz',
            'deviceName': 'laptop',
            'namespace': {'*': 'rw', '__manage': 'rw'},
            'status': 'approved',
          }
        });
    return (remote: remote, events: events);
  }

  Future<AtClientImpl> open(AtClientPreference preference, InMemoryAtKeysIo io,
          MockRemoteSecondary remote) async =>
      await AtClientImpl.create(atSign, 'buzz', preference,
              lookUps: loopbackLookUps(),
              secondaryAddressFinder: await refusingAtDirectory(),
              remoteSecondary: remote,
              atKeysIo: io,
              enrollmentId: enrollmentId,
              storage:
                  InMemoryAtClientStorage(atSign: atSign, closedByClient: true))
          as AtClientImpl;

  AtClientPreference pqActive({bool inert = false}) => AtClientPreference(
      posture: PqPosture.pqActive,
      pqStartupGates: inert ? const PqStartupGates.inert() : null);

  group('a start-up run on a client', () {
    test('The report completes when start-up finishes', () async {
      final client =
          await open(pqActive(), await pqKeyfile(), recordingAtServer().remote);
      final bootstrap = client.pqBootstrap!;
      expect(bootstrap.gates, const PqStartupGates(),
          reason: 'the premise: a pqActive client runs every step');

      final report = await reportOf(bootstrap);

      expect(report.end, PqStartupEnd.finished);
      expect(report.atSign, atSign);
      expect(report.enrollmentId, enrollmentId);
      expect(report.error, isNull);
    });

    test('Linked own keys are reported', () async {
      final server = recordingAtServer();
      final client = await open(pqActive(), await pqKeyfile(), server.remote);

      final report = await reportOf(client.pqBootstrap!);

      expect(server.events, contains('enroll:link:$enrollmentId:rootlink'),
          reason: 'the premise: start-up root-linked this enrollment\'s keys');
      expect(report.ownKeysLinked, isTrue);
      expect(report.end, PqStartupEnd.finished);
    });

    test('Own keys start-up could not link are reported', () async {
      final server = recordingAtServer();
      when(() => server.remote.executeVerb(any(that: isA<EnrollVerbBuilder>())))
          .thenAnswer((invocation) async {
        final builder = invocation.positionalArguments.first;
        if (builder is EnrollVerbBuilder &&
            builder.operation == EnrollOperationEnum.link) {
          server.events.add('enroll:link:${builder.enrollmentId}:refused');
          return 'error:AT0011-Internal server exception : link refused';
        }
        throw StateError('unhandled ${builder.runtimeType}');
      });
      final client = await open(pqActive(), await pqKeyfile(), server.remote);

      final report = await reportOf(client.pqBootstrap!);

      expect(server.events, contains('enroll:link:$enrollmentId:refused'),
          reason: 'the premise: start-up asked, and the atServer refused');
      expect(report.ownKeysLinked, isFalse);
      expect(report.end, PqStartupEnd.finished);
    });

    test('The signing keys in use are reported', () async {
      final client =
          await open(pqActive(), await pqKeyfile(), recordingAtServer().remote);

      final report = await reportOf(client.pqBootstrap!);

      expect(report.signingKeyAlgorithms, [SigningAlgoType.mldsa65]);
    });

    test('A client asked to do no post-quantum start-up says nothing was asked',
        () async {
      final client = await open(AtClientPreference(posture: PqPosture.legacy),
          await legacyKeyfile(), quietAtServer());
      expect(client.pqBootstrap!.gates, const PqStartupGates.inert(),
          reason: 'the premise: a legacy client gets every gate off');

      final report = await reportOf(client.pqBootstrap!);

      expect(report.end, PqStartupEnd.nothingAsked);
      expect(report.ownKeysLinked, isNull);
      expect(report.retrofit?.result, RetrofitResult.notDue);
    });
  });

  group('the retrofit, as the client opens', () {
    test('A replaced enrollment is reported at once and in the report',
        () async {
      final remote = quietAtServer(
          enrollRequest: 'data:${jsonEncode({
            'enrollmentId': 'e-2',
            'status': 'approved'
          })}');
      final client =
          await open(pqActive(inert: true), await legacyKeyfile(), remote);

      final outcome = AtClientImpl.retrofitOutcomeOf(client);

      expect(outcome?.result, RetrofitResult.replaced);
      expect(outcome?.previousEnrollmentId, enrollmentId);
      expect(outcome?.newEnrollmentId, 'e-2');
      expect(outcome?.reason, isNull);
      expect(client.enrollmentId, 'e-2');
      final report = await reportOf(client.pqBootstrap!);
      expect(report.retrofit?.result, RetrofitResult.replaced);
      expect(report.retrofit?.previousEnrollmentId, enrollmentId);
      expect(report.retrofit?.newEnrollmentId, 'e-2');
      expect(report.enrollmentId, 'e-2');
    });

    test('An enrollment that needs no retrofit says so', () async {
      final client = await open(pqActive(inert: true),
          await pqKeyfile(signingKey: false), quietAtServer());

      final outcome = AtClientImpl.retrofitOutcomeOf(client);

      expect(outcome?.result, RetrofitResult.notDue);
      expect(outcome?.previousEnrollmentId, isNull);
      expect(outcome?.newEnrollmentId, isNull);
      expect(outcome?.reason, isNull);
      expect(AtClientImpl.retrofitOutcomeOf(_MockAtClient()), isNull,
          reason: 'a client that is not an AtClientImpl has no outcome');
    });

    test('A retrofit that does not happen is reported with its reason',
        () async {
      final client = await open(
          pqActive(inert: true), await legacyKeyfile(), quietAtServer());

      final outcome = AtClientImpl.retrofitOutcomeOf(client);

      expect(client.enrollmentId, enrollmentId,
          reason: 'it opens on the enrollment it had');
      expect(outcome?.result, RetrofitResult.notReplaced);
      expect(outcome?.reason, RetrofitNotReplacedReason.exception);
      expect(outcome?.error, contains('AT0011'));
      expect(outcome?.newEnrollmentId, isNull);
      final report = await reportOf(client.pqBootstrap!);
      expect(report.retrofit?.reason, RetrofitNotReplacedReason.exception);
    });
  });

  group('a start-up run on its own', () {
    late _MockAtClient client;

    setUp(() {
      client = _MockAtClient();
      when(() => client.getCurrentAtSign()).thenReturn(atSign);
      when(() => client.enrollmentId).thenReturn(enrollmentId);
      when(() => client.getPreferences()).thenReturn(null);
      when(() => client.dataEvents)
          .thenAnswer((_) => const Stream<DataEvent>.empty());
      final syncService = MockSyncService();
      when(() => client.syncService).thenReturn(syncService);
      final notifications = MockNotificationService();
      when(() => client.notificationService).thenReturn(notifications);
      when(() => notifications.subscribe(
              regex: any(named: 'regex'),
              shouldDecrypt: any(named: 'shouldDecrypt')))
          .thenAnswer((_) => const Stream<AtNotification>.empty());
      when(() => client.getAtKeys(
              regex: any(named: 'regex'),
              sharedBy: any(named: 'sharedBy'),
              sharedWith: any(named: 'sharedWith'),
              showHiddenKeys: any(named: 'showHiddenKeys'),
              useRemoteAtServer: any(named: 'useRemoteAtServer')))
          .thenAnswer((_) async => <AtKey>[]);
      when(() => client.get(any(),
              getRequestOptions: any(named: 'getRequestOptions')))
          .thenAnswer((inv) async =>
              throw AtKeyNotFoundException('${inv.positionalArguments[0]}'));
      when(() => client.put(any(), any(),
              putRequestOptions: any(named: 'putRequestOptions')))
          .thenAnswer((_) async => true);
    });

    test("A stopped client's report says so", () async {
      final privilege = _FakePrivilege();
      final bootstrap = PqClientBootstrap(client,
          keysIo: InMemoryAtKeysIo(),
          privilege: privilege,
          sweepUnanchoredEnrollments: () async => 0);
      final reachedMint = Completer<void>();
      final held = Completer<void>();
      bootstrap.holdBeforeMint = () {
        reachedMint.complete();
        return held.future;
      };

      unawaited(bootstrap.startup());
      await reachedMint.future.timeout(bound);
      final callsAtStop = privilege.calls;
      bootstrap.stop();
      held.complete();
      final report = await reportOf(bootstrap);

      expect(report.end, PqStartupEnd.stopped);
      expect(report.error, isNull);
      expect(privilege.calls, callsAtStop,
          reason: 'the premise: no step after the stop ran');
    });

    test('Start-up that fails before its steps still ends', () async {
      final privilege = _FakePrivilege();
      var swept = 0;
      final bootstrap = PqClientBootstrap(client,
          keysIo: InMemoryAtKeysIo(),
          privilege: privilege,
          sweepUnanchoredEnrollments: () async => ++swept);
      when(() => client.getPreferences())
          .thenThrow(Exception('the preferences cannot be read'));

      unawaited(bootstrap.startup());
      final report = await reportOf(bootstrap);

      expect(report.end, PqStartupEnd.failed);
      expect(report.error, 'Exception: the preferences cannot be read');
      expect((privilege.calls, swept), (0, 0), reason: 'no step ran');
      expect(logs.at('WARNING'),
          contains(contains('failed before its first step')),
          reason: 'the failure is logged at warning');
    });

    /// Every step gate off but the read path's, so start-up was asked
    /// something and runs no step.
    const noSteps = PqStartupGates(
      hydrateHeldSecrets: false,
      collectConveyedKeys: false,
      startEnvelopeListener: false,
      mintInUseSigningKeys: false,
      refreshOwnLinks: false,
      reconcileKeyPackage: false,
      seedNamespaceKeys: false,
      requestRootPrivate: false,
      requestMissingPrivates: false,
      anchorOwnKeys: false,
      sweepUnanchoredEnrollments: false,
      reconcileEnrollmentSnapshot: false,
    );

    /// A keyfile holding an ML-DSA-65 client data signing key for
    /// [heldFor], recorded as linked, and the report of a start-up over it.
    Future<PqStartupReport> reportOverLinkedKey(String heldFor) async {
      final pair = await MlDsa65PureDartAlgo().generateKeyPair();
      final publicKey = base64Encode(pair.publicKey);
      final io = InMemoryAtKeysIo();
      await io.write(atSign, AtKeys());
      await io.update(atSign.toAtsign(), (keys) {
        keys.fileSigningMaterial(
            enrollmentId: heldFor,
            algorithm: CryptographicMaterialAlgorithm.mlDsa65,
            publicKey: publicKey,
            privateKey: base64Encode(pair.secretKey));
        return true;
      });
      when(() => client.atKeysIo).thenReturn(io);
      rememberOwnLinkedKids(client, {publicKeyKidOfBase64(publicKey)});
      final bootstrap = PqClientBootstrap(client,
          keysIo: io,
          privilege: _FakePrivilege(),
          sweepUnanchoredEnrollments: () async => 0,
          gates: noSteps);
      unawaited(bootstrap.startup());
      return reportOf(bootstrap);
    }

    test(
        "a client on the atSign's own keys reports linking as not applying, "
        'even with its key recorded as linked', () async {
      when(() => client.enrollmentId).thenReturn(null);

      final report = await reportOverLinkedKey('primary');

      expect(report.signingKeyAlgorithms, [SigningAlgoType.mldsa65],
          reason: 'the premise: it holds a signing key, so the null is not '
              'for holding none');
      expect(report.end, PqStartupEnd.finished);
      expect(report.ownKeysLinked, isNull);
    });

    test('the same key on an enrollment reports linked', () async {
      final report = await reportOverLinkedKey(enrollmentId);

      expect(report.signingKeyAlgorithms, [SigningAlgoType.mldsa65]);
      expect(report.ownKeysLinked, isTrue,
          reason: 'the control for the own-credential null above');
    });

    test('an enrollment holding no signing key reports linking as not applying',
        () async {
      final io = InMemoryAtKeysIo();
      await io.write(atSign, AtKeys());
      when(() => client.atKeysIo).thenReturn(io);
      rememberOwnLinkedKids(client, const {});
      final bootstrap = PqClientBootstrap(client,
          keysIo: io,
          privilege: _FakePrivilege(),
          sweepUnanchoredEnrollments: () async => 0,
          gates: noSteps);

      unawaited(bootstrap.startup());
      final report = await reportOf(bootstrap);

      expect(report.signingKeyAlgorithms, isEmpty);
      expect(report.ownKeysLinked, isNull);
    });

    test('a keyfile that cannot be read reports linking as not known',
        () async {
      final io = UnreadableKeysIo();
      when(() => client.atKeysIo).thenReturn(io);
      final bootstrap = PqClientBootstrap(client,
          keysIo: io,
          privilege: _FakePrivilege(),
          sweepUnanchoredEnrollments: () async => 0,
          gates: noSteps);

      unawaited(bootstrap.startup());
      final report = await reportOf(bootstrap);

      expect(logs.at('WARNING'),
          contains(contains('Could not read which signing keys')),
          reason: 'the premise: the keyfile read failed');
      expect(report.signingKeyAlgorithms, isEmpty);
      expect(report.ownKeysLinked, isNull);
    });
  });

  test('A program can name the sealing-scheme refusal', () async {
    final key = await XWingKeyPair.generate();
    final ring = InMemoryNskeyKeyRing()
      ..seedPublicOnly('@bob', 'wavi', publicKey: key.publicKeyBytes);
    final resolver = barrel.NskeyResolver(ring,
        sealsToKeyAlgorithms: const [barrel.SecretSharingAlgos.mlKem1024]);

    Object? caught;
    try {
      await resolver.resolve('@bob', 'wavi');
    } on barrel.SealingSchemeMismatchException catch (e) {
      caught = e;
    }

    expect(caught, isA<barrel.SealingSchemeMismatchException>());
    expect('$caught', contains('no algorithm in common'));
  });
}
