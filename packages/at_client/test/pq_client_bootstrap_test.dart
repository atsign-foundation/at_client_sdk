import 'dart:async';
import 'dart:convert' show base64Encode, jsonDecode, jsonEncode;

import 'package:at_auth/at_auth.dart'
    show
        ApskSigningKey,
        apskAdvertisement,
        AtKeys,
        AtKeysIo,
        GeneratedAtKeysIo,
        InMemoryAtKeysIo,
        CryptographicMaterial,
        CryptographicMaterialAlgorithm,
        CryptographicMaterialRole,
        WrittenAtKeysIo;
import 'package:at_chops/at_chops.dart' show MlDsa65PureDartAlgo, RsaKeyPair;
import 'package:at_client/src/client/pq_client_bootstrap.dart';
import 'package:at_client/src/client/pq_startup_gates.dart';
import 'package:at_client/src/mixins/apkam_signing.dart' show ApkamSigning;
import 'package:at_client/src/client/at_client_spec.dart';
import 'package:at_client/src/client/data_event.dart' show DataEvent;
import 'package:at_client/src/preference/at_client_preference.dart'
    show AtClientPreference;
import 'package:at_client/src/response/enrollment.dart' show Enrollment;
import 'package:at_client/src/response/at_notification.dart'
    show AtNotification;
import 'package:at_client/src/service/notification_service.dart'
    show NotificationParams, NotificationResult;
import 'package:at_commons/at_commons.dart'
    show
        AtBytes,
        AtClientException,
        AtException,
        AtKey,
        AtKeyNotFoundException,
        AtValue,
        Atsign,
        StoppedException;
import 'package:at_commons/atsign.dart' show AtsignString;
import 'package:at_utils/at_utils.dart' show AtSignLogger;
import 'package:at_client/src/crypto/crypto.dart';
import 'package:at_commons/at_builders.dart' show UpdateVerbBuilder;
import 'package:at_client/src/enroll/privilege_resolver.dart';
import 'package:at_client/src/secret_sharing/algo_ids.dart'
    show SecretSharingAlgos;
import 'package:at_client/src/secret_sharing/at_client_secret_sharing.dart';
import 'package:at_client/src/secret_sharing/key_package.dart' show PackageKey;
import 'package:at_client/src/secret_sharing/secret_store.dart' show Secret;
import 'package:at_client/src/service/enrollment_privilege_resolver.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';
import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/unsavable_at_keys_io.dart';
import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/nskey_generation.dart';
import 'test_utils/test_keypairs.dart';

class MockAtClient extends Mock implements AtClient {}

/// Any signer at all, over the same client the bootstrap is running for.
class _Signer with ApkamSigning {
  _Signer(this.atClient);
  @override
  final AtClient atClient;
  @override
  final AtSignLogger logger = AtSignLogger('_Signer');
}

/// A key source that generates keys rather than persisting them.
class _GeneratedKeysIo extends GeneratedAtKeysIo {
  @override
  AtKeys read(String atsign) => AtKeys();

  @override
  AtKeys generateKeys(String publicKeyId) => AtKeys();
}

/// AtKeysIo is sealed; its abstract written flavour is the mockable face.
class MockAtKeysIo extends Mock implements WrittenAtKeysIo {}

class _FakePrivilege implements EnrollmentPrivilegeResolver {
  _FakePrivilege(this.answer);
  final bool answer;
  int calls = 0;
  final List<String> byIdCalls = [];
  @override
  Future<bool> isFullyPrivileged() async {
    calls++;
    return answer;
  }

  @override
  Future<bool> isEnrollmentFullyPrivileged(String enrollmentId) async {
    byIdCalls.add(enrollmentId);
    return answer;
  }
}

/// The one PQ startup a client runs, and the instances its steps share.
void main() {
  late MockAtClient client;

  setUpAll(() {
    registerFallbackValue(AtKey());
    registerFallbackValue(NotificationParams.forUpdate(AtKey()));
    registerFallbackValue(UpdateVerbBuilder());
  });

  setUp(() {
    client = MockAtClient();
    when(() => client.getCurrentAtSign()).thenReturn('@bootstrap🛠');
    when(() => client.enrollmentId).thenReturn(null);
    when(() => client.isStopped).thenReturn(false);
    when(() => client.getPreferences()).thenReturn(null);
    final syncService = MockSyncService();
    when(() => client.syncService).thenReturn(syncService);
    when(() => client.dataEvents)
        .thenAnswer((_) => const Stream<DataEvent>.empty());

    // NOTE: the startup steps read the atSign's own records and watch for
    // envelopes. Answering an empty scan is what a fresh atSign looks like -
    // the shape every step here is written for - whereas leaving these
    // unstubbed answers null into a non-nullable type, and each step then
    // logs a defect instead of running.
    final notifications = MockNotificationService();
    when(() => client.notificationService).thenReturn(notifications);
    when(() => notifications.notify(any(),
        waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
        checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
        encryptValue: any(named: 'encryptValue'),
        onSuccess: any(named: 'onSuccess'),
        onError: any(named: 'onError'),
        onSentToSecondary:
            any(named: 'onSentToSecondary'))).thenAnswer(
        (_) async => NotificationResult());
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
    when(() => client.get(any())).thenAnswer((inv) async =>
        throw AtKeyNotFoundException('${inv.positionalArguments[0]}'));
    when(() => client.put(any(), any(),
            putRequestOptions: any(named: 'putRequestOptions')))
        .thenAnswer((_) async => true);
    when(() => client.delete(any(),
            deleteRequestOptions: any(named: 'deleteRequestOptions')))
        .thenAnswer((_) async => true);
  });

  /// Answers every write [remote] is sent, and serves the root record the
  /// last root write put there, as the atServer does.
  void servesRootRecord(MockRemoteSecondary remote) {
    String? rootRecord;
    when(() => remote.executeVerb(any())).thenAnswer((inv) async {
      final builder = inv.positionalArguments[0];
      if (builder is UpdateVerbBuilder &&
          builder.atKey.key == PqSigningRoot.recordName) {
        rootRecord = builder.value as String?;
      }
      return 'data:1';
    });
    when(() => client.get(
        any(
            that: predicate(
                (k) => '$k'.startsWith('public:${PqSigningRoot.recordName}'))),
        getRequestOptions:
            any(named: 'getRequestOptions'))).thenAnswer((inv) async {
      final value = rootRecord;
      if (value == null) {
        throw AtKeyNotFoundException('${inv.positionalArguments[0]}');
      }
      return AtValue()..value = value;
    });
  }

  PqClientBootstrap build({
    EnrollmentPrivilegeResolver? privilege,
    Future<int> Function()? sweep,
    PqStartupGates gates = const PqStartupGates(),
    AtKeysIo? keysIo,
  }) =>
      PqClientBootstrap(
        client,
        keysIo: keysIo,
        privilege: privilege ?? _FakePrivilege(false),
        sweepUnanchoredEnrollments: sweep ?? (() async => 0),
        gates: gates,
      );

  group('the bootstrap collapses the instance fragmentation', () {
    test('the crypto-config ring IS the bootstrap ring', () {
      final bootstrap = build();
      CryptoConfig.adoptEraDefault(
        client,
        CryptoConfig.readsNskeyWritesLegacy(keyRing: bootstrap.ring),
      );
      final config = CryptoConfig.forClient(client);
      final providers = config.providers.whereType<NskeyProvider>().toList();
      expect(providers, isNotEmpty);
      for (final provider in providers) {
        expect(identical(provider.keyRing, bootstrap.ring), isTrue,
            reason: 'reads must see what the startup steps minted and filed');
      }
    });

    test(
        'construction wires the per-enrollment request gate to the '
        'privilege seam', () async {
      final privilege = _FakePrivilege(true);
      final bootstrap = build(privilege: privilege);

      final gate = bootstrap.sharing.perEnrollmentSecretRequestGate;
      expect(gate, isNotNull,
          reason: 'a null gate fails closed for every requester; the '
              'production composition must install the resolver at '
              'construction, because a request can arrive as soon as the '
              'client listens — not only after the startup steps run');
      expect(await gate!('enroll-x'), isTrue);
      expect(privilege.byIdCalls, ['enroll-x'],
          reason: 'the gate consults the ONE injected seam, with the '
              'requester\'s id');
      expect(privilege.calls, 0,
          reason: 'the requester\'s privilege is the question, not this '
              'client\'s own');
    });

    test(
        'construction hands the shared secret sharing this start-up\'s '
        'completion, which the retire call waits on', () {
      final bootstrap = build();
      expect(
          identical(
              AtClientSecretSharing.forClient(client).clientStartupComplete,
              bootstrap.startupComplete),
          isTrue,
          reason: 'a retire that ran during start-up would race the '
              'start-up\'s own reconcile, which publishes the keys it read '
              'before the retire filed its change');
    });

    test('seeding, sharing and ring are single shared instances', () {
      final bootstrap = build();
      expect(identical(bootstrap.seeding.ring, bootstrap.ring), isTrue);
      expect(
          identical(bootstrap.sharing, AtClientSecretSharing.forClient(client)),
          isTrue,
          reason: 'forClient caches per client; the bootstrap must hold '
              'that instance, not a rival');
      expect(
          identical(bootstrap.seeding.privateFiling, bootstrap.filing), isTrue);
    });
  });

  group('startup', () {
    test(
        'completes despite every step failing or skipping, and is '
        'idempotent', () async {
      final bootstrap = build();
      // With no keysIo, no preference and unstubbed client calls, every step
      // either skips its precondition or throws internally.
      await bootstrap.startup();
      await bootstrap.startupComplete;
      // A second call must not re-run the steps.
      await bootstrap.startup();
    });

    test('the sweep runs only for a fully privileged client', () async {
      var swept = 0;
      final privileged = _FakePrivilege(true);
      await build(privilege: privileged, sweep: () async => ++swept).startup();
      expect(swept, 1);

      swept = 0;
      await build(privilege: _FakePrivilege(false), sweep: () async => ++swept)
          .startup();
      expect(swept, 0, reason: 'an unprivileged client must not sweep');
    });

    test(
        "start-up's asks are pending from its start until its ask step has "
        'run', () async {
      final keysIo = MockAtKeysIo();
      final readGate = Completer<Never>();
      when(() => keysIo.read(any())).thenAnswer((_) => readGate.future);
      final sweeping = Completer<void>();
      final sweepGate = Completer<int>();
      final bootstrap = build(
          keysIo: keysIo,
          privilege: _FakePrivilege(true),
          sweep: () {
            sweeping.complete();
            return sweepGate.future;
          });
      expect(bootstrap.ring.startUpAsksPending, isNull,
          reason: 'nothing is pending before start-up begins');

      final startup = bootstrap.startup();
      final pending = bootstrap.ring.startUpAsksPending;
      expect(pending, isNotNull, reason: 'pending from its first step');
      var asked = false;
      unawaited(pending!.then((_) => asked = true));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(asked, isFalse,
          reason: 'its first step is parked, so it has yet to ask');

      readGate.completeError(Exception('the test releases the parked read'));
      await sweeping.future.timeout(const Duration(seconds: 5));
      await Future<void>.delayed(Duration.zero);
      expect(asked, isTrue,
          reason: 'done once its ask step has run, while a later step is '
              'still parked');
      sweepGate.complete(0);
      await startup;
    });

    test('a start-up that will not ask leaves nothing pending', () async {
      final bootstrap =
          build(keysIo: MockAtKeysIo(), gates: const PqStartupGates.inert());

      await bootstrap.startup();

      expect(bootstrap.ring.startUpAsksPending, isNull);
    });

    test("stop() ends what start-up's asks hold up", () async {
      final keysIo = MockAtKeysIo();
      final readGate = Completer<Never>();
      when(() => keysIo.read(any())).thenAnswer((_) => readGate.future);
      final bootstrap = build(keysIo: keysIo);
      final startup = bootstrap.startup();
      var asked = false;
      unawaited(bootstrap.ring.startUpAsksPending!.then((_) => asked = true));

      bootstrap.stop();
      await Future<void>.delayed(Duration.zero);

      expect(asked, isTrue,
          reason: 'a write waiting on start-up\'s asks is let go at once');
      readGate.completeError(Exception('the test releases the parked read'));
      await startup;
    });

    test('stop() ends the following of its own namespace key', () async {
      final changes = StreamController<DataEvent>.broadcast();
      addTearDown(changes.close);
      when(() => client.dataEvents).thenAnswer((_) => changes.stream);
      final bootstrap = build();
      await bootstrap.ring.currentPublic('@bootstrap🛠', 'app_1.my_apps');
      expect(changes.hasListener, isTrue, reason: 'the premise');

      bootstrap.stop();

      expect(changes.hasListener, isFalse);
    });

    test('stop() between steps halts the startup', () async {
      // Parks the first step: hydration reads the keyfile, so the read's
      // future is this test's hold on the sequence.
      final keysIo = MockAtKeysIo();
      final readGate = Completer<Never>();
      when(() => keysIo.read(any())).thenAnswer((_) => readGate.future);

      var swept = 0;
      final privilege = _FakePrivilege(true);
      final bootstrap = PqClientBootstrap(
        client,
        keysIo: keysIo,
        privilege: privilege,
        sweepUnanchoredEnrollments: () async => ++swept,
      );

      final startup = bootstrap.startup();
      bootstrap.stop();
      // The parked step finishes, by failing, which hydration contains.
      readGate.completeError(Exception('the test releases the parked read'));
      await startup;
      await bootstrap.startupComplete;

      expect(swept, 0, reason: 'a stopped client must not sweep');
      expect(privilege.calls, 0,
          reason: 'no step after the stop may run at all');
    });

    test('an abandoned startup says so at WARNING, naming what it skipped',
        () async {
      // NOTE: the cost of an abandoned tail is paid by a different principal
      // in another process — this atSign goes on sending while no peer can
      // seal to it, so the only symptom appears at the far end, naming the
      // wrong party. That is why the line has to be warning rather than info.
      final logs = RecordedLogs();
      final previousHandler = AtSignLogger.defaultLoggingHandler;
      final previousLevel = AtSignLogger.root_level;
      AtSignLogger.defaultLoggingHandler = logs;
      AtSignLogger.root_level = 'info';
      addTearDown(() {
        AtSignLogger.defaultLoggingHandler = previousHandler;
        AtSignLogger.root_level = previousLevel;
      });

      // The consequence sentence is emitted only for a client that seeds, and
      // the default fixture answers null here.
      when(() => client.getPreferences())
          .thenReturn(AtClientPreference()..seedNamespaceKeys = true);

      // NOTE: built AFTER the handler is installed — AtSignLogger binds its
      // handler at construction, so a bootstrap built earlier logs elsewhere
      // and every assertion below runs against an empty recorder.
      final keysIo = MockAtKeysIo();
      final readGate = Completer<Never>();
      when(() => keysIo.read(any())).thenAnswer((_) => readGate.future);
      final bootstrap = PqClientBootstrap(
        client,
        keysIo: keysIo,
        privilege: _FakePrivilege(true),
        sweepUnanchoredEnrollments: () async => 0,
      );

      final startup = bootstrap.startup();
      bootstrap.stop();
      readGate.completeError(Exception('the test releases the parked read'));
      await startup;

      // NOTE: positive control, and it has to stay independent of the level
      // under test — the parked read logs at SEVERE whatever level the
      // abandonment uses, whereas controlling on WARNING would go red under
      // the very mutation this test exists to catch.
      expect(logs.records, isNotEmpty,
          reason: 'the recorder is installed and capturing; without this an '
              'empty capture satisfies every absence assertion below while '
              'measuring nothing');

      final warnings = logs.at('WARNING').toList();

      final abandoned =
          warnings.where((m) => m.contains('was stopped with')).toList();
      expect(abandoned, hasLength(1),
          reason: 'the abandonment is reported once, at warning');
      expect(abandoned.single, contains('seedNamespaceKeys'),
          reason: 'and it NAMES the step that did not run — "the remaining '
              'steps" is not something a reader can act on, and which ones '
              'were missed is what decides what is now untrue');
      expect(abandoned.single, contains('no peer can seal to it'),
          reason: 'and states the consequence, because the symptom surfaces '
              'at a different atSign that names this one as the problem');
      expect(logs.at('INFO').where((m) => m.contains('PQ startup stopped')),
          isEmpty,
          reason: 'and it is no longer only an info line, which is what let '
              'it sit unread beside every other startup line');
    });

    test('a step a stop cuts short is reported as abandoned, not as failed',
        () async {
      final logs = RecordedLogs();
      final previousHandler = AtSignLogger.defaultLoggingHandler;
      final previousLevel = AtSignLogger.root_level;
      AtSignLogger.defaultLoggingHandler = logs;
      AtSignLogger.root_level = 'info';
      addTearDown(() {
        AtSignLogger.defaultLoggingHandler = previousHandler;
        AtSignLogger.root_level = previousLevel;
      });
      final bootstrap = build(
          gates: const PqStartupGates(
        hydrateHeldSecrets: false,
        collectConveyedKeys: false,
        mintInUseSigningKeys: false,
        reconcileKeyPackage: false,
        seedNamespaceKeys: false,
        requestRootPrivate: false,
        requestMissingPrivates: false,
        anchorOwnKeys: false,
        sweepUnanchoredEnrollments: false,
        reconcileEnrollmentSnapshot: false,
        askOnReadMiss: false,
      ));
      // NOTE: the sharing stops on its own, so the step meets the stop while
      // the bootstrap has not yet heard of it.
      bootstrap.sharing.stop();

      await bootstrap.startup();

      final warnings = logs.at('WARNING').toList();
      expect(warnings.where((m) => m.contains('was stopped with')).single,
          contains('startEnvelopeListener'),
          reason: 'the step the stop cut short is among what did not happen');
      expect(warnings.where((m) => m.contains('Could not start the envelope')),
          isEmpty,
          reason: 'a stop is not the step failing');
    });

    test('a privileged start publishes a root a stop kept from publishing',
        () async {
      final keysIo = InMemoryAtKeysIo();
      await keysIo.write('@bootstrap🛠', AtKeys());
      final pair = await MlDsa65PureDartAlgo().generateKeyPair();
      await PqSigningRoot(client, keysIo: keysIo)
          .store('@bootstrap🛠', pair.secretKey, public: pair.publicKey);
      final remote = MockRemoteSecondary();
      final lookUp = MockAtLookUp();
      final written = <String>[];
      when(() => client.getRemoteSecondary()).thenReturn(remote);
      when(() => remote.atLookUp).thenReturn(lookUp);
      when(() => remote.executeVerb(any())).thenAnswer((inv) async {
        final builder = inv.positionalArguments[0];
        if (builder is UpdateVerbBuilder) written.add(builder.atKey.key);
        return 'data:1';
      });

      await PqClientBootstrap(
        client,
        keysIo: keysIo,
        privilege: _FakePrivilege(true),
        sweepUnanchoredEnrollments: () async => 0,
        gates: const PqStartupGates(
          hydrateHeldSecrets: false,
          collectConveyedKeys: false,
          startEnvelopeListener: false,
          mintInUseSigningKeys: false,
          reconcileKeyPackage: false,
          seedNamespaceKeys: false,
          requestMissingPrivates: false,
          anchorOwnKeys: false,
          sweepUnanchoredEnrollments: false,
          reconcileEnrollmentSnapshot: false,
          askOnReadMiss: false,
        ),
      ).startup();

      expect(written, contains(PqSigningRoot.recordName),
          reason: 'the pair this enrollment filed is the root, and nothing '
              'else on a start would ever publish it');
    });

    test(
        'a privileged start that may not create the signing root publishes '
        'none a stop kept from publishing', () async {
      final keysIo = InMemoryAtKeysIo();
      await keysIo.write('@bootstrap🛠', AtKeys());
      final pair = await MlDsa65PureDartAlgo().generateKeyPair();
      await PqSigningRoot(client, keysIo: keysIo)
          .store('@bootstrap🛠', pair.secretKey, public: pair.publicKey);
      final remote = MockRemoteSecondary();
      final lookUp = MockAtLookUp();
      final written = <String>[];
      when(() => client.getRemoteSecondary()).thenReturn(remote);
      when(() => remote.atLookUp).thenReturn(lookUp);
      when(() => remote.executeVerb(any())).thenAnswer((inv) async {
        final builder = inv.positionalArguments[0];
        if (builder is UpdateVerbBuilder) written.add(builder.atKey.key);
        return 'data:1';
      });

      await PqClientBootstrap(
        client,
        keysIo: keysIo,
        privilege: _FakePrivilege(true),
        sweepUnanchoredEnrollments: () async => 0,
        createsSigningRoot: false,
        gates: const PqStartupGates(
          hydrateHeldSecrets: false,
          collectConveyedKeys: false,
          startEnvelopeListener: false,
          mintInUseSigningKeys: false,
          reconcileKeyPackage: false,
          seedNamespaceKeys: false,
          requestMissingPrivates: false,
          anchorOwnKeys: false,
          sweepUnanchoredEnrollments: false,
          reconcileEnrollmentSnapshot: false,
          askOnReadMiss: false,
        ),
      ).startup();

      expect(written, isNot(contains(PqSigningRoot.recordName)));
    });

    test(
        'Given a rootless atSign, when a fully privileged start mints the '
        'root, then it can answer other enrollments\' pulls for it', () async {
      final keysIo = InMemoryAtKeysIo();
      await keysIo.write('@bootstrap🛠', AtKeys());
      final remote = MockRemoteSecondary();
      final lookUp = MockAtLookUp();
      when(() => client.getRemoteSecondary()).thenReturn(remote);
      when(() => remote.atLookUp).thenReturn(lookUp);
      servesRootRecord(remote);
      when(() => client.getPreferences())
          .thenReturn(AtClientPreference()..namespace = 'wavi');

      final bootstrap = PqClientBootstrap(
        client,
        keysIo: keysIo,
        privilege: _FakePrivilege(true),
        sweepUnanchoredEnrollments: () async => 0,
        gates: const PqStartupGates(
          collectConveyedKeys: false,
          startEnvelopeListener: false,
          mintInUseSigningKeys: false,
          refreshOwnLinks: false,
          reconcileKeyPackage: false,
          seedNamespaceKeys: false,
          requestRootPrivate: false,
          requestMissingPrivates: false,
          sweepUnanchoredEnrollments: false,
          reconcileEnrollmentSnapshot: false,
          askOnReadMiss: false,
        ),
      );
      await bootstrap.startup();

      expect(await bootstrap.root.privateHalf('@bootstrap🛠'), isNotNull,
          reason: 'the start minted the root');
      expect(
          bootstrap.sharing.secretStore
              .getSecret('wavi', PqSigningRoot.secretName),
          isNotNull,
          reason: 'the hydrate step ran before there was a root to prime, and '
              'the listener sweeping since consumes every request it cannot '
              'answer — so the root the start mints is primed as it is minted');
    });

    /// Catalogue: features/at_client/signing_root_late_write.feature
    test(
        'A start that cannot set aside a root private the record does not '
        'list offers no root private', () async {
      const atSign = '@bootstrap🛠';
      final logs = RecordedLogs();
      final previousHandler = AtSignLogger.defaultLoggingHandler;
      final previousLevel = AtSignLogger.root_level;
      AtSignLogger.defaultLoggingHandler = logs;
      AtSignLogger.root_level = 'info';
      addTearDown(() {
        AtSignLogger.defaultLoggingHandler = previousHandler;
        AtSignLogger.root_level = previousLevel;
      });
      final prepared = InMemoryAtKeysIo();
      await prepared.write(atSign, AtKeys());
      final held = await MlDsa65PureDartAlgo().generateKeyPair();
      await PqSigningRoot(client, keysIo: prepared)
          .store(atSign, held.secretKey);
      final generation = await nskeyGeneration();
      await NskeyPrivateFiling(keysIo: prepared, atSign: atSign).store(
          namespace: 'wavi',
          nskeyKid: generation.kid,
          seed: NskeySeed(generation.seed));
      final keysIo = UnsavableAtKeysIo();
      await keysIo.write(atSign, await prepared.read(atSign));

      final listed = await MlDsa65PureDartAlgo().generateKeyPair();
      when(() => client.get(
              any(
                  that: predicate((k) =>
                      '$k'.startsWith('public:${PqSigningRoot.recordName}'))),
              getRequestOptions: any(named: 'getRequestOptions')))
          .thenAnswer((_) async => AtValue()
            ..value = jsonEncode(apskAdvertisement(keys: [
              ApskSigningKey.forPublicKey(
                  alg: PqSigningRoot.rootKeyAlgo,
                  pub: base64Encode(listed.publicKey))
            ])));
      when(() => client.getPreferences())
          .thenReturn(AtClientPreference()..namespace = 'wavi');

      final bootstrap = PqClientBootstrap(
        client,
        keysIo: keysIo,
        privilege: _FakePrivilege(true),
        sweepUnanchoredEnrollments: () async => 0,
        gates: const PqStartupGates(
          collectConveyedKeys: false,
          startEnvelopeListener: false,
          mintInUseSigningKeys: false,
          anchorOwnKeys: false,
          refreshOwnLinks: false,
          reconcileKeyPackage: false,
          seedNamespaceKeys: false,
          requestRootPrivate: false,
          requestMissingPrivates: false,
          sweepUnanchoredEnrollments: false,
          reconcileEnrollmentSnapshot: false,
          askOnReadMiss: false,
        ),
      );
      await bootstrap.startup();

      expect(keysIo.updates, 1,
          reason: 'the premise: the reconcile tried once to set the private '
              'aside, and no other step wrote to the keyfile');
      expect(await bootstrap.root.privateHalf(atSign), isNotNull,
          reason: 'the premise: the keyfile still holds the private as active');
      expect(
          bootstrap.sharing.secretStore
              .getSecret('wavi', PqSigningRoot.secretName),
          isNull,
          reason: 'a start that could not set aside a root private the '
              'record does not list offers no root private');
      expect(
          bootstrap.sharing.secretStore
              .getSecret('wavi',
                  '${NskeyPrivateFiling.secretNamePrefix}${generation.kid}')
              ?.value,
          base64Encode(generation.seed),
          reason: 'the namespace keys this client holds are offered whatever '
              'happened to the root');
      expect(
          logs.at('WARNING'),
          contains(contains(
              'so no root private is offered to other enrollments this start')),
          reason: 'the warning says the root private is not offered');
    });

    test(
        'Given a rootless atSign and the priming gate off, when a fully '
        'privileged start mints the root, then it primes nothing', () async {
      final keysIo = InMemoryAtKeysIo();
      await keysIo.write('@bootstrap🛠', AtKeys());
      final remote = MockRemoteSecondary();
      final lookUp = MockAtLookUp();
      when(() => client.getRemoteSecondary()).thenReturn(remote);
      when(() => remote.atLookUp).thenReturn(lookUp);
      servesRootRecord(remote);
      when(() => client.getPreferences())
          .thenReturn(AtClientPreference()..namespace = 'wavi');

      final bootstrap = PqClientBootstrap(
        client,
        keysIo: keysIo,
        privilege: _FakePrivilege(true),
        sweepUnanchoredEnrollments: () async => 0,
        gates: const PqStartupGates(
          hydrateHeldSecrets: false,
          collectConveyedKeys: false,
          startEnvelopeListener: false,
          mintInUseSigningKeys: false,
          refreshOwnLinks: false,
          reconcileKeyPackage: false,
          seedNamespaceKeys: false,
          requestRootPrivate: false,
          requestMissingPrivates: false,
          sweepUnanchoredEnrollments: false,
          reconcileEnrollmentSnapshot: false,
          askOnReadMiss: false,
        ),
      );
      await bootstrap.startup();

      expect(await bootstrap.root.privateHalf('@bootstrap🛠'), isNotNull,
          reason: 'the premise: the start minted the root');
      expect(
          bootstrap.sharing.secretStore
              .getSecret('wavi', PqSigningRoot.secretName),
          isNull);
    });

    test('a secret an envelope delivers is filed into the keyfile', () async {
      final keysIo = InMemoryAtKeysIo();
      await keysIo.write('@bootstrap🛠', AtKeys());
      final bootstrap = PqClientBootstrap(
        client,
        keysIo: keysIo,
        privilege: _FakePrivilege(true),
        sweepUnanchoredEnrollments: () async => 0,
      );
      final generation = await nskeyGeneration();

      await bootstrap.sharing.fileReceivedSecret!(Secret(
          namespace: 'wavi',
          name: '${NskeyPrivateFiling.secretNamePrefix}${generation.kid}',
          value: base64Encode(generation.seed)));

      expect(await bootstrap.filing!.read('wavi', generation.kid), isNotNull,
          reason: 'a sweep deletes the envelope once handled, so what it '
              'carried has to be on disk by then');
    });

    test(
        'Given a key store that cannot save, when an envelope delivers a '
        'namespace key private, then the filing hook throws, so the sweep '
        'keeps the envelope', () async {
      final keysIo = UnsavableAtKeysIo();
      await keysIo.write('@bootstrap🛠', AtKeys());
      final bootstrap = PqClientBootstrap(
        client,
        keysIo: keysIo,
        privilege: _FakePrivilege(true),
        sweepUnanchoredEnrollments: () async => 0,
      );
      final generation = await nskeyGeneration();

      await expectLater(
          bootstrap.sharing.fileReceivedSecret!(Secret(
              namespace: 'wavi',
              name: '${NskeyPrivateFiling.secretNamePrefix}${generation.kid}',
              value: base64Encode(generation.seed))),
          throwsA(isA<AtClientException>().having((e) => e.message, 'message',
              contains('the key store could not save the nskey private'))));
      expect(keysIo.updates, 1,
          reason: 'the premise: the hook reached the save');
    });

    test(
        'Given a published root that cannot be read, when an envelope '
        'delivers the root private, then the filing hook throws, so the '
        'sweep keeps the envelope', () async {
      final reads = <String>[];
      final keysIo = InMemoryAtKeysIo();
      await keysIo.write('@bootstrap🛠', AtKeys());
      when(() => client.get(any(),
              getRequestOptions: any(named: 'getRequestOptions')))
          .thenAnswer((inv) async {
        reads.add('${inv.positionalArguments[0]}');
        throw Exception('connection reset');
      });
      final bootstrap = PqClientBootstrap(
        client,
        keysIo: keysIo,
        privilege: _FakePrivilege(true),
        sweepUnanchoredEnrollments: () async => 0,
      );

      await expectLater(
          bootstrap.sharing.fileReceivedSecret!(Secret(
              namespace: 'wavi',
              name: PqSigningRoot.secretName,
              value: base64Encode(List<int>.filled(32, 7)))),
          throwsA(isA<AtClientException>().having((e) => e.message, 'message',
              contains('could not read the published signing root'))));
      expect(reads, ['public:pq_signing_root@bootstrap🛠'],
          reason: 'the premise: the hook reached the read of the root');
    });

    test('a signer answers while a startup step is still parked', () async {
      // NOTE: the sweep is parked, so the startup is genuinely mid-flight and
      // has not reached the mint. Signing must not consult the startup in any
      // way: the startup's own steps sign, so a signer that waits on it
      // deadlocks both.
      when(() => client.atKeysIo).thenReturn(
          keysHoldingApkam('@bootstrap🛠', null, RsaKeyPair.generate()));

      final parked = Completer<int>();
      final bootstrap =
          build(privilege: _FakePrivilege(true), sweep: () => parked.future);
      final startup = bootstrap.startup();

      final keys =
          await _Signer(client).signingKeys.timeout(const Duration(seconds: 5),
              onTimeout: () => fail('a signer must not wait on the startup: '
                  'the startup signs, so waiting deadlocks both'));
      expect(keys, isNotEmpty,
          reason: 'and it answers with something usable — returning an empty '
              'list would satisfy the timeout without signing anything');

      parked.complete(0);
      await startup;
    });

    test('a gated-off mint still completes the startup', () async {
      final bootstrap =
          build(gates: const PqStartupGates(mintInUseSigningKeys: false));

      await bootstrap.startup().timeout(const Duration(seconds: 5),
          onTimeout: () => fail('a gated-off step must be skipped, not waited '
              'on — nothing settles a step that never runs'));
      await bootstrap.startupComplete.timeout(const Duration(seconds: 5));
    });

    /// Records the key of every remote read the startup makes.
    List<String> recordReads() {
      final read = <String>[];
      when(() => client.get(any(),
              getRequestOptions: any(named: 'getRequestOptions')))
          .thenAnswer((inv) async {
        read.add('${inv.positionalArguments[0]}');
        throw AtKeyNotFoundException('${inv.positionalArguments[0]}');
      });
      return read;
    }

    test(
        'Given the mint gate off, when the startup runs, then it still reads '
        'which of this enrollment\'s keys have a link', () async {
      when(() => client.enrollmentId).thenReturn('b-1');
      final read = recordReads();

      await build(
          gates: const PqStartupGates(
        hydrateHeldSecrets: false,
        collectConveyedKeys: false,
        startEnvelopeListener: false,
        mintInUseSigningKeys: false,
        reconcileKeyPackage: false,
        seedNamespaceKeys: false,
        requestRootPrivate: false,
        requestMissingPrivates: false,
        anchorOwnKeys: false,
        sweepUnanchoredEnrollments: false,
        reconcileEnrollmentSnapshot: false,
      )).startup();

      expect(read.where((key) => key.contains('_apsk.b-1')), isNotEmpty);
    });

    test(
        'Given the refresh gate off as well, when the startup runs, then it '
        'reads no _apsk record of its own', () async {
      when(() => client.enrollmentId).thenReturn('b-1');
      final read = recordReads();

      await build(
          gates: const PqStartupGates(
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
      )).startup();

      expect(read.where((key) => key.contains('_apsk.b-1')), isEmpty);
    });

    test('Given an inert startup, when it runs, then it reads no _apsk record',
        () async {
      when(() => client.enrollmentId).thenReturn('b-1');
      final read = recordReads();

      await build(gates: const PqStartupGates.inert()).startup();

      expect(read.where((key) => key.contains('_apsk')), isEmpty);
    });

    test(
        'Given a fully privileged client on a key source that cannot persist, '
        'when it links its own keys, then it mints no signing root and goes '
        'on to link them', () async {
      when(() => client.enrollmentId).thenReturn('b-1');
      final read = recordReads();

      await build(
          keysIo: _GeneratedKeysIo(),
          privilege: _FakePrivilege(true),
          gates: const PqStartupGates(
            hydrateHeldSecrets: false,
            collectConveyedKeys: false,
            startEnvelopeListener: false,
            mintInUseSigningKeys: false,
            refreshOwnLinks: false,
            reconcileKeyPackage: false,
            seedNamespaceKeys: false,
            requestRootPrivate: false,
            requestMissingPrivates: false,
            sweepUnanchoredEnrollments: false,
            reconcileEnrollmentSnapshot: false,
            askOnReadMiss: false,
          )).startup();

      expect(read.where((key) => key.contains('pq_signing_root')), isEmpty,
          reason: 'a mint starts by reading the published root; nothing is '
              'minted into a store that cannot keep it');
      expect(read.where((key) => key.contains('_apsk.b-1')), isNotEmpty,
          reason: 'with the refresh gate off, only linking its own keys reads '
              'its own record');
    });

    test('gates silence the active steps', () async {
      var swept = 0;
      final privilege = _FakePrivilege(true);
      await build(
        privilege: privilege,
        sweep: () async => ++swept,
        gates: const PqStartupGates(
          requestRootPrivate: false,
          requestMissingPrivates: false,
          anchorOwnKeys: false,
          sweepUnanchoredEnrollments: false,
          askOnReadMiss: false,
        ),
      ).startup();
      expect(swept, 0, reason: 'the sweep gate must silence the sweep');
      expect(privilege.calls, 0,
          reason: 'a fully gated startup has no reason to resolve '
              'privilege at all');
    });
  });

  group('Given a start-up that seeds namespace keys', () {
    // NOTE: only the seeding step runs, so nothing else holds a write's wait.
    const seedingOnly = PqStartupGates(
      hydrateHeldSecrets: false,
      collectConveyedKeys: false,
      startEnvelopeListener: false,
      mintInUseSigningKeys: false,
      refreshOwnLinks: false,
      reconcileKeyPackage: false,
      requestRootPrivate: false,
      requestMissingPrivates: false,
      anchorOwnKeys: false,
      sweepUnanchoredEnrollments: false,
      reconcileEnrollmentSnapshot: false,
    );
    late Completer<void> held;

    /// A bootstrap parked just before its seeding step until [held] completes.
    Future<PqClientBootstrap> parked(
        {PqStartupGates gates = seedingOnly,
        bool keysIo = true,
        AtKeys? keys,
        bool seedNamespaceKeys = true,
        Future<int> Function()? sweep}) async {
      when(() => client.getPreferences()).thenReturn(AtClientPreference()
        ..namespace = 'todos.demos'
        ..seedNamespaceKeys = seedNamespaceKeys);
      final io = InMemoryAtKeysIo();
      await io.write('@bootstrap🛠', keys ?? AtKeys());
      held = Completer<void>();
      final bootstrap = build(
          keysIo: keysIo ? io : null,
          gates: gates,
          privilege: _FakePrivilege(true),
          sweep: sweep)
        ..holdBeforeMint = () => held.future;
      CryptoConfig.adoptEraDefault(
          client, CryptoConfig.nskey(keyRing: bootstrap.ring));
      unawaited(bootstrap.startup());
      return bootstrap;
    }

    Future<bool> pending(Future<void> future) async {
      var done = false;
      unawaited(future.then((_) => done = true, onError: (_) => done = true));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      return !done;
    }

    test(
        'when it starts, then writes wait on its seeding, and one in a '
        'namespace it will not seed is answered at once', () async {
      final bootstrap = await parked();
      final seeding = bootstrap.startUpSeeding;

      expect(
          identical(CryptoConfig.forClient(client).ckManager!.startUpSeeding,
              seeding),
          isTrue);
      expect(
          await seeding
              .covering('x.other.app')
              .timeout(const Duration(seconds: 1)),
          isNull,
          reason: 'the own credential seeds its namespace alone, known '
              'before the step runs');
      final waiting = seeding.covering('x.todos.demos');
      expect(await pending(waiting), isTrue);

      held.complete();

      expect(await waiting.timeout(const Duration(seconds: 5)), 'todos.demos');
      expect(seeding.failureFor('todos.demos'), isNotNull,
          reason: 'this mock atServer lets nothing be published, and the step '
              'keeps why for the writes it releases');
      await bootstrap.startupComplete;
    });

    test(
        'when its seeding step ends, then the writes waiting on it go on '
        'while a later step still runs', () async {
      final sweeping = Completer<int>();
      final bootstrap = await parked(
          gates: const PqStartupGates(
            hydrateHeldSecrets: false,
            collectConveyedKeys: false,
            startEnvelopeListener: false,
            mintInUseSigningKeys: false,
            refreshOwnLinks: false,
            reconcileKeyPackage: false,
            requestRootPrivate: false,
            requestMissingPrivates: false,
            anchorOwnKeys: false,
            reconcileEnrollmentSnapshot: false,
          ),
          sweep: () => sweeping.future);
      final waiting = bootstrap.startUpSeeding.covering('x.todos.demos');

      held.complete();

      expect(await waiting.timeout(const Duration(seconds: 5)), 'todos.demos');
      expect(sweeping.isCompleted, isFalse,
          reason: 'the precondition: the sweep after it is still running');
      sweeping.complete(0);
      await bootstrap.startupComplete;
    });

    test('when seedNamespaceKeys is off, then no write waits on it', () async {
      final bootstrap = await parked(seedNamespaceKeys: false);
      held.complete();
      await bootstrap.startupComplete;

      expect(CryptoConfig.forClient(client).ckManager!.startUpSeeding, isNull);
      verifyNever(() => client.get(
          any(
              that: isA<AtKey>()
                  .having((k) => k.key, 'key', startsWith('__nskey'))),
          getRequestOptions: any(named: 'getRequestOptions')));
    });

    test('when its gates leave out the seeding step, then no write waits on it',
        () async {
      final bootstrap = await parked(gates: const PqStartupGates.inert());
      held.complete();
      await bootstrap.startupComplete;

      expect(CryptoConfig.forClient(client).ckManager!.startUpSeeding, isNull);
    });

    test('when it has no key source, then no write waits on it', () async {
      final bootstrap = await parked(keysIo: false);
      held.complete();
      await bootstrap.startupComplete;

      expect(CryptoConfig.forClient(client).ckManager!.startUpSeeding, isNull);
    });

    test(
        "when an enrollment's start-up cannot read its grants, then a write "
        'waiting on it is answered at once', () async {
      when(() => client.enrollmentId).thenReturn('e-1');
      final enrollments = MockEnrollmentService();
      when(() => enrollments.fetchEnrollmentRequests()).thenAnswer((_) async =>
          throw AtException('the enrollment record is unreadable'));
      when(() => client.enrollmentService).thenReturn(enrollments);
      final bootstrap = await parked();
      final waiting = bootstrap.startUpSeeding.covering('x.todos.demos');
      expect(await pending(waiting), isTrue,
          reason: 'an enrollment waits for start-up to read its grants');

      held.complete();

      expect(
          await waiting.timeout(const Duration(seconds: 5),
              onTimeout: () => fail('the write waited on after start-up had '
                  'ended without seeding')),
          isNull);
      await bootstrap.startupComplete;
    });

    test(
        'when its start-up ends before its seeding step, then a write waiting '
        'on it is answered at once', () async {
      when(() => client.getPreferences()).thenReturn(AtClientPreference()
        ..namespace = 'todos.demos'
        ..seedNamespaceKeys = true);
      final io = InMemoryAtKeysIo();
      await io.write('@bootstrap🛠', AtKeys());
      final bootstrap = build(
          keysIo: io,
          gates: const PqStartupGates(
            hydrateHeldSecrets: false,
            collectConveyedKeys: false,
            mintInUseSigningKeys: false,
            refreshOwnLinks: false,
            reconcileKeyPackage: false,
            requestRootPrivate: false,
            requestMissingPrivates: false,
            anchorOwnKeys: false,
            sweepUnanchoredEnrollments: false,
            reconcileEnrollmentSnapshot: false,
          ),
          privilege: _FakePrivilege(true));
      CryptoConfig.adoptEraDefault(
          client, CryptoConfig.nskey(keyRing: bootstrap.ring));
      // NOTE: the sharing stops on its own, so the step before the seeding
      // step meets the stop while the bootstrap has not yet heard of it.
      bootstrap.sharing.stop();
      final waiting = bootstrap.startUpSeeding.covering('x.todos.demos');

      await bootstrap.startup();

      expect(
          await waiting.timeout(const Duration(seconds: 5),
              onTimeout: () => fail('the write waited on after start-up had '
                  'ended without seeding')),
          'todos.demos');
      expect(bootstrap.startUpSeeding.failureFor('todos.demos'), isNull,
          reason: 'the precondition: the seeding step never ran');
    });

    test('when the client stops, then every write waiting on it ends',
        () async {
      final bootstrap = await parked();
      final waiting = bootstrap.startUpSeeding.covering('x.todos.demos');
      expect(await pending(waiting), isTrue);

      bootstrap.stop();

      await expectLater(waiting.timeout(const Duration(seconds: 1)),
          throwsA(isA<StoppedException>()));
      held.complete();
      await bootstrap.startupComplete;
    });

    test(
        'when an enrollment\'s start-up has read its grants, then a namespace '
        'it may only read is not waited for', () async {
      when(() => client.enrollmentId).thenReturn('e-1');
      final enrollments = MockEnrollmentService();
      when(() => enrollments.fetchEnrollmentRequests())
          .thenAnswer((_) async => [
                Enrollment()
                  ..enrollmentId = 'e-1'
                  ..namespace = {'todos.demos': 'rw', 'other': 'r'}
              ]);
      when(() => client.enrollmentService).thenReturn(enrollments);
      final bootstrap = await parked();
      final seeding = bootstrap.startUpSeeding;
      final readOnly = seeding.covering('x.other');
      final writable = seeding.covering('x.todos.demos');
      expect(await pending(readOnly), isTrue,
          reason: 'an enrollment waits for start-up to read its grants');

      held.complete();

      expect(await readOnly.timeout(const Duration(seconds: 5)), isNull);
      expect(await writable.timeout(const Duration(seconds: 5)), 'todos.demos');
      await bootstrap.startupComplete;
    });

    group('Given an APKAM enrollment, before start-up reads its grants', () {
      /// An enrollment whose grant read, once start-up reaches it, answers
      /// todos.demos writable.
      void enrolled() {
        when(() => client.enrollmentId).thenReturn('e-1');
        final enrollments = MockEnrollmentService();
        when(() => enrollments.fetchEnrollmentRequests())
            .thenAnswer((_) async => [
                  Enrollment()
                    ..enrollmentId = 'e-1'
                    ..namespace = {'todos.demos': 'rw'}
                ]);
        when(() => client.enrollmentService).thenReturn(enrollments);
      }

      test(
          'when its keyfile records todos.demos and a write finds only demos, '
          'then the write waits for seeding', () async {
        enrolled();
        final bootstrap = await parked(
            keys: AtKeys()
              ..recordEnrollmentSnapshot('e-1',
                  namespaces: {'todos.demos': 'rw'}));
        final waiting =
            bootstrap.startUpSeeding.coveringBeyond('x.todos.demos', 'demos');
        expect(await pending(waiting), isTrue,
            reason: 'the keyfile said what start-up will seed, with no read '
                'from the atServer');

        held.complete();

        expect(
            await waiting.timeout(const Duration(seconds: 5)), 'todos.demos');
        await bootstrap.startupComplete;
      });

      test(
          'when its keyfile records todos.demos and start-up cannot read its '
          'grants, then a write waiting for todos.demos is told why', () async {
        when(() => client.enrollmentId).thenReturn('e-1');
        final enrollments = MockEnrollmentService();
        when(() => enrollments.fetchEnrollmentRequests()).thenAnswer(
            (_) async =>
                throw AtException('the enrollment record is unreadable'));
        when(() => client.enrollmentService).thenReturn(enrollments);
        final bootstrap = await parked(
            keys: AtKeys()
              ..recordEnrollmentSnapshot('e-1',
                  namespaces: {'todos.demos': 'rw'}));
        final waiting = bootstrap.startUpSeeding.covering('x.todos.demos');
        expect(await pending(waiting), isTrue);

        held.complete();

        expect(
            await waiting.timeout(const Duration(seconds: 5)), 'todos.demos');
        expect(bootstrap.startUpSeeding.failureFor('todos.demos')?.toString(),
            contains('the enrollment record is unreadable'));
        await bootstrap.startupComplete;
      });

      test(
          'when its keyfile records no grants and a write finds only demos, '
          'then the write does not wait', () async {
        enrolled();
        final bootstrap = await parked();

        expect(
            await bootstrap.startUpSeeding
                .coveringBeyond('x.todos.demos', 'demos')
                .timeout(const Duration(seconds: 1)),
            isNull);
        held.complete();
        await bootstrap.startupComplete;
      });
    });
  });

  group('the record-backed privilege resolver', () {
    test(
        'a client with no enrollment id is fully privileged by '
        'construction', () async {
      final remote = MockRemoteSecondary();
      final lookUp = MockAtLookupImpl();
      when(() => client.getRemoteSecondary()).thenReturn(remote);
      when(() => remote.atLookUp).thenReturn(lookUp);
      when(() => client.enrollmentId).thenReturn(null);
      expect(
          await EnrollmentRecordPrivilegeResolver(client,
                  listEnrollments: ({enrollmentListParams}) async => [])
              .isFullyPrivileged(),
          isTrue);
    });
  });

  group('the enrollment snapshot', () {
    const atSign = '@bootstrap🛠';
    const enrollmentId = 'enroll-1';

    /// A keyfile holding APKAM material for [id], so the enrollment slot
    /// exists — the precondition the reconciliation requires.
    Future<InMemoryAtKeysIo> keyfileHolding(String id,
        {InMemoryAtKeysIo? into}) async {
      final io = into ?? InMemoryAtKeysIo();
      final keys = AtKeys(atsign: atSign.toAtsign())
        ..fileApkamMaterial(
          enrollmentId: id,
          algorithm: CryptographicMaterialAlgorithm.rsa2048,
          // AtBytes.fromString base64-decodes, so these have to be valid
          // base64 rather than readable placeholders.
          publicKey: 'cHVibGlj',
          privateKey: 'cHJpdmF0ZQ==',
        );
      await io.write(atSign, keys);
      return io;
    }

    /// A local store whose read answers [record], and keeps it unless
    /// [kept] is false.
    MockLocalSecondary localSecondaryReturning(Enrollment? record,
        {bool kept = true}) {
      final local = MockLocalSecondary();
      when(() => local.getEnrollmentDetails()).thenAnswer((_) async => record);
      when(() => local.keptEnrollment).thenReturn(kept ? record : null);
      return local;
    }

    Enrollment recordWith({
      Map<String, dynamic>? namespace,
      String? appName,
      String? deviceName,
    }) =>
        Enrollment()
          ..appName = appName
          ..deviceName = deviceName
          ..namespace = namespace;

    Future<void> runStartup(AtKeysIo io, MockLocalSecondary local) async {
      when(() => client.enrollmentId).thenReturn(enrollmentId);
      when(() => client.getLocalSecondary()).thenReturn(local);
      await PqClientBootstrap(
        client,
        keysIo: io,
        privilege: _FakePrivilege(false),
        sweepUnanchoredEnrollments: () async => 0,
      ).startup();
    }

    test('is filled in from the enrollment record on a keyfile that has none',
        () async {
      final io = await keyfileHolding(enrollmentId);
      await runStartup(
          io,
          localSecondaryReturning(recordWith(
            namespace: {'buzz': 'rw'},
            appName: 'wavi',
            deviceName: 'pixel',
          )));

      final held = (await io.read(atSign)).enrollmentInfo(enrollmentId)!;
      expect(held.namespaces, {'buzz': 'rw'});
      expect(held.appName, 'wavi');
      expect(held.deviceName, 'pixel');
    });

    test('is NOT created for an enrollment the keyfile holds no material for',
        () async {
      // The slot would be typed content, so creating one here rewrites a
      // legacy-flat keyfile as a version 1 document as a side effect of
      // merely opening it.
      final io = await keyfileHolding('some-other-enrollment');
      await runStartup(
          io, localSecondaryReturning(recordWith(namespace: {'buzz': 'rw'})));

      expect((await io.read(atSign)).enrollmentInfo(enrollmentId), isNull);
    });

    test('A post-quantum start leaves recorded grants as they are', () async {
      final io = _WriteCountingAtKeysIo();
      await keyfileHolding(enrollmentId, into: io);
      await io.update(atSign.toAtsign(), (keys) {
        keys.recordEnrollmentSnapshot(enrollmentId,
            namespaces: {'sshnp': 'rw'}, appName: 'wavi');
        return true;
      });
      io.writes = 0;
      final logs = RecordedLogs();
      final previousHandler = AtSignLogger.defaultLoggingHandler;
      final previousLevel = AtSignLogger.root_level;
      AtSignLogger.defaultLoggingHandler = logs;
      AtSignLogger.root_level = 'finer';
      addTearDown(() {
        AtSignLogger.defaultLoggingHandler = previousHandler;
        AtSignLogger.root_level = previousLevel;
      });

      // NOTE: a record that disagrees, which the contract rules out, so that
      // a replacement would show.
      await runStartup(
          io,
          localSecondaryReturning(recordWith(
              namespace: {'sshnp': 'r'}, appName: 'other', deviceName: 'x')));

      expect(io.writes, 0);
      final held = (await io.read(atSign)).enrollmentInfo(enrollmentId)!;
      expect(held.namespaces, {'sshnp': 'rw'});
      expect(logs.records, isNotEmpty, reason: 'the recorder is capturing');
      expect(
          logs.at('WARNING').where((m) => m.contains('have changed')), isEmpty);
    });

    test('A post-quantum start records grants where none are recorded',
        () async {
      final io = _WriteCountingAtKeysIo();
      await keyfileHolding(enrollmentId, into: io);

      await runStartup(
          io,
          localSecondaryReturning(recordWith(
              namespace: {'sshnp': 'rw'},
              appName: 'wavi',
              deviceName: 'pixel')));

      expect(io.writes, 1, reason: 'the control: this start writes');
      final written = (await io.read(atSign)).toJson();
      final entry = (written['enrollments'] as List)
          .cast<Map>()
          .singleWhere((e) => e['enrollmentId'] == enrollmentId);
      expect(entry['keys'], isA<List>(),
          reason: "at_auth's reader refuses an enrollments entry with no keys");
      final reread = AtKeys.fromJson(
          jsonDecode(jsonEncode(written)) as Map<String, dynamic>);
      expect(reread.enrollmentInfo(enrollmentId)!.namespaces, {'sshnp': 'rw'});
    });

    test('a client authenticating with the atSign\'s own keys records nothing',
        () async {
      final io = await keyfileHolding(enrollmentId);
      final local = localSecondaryReturning(recordWith(appName: 'wavi'));
      when(() => client.enrollmentId).thenReturn(null);
      when(() => client.getLocalSecondary()).thenReturn(local);
      await PqClientBootstrap(
        client,
        keysIo: io,
        privilege: _FakePrivilege(false),
        sweepUnanchoredEnrollments: () async => 0,
      ).startup();

      verifyNever(() => local.getEnrollmentDetails());
    });

    test(
        'A post-quantum start records only grants its local store keeps as '
        'the atServer\'s', () async {
      final io = _WriteCountingAtKeysIo();
      await keyfileHolding(enrollmentId, into: io);

      // NOTE: well formed, as local storage's record read offline is, so
      // only the kept check stops it.
      await runStartup(
          io,
          localSecondaryReturning(recordWith(namespace: {'buzz': 'rw'}),
              kept: false));

      expect(io.writes, 0);
      expect((await io.read(atSign)).enrollmentInfo(enrollmentId)?.namespaces,
          isNull);
    });
  });

  test('the step order is the documented one', () {
    // NOTE: `stepNamesInOrder` must stay derived from the list `startup()`
    // iterates. A transcription beside it compares one copy to another and
    // stays green while a step goes missing.
    expect(build().stepNamesInOrder, const [
      'hydrateHeldSecrets',
      'collectConveyedKeys',
      'startEnvelopeListener',
      // Before every step that signs — seeding, both link publications and
      // the sweep all produce signed envelopes, and a key minted after them
      // would leave that start's envelopes signed under a key the
      // advertisement of that moment did not name.
      'mintInUseSigningKeys',
      // After the signing keys, because the key package is signed by whatever
      // key `_apsk` advertises: signing it first would sign under the key this
      // start is about to retire, and a peer verifying against the new `_apsk`
      // would refuse a package written moments earlier.
      'reconcileKeyPackage',
      'seedNamespaceKeys',
      'requestRootPrivate',
      'requestMissingPrivates',
      'anchorOwnKeys',
      'sweepUnanchoredEnrollments',
      // Last: what it records is the grants every step before it reads for
      // itself, so this step can only delay a step that heals key material,
      // never enable one.
      'reconcileEnrollmentSnapshot',
    ]);
  });

  group('the key ring and local storage', () {
    test(
        'the ring listens for local changes once it reads its own advertisement',
        () async {
      final changes = StreamController<DataEvent>.broadcast();
      addTearDown(changes.close);
      when(() => client.dataEvents).thenAnswer((_) => changes.stream);
      final bootstrap = build();

      expect(changes.hasListener, isFalse,
          reason: 'a client that never reads its own advertisement - every '
              'legacy client - subscribes to nothing');
      await bootstrap.ring.currentPublic('@bootstrap🛠', 'app_1.my_apps');

      expect(changes.hasListener, isTrue,
          reason: 'otherwise a sibling\'s rotation that sync lands waits out '
              'the whole advertisement TTL');
    });
  });

  group('Given a key ring over a keyfile, missing an advertised own private',
      () {
    const owner = '@bootstrap🛠';
    const namespace = 'app.ns';

    /// What reaches the atServer: remote reads, writes and scans.
    ({List<String> gets, List<String> puts, List<String> scans}) recording() {
      final gets = <String>[];
      final puts = <String>[];
      final scans = <String>[];
      when(() => client.get(any(),
              getRequestOptions: any(named: 'getRequestOptions')))
          .thenAnswer((inv) async {
        gets.add('${inv.positionalArguments[0]}');
        throw AtKeyNotFoundException('${inv.positionalArguments[0]}');
      });
      when(() => client.put(any(), any(),
              putRequestOptions: any(named: 'putRequestOptions')))
          .thenAnswer((inv) async {
        puts.add('${inv.positionalArguments[0]}');
        return true;
      });
      when(() => client.getAtKeys(
              regex: any(named: 'regex'),
              sharedBy: any(named: 'sharedBy'),
              sharedWith: any(named: 'sharedWith'),
              showHiddenKeys: any(named: 'showHiddenKeys'),
              useRemoteAtServer: any(named: 'useRemoteAtServer')))
          .thenAnswer((inv) async {
        scans.add('${inv.namedArguments[#regex]}');
        return <AtKey>[];
      });
      return (gets: gets, puts: puts, scans: scans);
    }

    /// A bootstrap over a keyfile holding this enrollment's APKAM keys, whose
    /// ring holds an own advertisement naming a generation it has no private
    /// for; returns that generation's kid.
    Future<({PqClientBootstrap bootstrap, String kid})> missing(
        PqStartupGates gates) async {
      when(() => client.enrollmentId).thenReturn('b-1');
      final io = keysHoldingApkam(owner, 'b-1', pkamKeyPairFor(owner, 'b-1'));
      when(() => client.atKeysIo).thenReturn(io);
      stubApproverKeys(client);
      final bootstrap = build(gates: gates, keysIo: io);
      final generation = await nskeyGeneration();
      final kem = SecretSharingAlgos.kemFor(SecretSharingAlgos.xWing)!;
      final advertised = NskeyAdvertisement.single(
          publicKey: (await kem.keyPairFromSeed(generation.seed)).publicKey,
          alg: SecretSharingAlgos.xWing);
      bootstrap.ring.rememberOwn(owner, namespace, advertised);
      return (bootstrap: bootstrap, kid: advertised.nskeyKid);
    }

    test(
        'when the gates are inert, then a miss on it makes no call to the '
        'atServer', () async {
      final wire = recording();
      final m = await missing(const PqStartupGates.inert());
      await m.bootstrap.startup();

      expect(
          await m.bootstrap.ring.privateHalf(owner, namespace, m.kid), isNull);
      await pumpEventQueue();

      expect(wire.gets, isEmpty);
      expect(wire.puts, isEmpty);
      expect(wire.scans, isEmpty);
      expect(m.bootstrap.ring.asksOnReadMiss, isFalse);
    });

    test(
        'when only askOnReadMiss is off, then a miss on it makes no call to '
        'the atServer', () async {
      final wire = recording();
      final m = await missing(const PqStartupGates(askOnReadMiss: false));

      expect(
          await m.bootstrap.ring.privateHalf(owner, namespace, m.kid), isNull);
      await pumpEventQueue();

      expect(wire.gets, isEmpty);
      expect(wire.puts, isEmpty);
      expect(wire.scans, isEmpty);
    });

    test(
        'when askOnReadMiss is on, then a miss on it fetches this '
        'enrollment\'s conveyance records', () async {
      // NOTE: the control for the two tests above, through the same bootstrap
      // and recorder.
      final wire = recording();
      final m = await missing(const PqStartupGates());

      expect(
          await m.bootstrap.ring.privateHalf(owner, namespace, m.kid), isNull);
      await pumpEventQueue();

      expect(wire.puts.where((key) => key.contains('_apsk')), isNotEmpty);
      expect(wire.scans, isNotEmpty);
    });
  });

  // NOTE: only the reconcile runs, so start-up ends once it has.
  const reconcileOnly = PqStartupGates(
    hydrateHeldSecrets: false,
    collectConveyedKeys: false,
    startEnvelopeListener: false,
    mintInUseSigningKeys: false,
    refreshOwnLinks: false,
    seedNamespaceKeys: false,
    requestRootPrivate: false,
    requestMissingPrivates: false,
    anchorOwnKeys: false,
    sweepUnanchoredEnrollments: false,
    reconcileEnrollmentSnapshot: false,
    askOnReadMiss: false,
  );

  /// Files an [algorithm] encapsulation keypair for [enrollmentId] in [io].
  Future<void> fileKey(WrittenAtKeysIo io, String owner, String enrollmentId,
      String algorithm) async {
    final kem = SecretSharingAlgos.kemFor(algorithm)!;
    final seed = kem.newSeed();
    final publicKey = (await kem.keyPairFromSeed(seed)).publicKey;
    final kid = PackageKey.computeKid(base64Encode(publicKey));
    await io.update(owner.toAtsign(), (keys) {
      for (final (role, bytes) in [
        (CryptographicMaterialRole.publicEncapsulation, publicKey),
        (CryptographicMaterialRole.privateDecapsulation, seed),
      ]) {
        keys.addKey(CryptographicMaterial(
            enrollmentId: enrollmentId,
            keyId: kid,
            role: role,
            algorithm: SecretSharingAlgos.materialAlgoFor(algorithm)!,
            bytes: AtBytes(bytes),
            createdAt: DateTime.now().toUtc()));
      }
      return true;
    });
  }

  /// Answers every command the client sends as an approved `enroll:update`,
  /// and returns the commands, in order.
  List<String> recordPublishes(String enrollmentId) {
    final remote = MockRemoteSecondary();
    final atLookUp = MockAtLookUp();
    when(() => client.getRemoteSecondary()).thenReturn(remote);
    when(() => remote.atLookUp).thenReturn(atLookUp);
    final sent = <String>[];
    when(() => atLookUp.executeCommand(any(), auth: true))
        .thenAnswer((i) async {
      sent.add(i.positionalArguments[0] as String);
      return 'data:{"enrollmentId":"$enrollmentId","status":"approved"}';
    });
    return sent;
  }

  group(
      'Given an enrollment holding only an X-Wing key, and a client whose '
      'KEM list is [ml-kem-1024]', () {
    test(
        'when the program asks to retire X-Wing as the client starts, then '
        'the call waits for start-up to add an ML-KEM-1024 key, and retires '
        'X-Wing', () async {
      const owner = '@bootstrap🛠';
      const enrollmentId = 'b-1';
      when(() => client.enrollmentId).thenReturn(enrollmentId);
      when(() => client.getPreferences()).thenReturn(AtClientPreference(
          keyEstablishmentAlgorithms: const [SecretSharingAlgos.mlKem1024]));
      final io = keysHoldingApkam(
          owner, enrollmentId, pkamKeyPairFor(owner, enrollmentId));
      when(() => client.atKeysIo).thenReturn(io);
      await fileKey(io, owner, enrollmentId, SecretSharingAlgos.xWing);
      final sent = recordPublishes(enrollmentId);
      final bootstrap = build(gates: reconcileOnly, keysIo: io)
        ..keyfileReadBoundForReport = const Duration(milliseconds: 50);

      final retiring = bootstrap.sharing
          .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing);
      await bootstrap.startup();
      await retiring;

      final statuses = {
        for (final material in (await io.read(owner)).keys)
          if (material.role == CryptographicMaterialRole.publicEncapsulation)
            '${SecretSharingAlgos.keyAlgoForMaterial(material.algorithm)} '
                '${material.status}'
      };
      expect(statuses, {'x-wing retired', 'ml-kem-1024 active'},
          reason: 'start-up added the ML-KEM-1024 key first, so X-Wing was '
              'no longer the last active key when the retire acted');
      expect(sent.where((c) => c.startsWith('enroll:update:')), hasLength(2),
          reason: 'start-up published its addition, then the retire '
              'published the retirement');
    });
  });

  group(
      'Given an enrollment holding X-Wing and ML-KEM-1024 keys, and a retire '
      'call that waits for start-up', () {
    test('The retire call refuses once its client has stopped', () async {
      const owner = '@bootstrap🛠';
      const enrollmentId = 'b-1';
      when(() => client.enrollmentId).thenReturn(enrollmentId);
      when(() => client.getPreferences()).thenReturn(AtClientPreference(
          keyEstablishmentAlgorithms: const [SecretSharingAlgos.mlKem1024]));
      final io = keysHoldingApkam(
          owner, enrollmentId, pkamKeyPairFor(owner, enrollmentId));
      when(() => client.atKeysIo).thenReturn(io);
      await fileKey(io, owner, enrollmentId, SecretSharingAlgos.xWing);
      await fileKey(io, owner, enrollmentId, SecretSharingAlgos.mlKem1024);
      final filed = jsonEncode((await io.read(owner)).toJson());
      final sent = recordPublishes(enrollmentId);
      final bootstrap = build(gates: reconcileOnly, keysIo: io);

      final retiring = bootstrap.sharing
          .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing);
      final outcome = retiring.then<Object?>((_) => null, onError: (e) => e);
      bootstrap.stop();
      await bootstrap.startup();

      expect(await outcome, isA<StoppedException>(),
          reason: 'the call ends once start-up has, and refuses: the client '
              'has stopped');
      expect(jsonEncode((await io.read(owner)).toJson()), filed,
          reason: 'the keyfile is as it was');
      expect(sent, isEmpty, reason: 'and nothing is published');
    });
  });
}

/// An in-memory key store counting the updates that wrote.
class _WriteCountingAtKeysIo extends InMemoryAtKeysIo {
  var writes = 0;

  @override
  Future<void> update(
          Atsign atsign, FutureOr<bool> Function(AtKeys keys) mutate) =>
      super.update(atsign, (keys) async {
        final wrote = await mutate(keys);
        if (wrote) writes++;
        return wrote;
      });
}
