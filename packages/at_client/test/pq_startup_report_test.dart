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
import 'package:at_client/src/client/pq_startup_gates.dart';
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
    AtClientImpl.supersededInstanceKeys.clear();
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
  /// device a retrofit carries over unless [names] is false.
  Future<InMemoryAtKeysIo> legacyKeyfile(
      {bool names = true, InMemoryAtKeysIo? into}) async {
    const demoAtSign = '@alice\u{1F6E0}';
    final keys = AtKeys.legacy(
      apkamPublicKey: demo.pkamPublicKeyMap[demoAtSign],
      apkamPrivateKey: demo.pkamPrivateKeyMap[demoAtSign],
      encryptionPublicKey: demo.encryptionPublicKeyMap[demoAtSign],
      encryptionPrivateKey: demo.encryptionPrivateKeyMap[demoAtSign],
      selfEncryptionKey: demo.aesKeyMap[demoAtSign],
      enrollmentId: enrollmentId,
    )..recordEnrollmentSnapshot(enrollmentId,
        namespaces: {'buzz': 'rw'},
        appName: names ? 'buzz' : null,
        deviceName: names ? 'laptop' : null);
    final io = into ?? InMemoryAtKeysIo();
    await io.write(atSign, keys);
    return io;
  }

  /// An atServer holding nothing for this client, whose connection answers
  /// an `enroll:request` with [enrollRequest], or with what
  /// [onEnrollRequest] returns or throws, and refuses every other command.
  MockRemoteSecondary quietAtServer(
      {String enrollRequest = 'error:AT0011-Internal server exception',
      String Function()? onEnrollRequest}) {
    final lookUp = MockAtLookupImpl();
    when(() => lookUp.executeCommand(any(), auth: any(named: 'auth')))
        .thenAnswer((invocation) async =>
            (invocation.positionalArguments.first as String)
                    .startsWith('enroll:request:')
                ? (onEnrollRequest?.call() ?? enrollRequest)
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
          MockRemoteSecondary remote, {String? runAs = enrollmentId}) async =>
      await AtClientImpl.create(atSign, 'buzz', preference,
              lookUps: loopbackLookUps(),
              secondaryAddressFinder: await refusingAtDirectory(),
              remoteSecondary: remote,
              atKeysIo: io,
              enrollmentId: runAs,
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
      expect(report.signingKeyAlgorithms, isNull,
          reason: 'start-up asked nothing reads no keys');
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
      expect(outcome?.reason, RetrofitNotReplacedReason.threw);
      expect(outcome?.error, contains('AT0011'));
      expect(outcome?.newEnrollmentId, isNull);
      final report = await reportOf(client.pqBootstrap!);
      expect(report.retrofit?.reason, RetrofitNotReplacedReason.threw);
    });

    test('a retrofit whose keyfile cannot be read is not replaced, for that',
        () async {
      final io = await legacyKeyfile(into: _ReadFailsWhenArmed());

      final client = await open(pqActive(inert: true), io, quietAtServer());

      expect((io as _ReadFailsWhenArmed).failures, greaterThan(0),
          reason: 'the premise: a keyfile read failed');
      final outcome = AtClientImpl.retrofitOutcomeOf(client);
      expect(outcome?.result, RetrofitResult.notReplaced);
      expect(outcome?.reason, RetrofitNotReplacedReason.keyfileUnreadable);
      expect(outcome?.error, contains('the keyfile cannot be read'));
    });

    test(
        'a retrofit whose keyfile read throws an error opens on the '
        'enrollment it had, keyfile unreadable', () async {
      final io = await legacyKeyfile(into: _FirstReadErrs());

      final client = await open(pqActive(inert: true), io, quietAtServer());

      expect((io as _FirstReadErrs).failed, isTrue,
          reason: 'the premise: the retrofit\'s read threw');
      expect(client.enrollmentId, enrollmentId);
      final outcome = AtClientImpl.retrofitOutcomeOf(client);
      expect(outcome?.result, RetrofitResult.notReplaced);
      expect(outcome?.reason, RetrofitNotReplacedReason.keyfileUnreadable);
      expect(outcome?.error, 'Bad state: the keyfile read broke');
      expect(
          logs.at('SEVERE'),
          contains(contains('Reading key material for enrollment '
              '$enrollmentId failed with an error')));
    });

    test(
        'a retrofit whose record names no app or device is not replaced, for '
        'that', () async {
      final client = await open(pqActive(inert: true),
          await legacyKeyfile(names: false), quietAtServer());

      final outcome = AtClientImpl.retrofitOutcomeOf(client);

      expect(outcome?.result, RetrofitResult.notReplaced);
      expect(
          outcome?.reason, RetrofitNotReplacedReason.noAppOrDeviceToCarryOver);
      expect(outcome?.error, isNull);
    });

    test(
        'a retrofit the atServer answers with the same enrollment is not '
        'replaced, for want of a new id', () async {
      final remote = quietAtServer(
          enrollRequest: 'data:${jsonEncode({
            'enrollmentId': enrollmentId,
            'status': 'approved'
          })}');

      final client =
          await open(pqActive(inert: true), await legacyKeyfile(), remote);

      final outcome = AtClientImpl.retrofitOutcomeOf(client);
      expect(outcome?.result, RetrofitResult.notReplaced);
      expect(outcome?.reason, RetrofitNotReplacedReason.noNewEnrollmentId);
      expect(client.enrollmentId, enrollmentId);
    });

    test('a retrofit that throws an error is not replaced, and says it threw',
        () async {
      final remote = quietAtServer(
          onEnrollRequest: () => throw StateError('the request broke'));

      final client =
          await open(pqActive(inert: true), await legacyKeyfile(), remote);

      final outcome = AtClientImpl.retrofitOutcomeOf(client);
      expect(logs.at('SEVERE'),
          contains(contains('failed with an error rather than an exception')),
          reason: 'the premise: the retrofit threw an Error');
      expect(outcome?.result, RetrofitResult.notReplaced);
      expect(outcome?.reason, RetrofitNotReplacedReason.threw);
      expect(outcome?.error, contains('the request broke'));
      expect(client.enrollmentId, enrollmentId);
    });

    test(
        'a retrofit that fails after the client switched enrollment is '
        'reported as replaced', () async {
      final io = _ReadFailsWhenArmed(
          armed: () => AtClientImpl.supersededInstanceKeys
              .containsKey(AtClientImpl.instanceKey(atSign, enrollmentId)));
      await legacyKeyfile(into: io);
      final remote = quietAtServer(
          enrollRequest: 'data:${jsonEncode({
            'enrollmentId': 'e-2',
            'status': 'approved'
          })}');

      final client = await open(pqActive(inert: true), io, remote);

      expect(io.failures, 1,
          reason: 'the premise: the first read after the switch failed');
      expect(logs.at('SEVERE'),
          contains(contains('failed with an error rather than an exception')),
          reason: 'the failure is logged as before');
      expect(client.enrollmentId, 'e-2');
      final outcome = AtClientImpl.retrofitOutcomeOf(client);
      expect(outcome?.result, RetrofitResult.replaced);
      expect(outcome?.previousEnrollmentId, enrollmentId);
      expect(outcome?.newEnrollmentId, 'e-2');
    });

    test(
        "a retrofit of the atSign's own credential names no previous "
        'enrollment', () async {
      final io = InMemoryAtKeysIo();
      const demoAtSign = '@alice\u{1F6E0}';
      await io.write(
          atSign,
          AtKeys.legacy(
            apkamPublicKey: demo.pkamPublicKeyMap[demoAtSign],
            apkamPrivateKey: demo.pkamPrivateKeyMap[demoAtSign],
            encryptionPublicKey: demo.encryptionPublicKeyMap[demoAtSign],
            encryptionPrivateKey: demo.encryptionPrivateKeyMap[demoAtSign],
            selfEncryptionKey: demo.aesKeyMap[demoAtSign],
          ));
      final remote = quietAtServer(
          enrollRequest: 'data:${jsonEncode({
            'enrollmentId': 'e-2',
            'status': 'approved'
          })}');

      final client =
          await open(pqActive(inert: true), io, remote, runAs: 'primary');

      final outcome = AtClientImpl.retrofitOutcomeOf(client);
      expect(outcome?.result, RetrofitResult.replaced);
      expect(outcome?.newEnrollmentId, 'e-2');
      expect(outcome?.previousEnrollmentId, isNull);
      expect('$outcome', contains("the atSign's own credential"));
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

    /// Runs a start-up to its hold before the mint step, stops it there when
    /// [stop] says so, then lets it go; returns how often it had asked for
    /// privilege at the hold, and the report.
    Future<({int callsAtHold, int callsAfter, PqStartupReport report})>
        heldAtMint({required bool stop}) async {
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
      final callsAtHold = privilege.calls;
      if (stop) bootstrap.stop();
      held.complete();
      final report = await reportOf(bootstrap);
      return (
        callsAtHold: callsAtHold,
        callsAfter: privilege.calls,
        report: report
      );
    }

    test("A stopped client's report says so", () async {
      final run = await heldAtMint(stop: true);

      expect(run.report.end, PqStartupEnd.stopped);
      expect(run.report.error, isNull);
      expect(run.callsAfter, run.callsAtHold,
          reason: 'the premise: no step after the stop ran');
    });

    test('the same start-up, not stopped, runs a later step', () async {
      final run = await heldAtMint(stop: false);

      expect(run.report.end, PqStartupEnd.finished);
      expect(run.callsAfter, greaterThan(run.callsAtHold),
          reason: 'the control: a later step asks for privilege, so the '
              'stopped run asking nothing more is the stop\'s doing');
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
      expect(report.signingKeyAlgorithms, isNull);
      expect(report.ownKeysLinked, isNull);
    });

    test('an enrollment with one of two keys linked reports not linked',
        () async {
      final mlDsa = await MlDsa65PureDartAlgo().generateKeyPair();
      final rsa = RsaKeyPair.generate();
      final io = InMemoryAtKeysIo();
      await io.write(atSign, AtKeys());
      await io.update(atSign.toAtsign(), (keys) {
        keys
          ..fileSigningMaterial(
              enrollmentId: enrollmentId,
              algorithm: CryptographicMaterialAlgorithm.mlDsa65,
              publicKey: base64Encode(mlDsa.publicKey),
              privateKey: base64Encode(mlDsa.secretKey))
          ..fileSigningMaterial(
              enrollmentId: enrollmentId,
              algorithm: CryptographicMaterialAlgorithm.rsa2048,
              publicKey: rsa.atPublicKey.publicKey,
              privateKey: rsa.atPrivateKey.privateKey);
        return true;
      });
      when(() => client.atKeysIo).thenReturn(io);
      rememberOwnLinkedKids(
          client, {publicKeyKidOfBase64(base64Encode(mlDsa.publicKey))});
      final bootstrap = PqClientBootstrap(client,
          keysIo: io,
          privilege: _FakePrivilege(),
          sweepUnanchoredEnrollments: () async => 0,
          gates: noSteps);

      unawaited(bootstrap.startup());
      final report = await reportOf(bootstrap);

      expect(report.signingKeyAlgorithms,
          unorderedEquals([SigningAlgoType.mldsa65, SigningAlgoType.rsa2048]),
          reason: 'the premise: it holds two keys');
      expect(report.ownKeysLinked, isFalse);
    });

    test(
        'a keyfile read that never answers reports the keys and links as '
        'not read, and start-up still ends', () async {
      when(() => client.atKeysIo).thenReturn(_NeverAnswers());
      final bootstrap = PqClientBootstrap(client,
          keysIo: InMemoryAtKeysIo(),
          privilege: _FakePrivilege(),
          sweepUnanchoredEnrollments: () async => 0,
          gates: noSteps)
        ..keyfileReadBoundForReport = const Duration(milliseconds: 50);

      unawaited(bootstrap.startup());
      final report = await reportOf(bootstrap);

      expect(report.end, PqStartupEnd.finished);
      expect(report.signingKeyAlgorithms, isNull);
      expect(report.ownKeysLinked, isNull);
      expect(PqClientBootstrap.keyfileReadBound, const Duration(seconds: 5));
    });

    test(
        'a report whose atSign cannot be read when start-up ends names the '
        'one it was built for', () async {
      when(() => client.atKeysIo).thenReturn(InMemoryAtKeysIo());
      final bootstrap = PqClientBootstrap(client,
          keysIo: InMemoryAtKeysIo(),
          privilege: _FakePrivilege(),
          sweepUnanchoredEnrollments: () async => 0,
          gates: noSteps);
      when(() => client.getCurrentAtSign())
          .thenThrow(StateError('the atSign cannot be read'));

      unawaited(bootstrap.startup());
      final report = await reportOf(bootstrap);

      expect(report.atSign, atSign);
      expect(report.enrollmentId, enrollmentId);
      expect(report.signingKeyAlgorithms, isNull,
          reason: 'reading the keys asks the atSign, and that failed');
    });

    test('a stop that lands before the first step reports stopped', () async {
      final bootstrap = PqClientBootstrap(client,
          keysIo: InMemoryAtKeysIo(),
          privilege: _FakePrivilege(),
          sweepUnanchoredEnrollments: () async => 0);
      var asked = 0;
      when(() => client.getPreferences()).thenAnswer((_) => asked++ == 0
          ? throw StoppedException('stopped while start-up was beginning')
          : null);

      unawaited(bootstrap.startup());
      final report = await reportOf(bootstrap);

      expect(report.end, PqStartupEnd.stopped);
      expect(report.error, isNull);
      expect(logs.at('WARNING'),
          contains(contains('was stopped with 11 of 11 steps still to run')));
    });

    test(
        'an error before the first step is reported as failed, logged at '
        'severe and rethrown once both futures complete', () async {
      final bootstrap = PqClientBootstrap(client,
          keysIo: InMemoryAtKeysIo(),
          privilege: _FakePrivilege(),
          sweepUnanchoredEnrollments: () async => 0);
      when(() => client.getPreferences())
          .thenThrow(StateError('the preferences are broken'));

      final run = bootstrap.startup();
      final rethrown = expectLater(run, throwsA(isA<StateError>()));
      final report = await reportOf(bootstrap);
      await rethrown;

      expect(report.end, PqStartupEnd.failed);
      expect(report.error, 'Bad state: the preferences are broken');
      expect(logs.at('SEVERE'),
          contains(contains('failed before its first step with an error')));
    });

    /// Every step gate off but the last step's, which reads the client's
    /// enrollment id before its own `try`.
    const lastStepOnly = PqStartupGates(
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
    );

    test(
        'a step that lets an error out is reported as failed, and rethrown '
        'once both futures complete', () async {
      final bootstrap = PqClientBootstrap(client,
          keysIo: InMemoryAtKeysIo(),
          privilege: _FakePrivilege(),
          sweepUnanchoredEnrollments: () async => 0,
          gates: lastStepOnly);
      when(() => client.enrollmentId)
          .thenThrow(StateError('the enrollment id is broken'));

      final run = bootstrap.startup();
      final rethrown = expectLater(run, throwsA(isA<StateError>()));
      final report = await reportOf(bootstrap);
      await rethrown;

      expect(report.end, PqStartupEnd.failed);
      expect(report.error, 'Bad state: the enrollment id is broken');
    });

    test('a stop that cuts a step short reports stopped', () async {
      final bootstrap = PqClientBootstrap(client,
          keysIo: InMemoryAtKeysIo(),
          privilege: _FakePrivilege(),
          sweepUnanchoredEnrollments: () async => 0,
          gates: lastStepOnly);
      when(() => client.enrollmentId)
          .thenThrow(StoppedException('stopped inside the step'));

      unawaited(bootstrap.startup());
      final report = await reportOf(bootstrap);

      expect(report.end, PqStartupEnd.stopped);
      expect(
          logs.at('WARNING'),
          contains(contains('was stopped with 1 of 11 steps still to run, so '
              'these did not happen: reconcileEnrollmentSnapshot')),
          reason: 'the premise: the stop landed inside the last step');
    });

    test(
        'a start-up asked nothing and stopped reports stopped, and reads no '
        'keys', () async {
      final io = _ReadFailsWhenArmed();
      when(() => client.atKeysIo).thenReturn(io);
      final bootstrap = PqClientBootstrap(client,
          keysIo: io,
          privilege: _FakePrivilege(),
          sweepUnanchoredEnrollments: () async => 0,
          gates: const PqStartupGates.inert());
      bootstrap.stop();

      unawaited(bootstrap.startup());
      final report = await reportOf(bootstrap);

      expect(report.end, PqStartupEnd.stopped);
      expect(report.signingKeyAlgorithms, isNull);
      expect(report.ownKeysLinked, isNull);
      expect(io.failures, 0, reason: 'nothing read the keyfile');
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

/// A keyfile whose reads fail with an [Error] while [armed] answers true, the
/// first such read only when [once]; by default every read fails, as an
/// unreadable keyfile's do.
class _ReadFailsWhenArmed extends InMemoryAtKeysIo {
  _ReadFailsWhenArmed({bool Function()? armed})
      : _armed = armed,
        _once = armed != null;

  final bool Function()? _armed;
  final bool _once;
  var failures = 0;

  @override
  FutureOr<AtKeys> read(String atsign) {
    final armed = _armed?.call() ?? true;
    if (armed && (!_once || failures == 0)) {
      failures++;
      if (_once) throw StateError('probe: read failed after the switch');
      throw Exception('the keyfile cannot be read');
    }
    return super.read(atsign);
  }
}

/// A keyfile whose reads never answer.
class _NeverAnswers extends InMemoryAtKeysIo {
  @override
  FutureOr<AtKeys> read(String atsign) => Completer<AtKeys>().future;
}

/// A keyfile whose first read from the retrofit's check throws an [Error];
/// every other read answers, so the client's earlier reads are untouched.
class _FirstReadErrs extends InMemoryAtKeysIo {
  var failed = false;

  @override
  FutureOr<AtKeys> read(String atsign) {
    if (!failed &&
        StackTrace.current.toString().contains('_settleEnrollmentIdentity')) {
      failed = true;
      throw StateError('the keyfile read broke');
    }
    return super.read(atsign);
  }
}
