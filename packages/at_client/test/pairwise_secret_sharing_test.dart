import 'dart:async'
    show
        Completer,
        FutureOr,
        StreamController,
        TimeoutException,
        Timer,
        ZoneSpecification,
        runZoned,
        runZonedGuarded;
import 'dart:convert';
import 'dart:io' show Directory;
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:at_auth/at_auth_io.dart' show FileAtKeysIo;
import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/src/crypto/nskey/pre_publish_conveyance.dart'
    show PrePublishConveyance;
import 'package:at_client/src/crypto/nskey/nskey_seeding.dart'
    show NskeySeeding;
import 'package:at_client/src/secret_sharing/envelope_addressing.dart'
    show EnvelopeAddressing;
import 'package:at_client/src/manager/monitor.dart' show Monitor;
import 'package:at_client/src/service/notification_service_impl.dart'
    show NotificationServiceImpl;
import 'package:at_client/src/secret_sharing/key_package_minting.dart'
    show KeyPackageMinting;
import 'package:at_client/src/secret_sharing/key_package_persistence.dart'
    show bindKeyPackageToAtKeys;
import 'package:at_client/src/signing/envelope_signature.dart'
    show EnvelopeType, verifyEnvelope;
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show CommitOp;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'package:at_auth/at_auth.dart'
    show
        ApskSigningKey,
        AtEnrollmentResponse,
        CryptographicMaterial,
        CryptographicMaterialRole,
        WrittenAtKeysIo,
        apskAdvertisement;
import 'package:at_lookup/at_lookup.dart' show AtLookUp, AtLookUpException;

import 'fake_enrollment_directory.dart';
import 'test_utils/envelope_tamper.dart';
import 'test_utils/mocks.dart';
import 'test_utils/nskey_generation.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/unsavable_at_keys_io.dart';
import 'test_utils/test_keypairs.dart';
import 'test_utils/transport.dart' show defaultAtDirectory;
import 'test_utils/ml_dsa_keyfile.dart';

class MockAtClient extends Mock implements AtClient {}

class FakeSyncProgressListener extends Fake implements SyncProgressListener {}

/// A periodic timer that is never scheduled: the test fires its callback.
class _HeldTimer implements Timer {
  bool _active = true;

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

/// A monitor whose connection is down: it delivers nothing until the test
/// hands the service what a reconnect would replay.
class _MonitorDown extends Fake implements Monitor {
  @override
  NotificationListenerState currentState =
      NotificationListenerState.notConnected;
  @override
  NotificationListenerState targetState =
      NotificationListenerState.notConnected;
  @override
  Future<void> start({int? lastNotificationTime}) async {}
  @override
  void stop() {}
  @override
  Stream<NotificationListenerState> get currentStateStream =>
      const Stream.empty();
}

class TestSharer
    with
        ApkamSigning,
        EnvelopeSigning,
        KeyPackageRegistration,
        PairwiseSecretSharing {
  @override
  final AtClient atClient;

  @override
  final AtSignLogger logger = AtSignLogger('TestSharer');

  @override
  final ({Duration cacheExpiry})? publicKeyCacheSettings = null;

  TestSharer(this.atClient);
}

void main() {
  const atSign = '@alice';

  /// Simulates the atServer's keystore: full key string -> value. The same
  /// map backs every mocked client's put/get/scan/delete, modelling the
  /// post-sync state in which sender writes are visible to recipients.
  ///
  /// One map backs both stores, so a local-first write is indistinguishable
  /// from a remote-first one on the read side; routing is asserted through
  /// [putOptions] and [scanRoutedRemote] instead.
  late Map<String, String> remoteData;

  /// Full key string -> the [PutRequestOptions] that wrote it.
  late Map<String, PutRequestOptions> putOptions;

  /// One entry per envelope scan: whether it was routed to the atServer.
  late List<bool> scanRoutedRemote;

  /// Simulates the atServer fanning self-notifications to every one of the
  /// atSign's monitors: a notify() on any client adds to this bus, and every
  /// client's subscribe() reads from it (filtered by regex).
  late StreamController<AtNotification> notificationBus;

  /// Shared across the test's sharers so one's registered key package is
  /// discoverable by another.
  late FakeEnrollmentDirectory directory;

  // Deterministic X-Wing seeds injected as stable identities.
  final Uint8List seedA = Uint8List.fromList(List<int>.generate(32, (i) => i));
  final Uint8List seedB =
      Uint8List.fromList(List<int>.generate(32, (i) => 32 + i));
  final Uint8List seedC =
      Uint8List.fromList(List<int>.generate(32, (i) => 64 + i));

  final logs = RecordedLogs();

  /// The warnings logged about the envelope at [key].
  List<String> warningsAbout(String key) =>
      logs.at('WARNING').where((m) => m.contains(key)).toList();

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(AtKey());
    registerFallbackValue(FakeSyncProgressListener());
    registerFallbackValue(NotificationParams.forUpdate(AtKey()));
  });

  MockAtClient buildMockClient(String enrollmentId,
      {MockSyncService? syncService}) {
    final atClient = MockAtClient();
    when(() => atClient.atKeysIo).thenReturn(keysHoldingApkam(
        atSign, enrollmentId, pkamKeyPairFor(atSign, enrollmentId)));
    when(() => atClient.getCurrentAtSign()).thenReturn(atSign);
    final sync = syncService ?? MockSyncService();
    when(() => atClient.syncService).thenReturn(sync);
    if (syncService == null) {
      // A client whose sync isn't delivering these envelopes: the wake-up
      // path is its only route, so listener registration is a no-op.
      when(() => sync.addProgressListener(any())).thenAnswer((_) {});
      when(() => sync.removeProgressListener(any())).thenAnswer((_) {});
    }

    final notificationService = MockNotificationService();
    when(() => atClient.notificationService).thenReturn(notificationService);
    when(() => notificationService.notify(any(),
        waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
        checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
        encryptValue: any(named: 'encryptValue'))).thenAnswer((inv) {
      // model the atServer fanning the self-notification to every monitor
      final params = inv.positionalArguments[0] as NotificationParams;
      notificationBus.add(AtNotification.empty()
        ..id = 'wake'
        ..key = params.atKey.toString()
        ..from = atSign
        ..to = atSign);
      return Future.value(NotificationResult());
    });
    when(() => notificationService.subscribe(
        regex: any(named: 'regex'),
        shouldDecrypt: any(named: 'shouldDecrypt'))).thenAnswer((inv) {
      final regex = RegExp(inv.namedArguments[#regex] as String);
      return notificationBus.stream.where((n) => regex.hasMatch(n.key));
    });

    final remoteSecondary = MockRemoteSecondary();
    final atLookUp = MockAtLookUp();
    when(() => atClient.getRemoteSecondary()).thenReturn(remoteSecondary);
    when(() => remoteSecondary.atLookUp).thenReturn(atLookUp);
    when(() => atClient.enrollmentId).thenReturn(enrollmentId);

    when(() => atClient.put(any(), any(),
        putRequestOptions: any(named: 'putRequestOptions'))).thenAnswer((inv) {
      final keyString = inv.positionalArguments[0].toString();
      remoteData[keyString] = inv.positionalArguments[1];
      final options = inv.namedArguments[#putRequestOptions];
      if (options is PutRequestOptions) {
        putOptions[keyString] = options;
      }
      return Future.value(true);
    });
    when(() => atClient.get(any(),
        getRequestOptions: any(named: 'getRequestOptions'))).thenAnswer((inv) {
      final keyString = inv.positionalArguments[0].toString();
      final value = remoteData[keyString];
      if (value == null) {
        throw AtKeyNotFoundException('$keyString not found');
      }
      return Future.value(AtValue()..value = value);
    });
    when(() => atClient.get(any())).thenAnswer((inv) {
      final keyString = inv.positionalArguments[0].toString();
      final value = remoteData[keyString];
      if (value == null) {
        throw AtKeyNotFoundException('$keyString not found');
      }
      return Future.value(AtValue()..value = value);
    });
    when(() => atClient.getAtKeys(
        regex: any(named: 'regex'),
        showHiddenKeys: any(named: 'showHiddenKeys'),
        useRemoteAtServer: any(named: 'useRemoteAtServer'))).thenAnswer((inv) {
      final regex = RegExp(inv.namedArguments[#regex] as String);
      scanRoutedRemote.add(inv.namedArguments[#useRemoteAtServer] == true);
      return Future.value(remoteData.keys
          .where((k) => regex.hasMatch(k))
          .map(AtKey.fromString)
          .toList());
    });
    when(() => atClient.delete(any(),
        deleteRequestOptions: any(named: 'deleteRequestOptions'))).thenAnswer(
      (inv) {
        remoteData.remove(inv.positionalArguments[0].toString());
        return Future.value(true);
      },
    );
    when(() => atClient.delete(any())).thenAnswer(
      (inv) {
        remoteData.remove(inv.positionalArguments[0].toString());
        return Future.value(true);
      },
    );
    return atClient;
  }

  TestSharer buildSharer(String enrollmentId, Uint8List seed,
      {MockSyncService? syncService}) {
    final sharer =
        TestSharer(buildMockClient(enrollmentId, syncService: syncService))
          ..directory = directory
          ..requestAnswerJitter = Duration.zero;
    sharer.loadApkamKeys =
        () async => PersistedApkamKeys.single(encSeed: base64Encode(seed));
    return sharer;
  }

  late TestSharer sharerA;
  late TestSharer sharerB;

  setUp(() async {
    logs.records.clear();
    remoteData = {};
    putOptions = {};
    scanRoutedRemote = [];
    notificationBus = StreamController<AtNotification>.broadcast();
    directory = FakeEnrollmentDirectory();
    sharerA = buildSharer('enroll-a', seedA);
    sharerB = buildSharer('enroll-b', seedB);
    // register() prepares each keypair + publishes its signing key; the key
    // package reaches the directory via enroll:request in production, modelled
    // here with seed() so peers discover each other via listForNamespace.
    directory.seed('enroll-a', await sharerA.register());
    directory.seed('enroll-b', await sharerB.register());
  });

  tearDown(() async {
    sharerA.stopListening();
    sharerB.stopListening();
    await notificationBus.close();
  });

  group('sendEnvelope', () {
    test(
        'stores a raw-JSON, ttl\'d, unencrypted self key addressed to the '
        'recipient kpid through the app namespace', () async {
      sharerA.envelopeTtl = Duration(hours: 1);
      await sharerA
          .sendEnvelope(sharerB.myKeyPackage, 'myapp', {'hello': 'bob'});

      final envelopeKeys = remoteData.keys
          .where((k) => k.contains('.${sharerB.kpid}.__ssenv.myapp@alice'))
          .toList();
      expect(envelopeKeys, hasLength(1));
      // raw JSON, never whole-value base64: older readers' legacy decrypt
      // fallback must hit FormatException and return the value untouched
      expect(remoteData[envelopeKeys.single]!.startsWith('{'), isTrue);

      final captured = verify(() => sharerA.atClient.put(captureAny(), any(),
          putRequestOptions: captureAny(named: 'putRequestOptions'))).captured;
      AtKey? envKey;
      PutRequestOptions? envOpts;
      for (var i = 0; i < captured.length; i += 2) {
        final k = captured[i] as AtKey;
        if (k.toString().contains('.__ssenv.')) {
          envKey = k;
          envOpts = captured[i + 1] as PutRequestOptions;
        }
      }
      expect(envKey!.toString(), envelopeKeys.single);
      expect(envKey.metadata.ttl, Duration(hours: 1).inMilliseconds);
      expect(envOpts!.shouldEncrypt, isFalse);
    });

    test('the envelope key emits its exact layout, segment by segment',
        () async {
      // NOTE: frozen wire layout, hand-built and hand-parsed at both ends —
      // <msgId uuidV4>.<inReplyTo>.<recipientKpid>.__ssenv.<ns>@<sender>.
      // An inReplyTo of '0' means the envelope answers nothing.
      await sharerA
          .sendEnvelope(sharerB.myKeyPackage, 'myapp', {'hello': 'bob'});

      final key = remoteData.keys.singleWhere((k) => k.contains('.__ssenv.'));
      expect(
          key,
          matches(RegExp(
              '^[0-9a-f-]{36}\\.0\\.${sharerB.kpid}\\.__ssenv\\.myapp@alice\$')));

      remoteData.clear();
      await sharerA.sendEnvelope(
          sharerB.myKeyPackage, 'myapp', {'hello': 'bob'},
          inReplyTo: 'abcdef0123456789');
      expect(
          remoteData.keys.singleWhere((k) => k.contains('.__ssenv.')),
          matches(RegExp('^[0-9a-f-]{36}\\.abcdef0123456789\\.'
              '${sharerB.kpid}\\.__ssenv\\.myapp@alice\$')));
    });

    test('writes the envelope remote-first, so the wake-up cannot outrun it',
        () async {
      await sharerA
          .sendEnvelope(sharerB.myKeyPackage, 'myapp', {'hello': 'bob'});

      final envelopeKey = putOptions.keys
          .singleWhere((k) => k.contains('.${sharerB.kpid}.__ssenv.'));
      expect(putOptions[envelopeKey]!.useRemoteAtServer, isTrue,
          reason: 'the wake-up notify is a direct remote call, so a '
              'local-first envelope would still be waiting for a sync cycle '
              'when a sync-less recipient remote-sweeps — and the wake-up is '
              'one-shot. This fixture backs local and remote with one map, so '
              'the routing has to be asserted here or nothing sees it');
    });

    test('throws StateError when the recipient package has no supported key',
        () async {
      final futureOnly = KeyPackage(
        enrollmentId: 'enroll-x',
        createdAt: DateTime.now().toUtc(),
        keys: [
          PackageKey(use: 'enc', alg: 'x-wing-99', pub: 'ZnV0dXJlLXB1Yg=='),
        ],
      );
      await expectLater(sharerA.sendEnvelope(futureOnly, 'myapp', {'a': 1}),
          throwsA(isA<StateError>()));
    });

    /// The construction the sender actually emitted: the envelope's declared
    /// suite, and the `pqSeal` version byte that leads its wire form.
    ({String suite, int version}) sentConstruction(String kpid) {
      final key =
          remoteData.keys.singleWhere((k) => k.contains('.$kpid.__ssenv.'));
      final payload =
          (SignedEnvelope.fromJson(jsonDecode(remoteData[key]!) as Map).payload
                  as Map)
              .cast<String, dynamic>();
      return (
        suite: payload['suite'] as String,
        version: base64Decode(payload['sealed'] as String).first,
      );
    }

    test('negotiates RFC 9180 with a peer whose package says it opens it',
        () async {
      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'myapp', {'a': 1});

      final sent = sentConstruction(sharerB.kpid);
      expect(sent.suite, SecretSharingAlgos.xWingRfc9180);
      expect(sent.version, 0x02,
          reason: 'the suite and the version byte must agree — the recipient '
              'opens by the version and this client accepts by the suite');
    });

    test('refuses a peer that only opens the retired construction', () async {
      // NOTE: same X-Wing key as sharerB, so the only difference between this
      // peer and a supported one is what its `suites` field claims to open.
      final legacyPeer = KeyPackage.fromPayload({
        'v': 1,
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'keys': sharerB.myKeyPackage.keys.map((k) => k.toJson()).toList(),
        // A raw wire id: this build holds no constant for that construction.
        'suites': const ['x-wing-hpke-v1'],
      }, enrollmentId: sharerB.enrollmentId);
      expect(legacyPeer.suites, ['x-wing-hpke-v1'],
          reason: 'a suite this build does not know is still kept — the list '
              'is the holder\'s claim about itself, not ours');

      await expectLater(
          sharerA.sendEnvelope(legacyPeer, 'myapp', {'a': 1}),
          throwsA(isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(
                  contains('x-wing-hpke-v1'), contains('x-wing-rfc9180-v1')))),
          reason: 'no shared construction must refuse rather than seal '
              'something the peer cannot open — and the refusal must name '
              'both lists, or the operator cannot tell which side is narrow');
    });

    test('two ML-KEM-1024 clients exchange the no-hybrid construction',
        () async {
      TestSharer mlKemSharer(String enrollmentId, Uint8List seed) {
        final client = buildMockClient(enrollmentId);
        when(() => client.getPreferences()).thenReturn(AtClientPreference(
            keyEstablishmentAlgorithms: const [SecretSharingAlgos.mlKem1024]));
        final sharer = TestSharer(client)
          ..directory = directory
          ..requestAnswerJitter = Duration.zero;
        sharer.loadApkamKeys = () async => PersistedApkamKeys.single(
            encSeed: base64Encode(seed), keyAlgo: SecretSharingAlgos.mlKem1024);
        return sharer;
      }

      // ML-KEM seeds are the 64-byte d||z, not X-Wing's 32.
      final mlSeedA =
          Uint8List.fromList(List<int>.generate(64, (i) => 100 + i));
      final mlSeedB =
          Uint8List.fromList(List<int>.generate(64, (i) => 164 + i));
      final senderML = mlKemSharer('enroll-ml-a', mlSeedA);
      final recipientML = mlKemSharer('enroll-ml-b', mlSeedB);
      directory.seed('enroll-ml-a', await senderML.register());
      directory.seed('enroll-ml-b', await recipientML.register());

      expect(recipientML.encKeyAlgo, SecretSharingAlgos.mlKem1024);

      final received = <ReceivedEnvelope>[];
      final sub = recipientML.receivedEnvelopes.listen(received.add);
      addTearDown(sub.cancel);

      await senderML
          .sendEnvelope(recipientML.myKeyPackage, 'myapp', {'hello': 'pq'});

      final sent = sentConstruction(recipientML.kpid);
      expect(sent.suite, SecretSharingAlgos.mlKem1024Rfc9180);
      expect(sent.version, 0x03);

      expect(await recipientML.sweepOnce(), 1);
      expect(received.single.payload, {'hello': 'pq'});
    });

    test('refuses rather than guessing when nothing is mutually supported',
        () async {
      final noOverlap = KeyPackage(
        enrollmentId: 'enroll-x',
        createdAt: DateTime.now().toUtc(),
        keys: sharerB.myKeyPackage.keys,
        suites: const ['x-wing-hpke-v99'],
      );
      await expectLater(sharerA.sendEnvelope(noOverlap, 'myapp', {'a': 1}),
          throwsA(isA<StateError>()));
    });
  });

  /// FROZEN FOREVER: the domain-separation binding this substrate seals under.
  ///
  /// Read from real [PairwiseSecretSharing.sendEnvelope] output rather than
  /// compared against the constant: a symmetric seal-and-open stays green
  /// under any shared `info`, the wrong one included.
  group('FROZEN FOREVER: the pairwise seal binding, read from real output', () {
    /// The exact bytes each substrate binds, as raw literals: reading the
    /// constants would follow one of them being changed into the other.
    /// The pairwise binding names the sender's enrollment and keypair, the
    /// recipient keypair and the namespace, in that order, after the label,
    /// each as a two-byte big-endian length and then its UTF-8.
    Uint8List pairwiseInfo({String ns = 'myapp', String? fromKpid}) =>
        Uint8List.fromList([
          for (final component in [
            'at_client/secret_sharing/v2',
            'enroll-a',
            fromKpid ?? sharerA.kpid,
            sharerB.kpid,
            ns,
          ]) ...[
            utf8.encode(component).length >> 8,
            utf8.encode(component).length & 0xff,
            ...utf8.encode(component),
          ],
        ]);
    final nskeyInfo = Uint8List.fromList(utf8.encode('at/nskey:@alice:myapp'));

    /// The `sealed` bytes off the envelope A actually wrote to B.
    Uint8List sentSealed(String kpid) {
      final key =
          remoteData.keys.singleWhere((k) => k.contains('.$kpid.__ssenv.'));
      final payload =
          (SignedEnvelope.fromJson(jsonDecode(remoteData[key]!) as Map).payload
                  as Map)
              .cast<String, dynamic>();
      return base64Decode(payload['sealed'] as String);
    }

    test('the two substrates bind different bytes', () {
      expect(pairwiseInfo(), isNot(nskeyInfo));
    });

    test('a real envelope opens under this substrate\'s info and not the other',
        () async {
      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'myapp', {'hello': 'b'});
      final sealed = sentSealed(sharerB.kpid);

      expect(sealed.first, 0x02);

      final kem = XWingPureDartAlgo.instance;
      final recipient = await kem.keyPairFromSeed(seedB);

      // NOTE: positive control — without a green open here the refusal below
      // is equally explained by a wrong key, KEM or version.
      final opened =
          await pqOpen(kem, recipient.secretKey, sealed, info: pairwiseInfo());
      expect(jsonDecode(utf8.decode(opened))['hello'], 'b');

      for (final other in [
        pairwiseInfo(ns: 'otherapp'),
        pairwiseInfo(fromKpid: sharerB.kpid),
      ]) {
        await expectLater(pqOpen(kem, recipient.secretKey, sealed, info: other),
            throwsA(isA<PqOpenException>()),
            reason: 'the binding names the namespace and the sender, so a '
                'sealed body opens only in the envelope it was sealed for: '
                '${utf8.decode(other)}');
      }

      await expectLater(
          pqOpen(kem, recipient.secretKey, sealed, info: nskeyInfo),
          throwsA(isA<PqOpenException>()),
          reason: 'the cross-substrate replay control: an envelope sealed by '
              'this substrate must not open under the at/nskey binding, or an '
              'envelope from one could be replayed into the other');
    });
  });

  group('an envelope opens only where its sender sealed it', () {
    /// The key A's envelope to B was written under.
    String sentKey() => remoteData.keys
        .singleWhere((k) => k.contains('.${sharerB.kpid}.__ssenv.'));

    test(
        "Every envelope at_client signs names its signer's Atsign: a secret "
        'envelope through AtClientSecretSharing', () async {
      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'myapp', {'n': 1});

      final envelope =
          SignedEnvelope.fromJson(jsonDecode(remoteData[sentKey()]!) as Map);
      expect(envelope.signatures.map((s) => s.iss).toSet(), {atSign});
      expect(envelope.signerAtSign, atSign);
    });

    test(
        'found under a namespace other than the one it was sent through, it is '
        'skipped and retained', () async {
      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'myapp', {'n': 1});
      final original = sentKey();
      final moved =
          original.replaceFirst('.__ssenv.myapp@', '.__ssenv.otherapp@');
      remoteData[moved] = remoteData.remove(original)!;

      expect(await sharerB.sweepOnce(), 0,
          reason: 'the namespace the envelope sits in is not the one A signed');
      expect(remoteData.containsKey(moved), isTrue);

      // NOTE: positive control — the same bytes back where A put them open, so
      // the refusal above is about the move and nothing else.
      remoteData[original] = remoteData.remove(moved)!;
      expect(await sharerB.sweepOnce(), 1);
    });

    test('its sealed body opens only inside the envelope its sender signed',
        () async {
      final sharerC = buildSharer('enroll-c', seedC);
      directory.seed('enroll-c', await sharerC.register());
      addTearDown(sharerC.stopListening);

      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'myapp', {'n': 1});
      final fromA = SecretEnvelope.fromJson(SignedEnvelope.fromJson(
              jsonDecode(remoteData.remove(sentKey())!) as Map)
          .payload);
      final lifted = SecretEnvelope(
        fromKpid: sharerC.kpid,
        fromEnrollmentId: 'enroll-c',
        toKpid: fromA.toKpid,
        appNamespace: fromA.appNamespace,
        suite: fromA.suite,
        kid: fromA.kid,
        sealed: fromA.sealed,
      );
      remoteData['lifted.0.${sharerB.kpid}.__ssenv.myapp@alice'] =
          await sharerC.wrapAndSignAndJsonEncode(lifted.toJson(),
              type: EnvelopeType.secretEnvelope);

      expect(await sharerB.sweepOnce(), 0,
          reason: 'C signed it, but A sealed the body for an envelope from A');

      // NOTE: positive control — an envelope C seals itself is delivered, so
      // C's signature and key package are not what refused the lifted one.
      await sharerC.sendEnvelope(sharerB.myKeyPackage, 'myapp', {'n': 2});
      final received = <ReceivedEnvelope>[];
      final sub = sharerB.receivedEnvelopes.listen(received.add);
      expect(await sharerB.sweepOnce(), 1);
      await Future.delayed(Duration.zero);
      await sub.cancel();
      expect(received.single.fromEnrollmentId, 'enroll-c');
      expect(received.single.payload, {'n': 2});
    });

    test('a namespace sent in mixed case is delivered, under lower case',
        () async {
      // NOTE: AtKey lowercases a namespace, so the key name is always lower
      // case; the signed namespace has to agree with it or nothing opens.
      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'MyApp', {'n': 1});
      final received = <ReceivedEnvelope>[];
      final sub = sharerB.receivedEnvelopes.listen(received.add);
      expect(await sharerB.sweepOnce(), 1);
      await Future.delayed(Duration.zero);
      await sub.cancel();
      expect(received.single.appNamespace, 'myapp');
    });

    test('an empty namespace is refused before anything is written', () async {
      await expectLater(
          sharerA.sendEnvelope(sharerB.myKeyPackage, '', {'n': 1}),
          throwsA(isA<ArgumentError>()));
      expect(remoteData.keys.where((k) => k.contains('__ssenv')), isEmpty);
    });

    test(
        'sent through a namespace no atKey can carry, it is skipped and '
        'retained', () async {
      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'my-app', {'n': 1});
      final sent = sentKey();

      expect(await sharerB.sweepOnce(), 0,
          reason: 'a namespace whose last part holds a hyphen is not one an '
              'atKey can carry');
      expect(remoteData.containsKey(sent), isTrue);

      // NOTE: positive control — the same send through a namespace an atKey
      // can carry is delivered, so the refusal above is about the namespace.
      remoteData.remove(sent);
      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'my_app', {'n': 1});
      expect(await sharerB.sweepOnce(), 1);
    });

    test(
        'sent through a namespace holding an escape, a U+202E and a long tail, '
        'the warning shows it escaped and cut short', () async {
      await sharerA.sendEnvelope(sharerB.myKeyPackage,
          'my-app\u001b\u202e\u009b${'x' * 3000}', {'n': 1});
      final sent = sentKey();
      logs.records.clear();

      expect(await sharerB.sweepOnce(), 0);

      final quoted = [
        for (final warning in logs.at('WARNING'))
          if (warning.contains(sent.split('.__ssenv.').first) &&
              warning.contains(', which is not a namespace'))
            warning
                .split(' names ')
                .last
                .split(', which is not a namespace')
                .first
      ];
      expect(quoted, hasLength(1), reason: 'the premise: it is refused');
      expect(
          quoted.single.runes
              .where((r) => r == 0x1b || r == 0x202e || r == 0x9b),
          isEmpty,
          reason: quoted.single);
      expect(quoted.single.length, lessThan(200));
    });

    test('a version 1 envelope is refused at parse', () async {
      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'myapp', {'n': 1});
      final json = Map<String, Object?>.from(
          SignedEnvelope.fromJson(jsonDecode(remoteData[sentKey()]!) as Map)
              .payload as Map);

      // NOTE: positive control — the envelope as written parses.
      expect(SecretEnvelope.fromJson(json).appNamespace, 'myapp');
      expect(() => SecretEnvelope.fromJson({...json, 'v': 1}),
          throwsFormatException,
          reason: 'only version 2 is read');
    });
  });

  /// A third client of the atSign, enrolled for the same namespace.
  Future<TestSharer> enrolledSharerC() async {
    final sharerC = buildSharer('enroll-c', seedC);
    directory.seed('enroll-c', await sharerC.register());
    addTearDown(sharerC.stopListening);
    return sharerC;
  }

  group("Given an envelope C seals and signs whose body names A's enrollment",
      () {
    test('when B sweeps, then it is refused, by name', () async {
      final sharerC = await enrolledSharerC();
      final toB = sharerB.myKeyPackage.bestKeyFor(SecretSharingAlgos.keyAlgos)!;
      final sealed = await pqSeal(XWingPureDartAlgo.instance,
          base64Decode(toB.pub), Uint8List.fromList(utf8.encode('{"n":1}')),
          info: PairwiseSecretSharing.sealInfoFor(
              fromEnrollmentId: 'enroll-a',
              fromKpid: sharerA.kpid,
              toKpid: toB.kid,
              appNamespace: 'myapp'),
          version: 0x02);
      final claimingA = SecretEnvelope(
        fromKpid: sharerA.kpid,
        fromEnrollmentId: 'enroll-a',
        toKpid: toB.kid,
        appNamespace: 'myapp',
        suite: SecretSharingAlgos.xWingRfc9180,
        kid: toB.kid,
        sealed: base64Encode(sealed),
      );
      final keyName = 'claims-a.0.${toB.kid}.__ssenv.myapp@alice';
      remoteData[keyName] = await sharerC.wrapAndSignAndJsonEncode(
          claimingA.toJson(),
          type: EnvelopeType.secretEnvelope);

      expect(await sharerB.sweepOnce(), 0,
          reason: 'C signed it, and its body names enroll-a as the sender');
      expect(
          warningsAbout(keyName),
          [
            contains('signer enrollment enroll-c does not match claimed sender '
                'enrollment "enroll-a"')
          ],
          reason: 'C sealed the body under the binding that names A, so only '
              'the check of signer against sender refuses it');
      expect(remoteData.containsKey(keyName), isTrue);
    });

    test(
        'when its kpid, its claimed sender or the namespace it sits in holds an '
        'escape, a U+202E and a long tail, then each warning shows the value '
        'escaped and cut short', () async {
      final sharerC = await enrolledSharerC();
      final toB = sharerB.myKeyPackage.bestKeyFor(SecretSharingAlgos.keyAlgos)!;
      final tail = '\u001b\u202e\u009b${'x' * 3000}';
      Future<void> place(String keyName,
          {String? toKpid, String fromEnrollmentId = 'enroll-c'}) async {
        remoteData[keyName] = await sharerC.wrapAndSignAndJsonEncode(
            SecretEnvelope(
              fromKpid: sharerC.kpid,
              fromEnrollmentId: fromEnrollmentId,
              toKpid: toKpid ?? toB.kid,
              appNamespace: 'myapp',
              suite: SecretSharingAlgos.xWingRfc9180,
              kid: toB.kid,
              sealed: base64Encode(Uint8List(64)),
            ).toJson(),
            type: EnvelopeType.secretEnvelope);
      }

      await place('kpid.0.${toB.kid}.__ssenv.myapp@alice', toKpid: tail);
      await place('sender.0.${toB.kid}.__ssenv.myapp@alice',
          fromEnrollmentId: tail);
      await place('space.0.${toB.kid}.__ssenv.my_app$tail@alice');
      logs.records.clear();

      expect(await sharerB.sweepOnce(), 0);

      final quoted = {
        for (final (prefix, before, after) in [
          ('kpid.0.', ' is addressed to ', ', not to any key'),
          ('sender.0.', 'claimed sender enrollment ', '; skipping'),
          ('space.0.', ' sits in ', ' but its sender'),
        ])
          prefix: [
            for (final warning in logs.at('WARNING'))
              if (warning.contains(prefix) && warning.contains(before))
                warning.split(before).last.split(after).first
          ]
      };
      for (final MapEntry(key: prefix, value: shown) in quoted.entries) {
        expect(shown, hasLength(1), reason: 'the premise: $prefix is refused');
        expect(shown.single.length, lessThan(200), reason: prefix);
      }
    });
  });

  group("Given A's sealed body re-signed by C with A's kpid kept", () {
    test('when B sweeps, then it is refused', () async {
      final sharerC = await enrolledSharerC();
      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'myapp', {'n': 1});
      final sentByA = remoteData.keys
          .singleWhere((k) => k.contains('.${sharerB.kpid}.__ssenv.'));
      final signedByA = remoteData.remove(sentByA)!;
      final fromA = SecretEnvelope.fromJson(
          SignedEnvelope.fromJson(jsonDecode(signedByA) as Map).payload);
      final reSigned = SecretEnvelope(
        fromKpid: fromA.fromKpid,
        fromEnrollmentId: 'enroll-c',
        toKpid: fromA.toKpid,
        appNamespace: fromA.appNamespace,
        suite: fromA.suite,
        kid: fromA.kid,
        sealed: fromA.sealed,
      );
      final keyName = 're-signed.0.${sharerB.kpid}.__ssenv.myapp@alice';
      remoteData[keyName] = await sharerC.wrapAndSignAndJsonEncode(
          reSigned.toJson(),
          type: EnvelopeType.secretEnvelope);

      expect(await sharerB.sweepOnce(), 0,
          reason: 'A sealed the body for an envelope from enroll-a, and this '
              'one names enroll-c');
      expect(warningsAbout(keyName), [contains('failed to open')]);
      expect(remoteData.containsKey(keyName), isTrue);

      // NOTE: positive control — the same body in the envelope A signed opens,
      // so the refusal above is about the sending enrollment it names.
      remoteData.remove(keyName);
      remoteData[sentByA] = signedByA;
      expect(await sharerB.sweepOnce(), 1);
    });
  });

  group(
      'Given an envelope signed by A with a seal-info component longer than '
      '65535 bytes', () {
    test(
        'when B sweeps, then the envelope is refused with a warning naming it, '
        'and the sweep goes on to the next envelope', () async {
      final oversized = SecretEnvelope(
        fromKpid: 'k' * 0x10000,
        fromEnrollmentId: 'enroll-a',
        toKpid: sharerB.kpid,
        appNamespace: 'myapp',
        suite: SecretSharingAlgos.xWingRfc9180,
        kid: sharerB.kpid,
        sealed: 'xx',
      );
      final keyName = 'oversized.0.${sharerB.kpid}.__ssenv.myapp@alice';
      remoteData[keyName] = await sharerA.wrapAndSignAndJsonEncode(
          oversized.toJson(),
          type: EnvelopeType.secretEnvelope);
      await sharerA
          .sendEnvelope(sharerB.myKeyPackage, 'myapp', {'n': 'behind it'});
      expect(
          remoteData.keys.where((k) => k.contains('.__ssenv.')).first, keyName,
          reason:
              'the premise: the sweep reaches the oversized envelope first');

      final received = <ReceivedEnvelope>[];
      final sub = sharerB.receivedEnvelopes.listen(received.add);
      expect(await sharerB.sweepOnce(), 1);
      await Future.delayed(Duration.zero);
      await sub.cancel();

      expect(received.single.payload, {'n': 'behind it'},
          reason: 'the sweep goes on to the next envelope');
      expect(
          warningsAbout(keyName),
          [
            allOf(contains('too long to bind into its seal'),
                endsWith('skipping'))
          ],
          reason: 'a component no seal can bind is a refusal of this envelope, '
              'not a failure to process it');
      expect(remoteData.containsKey(keyName), isTrue);
    });
  });

  group(
      'Given a secret payload from another enrollment whose name, value or '
      'createdAt is missing or not a string, or whose createdAt is not a date',
      () {
    // NOTE: a group's setUpAll runs before the outer setUp, so the sharers'
    // loggers are built at this level.
    setUpAll(() => logs.installOn(level: 'finest'));
    tearDownAll(logs.installOn);

    test(
        'when it is handled, then it is discarded, a warning names the sending '
        'enrollment and the field at fault, and no log record or exception '
        'message holds any of the payload\'s text', () async {
      const value = 'distinctive-plaintext-2a8f';
      final payload = <String, dynamic>{
        'kind': PairwiseSecretSharing.secretPayloadKind,
        'name': 'token',
        'value': value,
        'createdAt': DateTime.utc(2026, 6, 11).toIso8601String(),
        // Still in the payload when `value` itself is the field removed.
        'note': value,
      };

      final shapes = <(Map<String, dynamic>, String)>[
        for (final field in ['name', 'value', 'createdAt']) ...[
          ({...payload}..remove(field), "'$field' is missing or not a string"),
          (
            {
              ...payload,
              field: [value]
            },
            "'$field' is missing or not a string"
          ),
        ],
        (
          {...payload, 'createdAt': '$value\nnot a date'},
          "'createdAt' is not a date"
        ),
      ];
      for (final (malformed, fault) in shapes) {
        logs.records.clear();
        await sharerA.sendEnvelope(sharerB.myKeyPackage, 'myapp', malformed);

        expect(await sharerB.sweepOnce(), 1,
            reason: 'the premise: the payload reached its handler');

        expect(sharerB.secretStore.listSecrets(), isEmpty);
        expect(
            logs.at('WARNING').where(
                (m) => m.contains('Discarding malformed secret payload')),
            [
              allOf(
                  contains(sharerA.kpid), contains('enroll-a'), contains(fault))
            ]);
        expect(logs.records.where((r) => r.message.contains(value)), isEmpty);
      }
    });
  });

  group('sweepOnce', () {
    test(
        'A to B round trip: B receives, envelope is deleted, second sweep '
        'is empty', () async {
      await sharerA.sendEnvelope(
          sharerB.myKeyPackage, 'myapp', {'token': 'abc123', 'n': 7});

      final received = <ReceivedEnvelope>[];
      final sub = sharerB.receivedEnvelopes.listen(received.add);

      expect(await sharerB.sweepOnce(), 1);
      await Future.delayed(Duration.zero); // let the stream deliver
      expect(received, hasLength(1));
      expect(received.single.fromKpid, sharerA.kpid);
      expect(received.single.fromEnrollmentId, 'enroll-a');
      expect(received.single.appNamespace, 'myapp');
      expect(received.single.payload, {'token': 'abc123', 'n': 7});

      // consumed envelope was deleted
      expect(remoteData.keys.where((k) => k.contains('.__ssenv.')), isEmpty);
      expect(await sharerB.sweepOnce(), 0);
      await sub.cancel();
    });

    /// Makes [sharer]'s deletes refuse, as the atServer refuses a delete
    /// its enrollment may not make, recording each one asked for.
    List<String> refuseDeletes(TestSharer sharer) {
      final asked = <String>[];
      final client = sharer.atClient as MockAtClient;
      Never refuse(Invocation inv) {
        asked.add('${inv.positionalArguments[0]}');
        throw AtException('Enrollment enroll-b is not authorized for delete '
            'operation on the key');
      }

      when(() => client.delete(any(),
              deleteRequestOptions: any(named: 'deleteRequestOptions')))
          .thenAnswer(refuse);
      when(() => client.delete(any())).thenAnswer(refuse);
      return asked;
    }

    for (final grants in const [
      {'myapp': 'r'},
      {'*': 'r'},
      {'*': 'rw', 'myapp': 'r'},
    ]) {
      test(
          'an enrollment granted read-only access to the namespace keeps the '
          'envelope it consumed, and logs no warning: $grants', () async {
        stubApproverKeys(sharerB.atClient, grants: grants);
        final deletes = refuseDeletes(sharerB);
        await sharerA.sendEnvelope(sharerB.myKeyPackage, 'myapp', {'n': 1});
        final received = <ReceivedEnvelope>[];
        final sub = sharerB.receivedEnvelopes.listen(received.add);

        expect(await sharerB.sweepOnce(fromRemote: true), 1);
        await Future.delayed(Duration.zero);

        expect(received, hasLength(1), reason: 'the envelope was consumed');
        expect(deletes, isEmpty);
        expect(remoteData.keys.where((k) => k.contains('.__ssenv.')),
            hasLength(1));
        expect(logs.at('WARNING').where((m) => m.contains('consumed envelope')),
            isEmpty);
        await sub.cancel();
      });
    }

    test(
        'an enrollment granted read-write access to the namespace deletes the '
        'envelope it consumed', () async {
      stubApproverKeys(sharerB.atClient, grants: const {'myapp': 'rw'});
      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'myapp', {'n': 1});

      expect(await sharerB.sweepOnce(fromRemote: true), 1);

      expect(remoteData.keys.where((k) => k.contains('.__ssenv.')), isEmpty);
    });

    test(
        'an enrollment whose grants cannot be read tries the delete of the '
        'envelope it consumed', () async {
      final local = stubApproverKeys(sharerB.atClient);
      when(() => local.getEnrollmentDetails())
          .thenThrow(AtKeyNotFoundException('no enrollment record'));
      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'myapp', {'n': 1});

      expect(await sharerB.sweepOnce(fromRemote: true), 1);

      expect(remoteData.keys.where((k) => k.contains('.__ssenv.')), isEmpty);
    });

    test('a received secret is filed before its envelope is deleted', () async {
      await sharerA.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));
      await sharerA.shareAllSecretsWith(sharerB.myKeyPackage);
      final envelopesWhenFiled = <int>[];
      sharerB.fileReceivedSecret = (secret) async => envelopesWhenFiled
          .add(remoteData.keys.where((k) => k.contains('.__ssenv.')).length);

      expect(await sharerB.sweepOnce(), 1);

      expect(envelopesWhenFiled, [1],
          reason: 'filed while the envelope still exists, so it is never the '
              'only copy of the secret that is lost');
      expect(remoteData.keys.where((k) => k.contains('.__ssenv.')), isEmpty);
    });

    test(
        'a sweep that meets an envelope another sweep is filing returns only '
        'once it is filed', () async {
      await sharerA.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));
      await sharerA.shareAllSecretsWith(sharerB.myKeyPackage);
      final filing = Completer<void>();
      final filed = <String>[];
      sharerB.fileReceivedSecret = (secret) async {
        await filing.future;
        filed.add(secret.value);
      };

      final first = sharerB.sweepOnce();
      await pumpEventQueue();
      var secondReturned = false;
      final second = sharerB.sweepOnce().then((n) {
        secondReturned = true;
        return n;
      });
      await pumpEventQueue();
      expect(secondReturned, isFalse,
          reason: 'the first sweep holds the envelope and has not filed it, '
              'so a caller reading what the second filed would find nothing');

      filing.complete();
      expect(await first, 1);
      expect(await second, 0,
          reason: 'the second waited rather than handling it again');
      expect(filed, ['v1']);
    });

    test('a secret that cannot be filed keeps its envelope', () async {
      await sharerA.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));
      await sharerA.shareAllSecretsWith(sharerB.myKeyPackage);
      sharerB.fileReceivedSecret =
          (secret) async => throw Exception('the keyfile is not writable');

      expect(await sharerB.sweepOnce(), 0);

      expect(
          remoteData.keys.where((k) => k.contains('.__ssenv.')), hasLength(1),
          reason: 'deleting it would leave the secret only in memory, gone at '
              'the next stop');
    });

    test('a secret that cannot be filed still reaches whoever waits for it',
        () async {
      await sharerA.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));
      await sharerA.shareAllSecretsWith(sharerB.myKeyPackage);
      final received = <ReceivedSecret>[];
      final sub = sharerB.receivedSecrets.listen(received.add);
      sharerB.fileReceivedSecret =
          (secret) async => throw Exception('the keyfile is not writable');

      expect(await sharerB.sweepOnce(), 0);
      await Future.delayed(Duration.zero); // let the stream deliver

      expect(received.map((r) => r.secret.value), ['v1'],
          reason: 'the store holds it by now, so a waiter is owed it whether '
              'the filing worked or not - it hangs out its timeout otherwise');
      await sub.cancel();
    });

    test('the retry a kept envelope buys reaches the filing', () async {
      await sharerA.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));
      await sharerA.shareAllSecretsWith(sharerB.myKeyPackage);
      sharerB.fileReceivedSecret =
          (secret) async => throw Exception('the keyfile is not writable');
      expect(await sharerB.sweepOnce(), 0);

      // The next start: a fresh client, the envelope still there, and a store
      // that kept what the attempt that failed had already committed to it.
      final restarted = buildSharer('enroll-b', seedB);
      await restarted.register();
      await restarted.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));
      final filed = <String>[];
      restarted.fileReceivedSecret = (secret) async => filed.add(secret.value);

      expect(await restarted.sweepOnce(), 1);

      expect(filed, ['v1'],
          reason: 'the envelope is kept for a retry, so the retry has to get '
              'past the store already holding what it carries');
      expect(remoteData.keys.where((k) => k.contains('.__ssenv.')), isEmpty,
          reason: 'and the envelope goes once the filing has worked');
    });

    /// Catalogue: features/at_client/pq_conveyed_key_kept.feature
    group('filing a conveyed key through the filers', () {
      const rootRecordKey = 'public:pq_signing_root$atSign';

      Iterable<String> envelopes() =>
          remoteData.keys.where((k) => k.contains('.__ssenv.'));

      Future<NskeyPrivateFiling> nskeyFiling(WrittenAtKeysIo io) async {
        await io.write(atSign, AtKeys());
        return NskeyPrivateFiling(keysIo: io, atSign: atSign);
      }

      Future<Secret> conveyNskey(({String kid, Uint8List seed}) generation,
          {Uint8List? value}) async {
        final secret = Secret(
            namespace: 'myapp',
            name: '${NskeyPrivateFiling.secretNamePrefix}${generation.kid}',
            value: base64Encode(value ?? generation.seed));
        await sharerA.shareSecretWith(sharerB.myKeyPackage, secret,
            inReplyTo: EnvelopeAddressing.unsolicited);
        return secret;
      }

      Future<Uint8List> conveyRoot() async {
        final root = await MlDsa65PureDartAlgo().generateKeyPair();
        remoteData[rootRecordKey] = jsonEncode(apskAdvertisement(keys: [
          ApskSigningKey.forPublicKey(
              alg: PqSigningRoot.rootKeyAlgo,
              pub: base64Encode(root.publicKey),
              status: KeyEntryStatus.active)
        ]));
        await sharerA.shareSecretWith(
            sharerB.myKeyPackage,
            Secret(
                namespace: 'myapp',
                name: PqSigningRoot.secretName,
                value: base64Encode(root.secretKey)),
            inReplyTo: EnvelopeAddressing.unsolicited);
        return root.secretKey;
      }

      test('A conveyed namespace key the key store cannot save is kept',
          () async {
        final io = UnsavableAtKeysIo();
        final filing = await nskeyFiling(io);
        sharerB.fileReceivedSecret = filing.fileArrived;
        await conveyNskey(await nskeyGeneration());

        expect(await sharerB.sweepOnce(), 0);

        expect(io.updates, 1,
            reason: 'the premise: the filing tried to save the key');
        expect(envelopes(), hasLength(1),
            reason: 'the envelope is the only copy of the key outside memory');
        expect(
            warningsAbout('.__ssenv.'),
            contains(allOf(contains('kept for a retry at the next start'),
                contains('the key store could not save the nskey private'))));

        Iterable<String> unsaved() => logs
            .at('SEVERE')
            .where((m) => m.contains('Cannot file the nskey private'));
        expect(unsaved(), isEmpty,
            reason: 'the sweep warns that the envelope is kept, with the '
                'cause; the hook does not also log the failed save');

        await filing.filePending(sharerB.secretStore.listSecrets());
        expect(io.updates, 2,
            reason: 'the premise: the start\'s second filing tried the save');
        expect(unsaved(), hasLength(1),
            reason: 'the failed save is severe once, from the filing that '
                'returns false');
      });

      test('A conveyed signing root the key store cannot save is kept',
          () async {
        final io = UnsavableAtKeysIo();
        await io.write(atSign, AtKeys());
        final root = PqSigningRoot(sharerB.atClient, keysIo: io);
        sharerB.fileReceivedSecret =
            (secret) => root.fileArrived(atSign, secret);
        await conveyRoot();

        expect(await sharerB.sweepOnce(), 0);

        expect(io.updates, 1,
            reason: 'the premise: the root corresponded and the filing tried '
                'to save it');
        expect(envelopes(), hasLength(1));
        expect(
            warningsAbout('.__ssenv.'),
            contains(allOf(contains('kept for a retry at the next start'),
                contains('the key store could not save the signing root'))));

        Iterable<String> unsaved() => logs
            .at('SEVERE')
            .where((m) => m.contains('Cannot store the signing root private'));
        expect(unsaved(), isEmpty,
            reason: 'the sweep warns that the envelope is kept, with the '
                'cause; the hook does not also log the failed save');

        await root.filePendingPrivate(
            atSign, sharerB.secretStore.listSecrets());
        expect(io.updates, 2,
            reason: 'the premise: the start\'s second filing tried the save');
        expect(unsaved(), hasLength(1),
            reason: 'the failed save is severe once, from the filing that '
                'returns false');
      });

      test('The next start files a kept key without asking another enrollment',
          () async {
        final generation = await nskeyGeneration();
        final failing = UnsavableAtKeysIo();
        sharerB.fileReceivedSecret = (await nskeyFiling(failing)).fileArrived;
        await conveyNskey(generation);
        expect(await sharerB.sweepOnce(), 0);
        expect(envelopes(), hasLength(1), reason: 'the premise: it was kept');

        sharerA.stopListening();
        final restarted = buildSharer('enroll-b', seedB);
        await restarted.register();
        final filing = await nskeyFiling(InMemoryAtKeysIo());
        restarted.fileReceivedSecret = filing.fileArrived;

        expect(await restarted.sweepOnce(), 1);

        expect(await filing.read('myapp', generation.kid), isNotNull,
            reason: 'the key came from the kept envelope');
        expect(envelopes(), isEmpty,
            reason: 'the kept envelope goes once the key is filed');
      });

      test('A conveyed key the client refuses is not kept', () async {
        final io = InMemoryAtKeysIo();
        final filing = await nskeyFiling(io);
        sharerB.fileReceivedSecret = filing.fileArrived;
        final named = await nskeyGeneration();
        final other = await nskeyGeneration();
        await conveyNskey(named, value: other.seed);

        expect(await sharerB.sweepOnce(), 1);

        expect(await filing.read('myapp', named.kid), isNull);
        expect(
            (await io.read(atSign)).atSignKeys.where((m) =>
                m.role == CryptographicMaterialRole.privateDecapsulation),
            isEmpty);
        expect(envelopes(), isEmpty,
            reason: 'a refusal is final, so keeping the envelope would only '
                'refuse it again at every start');
      });

      test(
          'Given a key store whose save stops, when the client sweeps a '
          'conveyed namespace key, then the envelope is kept and the sweep '
          'goes on', () async {
        final io = UnsavableAtKeysIo(
            failure: () => StoppedException('the key store has stopped'));
        final filing = await nskeyFiling(io);
        sharerB.fileReceivedSecret = filing.fileArrived;
        await conveyNskey(await nskeyGeneration());

        expect(await sharerB.sweepOnce(), 0);

        expect(io.updates, 1, reason: 'the premise: the save was tried');
        expect(envelopes(), hasLength(1));
      });

      test(
          'Given conveyed values that are not base64, when the client sweeps '
          'them, then each is refused, its envelope goes, and no log line '
          'carries the value', () async {
        logs.installOn(level: 'finest');
        addTearDown(logs.installOn);
        final filing = await nskeyFiling(InMemoryAtKeysIo());
        final root =
            PqSigningRoot(sharerB.atClient, keysIo: InMemoryAtKeysIo());
        sharerB.fileReceivedSecret = (secret) async {
          await filing.fileArrived(secret);
          await root.fileArrived(atSign, secret);
        };
        final nskeyValue = '${base64Encode(List<int>.generate(32, (i) => i))}!';
        final rootValue =
            '${base64Encode(List<int>.generate(4032, (i) => i % 251))}!';
        Iterable<String> slices(String value) sync* {
          for (var i = 0; i + 12 <= value.length - 1; i++) {
            yield value.substring(i, i + 12);
          }
        }

        final valueSlices = {...slices(nskeyValue), ...slices(rootValue)};
        await sharerA.shareSecretWith(
            sharerB.myKeyPackage,
            Secret(
                namespace: 'myapp',
                name: '${NskeyPrivateFiling.secretNamePrefix}0123456789abcdef',
                value: nskeyValue),
            inReplyTo: EnvelopeAddressing.unsolicited);
        await sharerA.shareSecretWith(
            sharerB.myKeyPackage,
            Secret(
                namespace: 'myapp',
                name: PqSigningRoot.secretName,
                value: rootValue),
            inReplyTo: EnvelopeAddressing.unsolicited);

        expect(await sharerB.sweepOnce(), 2);

        expect(envelopes(), isEmpty);
        expect(logs.records.where((r) => r.message.contains('not base64')),
            hasLength(2),
            reason: 'the premise: both refusals were logged');
        expect(
            logs.records
                .where((r) => valueSlices.any((v) => r.message.contains(v))),
            isEmpty,
            reason: 'a conveyed value is key material, and a log line is not '
                'a place for it');
      });

      test(
          'Given a published root, when an envelope conveys a key that does '
          'not correspond to it, then the root filer refuses it and the '
          'envelope goes', () async {
        final io = InMemoryAtKeysIo();
        await io.write(atSign, AtKeys());
        final root = PqSigningRoot(sharerB.atClient, keysIo: io);
        sharerB.fileReceivedSecret =
            (secret) => root.fileArrived(atSign, secret);
        await conveyRoot();
        final other = await MlDsa65PureDartAlgo().generateKeyPair();
        remoteData[rootRecordKey] = jsonEncode(apskAdvertisement(keys: [
          ApskSigningKey.forPublicKey(
              alg: PqSigningRoot.rootKeyAlgo,
              pub: base64Encode(other.publicKey),
              status: KeyEntryStatus.active)
        ]));

        expect(await sharerB.sweepOnce(), 1);

        expect(await root.privateHalf(atSign), isNull);
        expect(envelopes(), isEmpty,
            reason: 'a refusal is final, so keeping the envelope would only '
                'refuse it again at every start');
      });

      test(
          'A conveyed signing root is kept when the published root cannot be '
          'read', () async {
        final io = InMemoryAtKeysIo();
        await io.write(atSign, AtKeys());
        final root = PqSigningRoot(sharerB.atClient, keysIo: io);
        sharerB.fileReceivedSecret =
            (secret) => root.fileArrived(atSign, secret);
        await conveyRoot();
        final client = sharerB.atClient as MockAtClient;
        when(() => client.get(any(),
                getRequestOptions: any(named: 'getRequestOptions')))
            .thenAnswer((inv) async {
          final keyString = inv.positionalArguments[0].toString();
          if (keyString == rootRecordKey) {
            throw AtLookUpException('AT0011', 'connection reset');
          }
          final value = remoteData[keyString];
          if (value == null) {
            throw AtKeyNotFoundException('$keyString not found');
          }
          return AtValue()..value = value;
        });

        expect(await sharerB.sweepOnce(), 0);

        expect(await root.privateHalf(atSign), isNull);
        expect(envelopes(), hasLength(1));
        expect(
            warningsAbout('.__ssenv.'),
            contains(allOf(contains('kept for a retry at the next start'),
                contains('could not read the published signing root'))));
      });
    });

    test('a stale copy of a secret we hold is not filed', () async {
      await sharerB.secretStore.putSecret(
          Secret(namespace: 'myapp', name: 'token', value: 'new', version: 2));
      await sharerA.secretStore.putSecret(
          Secret(namespace: 'myapp', name: 'token', value: 'old', version: 1));
      await sharerA.shareAllSecretsWith(sharerB.myKeyPackage);
      final filed = <String>[];
      sharerB.fileReceivedSecret = (secret) async => filed.add(secret.value);

      expect(await sharerB.sweepOnce(), 1);

      expect(filed, isEmpty,
          reason: 'filing an older secret would put stale key material in the '
              'keyfile, and the store has already refused it');
      expect(sharerB.secretStore.getSecret('myapp', 'token')!.value, 'new');
    });

    test('a dotted application namespace survives the round trip intact',
        () async {
      // regression: AtKey.namespace is only the LAST dot segment, so the
      // received namespace used to arrive truncated ('demos' instead of
      // 'examples.demos')
      await sharerA
          .sendEnvelope(sharerB.myKeyPackage, 'examples.demos', {'a': 1});
      expect(
          remoteData.keys
              .where((k) => k.endsWith('.__ssenv.examples.demos@alice')),
          hasLength(1));

      final received = <ReceivedEnvelope>[];
      final sub = sharerB.receivedEnvelopes.listen(received.add);
      expect(await sharerB.sweepOnce(), 1);
      await Future.delayed(Duration.zero);
      expect(received.single.appNamespace, 'examples.demos');
      await sub.cancel();
    });

    test(
        'a different keypair on the same enrollment is not the addressee '
        '(kpid differs); envelope is retained', () async {
      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'myapp', {'a': 1});

      // Same enrollment, a different keypair (different seed) → different kpid:
      // the envelope is addressed to B's kpid, so this client's sweep does not
      // even match it.
      final restartedB = buildSharer('enroll-b', seedC);
      await restartedB.register();

      expect(await restartedB.sweepOnce(), 0);
      // not deleted: the envelope outlives the non-addressee's sweep
      expect(
          remoteData.keys.where((k) => k.contains('.__ssenv.')), hasLength(1));
    });

    test(
        'a tampered envelope fails signature verification, is not emitted, '
        'and is retained', () async {
      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'myapp', {'a': 1});
      final envelopeKeyString =
          remoteData.keys.firstWhere((k) => k.contains('.__ssenv.'));
      final signedEnvelope = jsonDecode(remoteData[envelopeKeyString]!) as Map;
      final inner = Map<String, Object?>.from(
          SignedEnvelope.fromJson(signedEnvelope).payload as Map);
      // flip bytes in the sealed envelope; the APKAM signature over the
      // payload is what rejects this, before decryption is even attempted.
      inner['sealed'] = base64Encode(
          base64Decode(inner['sealed'] as String).reversed.toList());
      signedEnvelope['payload'] =
          base64Url.encode(utf8.encode(jsonEncode(inner))).replaceAll('=', '');
      remoteData[envelopeKeyString] = jsonEncode(signedEnvelope);

      expect(await sharerB.sweepOnce(), 0);
      expect(remoteData.containsKey(envelopeKeyString), isTrue);
    });

    test(
        'an envelope with an unsupported sealing suite is skipped without '
        'crashing and retained', () async {
      // Validly signed by A, but uses a suite B does not support
      final envelope = SecretEnvelope(
        fromKpid: sharerA.kpid,
        fromEnrollmentId: 'enroll-a',
        toKpid: sharerB.kpid,
        appNamespace: 'myapp',
        suite: 'x-wing-hpke-v99',
        kid: sharerB.kpid,
        sealed: 'xx',
      );
      final signedJson = await sharerA.wrapAndSignAndJsonEncode(
          envelope.toJson(),
          type: EnvelopeType.secretEnvelope);
      final keyName = 'future-msg.${sharerB.kpid}.__ssenv.myapp@alice';
      remoteData[keyName] = signedJson;

      expect(await sharerB.sweepOnce(), 0);
      expect(remoteData.containsKey(keyName), isTrue);
      expect(warningsAbout(keyName),
          [contains('uses unsupported sealing suite x-wing-hpke-v99')],
          reason: 'refused by the suite check, not by anything before it');
    });

    test(
        'an envelope whose payload is addressed to a different kpid than its '
        'key name is skipped', () async {
      final envelope = SecretEnvelope(
        fromKpid: sharerA.kpid,
        fromEnrollmentId: 'enroll-a',
        toKpid: 'some-other-kpid', // payload disagrees with the key name below
        appNamespace: 'myapp',
        suite: SecretSharingAlgos.xWingRfc9180,
        kid: sharerB.kpid,
        sealed: 'xx',
      );
      final signedJson = await sharerA.wrapAndSignAndJsonEncode(
          envelope.toJson(),
          type: EnvelopeType.secretEnvelope);
      final keyName = 'mismatch-msg.${sharerB.kpid}.__ssenv.myapp@alice';
      remoteData[keyName] = signedJson;

      expect(await sharerB.sweepOnce(), 0);
      expect(
          warningsAbout(keyName),
          [
            contains(
                'is addressed to "some-other-kpid", not to any key this client '
                'holds')
          ],
          reason: 'refused by the addressee check, not by anything before it');
    });
  });

  group('a rotated client still answers at its superseded address', () {
    late TestSharer rotated;
    late String oldKpid;

    /// A sender's view from before the rotation: the old key, with nothing
    /// marking it superseded.
    late KeyPackage staleView;

    setUp(() async {
      rotated = TestSharer(buildMockClient('enroll-b'))
        ..directory = directory
        ..requestAnswerJitter = Duration.zero;
      rotated.loadApkamKeys = () async => PersistedApkamKeys(encKeys: [
            PersistedEncKey(
                encSeed: base64Encode(seedB), status: KeyEntryStatus.retired),
            PersistedEncKey(encSeed: base64Encode(seedC)),
          ]);
      final pkg = await rotated.register();
      directory.seed('enroll-b', pkg);

      final old =
          pkg.keys.singleWhere((k) => k.status == KeyEntryStatus.retired);
      oldKpid = old.kid;
      staleView = KeyPackage(
        enrollmentId: 'enroll-b',
        createdAt: DateTime.now().toUtc(),
        keys: [PackageKey(use: old.use, alg: old.alg, pub: old.pub)],
      );
    });

    test('the address it advertises is the active key, not the retained one',
        () {
      expect(rotated.kpid, isNot(oldKpid));
      expect(rotated.heldKpids, {rotated.kpid, oldKpid});
      expect(rotated.myKeyPackage.kpid, rotated.kpid);
    });

    test('an envelope sealed to the superseded key is swept and opened',
        () async {
      await sharerA.sendEnvelope(staleView, 'myapp', {'hello': 'still here'});
      expect(
          remoteData.keys.any((k) => k.contains('.$oldKpid.__ssenv.')), isTrue,
          reason: 'the sender addressed the old key, which is the whole '
              'situation being tested');

      final received = <ReceivedEnvelope>[];
      final sub = rotated.receivedEnvelopes.listen(received.add);

      expect(await rotated.sweepOnce(), 1,
          reason: 'a sweep filtering on the active address alone would not '
              'even find this envelope, so the open would never be reached');

      await sub.cancel();
      expect(received.single.payload, {'hello': 'still here'});
      expect(received.single.fromKpid, sharerA.kpid);
    });

    test('an envelope to the active key still works alongside', () async {
      await sharerA
          .sendEnvelope(rotated.myKeyPackage, 'myapp', {'hello': 'current'});
      await sharerA.sendEnvelope(staleView, 'myapp', {'hello': 'in flight'});

      final received = <ReceivedEnvelope>[];
      final sub = rotated.receivedEnvelopes.listen(received.add);
      expect(await rotated.sweepOnce(), 2);
      await sub.cancel();

      expect(received.map((r) => r.payload['hello']),
          unorderedEquals(['current', 'in flight']));
    });

    test('an envelope addressed to a key it has never held is still skipped',
        () async {
      final envelope = SecretEnvelope(
        fromKpid: sharerA.kpid,
        fromEnrollmentId: 'enroll-a',
        toKpid: 'a-kpid-nobody-here-holds',
        appNamespace: 'myapp',
        suite: SecretSharingAlgos.xWingRfc9180,
        kid: 'a-kpid-nobody-here-holds',
        sealed: 'xx',
      );
      final keyName = 'x.${rotated.kpid}.__ssenv.myapp@alice';
      remoteData[keyName] = await sharerA.wrapAndSignAndJsonEncode(
          envelope.toJson(),
          type: EnvelopeType.secretEnvelope);

      expect(await rotated.sweepOnce(), 0,
          reason: 'widening "is it mine" from one address to a set must not '
              'widen it to any address at all');
      expect(
          warningsAbout(keyName),
          [
            contains(
                'is addressed to "a-kpid-nobody-here-holds", not to any key '
                'this client holds')
          ],
          reason: 'refused by the addressee check, not by anything before it');
    });

    test('an envelope whose suite and key name different KEMs is skipped',
        () async {
      // NOTE: deliberately unguarded — a wrong-length secret key surfaces as
      // the PqOpenException the open already catches, so the sweep skips this
      // envelope instead of losing the rest of the batch with it.
      final mlKem = MlKem1024PureDartAlgo.instance;
      final mlKemPair = await mlKem.keyPairFromSeed(mlKem.newSeed());
      final mlKemSealed = await pqSeal(
          mlKem, mlKemPair.publicKey, Uint8List.fromList(utf8.encode('{}')),
          info: PairwiseSecretSharing.sealInfoFor(
              fromEnrollmentId: 'enroll-a',
              fromKpid: sharerA.kpid,
              toKpid: oldKpid,
              appNamespace: 'myapp'),
          version: SecretSharingAlgos.sealVersionFor(
              SecretSharingAlgos.mlKem1024Rfc9180)!);
      final envelope = SecretEnvelope(
        fromKpid: sharerA.kpid,
        fromEnrollmentId: 'enroll-a',
        toKpid: oldKpid,
        appNamespace: 'myapp',
        suite: SecretSharingAlgos.mlKem1024Rfc9180,
        kid: oldKpid,
        sealed: base64Encode(mlKemSealed),
      );
      final keyName = 'y.$oldKpid.__ssenv.myapp@alice';
      remoteData[keyName] = await sharerA.wrapAndSignAndJsonEncode(
          envelope.toJson(),
          type: EnvelopeType.secretEnvelope);
      await sharerA.sendEnvelope(staleView, 'myapp', {'hello': 'behind it'});

      final received = <ReceivedEnvelope>[];
      final sub = rotated.receivedEnvelopes.listen(received.add);
      expect(await rotated.sweepOnce(), 1);
      await sub.cancel();
      expect(received.single.payload, {'hello': 'behind it'},
          reason: 'the good envelope beside it is still delivered');
      expect(
          warningsAbout(keyName),
          [
            allOf(contains('failed to open'),
                contains('decapsulation rejected the input'))
          ],
          reason: 'refused where the ML-KEM-1024 suite meets the X-Wing key, '
              'not by anything before it');
    });
  });

  group('A program retires a KEM key by asking', () {
    test(
        'The retire call retires the named algorithm\'s key in the keyfile and '
        'the published key package', () async {
      const enrollmentId = 'enroll-r';
      final client = buildMockClient(enrollmentId);
      when(() => client.getPreferences()).thenReturn(AtClientPreference(
          keyEstablishmentAlgorithms: const [SecretSharingAlgos.mlKem1024]));
      final keysIo = client.atKeysIo! as WrittenAtKeysIo;
      final kids = <String, String>{};
      for (final algorithm in SecretSharingAlgos.keyAlgos) {
        final kem = SecretSharingAlgos.kemFor(algorithm)!;
        final seed = kem.newSeed();
        final publicKey = (await kem.keyPairFromSeed(seed)).publicKey;
        final kid = PackageKey.computeKid(base64Encode(publicKey));
        kids[algorithm] = kid;
        await keysIo.update(atSign.toAtsign(), (keys) {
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
      final xWing = kids[SecretSharingAlgos.xWing]!;
      final mlKem = kids[SecretSharingAlgos.mlKem1024]!;
      final recipient = TestSharer(client)
        ..directory = directory
        ..requestAnswerJitter = Duration.zero;
      bindKeyPackageToAtKeys(recipient,
          keysIo: keysIo, atSign: atSign, enrollmentId: enrollmentId);
      final before = await recipient.register();
      directory.seed(enrollmentId, before);
      Iterable<String> sealedTo(String kid) =>
          remoteData.keys.where((k) => k.contains('.$kid.__ssenv.'));

      await sharerA.sendEnvelope(before, 'myapp', {'hello': 'sealed before'});
      expect(sealedTo(xWing), hasLength(1),
          reason: 'the precondition: a sender sealed to the X-Wing key');

      final published = <EnrollmentUpdateRequest>[];
      final xWingFiledAtPublish = <Set<String>>[];
      Future<Set<String>> xWingFiled() async => {
            for (final material in (await keysIo.read(atSign)).keys)
              if (material.keyId == xWing) material.status.toString()
          };
      await KeyPackageMinting(client,
              updater: _RecordingUpdater((request) async {
        published.add(request);
        xWingFiledAtPublish.add(await xWingFiled());
      }), holder: recipient)
          .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing);

      expect(await xWingFiled(), {'retired'},
          reason: 'the X-Wing key is retired in the keyfile, both halves');
      expect(
          xWingFiledAtPublish,
          [
            {'retired'}
          ],
          reason: 'filed before it was published');
      final envelope = SignedEnvelope.fromJson(
          published.single.metadata!['keyPackage'] as Map<String, dynamic>);
      await verifyEnvelope(envelope,
          signerAtSign: atSign,
          signerPublicKey:
              pkamKeyPairFor(atSign, enrollmentId).atPublicKey.publicKey,
          expecting: EnvelopeType.keyPackage);
      final after =
          KeyPackage.fromPayload(envelope.payload, enrollmentId: enrollmentId);
      expect({
        for (final key in after.keys) key.kid: key.status
      }, {
        xWing: 'retired',
        mlKem: 'active'
      }, reason: 'and in the published key package');
      expect(recipient.heldStatuses,
          {xWing: KeyEntryStatus.retired, mlKem: KeyEntryStatus.active},
          reason: 'the client holds what is filed');

      final received = <ReceivedEnvelope>[];
      final sub = recipient.receivedEnvelopes.listen(received.add);
      expect(await recipient.sweepOnce(), 1);
      expect(received.single.payload, {'hello': 'sealed before'},
          reason: 'an envelope already sealed to the X-Wing key still opens');

      await sharerA.sendEnvelope(after, 'myapp', {'hello': 'sealed after'});
      expect(sealedTo(mlKem), hasLength(1),
          reason: 'a sender reading the key package afterwards seals to '
              'ML-KEM-1024');
      expect(sealedTo(xWing), isEmpty);
      expect(await recipient.sweepOnce(), 1);
      await sub.cancel();
      expect(received.last.payload, {'hello': 'sealed after'});
    });

    test(
        'Given a listening client whose envelope reads fail, when it retires '
        'a key, then the call returns once the key package is published',
        () async {
      const enrollmentId = 'enroll-r';
      final client = buildMockClient(enrollmentId);
      when(() => client.getPreferences()).thenReturn(AtClientPreference(
          keyEstablishmentAlgorithms: const [SecretSharingAlgos.mlKem1024]));
      final keysIo = client.atKeysIo! as WrittenAtKeysIo;
      final kids = <String, String>{};
      for (final algorithm in SecretSharingAlgos.keyAlgos) {
        final kem = SecretSharingAlgos.kemFor(algorithm)!;
        final seed = kem.newSeed();
        final publicKey = (await kem.keyPairFromSeed(seed)).publicKey;
        final kid = PackageKey.computeKid(base64Encode(publicKey));
        kids[algorithm] = kid;
        await keysIo.update(atSign.toAtsign(), (keys) {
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
      final recipient = TestSharer(client)
        ..directory = directory
        ..requestAnswerJitter = Duration.zero;
      bindKeyPackageToAtKeys(recipient,
          keysIo: keysIo, atSign: atSign, enrollmentId: enrollmentId);
      directory.seed(enrollmentId, await recipient.register());
      await recipient.startListening();
      addTearDown(recipient.stopListening);
      when(() => client.getAtKeys(
              regex: any(named: 'regex'),
              showHiddenKeys: any(named: 'showHiddenKeys'),
              useRemoteAtServer: any(named: 'useRemoteAtServer')))
          .thenThrow(Exception('the atServer cannot be reached'));
      final published = <EnrollmentUpdateRequest>[];

      await KeyPackageMinting(client,
              updater: _RecordingUpdater((request) async {
        published.add(request);
      }), holder: recipient)
          .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing);

      final after = KeyPackage.fromPayload(
          SignedEnvelope.fromJson(published.single.metadata!['keyPackage']
                  as Map<String, dynamic>)
              .payload,
          enrollmentId: enrollmentId);
      expect({
        for (final key in after.keys) key.kid: key.status
      }, {
        kids[SecretSharingAlgos.xWing]!: 'retired',
        kids[SecretSharingAlgos.mlKem1024]!: 'active'
      });
      expect(recipient.heldStatuses, {
        kids[SecretSharingAlgos.xWing]!: KeyEntryStatus.retired,
        kids[SecretSharingAlgos.mlKem1024]!: KeyEntryStatus.active
      });
    });
  });

  group('startListening', () {
    test('a syncing client sweeps locally — sync is what fills that store',
        () async {
      await sharerB.startListening();
      expect(scanRoutedRemote, isNotEmpty,
          reason: 'startListening does an initial sweep');
      expect(scanRoutedRemote, everyElement(isFalse),
          reason: 'sync already delivers envelopes to the local store, so '
              'remote sweeps would be traffic for nothing');
    });

    test('a client that does not sync sweeps the atServer instead', () async {
      sharerB.clientRunsSync = false;
      await sharerB.startListening();
      expect(scanRoutedRemote, isNotEmpty);
      expect(scanRoutedRemote, everyElement(isTrue),
          reason: 'envelopes reach the local store only via sync, so on a '
              'sync-less client a local sweep can never find anything — the '
              'wake-up would be its only automatic path, and one missed past '
              'its expiry would strand an envelope still readable on the '
              'atServer');
    });

    test('sync delivery of an envelope key triggers a sweep', () async {
      final syncService = MockSyncService();
      SyncProgressListener? registeredListener;
      when(() => syncService.addProgressListener(any())).thenAnswer((inv) {
        registeredListener = inv.positionalArguments[0];
      });
      when(() => syncService.removeProgressListener(any())).thenAnswer((_) {});

      final listeningB =
          buildSharer('enroll-b', seedB, syncService: syncService);
      await listeningB.register();

      final received = <ReceivedEnvelope>[];
      final sub = listeningB.receivedEnvelopes.listen(received.add);
      await listeningB.startListening(); // initial sweep finds nothing
      expect(registeredListener, isNotNull);
      expect(received, isEmpty);

      // an envelope arrives "via sync"
      await sharerA.sendEnvelope(listeningB.myKeyPackage, 'myapp', {'x': 1});
      final envelopeKeyString =
          remoteData.keys.firstWhere((k) => k.contains('.__ssenv.'));
      registeredListener!.onSyncProgressEvent(SyncProgress()
        ..keyInfoList = [
          KeyInfo(
              envelopeKeyString, SyncDirection.remoteToLocal, CommitOp.UPDATE)
        ]);
      // the listener fires an unawaited sweep; give it a beat
      await Future.delayed(Duration(milliseconds: 50));

      expect(received, hasLength(1));
      expect(received.single.payload, {'x': 1});

      listeningB.stopListening();
      verify(() => syncService.removeProgressListener(any())).called(1);
      await sub.cancel();
    });

    test(
        'a listener started before the services are set attaches to them '
        'when they arrive, and delivers', () async {
      final syncService = MockSyncService();
      SyncProgressListener? registeredListener;
      when(() => syncService.addProgressListener(any())).thenAnswer((inv) {
        registeredListener = inv.positionalArguments[0];
      });
      when(() => syncService.removeProgressListener(any())).thenAnswer((_) {});

      final listeningB =
          buildSharer('enroll-b', seedB, syncService: syncService);
      await listeningB.register();
      final client = listeningB.atClient as MockAtClient;
      final notifications = client.notificationService;
      // NOTE: these getters throw until AtClientManager sets the services,
      // which is after the client and its PQ startup already exist.
      when(() => client.syncService)
          .thenThrow(StateError('SyncService has not yet been set'));
      when(() => client.notificationService)
          .thenThrow(StateError('notificationService has not yet been set'));

      final received = <ReceivedEnvelope>[];
      final sub = listeningB.receivedEnvelopes.listen(received.add);
      await listeningB.startListening();
      expect(registeredListener, isNull,
          reason: 'there was nothing to attach to yet; the start must still '
              'have succeeded rather than thrown');

      when(() => client.syncService).thenReturn(syncService);
      when(() => client.notificationService).thenReturn(notifications);
      listeningB.attachToServices();
      listeningB.attachToServices();
      expect(registeredListener, isNotNull,
          reason: 'the listener must attach to the sync service once it is '
              'set, or an envelope delivered by sync is never noticed');
      verify(() => syncService.addProgressListener(any())).called(1);
      verify(() => notifications.subscribe(
          regex: any(named: 'regex'),
          shouldDecrypt: any(named: 'shouldDecrypt'))).called(1);

      await sharerA.sendEnvelope(listeningB.myKeyPackage, 'myapp', {'x': 1});
      final envelopeKeyString =
          remoteData.keys.firstWhere((k) => k.contains('.__ssenv.'));
      registeredListener!.onSyncProgressEvent(SyncProgress()
        ..keyInfoList = [
          KeyInfo(
              envelopeKeyString, SyncDirection.remoteToLocal, CommitOp.UPDATE)
        ]);
      await Future.delayed(Duration(milliseconds: 50));
      expect(received, hasLength(1),
          reason: 'a listener attached after start must deliver exactly as '
              'one attached at start does');

      listeningB.stopListening();
      verify(() => syncService.removeProgressListener(any())).called(1);
      await sub.cancel();
    });

    test(
        'Given a client stopped before its services were set, when its '
        'envelope listener attaches, then it attaches to nothing and warns '
        'nothing', () async {
      final syncService = MockSyncService();
      when(() => syncService.addProgressListener(any())).thenAnswer((_) {});
      final listeningB =
          buildSharer('enroll-b', seedB, syncService: syncService);
      await listeningB.register();
      final client = listeningB.atClient as MockAtClient;
      when(() => client.syncService)
          .thenThrow(StoppedException('the client has stopped'));
      when(() => client.notificationService)
          .thenThrow(StoppedException('the client has stopped'));

      await listeningB.startListening();
      listeningB.attachToServices();

      verifyNever(() => syncService.addProgressListener(any()));
      expect(logs.at('WARNING').where((m) => m.contains('envelope')), isEmpty,
          reason: 'a stopped client\'s services read as absent, as before '
              'they are set');
      listeningB.stopListening();
    });

    test(
        'a client holding no key package starts no listener and throws '
        'nothing, however the services arrive', () async {
      final syncService = MockSyncService();
      when(() => syncService.addProgressListener(any())).thenAnswer((_) {});
      final unregistered =
          buildSharer('enroll-c', seedB, syncService: syncService);
      final client = unregistered.atClient as MockAtClient;
      final notifications = client.notificationService;
      expect(unregistered.heldKpids, isEmpty,
          reason: 'the control: a sharer that never registered holds no '
              'address, so what follows is about the empty case');

      await unregistered.startListening();
      unregistered.attachToServices();

      verifyNever(() => syncService.addProgressListener(any()));
      verifyNever(() => notifications.subscribe(
          regex: any(named: 'regex'),
          shouldDecrypt: any(named: 'shouldDecrypt')));
      unregistered.stopListening();
    });

    test(
        'a sync-less client receives an envelope via a wake-up notification '
        'and a remote sweep', () async {
      // sharerB's sync delivers nothing here (its progress listener is a
      // no-op); the wake-up notification + remote sweep is its only route.
      final received = <ReceivedEnvelope>[];
      final sub = sharerB.receivedEnvelopes.listen(received.add);
      await sharerB.startListening(); // subscribes for wake-ups; sweep empty
      expect(received, isEmpty);

      // sendEnvelope puts the envelope AND fires the wake-up notify, which the
      // bus fans to sharerB's subscription, triggering a remote sweep.
      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'myapp', {'wake': 'up'});

      for (var i = 0; i < 100 && received.isEmpty; i++) {
        await Future.delayed(Duration(milliseconds: 10));
      }

      expect(received, hasLength(1));
      expect(received.single.payload, {'wake': 'up'});
      // the remote sweep deleted the consumed envelope
      expect(remoteData.keys.where((k) => k.contains('.__ssenv.')), isEmpty);
      await sub.cancel();
    });

    test('sendEnvelope can be told not to fire a wake-up notification',
        () async {
      final fired = <AtNotification>[];
      final sub = notificationBus.stream.listen(fired.add);

      sharerA.sendWakeUpNotification = false;
      await sharerA.sendEnvelope(sharerB.myKeyPackage, 'myapp', {'x': 1});
      await Future.delayed(Duration(milliseconds: 20));

      expect(fired, isEmpty);
      verifyNever(() => sharerA.atClient.notificationService.notify(any(),
          waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
          checkForFinalDeliveryStatus:
              any(named: 'checkForFinalDeliveryStatus'),
          encryptValue: any(named: 'encryptValue')));
      await sub.cancel();
    });
  });

  group('waitForSecret', () {
    test('returns immediately when the secret is already held', () async {
      await sharerB.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));
      final secret = await sharerB.waitForSecret('myapp', 'token',
          timeout: Duration(milliseconds: 100));
      expect(secret.value, 'v1');
    });

    test('a stop after a wait answered from the store raises nothing',
        () async {
      await sharerB.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));
      await sharerB.waitForSecret('myapp', 'token');

      sharerB.stop();
      await Future.delayed(Duration(milliseconds: 20));
    });

    test('completes when the secret arrives after the wait starts', () async {
      final wait = sharerB.waitForSecret('myapp', '__rk.current',
          timeout: Duration(seconds: 5));

      // arrival happens after the wait is already pending: A shares a
      // (reserved-name, system) secret and B's sweep consumes it
      await sharerA.secretStore.putSecret(
          Secret(namespace: 'myapp', name: '__rk.current', value: 'epoch-7'),
          allowReservedName: true);
      await sharerA.shareAllSecretsWith(sharerB.myKeyPackage);
      expect(await sharerB.sweepOnce(), 1);

      final secret = await wait;
      expect(secret.value, 'epoch-7');
      // the reserved-name secret was accepted by the arrival path and stored
      expect(sharerB.secretStore.getSecret('myapp', '__rk.current')!.value,
          'epoch-7');
    });

    test('throws TimeoutException when nothing arrives', () async {
      await expectLater(
          sharerB.waitForSecret('myapp', 'never',
              timeout: Duration(milliseconds: 100)),
          throwsA(isA<TimeoutException>()));
    });

    test('a stop ends a long wait at once', () async {
      final waited = Stopwatch()..start();
      final wait = expectLater(
          sharerB.waitForSecret('myapp', 'never',
              timeout: Duration(minutes: 5)),
          throwsA(isA<StoppedException>()),
          reason: 'a stopped client has nothing left to wait with, and a '
              'five-minute timer would keep its process alive');
      await Future.delayed(Duration(milliseconds: 20));

      sharerB.stop();
      await wait;

      expect(waited.elapsed, lessThan(Duration(seconds: 2)));
      await expectLater(sharerB.waitForSecret('myapp', 'never'),
          throwsA(isA<StoppedException>()));
    });
  });

  group('a member with no mutually-supported key is skipped, not fatal', () {
    // A forward-compatible peer that advertises only a suite this client does
    // not understand has a null kpid. It must be skipped so delivery still
    // reaches the rest of the namespace — a null kpid used to satisfy the
    // `!= kpid` self-check and drive an aborting StateError.
    setUp(() {
      directory.authorize('myapp', 'enroll-a');
      directory.authorize('myapp', 'enroll-b');
      final futurePeer = KeyPackage(
        enrollmentId: 'enroll-future',
        createdAt: DateTime.utc(2026, 6, 11),
        keys: [
          PackageKey(use: 'enc', alg: 'x-wing-99', pub: 'ZnV0dXJlLXB1Yg==')
        ],
      );
      expect(futurePeer.kpid, isNull); // no key in SecretSharingAlgos.keyAlgos
      directory.seed('enroll-future', futurePeer);
      directory.authorize('myapp', 'enroll-future');
    });

    test('pushSecretToNamespaceMembers skips it and still reaches the rest',
        () async {
      await sharerA.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v'));
      final pushed = await sharerA.pushSecretToNamespaceMembers(
          sharerA.secretStore.getSecret('myapp', 'token')!);
      expect(pushed, 1); // enroll-b only; enroll-future skipped, no StateError
      expect(await sharerB.sweepOnce(), 1);
    });

    test('requestSecretsFromNamespace skips it and still reaches the rest',
        () async {
      final sent = await sharerA.requestSecretsFromNamespace('myapp');
      expect(sent, 1); // enroll-b only; enroll-future skipped, no StateError
    });
  });

  group('Given a member whose key package did not verify', () {
    setUp(() {
      directory.authorize('myapp', 'enroll-a');
      directory.authorize('myapp', 'enroll-b');
      directory.authorize('myapp', 'enroll-c');
      directory.authorize('myapp', 'primary');
      directory.rejected.add('enroll-c');
    });

    test(
        'when a secret is pushed to the namespace, then it is named and the '
        'rest are still reached', () async {
      await sharerA.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v'));

      final pushed = await sharerA.pushSecretToNamespaceMembers(
          sharerA.secretStore.getSecret('myapp', 'token')!);

      expect(pushed, 1);
      expect(await sharerB.sweepOnce(), 1);
      expect(
          logs.at('WARNING').where((m) =>
              m.contains('enrollment enroll-c') &&
              m.contains('did not verify')),
          hasLength(1));
      expect(logs.at('WARNING').where((m) => m.contains('primary')), isEmpty,
          reason: 'one with no key package is skipped silently');
    });
  });

  group('a member whose SUITES do not overlap is skipped, not fatal', () {
    setUp(() {
      directory.authorize('myapp', 'enroll-a');
      directory.authorize('myapp', 'enroll-b');
      final futureSuites = KeyPackage(
        enrollmentId: 'enroll-future-suites',
        createdAt: DateTime.utc(2026, 6, 11),
        keys: sharerB.myKeyPackage.keys,
        suites: const ['x-wing-hpke-v99'],
      );
      // A usable kpid, so this peer reaches sendEnvelope rather than being
      // filtered out ahead of it.
      expect(futureSuites.kpid, isNotNull);
      directory.seed('enroll-future-suites', futureSuites);
      directory.authorize('myapp', 'enroll-future-suites');
    });

    test('requestSecretsFromNamespace still reaches the rest', () async {
      final sent = await sharerA.requestSecretsFromNamespace('myapp');
      expect(sent, 1,
          reason: 'enroll-b must still be asked; the design is N holders '
              'precisely so some can be unreachable');
    });

    test('pushSecretToNamespaceMembers still reaches the rest', () async {
      await sharerA.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v'));
      final pushed = await sharerA.pushSecretToNamespaceMembers(
          sharerA.secretStore.getSecret('myapp', 'token')!);
      expect(pushed, 1);
      expect(await sharerB.sweepOnce(), 1,
          reason: 'the reachable member got a real, openable envelope');
    });
  });

  group(
      'Given a mint conveying a new private to a roster it cannot wholly '
      'reach', () {
    late String kid;
    late PrePublishConveyance conveyance;

    setUp(() async {
      directory.authorize('myapp', 'enroll-a');
      directory.authorize('myapp', 'enroll-b');
    });

    /// Files a fresh generation for `myapp` and prepares its conveyance over
    /// the roster as it stands.
    Future<void> minting() async {
      final io = InMemoryAtKeysIo();
      await io.write('@alice', AtKeys());
      final filing = NskeyPrivateFiling(keysIo: io, atSign: '@alice');
      final kem = SecretSharingAlgos.kemFor(SecretSharingAlgos.xWing)!;
      final seed = kem.newSeed();
      kid = nskeyKidOf((await kem.keyPairFromSeed(seed)).publicKey);
      await filing.store(
          namespace: 'myapp', nskeyKid: kid, seed: NskeySeed(seed));
      conveyance =
          (await PrePublishConveyance.prepare(sharerA, filing, 'myapp'))!;
      logs.records.clear();
    }

    /// Conveys, then asserts the conveyance returned so the mint publishes,
    /// that enroll-b holds the private, and that one warning names
    /// [unreached] and the generation.
    Future<void> conveysAndNames(String unreached) async {
      await conveyance.convey([kid]);

      expect(conveyance.conveyedKids, {kid},
          reason: 'convey returned, which is what lets the ring publish');
      await sharerB.sweepOnce();
      expect(sharerB.secretStore.getSecret('myapp', '__nskey.$kid'), isNotNull,
          reason: 'the reachable member holds the private');
      expect(
          logs.at('WARNING').where((m) =>
              m.contains('Could not push "__nskey.$kid"') &&
              m.contains('enrollment $unreached') &&
              m.contains('myapp')),
          hasLength(1));
    }

    test(
        'when a listed member shares no suite with the minter, then the '
        'conveyance completes and a warning names the member it missed',
        () async {
      directory
        ..seed(
            'enroll-future-suites',
            KeyPackage(
              enrollmentId: 'enroll-future-suites',
              createdAt: DateTime.utc(2026, 6, 11),
              keys: sharerB.myKeyPackage.keys,
              suites: const ['x-wing-hpke-v99'],
            ))
        ..authorize('myapp', 'enroll-future-suites');
      await minting();

      await conveysAndNames('enroll-future-suites');
    });

    test(
        'when the push to a listed member fails, then the conveyance completes '
        'and a warning names the member it missed', () async {
      final seedC = Uint8List.fromList(List<int>.generate(32, (i) => 200 - i));
      final sharerC = buildSharer('enroll-c', seedC);
      addTearDown(sharerC.stopListening);
      directory
        ..seed('enroll-c', await sharerC.register())
        ..authorize('myapp', 'enroll-c');
      final toC = '.${sharerC.kpid}.__ssenv.';
      when(() => sharerA.atClient.put(
              any(that: predicate((Object? k) => '$k'.contains(toC))), any(),
              putRequestOptions: any(named: 'putRequestOptions')))
          .thenThrow(SecondaryConnectException('the atServer cannot be '
              'reached'));
      await minting();

      await conveysAndNames('enroll-c');
    });
  });

  group('a broadcast identifies itself by enrollment, not by kpid', () {
    // NOTE: KeyPackage.kpid is the reader's preferred key, not an identity —
    // an instance can hold a keypair the directory no longer serves, so a kpid
    // comparison would call its own roster entry a peer and send to an address
    // nobody listens on.
    late TestSharer staleSelf;

    setUp(() async {
      directory.authorize('myapp', 'enroll-a');
      directory.authorize('myapp', 'enroll-b');
      // Same enrollment, different key material -> different kpid.
      staleSelf = buildSharer('enroll-a', seedC);
      await staleSelf.register();
      directory.seed('enroll-a', staleSelf.myKeyPackage);
      expect(directory.registered['enroll-a']!.kpid, isNot(sharerA.kpid),
          reason: 'the arms must differ: a roster entry with this client\'s '
              'own kpid would pass either comparison');
    });

    test('pushSecretToNamespaceMembers reaches the peer and not itself',
        () async {
      await sharerA.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v'));
      final pushed = await sharerA.pushSecretToNamespaceMembers(
          sharerA.secretStore.getSecret('myapp', 'token')!);
      expect(pushed, 1);
      expect(
          remoteData.keys.where(
              (k) => k.contains('.${staleSelf.kpid}.__ssenv.myapp@alice')),
          isEmpty,
          reason: 'nothing may be addressed to the stale self entry');
    });

    test('requestSecretsFromNamespace reaches the peer and not itself',
        () async {
      final sent = await sharerA.requestSecretsFromNamespace('myapp');
      expect(sent, 1);
    });
  });

  group('request/response pull flow', () {
    setUp(() {
      // Both enrollments authorized for the namespace so they discover each
      // other via the directory.
      directory.authorize('myapp', 'enroll-a');
      directory.authorize('myapp', 'enroll-b');
    });

    test('a holder answers a request and the requester receives the secret',
        () async {
      await sharerB.secretStore.putSecret(
          Secret(
              namespace: 'myapp', name: '__rk.1.deadbeef', value: 'KEYBYTES'),
          allowReservedName: true);

      // A asks the namespace for the epoch key it lacks.
      expect(
          await sharerA
              .requestSecretsFromNamespace('myapp', names: ['__rk.1.deadbeef']),
          1); // one holder (B) to ask

      // B consumes the request and shares the held secret back.
      expect(await sharerB.sweepOnce(), 1);
      // A consumes the answer and now holds the secret.
      expect(await sharerA.sweepOnce(), 1);
      expect(sharerA.secretStore.getSecret('myapp', '__rk.1.deadbeef')!.value,
          'KEYBYTES');
    });

    test(
        'a holder that filed a superseded generation answers an ask for it, '
        'and the asker opens a record sealed to it', () async {
      const namespace = 'app_1.my_apps';
      directory.authorize(namespace, 'enroll-a');
      directory.authorize(namespace, 'enroll-b');
      final g1 = await XWingKeyPair.generate();
      final g2 = await XWingKeyPair.generate();
      final g1Kid = nskeyKidOf(g1.publicKeyBytes);

      Future<NskeyPrivateFiling> filing(List<XWingKeyPair> held) async {
        final io = InMemoryAtKeysIo();
        await io.write(atSign, AtKeys());
        final filing = NskeyPrivateFiling(keysIo: io, atSign: atSign);
        for (final pair in held) {
          await filing.store(
              namespace: namespace,
              nskeyKid: nskeyKidOf(pair.publicKeyBytes),
              seed: NskeySeed(pair.privateKeyBytes));
        }
        return filing;
      }

      // B, the holder, filed g1 and then its successor g2, and its start
      // primes what it answers from what it filed.
      final holding = await filing([g1, g2]);
      final primed = await NskeySeeding(
              atClient: sharerB.atClient,
              ring: PublishedNskeyKeyRing(sharerB.atClient,
                  privateFiling: holding),
              privateFiling: holding)
          .hydrateStoreFromFiling(sharerB);

      // A re-enrolled after the rotation, so it holds only g2.
      final asking = await filing([g2]);
      Future<void>? answered;
      final ring = PublishedNskeyKeyRing(sharerA.atClient,
          privateFiling: asking,
          fetchConveyance: () async {},
          requestConveyance: (ns, name) => answered =
              requestAndFileNskeyPrivate(sharerA, asking, ns, name,
                  logger: AtSignLogger('asker'),
                  timeout: const Duration(seconds: 5)));

      // A record @alice wrote before the rotation, sealed to g1.
      final writer = NskeyProvider(
          keyRing: InMemoryNskeyKeyRing()
            ..seedKeypair(atSign, namespace,
                publicKey: g1.publicKeyBytes, privateKey: g1.privateKeyBytes),
          cache: ContentKeyCache());
      final ck = ContentKey(Uint8List.fromList(List.generate(32, (i) => i)));
      final record = AtKey()
        ..key = '${ck.ckKid}.__ck'
        ..namespace = namespace
        ..sharedBy = atSign
        ..metadata = Metadata();
      final context = CryptoContext(atClient: sharerA.atClient);
      final sealed = await writer.encrypt(context, record, ck.toBase64());
      expect(record.metadata.appMetadata!.additional!['nskeyKid'], g1Kid);

      final reader = NskeyProvider(keyRing: ring, cache: ContentKeyCache());
      await expectLater(reader.decrypt(context, record, sealed),
          throwsA(isA<NskeyPrivateUnavailableException>()),
          reason: 'A holds no private for g1 yet, and the miss asks for it');
      expect(answered, isNotNull, reason: 'the miss asked');
      await pumpEventQueue();

      expect(await sharerB.sweepOnce(), 1,
          reason: 'B takes the request and answers it');
      expect(await sharerA.sweepOnce(), 1, reason: 'A takes the answer');
      await answered;

      expect(await reader.decrypt(context, record, sealed), ck.toBase64(),
          reason: 'A filed the private B answered with, and the record '
              'sealed to the superseded generation opens');
      expect(primed, 2,
          reason: 'checked last, so a holder that primes one generation fails '
              'above when that one is g1 and only here when it is g2');
    });

    test('a request whose requestId is not id-shaped is answered unsolicited',
        () async {
      await sharerB.secretStore.putSecret(
          Secret(namespace: 'myapp', name: '__rk.1.shape', value: 'KEYBYTES'),
          allowReservedName: true);
      await sharerA.sendEnvelope(
          sharerB.myKeyPackage,
          'myapp',
          {
            'kind': PairwiseSecretSharing.secretRequestKind,
            'requestId': 'not an id',
            'want': ['__rk.1.shape'],
          },
          inReplyTo: EnvelopeAddressing.unsolicited);

      expect(await sharerB.sweepOnce(), 1);
      expect(
          remoteData.keys.where((k) => k.contains(
              '.${EnvelopeAddressing.unsolicited}.${sharerA.kpid}.__ssenv.')),
          hasLength(1),
          reason: 'the answer is addressed as unsolicited, carrying nothing '
              'of a requestId that is not id-shaped');
      expect(await sharerA.sweepOnce(), 1);
      expect(sharerA.secretStore.getSecret('myapp', '__rk.1.shape')!.value,
          'KEYBYTES');
    });

    test('a holder stopped during its answer jitter does not answer', () async {
      await sharerB.secretStore.putSecret(
          Secret(namespace: 'myapp', name: '__rk.1.jitter', value: 'KEYBYTES'),
          allowReservedName: true);
      sharerB.requestAnswerJitter = Duration(seconds: 5);
      // NOTE: seeded, because a draw under the 50ms before the stop answers
      // first. Seed 0 draws about 4.7s.
      sharerB.requestAnswerRandom = Random(0);
      await sharerA
          .requestSecretsFromNamespace('myapp', names: ['__rk.1.jitter']);
      final waited = Stopwatch()..start();
      final sweeping = sharerB.sweepOnce();
      await Future.delayed(Duration(milliseconds: 50));

      sharerB.stop();
      await sweeping.timeout(Duration(seconds: 2),
          onTimeout: () => fail('the jitter was not cut short by the stop'));

      expect(waited.elapsed, lessThan(Duration(seconds: 2)));
      expect(
          remoteData.keys.where((k) => k.contains('.${sharerA.kpid}.__ssenv.')),
          isEmpty,
          reason: 'a stopped client answers nothing');
    });

    test('a second holder stays quiet once another has answered', () async {
      final sharerC = buildSharer('enroll-c', seedC)..directory = directory;
      directory.authorize('myapp', 'enroll-c');
      directory.seed('enroll-c', await sharerC.register());
      for (final holder in [sharerB, sharerC]) {
        await holder.secretStore.putSecret(
            Secret(namespace: 'myapp', name: '__rk.1.dupe', value: 'KEYBYTES'),
            allowReservedName: true);
      }

      expect(
          await sharerA
              .requestSecretsFromNamespace('myapp', names: ['__rk.1.dupe']),
          2,
          reason: 'both holders are asked');

      expect(await sharerB.sweepOnce(), 1);
      final afterB = remoteData.keys
          .where((k) => k.contains('.${sharerA.kpid}.__ssenv.'))
          .length;
      expect(afterB, 1);

      expect(await sharerC.sweepOnce(), 1,
          reason: 'C still consumes the '
              'request envelope — it just declines to answer it');
      expect(
          remoteData.keys
              .where((k) => k.contains('.${sharerA.kpid}.__ssenv.'))
              .length,
          afterB,
          reason: 'a duplicate answer is merged away by putIfNewer, so this '
              'is about cost rather than correctness — N holders should not '
              'mean N seals and N writes');

      expect(await sharerA.sweepOnce(), 1);
      expect(sharerA.secretStore.getSecret('myapp', '__rk.1.dupe')!.value,
          'KEYBYTES');
    });

    test(
        'another enrollment\'s request at my address does not silence my '
        'holders', () async {
      // NOTE: every envelope — request, answer and push alike — is addressed
      // to the recipient's kpid, and a request fans out one record per other
      // roster member, so C's request also lands at A's address. Suppression
      // that matched on the address alone silences A's holders outright.
      final sharerC = buildSharer('enroll-c', seedC)..directory = directory;
      directory.authorize('myapp', 'enroll-c');
      directory.seed('enroll-c', await sharerC.register());

      await sharerB.secretStore.putSecret(
          Secret(namespace: 'myapp', name: '__rk.1.cross', value: 'KEYBYTES'),
          allowReservedName: true);

      await sharerC
          .requestSecretsFromNamespace('myapp', names: ['__rk.1.cross']);
      final atAsAddress = remoteData.keys
          .where((k) => k.contains('.${sharerA.kpid}.__ssenv.'))
          .length;
      expect(atAsAddress, greaterThan(0),
          reason: 'the premise: C\'s fan-out really does write to A\'s '
              'address. Without this the test proves nothing about '
              'suppression');

      // A has NOT swept C's request, and now asks for the same secret.
      expect(
          await sharerA
              .requestSecretsFromNamespace('myapp', names: ['__rk.1.cross']),
          2);

      expect(await sharerB.sweepOnce(), greaterThan(0));
      await sharerA.sweepOnce();
      expect(sharerA.secretStore.getSecret('myapp', '__rk.1.cross')?.value,
          'KEYBYTES',
          reason: 'a holder must stand down only for an answer to THIS '
              'request; standing down for another enrollment\'s request '
              'costs the requester the secret outright');
    });

    test(
        'a holder answers a second request even with the first still '
        'unconsumed', () async {
      // NOTE: the anti-storm cap is neutralised deliberately. It is a
      // separate guard, keyed on (requester, secret name) with a 5s floor, so
      // at unit timescales it refuses the second answer on its own and this
      // test would pass or fail for that reason instead of the correlation.
      sharerB.requestAnswerMinInterval = Duration.zero;
      await sharerB.secretStore.putSecret(
          Secret(namespace: 'myapp', name: '__rk.1.twice', value: 'KEYBYTES'),
          allowReservedName: true);

      await sharerA
          .requestSecretsFromNamespace('myapp', names: ['__rk.1.twice']);
      expect(await sharerB.sweepOnce(), 1);
      // A deliberately does NOT sweep, so B's answer stays at A's address.

      // NOTE: count answers, not sweeps — sweepOnce's return counts the
      // request B consumes, and is >0 whether or not B answers it.
      int answersToA() => remoteData.keys
          .where((k) => k.contains('.${sharerA.kpid}.__ssenv.'))
          .length;
      final afterFirst = answersToA();
      expect(afterFirst, 1,
          reason: 'the premise: B\'s first answer is still '
              'sitting unconsumed at A\'s address');

      await sharerA
          .requestSecretsFromNamespace('myapp', names: ['__rk.1.twice']);
      await sharerB.sweepOnce();
      expect(answersToA(), greaterThan(afterFirst),
          reason: 'the second request is a different exchange; a holder that '
              'stands down because an answer to the FIRST is still unconsumed '
              'leaves the second unanswered for the whole envelope ttl');
    });

    test('namePrefix request pulls every matching held secret', () async {
      await sharerB.secretStore.putSecret(
          Secret(namespace: 'myapp', name: '__rk.1.aaaa', value: 'k1'),
          allowReservedName: true);
      await sharerB.secretStore.putSecret(
          Secret(namespace: 'myapp', name: '__rk.2.bbbb', value: 'k2'),
          allowReservedName: true);
      await sharerB.secretStore.putSecret(
          Secret(namespace: 'myapp', name: 'token', value: 'not-an-rk'),
          allowReservedName: true);

      await sharerA.requestSecretsFromNamespace('myapp', namePrefix: '__rk.');
      expect(await sharerB.sweepOnce(), 1); // request
      // Two epoch keys shared back (the non-__rk token is excluded).
      expect(await sharerA.sweepOnce(), 2);
      expect(
          sharerA.secretStore.getSecret('myapp', '__rk.1.aaaa')!.value, 'k1');
      expect(
          sharerA.secretStore.getSecret('myapp', '__rk.2.bbbb')!.value, 'k2');
      expect(sharerA.secretStore.getSecret('myapp', 'token'), isNull);
    });

    test('answerSecretRequests=false suppresses the answer', () async {
      sharerB.answerSecretRequests = (request, requester) => false;
      await sharerB.secretStore.putSecret(
          Secret(
              namespace: 'myapp', name: '__rk.1.deadbeef', value: 'KEYBYTES'),
          allowReservedName: true);

      await sharerA
          .requestSecretsFromNamespace('myapp', names: ['__rk.1.deadbeef']);
      expect(await sharerB.sweepOnce(), 1); // request consumed
      // Policy declined → nothing shared back → A's sweep finds nothing.
      expect(await sharerA.sweepOnce(), 0);
      expect(sharerA.secretStore.getSecret('myapp', '__rk.1.deadbeef'), isNull);
    });

    group('per-enrollment secrets on the request path', () {
      const rootName =
          '${PairwiseSecretSharing.perEnrollmentSecretPrefix}pqSigningRoot';

      setUp(() async {
        await sharerB.secretStore.putSecret(
            Secret(namespace: 'myapp', name: rootName, value: 'ROOTPRIVATE'),
            allowReservedName: true);
      });

      test('with no privilege resolver wired, the request is never answered',
          () async {
        // sharerB is a bare mixin composition, so
        // perEnrollmentSecretRequestGate is null and must fail closed.
        expect(
            await sharerA
                .requestSecretsFromNamespace('myapp', names: [rootName]),
            1);
        expect(await sharerB.sweepOnce(), 1); // request consumed
        expect(await sharerA.sweepOnce(), 0,
            reason: 'namespace authorization is the only other check on this '
                'path, and ANY enrollment approved for the namespace clears '
                'it — per-enrollment material must not be servable on that '
                'bar alone, so a sharing with no resolver serves none of it');
        expect(sharerA.secretStore.getSecret('myapp', rootName), isNull);
      });

      test('a requester the resolver rejects is refused', () async {
        final consulted = <String>[];
        sharerB.perEnrollmentSecretRequestGate = (enrollmentId) async {
          consulted.add(enrollmentId);
          return false;
        };

        await sharerA.requestSecretsFromNamespace('myapp', names: [rootName]);
        expect(await sharerB.sweepOnce(), 1);
        expect(await sharerA.sweepOnce(), 0);
        expect(sharerA.secretStore.getSecret('myapp', rootName), isNull);
        expect(consulted, ['enroll-a'],
            reason: 'the refusal must be the resolver\'s answer about THIS '
                'requester — a gate that never ran would refuse identically, '
                'and this test would pass on a broken serve path');
      });

      test(
          'a holder answers a named per-enrollment secret it filed under a '
          'DIFFERENT namespace', () async {
        // NOTE: the signing root is atSign-level and carries no namespace, so
        // a holder files it under whichever app namespace it runs in, and two
        // privileged enrollments of one atSign in different apps would
        // otherwise never match. This name is deliberately absent from
        // 'myapp', so only the cross-namespace lookup can answer it.
        const crossName =
            '${PairwiseSecretSharing.perEnrollmentSecretPrefix}crossNsProbe';
        await sharerB.secretStore.putSecret(
            Secret(
                namespace: 'someotherapp',
                name: crossName,
                value: 'ROOTPRIVATE'),
            allowReservedName: true);
        expect(sharerB.secretStore.getSecret('myapp', crossName), isNull,
            reason: 'the precondition that makes this a cross-namespace test '
                'at all');
        sharerB.perEnrollmentSecretRequestGate = (_) async => true;

        await sharerA.requestSecretsFromNamespace('myapp', names: [crossName]);
        expect(await sharerB.sweepOnce(), 1);
        expect(await sharerA.sweepOnce(), greaterThan(0),
            reason: 'the root is the one key that can never be re-minted, and '
                'this pull is the only route to it — a namespace mismatch '
                'must not silently swallow the request');
        expect(
            sharerA.secretStore
                .listSecrets()
                .where((s) => s.name == crossName)
                .map((s) => s.value),
            contains('ROOTPRIVATE'));
      });

      test(
          'the cross-namespace reach is limited to NAMED per-enrollment '
          'secrets', () async {
        await sharerB.secretStore.putSecret(
            Secret(
                namespace: 'someotherapp',
                name: '__rk.1.elsewhere',
                value: 'OTHERAPPKEY'),
            allowReservedName: true);
        await sharerB.secretStore.putSecret(
            Secret(
                namespace: 'someotherapp',
                name: '${PairwiseSecretSharing.perEnrollmentSecretPrefix}other',
                value: 'OTHERAPPEN'),
            allowReservedName: true);
        sharerB.perEnrollmentSecretRequestGate = (_) async => true;

        await sharerA.requestSecretsFromNamespace('myapp', namePrefix: '__');
        expect(await sharerB.sweepOnce(), 1);
        await sharerA.sweepOnce();
        final got = sharerA.secretStore.listSecrets().map((s) => s.value);
        expect(got, isNot(contains('OTHERAPPKEY')),
            reason: 'a namespace boundary is still a boundary — this widening '
                'is for atSign-level material asked for BY NAME, not a way to '
                'sweep another app\'s secrets');
        expect(got, isNot(contains('OTHERAPPEN')));
      });

      test('a handler failure after emission never re-emits the envelope',
          () async {
        // NOTE: the gate runs inside the request handler, strictly after the
        // envelope is emitted on [receivedEnvelopes], so a claim released on
        // its failure would hand the same envelope to the next sweep.
        var gateCalls = 0;
        sharerB.perEnrollmentSecretRequestGate = (enrollmentId) async {
          gateCalls++;
          throw StateError('resolver outage');
        };
        final emitted = <ReceivedEnvelope>[];
        final sub = sharerB.receivedEnvelopes.listen(emitted.add);

        await sharerA.requestSecretsFromNamespace('myapp', names: [rootName]);
        await sharerB.sweepOnce();
        await sharerB.sweepOnce();
        await pumpEventQueue();

        expect(emitted, hasLength(1),
            reason: 'sweepOnce\'s own contract: the same payload is never '
                'emitted twice. A handler failure is not a consume failure — '
                'the envelope has already been delivered to listeners, and '
                'retrying it from scratch re-emits it');
        expect(gateCalls, 1,
            reason: 'the claim must survive the handler failure — a released '
                'claim is what turns the next sweep into a repeat');
        await sub.cancel();
      });

      test('a requester the resolver accepts is served', () async {
        sharerB.perEnrollmentSecretRequestGate =
            (enrollmentId) async => enrollmentId == 'enroll-a';

        await sharerA.requestSecretsFromNamespace('myapp', names: [rootName]);
        expect(await sharerB.sweepOnce(), 1);
        expect(await sharerA.sweepOnce(), 1);
        expect(sharerA.secretStore.getSecret('myapp', rootName)!.value,
            'ROOTPRIVATE',
            reason: 'the gate restricts, it does not disable: the pull is '
                'the one heal an enrollment that missed the approve-time '
                'conveyance has');
      });
    });

    group('the revocation guard', () {
      // NOTE: excluding an enrollment from a push is worth nothing on its own
      // — it can ask any other holder for the successor — so the serve side
      // refuses it too, against the atServer roster rather than any list a
      // client remembers.
      const successor = '__nskey.gen2';

      setUp(() async {
        await sharerB.secretStore.putSecret(
            Secret(namespace: 'myapp', name: successor, value: 'SUCCESSOR'),
            allowReservedName: true);
      });

      test('a holder refuses a requester the roster no longer lists', () async {
        // The request goes out while A is still approved: a revoked
        // enrollment cannot authenticate, so an envelope it left behind is
        // the only shape it can have.
        expect(
            await sharerA
                .requestSecretsFromNamespace('myapp', names: [successor]),
            1);

        // Revoked after the request is written and before it is swept, so a
        // serve path reading a roster cached at send time would still answer.
        directory.revoke('enroll-a');

        expect(await sharerB.sweepOnce(), 1,
            reason: 'B still consumes the request envelope — it declines to '
                'answer it');
        expect(await sharerA.sweepOnce(), 0);
        expect(sharerA.secretStore.getSecret('myapp', successor), isNull,
            reason: 'otherwise a revoke-then-rotate would be undone by the '
                'self-heal: the excluded enrollment pulls the very generation '
                'the rotation cut it off from, from a holder that has no idea '
                'a rotation happened');
      });

      test('and serves the same request while it is still listed', () async {
        // Control arm: without it the refusal above is equally explained by a
        // serve path that answers nobody.
        await sharerA.requestSecretsFromNamespace('myapp', names: [successor]);
        expect(await sharerB.sweepOnce(), 1);
        expect(await sharerA.sweepOnce(), 1);
        expect(sharerA.secretStore.getSecret('myapp', successor)!.value,
            'SUCCESSOR');
      });

      test(
          'a surviving child of a revoked parent is still answered, by the '
          'holder that just refused the parent', () async {
        // NOTE: a revoke names one enrollment id and reaches exactly that id.
        // Nothing a holder can read records what an enrollment spawned, so
        // the id below is a child only in the story and roster membership is
        // the only gate the serve path applies.
        final child = buildSharer('enroll-a-child', seedC);
        directory.authorize('myapp', 'enroll-a-child');
        directory.seed('enroll-a-child', await child.register());

        // Both ask while both are still approved, so the two arms differ in
        // the revoke and in nothing else.
        await sharerA.requestSecretsFromNamespace('myapp', names: [successor]);
        await child.requestSecretsFromNamespace('myapp', names: [successor]);

        directory.revoke('enroll-a');
        final roster = await directory.listForNamespace('myapp');
        expect(roster.map((m) => m.enrollmentId),
            unorderedEquals(['enroll-b', 'enroll-a-child']),
            reason: 'the premise: one revoke takes one id off the roster and '
                'leaves what that id spawned on it');

        expect(await sharerB.sweepOnce(), 2,
            reason: 'one holder, one pass, both requests — the arms are '
                'resolved against the same roster or they are not comparable');
        // Both requesters sweep, so "nothing arrived" is a measurement rather
        // than a client that never looked.
        await sharerA.sweepOnce();
        await child.sweepOnce();

        expect(sharerA.secretStore.getSecret('myapp', successor), isNull,
            reason: 'the refusal the arm above already holds, re-established '
                'here so the two results come from one run');
        expect(
            child.secretStore.getSecret('myapp', successor)!.value, 'SUCCESSOR',
            reason: 'and the successor the parent self-enrolled, which a '
                'revocation does not cascade to, is handed the generation the '
                'revocation was meant to cut off: excluding the parent from a '
                'rotation does not exclude what it self-enrolled, which can '
                'pull the successor from any holder that never heard of either');
      });
    });

    test('requestSecret convenience resolves the single named secret',
        () async {
      await sharerB.secretStore.putSecret(
          Secret(namespace: 'myapp', name: '__rk.1.deadbeef', value: 'KB'),
          allowReservedName: true);
      // requestSecret sends the request, then waits (its own internal
      // waitForSecret subscription observes the arrival).
      final pending = sharerA.requestSecret('myapp', '__rk.1.deadbeef',
          timeout: Duration(seconds: 5));
      // let the request send and the internal waitForSecret subscribe
      await Future.delayed(Duration(milliseconds: 50));
      expect(await sharerB.sweepOnce(), 1); // B answers
      expect(await sharerA.sweepOnce(), 1); // A consumes -> emits -> completes
      final secret = await pending;
      expect(secret.value, 'KB');
    });
  });

  test(
      'a background sweep that cannot list envelopes is logged, not thrown '
      'into the zone', () async {
    // NOTE: `sweepOnce` opens with a getAtKeys over the wire, so a transient
    // network failure or a revoked enrollment makes it throw on every
    // background trigger for as long as the client runs — and the triggers
    // cannot await it, so `unawaited` would discard the error with the future
    // into whatever zone the timer fired in.
    when(() => sharerA.atClient.getAtKeys(
            regex: any(named: 'regex'),
            showHiddenKeys: any(named: 'showHiddenKeys'),
            useRemoteAtServer: any(named: 'useRemoteAtServer')))
        .thenThrow(Exception('AT0027: enrollment_id: enroll-a is revoked'));

    // NOTE: the periodic timer is the trigger, not a wake-up notification — a
    // hand-built notification that misses the subscribe regex would make this
    // pass either way. startListening creates the timer before the awaited
    // sweep that throws, so it is live even though that call fails.
    sharerA.sweepInterval = const Duration(milliseconds: 50);

    final unhandled = <Object>[];
    await runZonedGuarded(() async {
      // Only the background triggers swallow: startListening's own final
      // sweep is awaited, so a caller that asked to start watching hears that
      // it could not.
      await expectLater(sharerA.startListening(), throwsA(isA<Exception>()));
      // Long enough for several timer ticks, each of which sweeps and throws.
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }, (error, stack) => unhandled.add(error));

    expect(unhandled, isEmpty,
        reason: 'a background sweep failure escaped as an unhandled async '
            'error. In a test that fails whichever test happens to be running; '
            'in an app it depends on the zone and can take the isolate down. '
            'It must be logged and swallowed; a failed read of the atServer '
            'leaves one owed, which the next periodic sweep makes. Escaped: '
            '$unhandled');

    sharerA.stopListening();
  });

  group('Given a listening client whose held keys are reloaded', () {
    test(
        'when a peer then seals to the key it now holds, then the wake-up '
        'reaches it', () async {
      final kem = SecretSharingAlgos.kemFor(SecretSharingAlgos.xWing)!;
      final reloading = buildSharer('enroll-c', kem.newSeed());
      await reloading.register();
      await reloading.startListening();
      addTearDown(reloading.stopListening);
      final before = reloading.kpid;
      final replacement = kem.newSeed();
      reloading.loadApkamKeys = () async =>
          PersistedApkamKeys.single(encSeed: base64Encode(replacement));

      await reloading.reloadApkamKeys();
      expect(reloading.kpid, isNot(before),
          reason: 'the precondition: it now holds a different key');

      final arrived =
          reloading.receivedEnvelopes.first.timeout(const Duration(seconds: 5));
      await sharerA.sendEnvelope(reloading.myKeyPackage, 'myapp', {'x': 1});

      expect((await arrived).payload, {'x': 1},
          reason: 'this client runs no sync here, so the wake-up is its only '
              'prompt, and it must be listening at the address it now holds '
              'rather than the one it held when it started listening');
    });
  });

  /// Catalogue: features/at_client/late_holder_key_pickup.feature
  group('A running program files a key a holder sends after it asked', () {
    late bool atServerListable;

    /// When set, the next listing of the atServer waits for it.
    Completer<void>? heldListing;

    setUp(() {
      atServerListable = true;
      heldListing = null;
    });

    /// Makes [sharer]'s client one that runs no sync, leaving
    /// `clientRunsSync` at its default: its local store never holds an
    /// envelope, and a scan of the atServer fails while [atServerListable] is
    /// false. Returns what each scan read, in order: true for the atServer.
    List<bool> runsNoSync(TestSharer sharer) {
      final reads = <bool>[];
      when(() => sharer.atClient.getAtKeys(
              regex: any(named: 'regex'),
              showHiddenKeys: any(named: 'showHiddenKeys'),
              useRemoteAtServer: any(named: 'useRemoteAtServer')))
          .thenAnswer((inv) async {
        final remote = inv.namedArguments[#useRemoteAtServer] == true;
        reads.add(remote);
        if (!remote) return <AtKey>[];
        final held = heldListing;
        heldListing = null;
        if (held != null) await held.future;
        if (!atServerListable) {
          throw AtLookUpException('AT0000', 'the atServer cannot be reached');
        }
        final regex = RegExp(inv.namedArguments[#regex] as String);
        return remoteData.keys
            .where(regex.hasMatch)
            .map(AtKey.fromString)
            .toList();
      });
      return reads;
    }

    /// Makes [sharer]'s gets answer with what [answer] returns for a key,
    /// and from the stored data where that is null.
    void getsAnswer(
        TestSharer sharer, Future<AtValue?> Function(String key) answer) {
      when(() => (sharer.atClient as MockAtClient).get(any(),
          getRequestOptions: any(named: 'getRequestOptions'))).thenAnswer(
        (inv) async {
          final keyString = inv.positionalArguments[0].toString();
          final answered = await answer(keyString);
          if (answered != null) return answered;
          final value = remoteData[keyString];
          if (value == null) {
            throw AtKeyNotFoundException('$keyString not found');
          }
          return AtValue()..value = value;
        },
      );
    }

    /// Starts [sharer] listening with its sweep timer held rather than
    /// scheduled, and returns what fires it once, so no periodic sweep runs
    /// unless the test fires one. What it returns completes once the event
    /// queue has run past the keyfile read that precedes the sweep.
    Future<Future<void> Function()> listenWithHeldTimer(
        TestSharer sharer) async {
      sharer.sweepInterval = const Duration(days: 1);
      final held = <({Duration period, void Function() fire})>[];
      await runZoned(sharer.startListening, zoneSpecification:
          ZoneSpecification(
              createPeriodicTimer: (self, parent, zone, period, callback) {
        final timer = _HeldTimer();
        held.add((
          period: period,
          fire: () {
            if (timer.isActive) zone.runUnary(callback, timer);
          }
        ));
        return timer;
      }));
      expect(held.map((t) => t.period), [sharer.sweepInterval],
          reason: 'the precondition: the sweep timer is the one periodic '
              'timer listening creates, and it is held');
      return () async {
        held.single.fire();
        await pumpEventQueue();
      };
    }

    /// Completes with each secret [sharer] files, in order.
    List<Completer<Secret>> filings(TestSharer sharer, int count) {
      final pending = List.generate(count, (_) => Completer<Secret>());
      var next = 0;
      sharer.fileReceivedSecret = (secret) async {
        if (next < pending.length) pending[next++].complete(secret);
      };
      return pending;
    }

    Future<Secret> filed(Completer<Secret> filing, String what) =>
        filing.future.timeout(const Duration(seconds: 20),
            onTimeout: () => throw StateError('$what was never filed'));

    /// Pumps the event queue until [logged] appears in a warning.
    Future<void> untilWarned(String logged) async {
      for (var i = 0; i < 200; i++) {
        if (logs.at('WARNING').any((m) => m.contains(logged))) return;
        await pumpEventQueue();
      }
      throw StateError('nothing warned "$logged"');
    }

    /// The wake-up for [envelopeKey], as the atServer fans it to every
    /// monitor of the Atsign.
    void wakeUpFor(String envelopeKey) =>
        notificationBus.add(AtNotification.empty()
          ..id = 'wake-$envelopeKey'
          ..key = envelopeKey
          ..from = atSign
          ..to = atSign);

    String envelopeTo(TestSharer sharer) => remoteData.keys
        .singleWhere((k) => k.contains('.${sharer.kpid}.__ssenv.'));

    const apskOfB = 'public:_apsk.enroll-b.a.__e@alice';

    /// An envelope B stored for A, with no wake-up sent for it.
    Future<String> storedForA() async {
      sharerB.sendWakeUpNotification = false;
      await sharerB.sendEnvelope(sharerA.myKeyPackage, 'myapp', {'n': 1});
      return envelopeTo(sharerA);
    }

    /// Wakes A for [key], and expects the periodic sweep after the read that
    /// meets it to read the local store, and that read to have warned
    /// [warned] about it and nothing else.
    Future<void> expectRefusedAndNotOwed(String key, String warned,
        List<bool> readsByA, Future<void> Function() tick) async {
      wakeUpFor(key);
      await untilWarned(key);
      await pumpEventQueue();
      expect(readsByA, [false, true],
          reason: 'the wake-up\'s read of the atServer met the envelope');

      await tick();

      expect(readsByA, [false, true, false],
          reason: 'reading the atServer again would only refuse it again, '
              'so the periodic sweep goes back to the local store');
      expect(warningsAbout(key), [contains(warned)],
          reason: 'the premise: the read refused the envelope, for this '
              'reason alone');
      expect(remoteData.containsKey(key), isTrue);
    }

    test(
        'a program that runs no sync files the private a holder started after '
        'its ask answers, with no new message', () async {
      directory.authorize('myapp', 'enroll-a');
      directory.authorize('myapp', 'enroll-b');
      const name = '__rk.1.latehold';
      await sharerB.secretStore.putSecret(
          Secret(namespace: 'myapp', name: name, value: 'PRIVATE'),
          allowReservedName: true);
      final readsByA = runsNoSync(sharerA);
      final [filing] = filings(sharerA, 1);
      await listenWithHeldTimer(sharerA);
      expect(
          await sharerA.requestSecretsFromNamespace('myapp', names: [name]), 1,
          reason: 'A asks B, the one other enrollment, while B is not '
              'running');
      await pumpEventQueue();
      expect(filing.isCompleted, isFalse);

      final sentToA = <String>[];
      final atServerFanOut =
          notificationBus.stream.listen((n) => sentToA.add(n.key));
      addTearDown(atServerFanOut.cancel);
      final notificationsOfA = sharerA.atClient.notificationService;
      clearInteractions(sharerA.atClient);
      clearInteractions(notificationsOfA);

      // B's start-up reads the atServer once, whatever clientRunsSync says.
      await sharerB.sweepOnce(fromRemote: true);

      expect((await filed(filing, 'the private')).value, 'PRIVATE');
      expect(readsByA, [false, true],
          reason: 'one start-up sweep of the local store, then the read of '
              'the atServer that B\'s wake-up started; no periodic sweep ran');
      expect(sentToA, [contains('.${sharerA.kpid}.__ssenv.')],
          reason: 'nothing reached A between B\'s start and the filing but '
              'B\'s wake-up for its answer');
      verifyNever(() => sharerA.atClient.put(any(), any(),
          putRequestOptions: any(named: 'putRequestOptions')));
      verifyNever(() => notificationsOfA.notify(any(),
          waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
          checkForFinalDeliveryStatus:
              any(named: 'checkForFinalDeliveryStatus'),
          encryptValue: any(named: 'encryptValue')));
    });

    test('a wake-up whose read fails is retried by the next periodic sweep',
        () async {
      final readsByA = runsNoSync(sharerA);
      final [filing] = filings(sharerA, 1);
      final tick = await listenWithHeldTimer(sharerA);
      expect(readsByA, [false],
          reason: 'the precondition: with clientRunsSync at its default the '
              'start-up sweep reads the local store');
      await sharerB.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));

      atServerListable = false;
      await sharerB.shareAllSecretsWith(sharerA.myKeyPackage);
      await untilWarned('Background envelope sweep failed');
      expect(readsByA, [false, true],
          reason: 'the wake-up started a read of the atServer, and it failed');
      expect(filing.isCompleted, isFalse);

      atServerListable = true;
      await tick();

      expect(readsByA, [false, true, true],
          reason: 'the wake-up left a read of the atServer owed, so the '
              'periodic sweep reads the atServer and not the local store');
      expect((await filed(filing, 'the private')).value, 'v1');
    });

    test(
        'with no wake-up received, the periodic sweep reads only the local '
        'store', () async {
      final readsByA = runsNoSync(sharerA);
      final tick = await listenWithHeldTimer(sharerA);

      await Future.wait([tick(), tick()]);

      expect(readsByA, [false, false, false],
          reason: 'a start-up sweep and two periodic sweeps, every one of the '
              'local store');
    });

    test(
        'a wake-up that arrives while a read is in flight keeps the next sweep '
        'remote when its own read fails', () async {
      final readsByA = runsNoSync(sharerA);
      final [first, second] = filings(sharerA, 2);
      final tick = await listenWithHeldTimer(sharerA);
      final client = sharerA.atClient as MockAtClient;
      final firstFetched = Completer<String>();
      final releaseFirst = Completer<void>();
      when(() => client.get(any(),
          getRequestOptions: any(named: 'getRequestOptions'))).thenAnswer(
        (inv) async {
          final keyString = inv.positionalArguments[0].toString();
          if (keyString.contains('.__ssenv.') && !firstFetched.isCompleted) {
            firstFetched.complete(keyString);
            await releaseFirst.future;
          }
          final value = remoteData[keyString];
          if (value == null) {
            throw AtKeyNotFoundException('$keyString not found');
          }
          return AtValue()..value = value;
        },
      );
      final one = Secret(namespace: 'myapp', name: 'one', value: 'v1');
      final two = Secret(namespace: 'myapp', name: 'two', value: 'v2');

      await sharerB.shareSecretWith(sharerA.myKeyPackage, one,
          inReplyTo: EnvelopeAddressing.unsolicited);
      final firstKey =
          await firstFetched.future.timeout(const Duration(seconds: 20));
      expect(readsByA, [false, true],
          reason: 'the first wake-up\'s read has listed the atServer and is '
              'fetching the one envelope it found');

      atServerListable = false;
      await sharerB.shareSecretWith(sharerA.myKeyPackage, two,
          inReplyTo: EnvelopeAddressing.unsolicited);
      await untilWarned('Background envelope sweep failed');
      expect(readsByA, [false, true, true],
          reason: 'the second wake-up started its own read, which failed');
      atServerListable = true;

      releaseFirst.complete();
      expect((await filed(first, 'the first private')).value, 'v1');
      for (var i = 0; i < 200 && remoteData.containsKey(firstKey); i++) {
        await pumpEventQueue();
      }
      await pumpEventQueue();
      expect(remoteData.containsKey(firstKey), isFalse,
          reason: 'the first read has completed: it filed and deleted the one '
              'envelope it listed');
      expect(second.isCompleted, isFalse,
          reason: 'it listed before the second answer was stored');

      await tick();

      expect(readsByA, [false, true, true, true],
          reason: 'the first read started before the second wake-up, so its '
              'completing does not answer that wake-up');
      expect((await filed(second, 'the second private')).value, 'v2');
    });

    test(
        'an envelope a read refuses does not keep the atServer read '
        'owed', () async {
      final readsByA = runsNoSync(sharerA);
      final tick = await listenWithHeldTimer(sharerA);
      sharerB.sendWakeUpNotification = false;
      await sharerB.sendEnvelope(sharerA.myKeyPackage, 'myapp', {'n': 1});
      final key = envelopeTo(sharerA);
      final signed =
          SignedEnvelope.fromJson(jsonDecode(remoteData[key]!) as Map);
      final body = Map<String, Object?>.from(signed.payload as Map);
      remoteData[key] = jsonEncode(
          signed.withPayloadJson({...body, 'suite': 'altered'}).toJson());

      wakeUpFor(key);
      await untilWarned(key);
      await pumpEventQueue();
      expect(readsByA, [false, true],
          reason: 'the wake-up\'s read of the atServer met the envelope');

      await tick();

      expect(readsByA, [false, true, false],
          reason: 'reading the atServer again would only refuse it again, '
              'so the periodic sweep goes back to the local store');
      expect(
          warningsAbout(key),
          [
            allOf(contains('failed signature verification'),
                contains('does not verify'))
          ],
          reason: 'the premise: the envelope is refused because its '
              'signature does not verify');
      expect(remoteData.containsKey(key), isTrue);
    });

    test(
        'an envelope sealed to a key the client does not hold does not keep '
        'the atServer read owed', () async {
      final readsByA = runsNoSync(sharerA);
      final tick = await listenWithHeldTimer(sharerA);
      final toA = sharerA.myKeyPackage.bestKeyFor(SecretSharingAlgos.keyAlgos)!;
      final key = 'unheld.0.${toA.kid}.__ssenv.myapp@alice';
      remoteData[key] = await sharerB.wrapAndSignAndJsonEncode(
          SecretEnvelope(
            fromKpid: sharerB.kpid,
            fromEnrollmentId: 'enroll-b',
            toKpid: toA.kid,
            appNamespace: 'myapp',
            suite: SecretSharingAlgos.xWingRfc9180,
            kid: 'unheld',
            sealed: base64Encode(Uint8List(64)),
          ).toJson(),
          type: EnvelopeType.secretEnvelope);

      wakeUpFor(key);
      await untilWarned('which this client does not hold');
      await pumpEventQueue();
      expect(readsByA, [false, true]);

      await tick();

      expect(readsByA, [false, true, false]);
    });

    test('an envelope whose handler fails does not keep the atServer read owed',
        () async {
      final readsByA = runsNoSync(sharerA);
      final tick = await listenWithHeldTimer(sharerA);
      sharerA.fileReceivedSecret =
          (secret) async => throw Exception('the keyfile is not writable');
      await sharerB.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));

      await sharerB.shareAllSecretsWith(sharerA.myKeyPackage);
      await untilWarned('its payload handler failed');
      await pumpEventQueue();
      expect(readsByA, [false, true]);

      await tick();

      expect(readsByA, [false, true, false],
          reason: 'the envelope is kept for the next start, which no read '
              'of the atServer in this process changes');
    });

    test('a read that could not fetch an envelope keeps the atServer read owed',
        () async {
      final readsByA = runsNoSync(sharerA);
      final [filing] = filings(sharerA, 1);
      final tick = await listenWithHeldTimer(sharerA);
      final client = sharerA.atClient as MockAtClient;
      var fetchFails = true;
      when(() => client.get(any(),
          getRequestOptions: any(named: 'getRequestOptions'))).thenAnswer(
        (inv) async {
          final keyString = inv.positionalArguments[0].toString();
          if (keyString.contains('.__ssenv.') && fetchFails) {
            throw AtLookUpException('AT0000', 'the atServer cannot be reached');
          }
          final value = remoteData[keyString];
          if (value == null) {
            throw AtKeyNotFoundException('$keyString not found');
          }
          return AtValue()..value = value;
        },
      );
      await sharerB.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));

      await sharerB.shareAllSecretsWith(sharerA.myKeyPackage);
      await untilWarned('.${sharerA.kpid}.__ssenv.');
      await pumpEventQueue();
      expect(readsByA, [false, true]);
      fetchFails = false;

      await tick();

      expect(readsByA, [false, true, true],
          reason: 'a retry could fetch the envelope, so the read stays owed');
      expect(warningsAbout('.${sharerA.kpid}.__ssenv.'),
          [contains('Could not read envelope')],
          reason: 'the premise: the first read could not fetch it');
      expect((await filed(filing, 'the private')).value, 'v1');
    });

    for (final failure in <String, Exception>{
      'FormatException': const FormatException('the response did not parse'),
      'AtDecryptionException': AtDecryptionException('does not decrypt'),
    }.entries) {
      test(
          'an envelope whose get throws ${failure.key} keeps the atServer '
          'read owed', () async {
        final readsByA = runsNoSync(sharerA);
        final [filing] = filings(sharerA, 1);
        final tick = await listenWithHeldTimer(sharerA);
        final client = sharerA.atClient as MockAtClient;
        var getFails = true;
        when(() => client.get(any(),
            getRequestOptions: any(named: 'getRequestOptions'))).thenAnswer(
          (inv) async {
            final keyString = inv.positionalArguments[0].toString();
            if (keyString.contains('.__ssenv.') && getFails) {
              throw failure.value;
            }
            final value = remoteData[keyString];
            if (value == null) {
              throw AtKeyNotFoundException('$keyString not found');
            }
            return AtValue()..value = value;
          },
        );
        await sharerB.secretStore
            .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));

        await sharerB.shareAllSecretsWith(sharerA.myKeyPackage);
        await untilWarned('.${sharerA.kpid}.__ssenv.');
        await pumpEventQueue();
        expect(readsByA, [false, true]);
        getFails = false;

        await tick();

        expect(readsByA, [false, true, true],
            reason: 'the introduction of late_holder_key_pickup.feature: '
                'only a read that could not fetch an envelope, whatever the '
                'reason, keeps the read owed, and a retry could fetch it');
        expect(warningsAbout('.${sharerA.kpid}.__ssenv.'),
            [contains('Could not read envelope')],
            reason: 'the premise: the first read could not fetch it');
        expect((await filed(filing, 'the private')).value, 'v1');
      });
    }

    test(
        'a read that waits on an envelope another read could not fetch keeps '
        'the atServer read owed', () async {
      final readsByA = runsNoSync(sharerA);
      final [second, first] = filings(sharerA, 2);
      final tick = await listenWithHeldTimer(sharerA);
      final client = sharerA.atClient as MockAtClient;
      final firstFetched = Completer<String>();
      final failFirst = Completer<void>();
      when(() => client.get(any(),
          getRequestOptions: any(named: 'getRequestOptions'))).thenAnswer(
        (inv) async {
          final keyString = inv.positionalArguments[0].toString();
          if (keyString.contains('.__ssenv.') && !firstFetched.isCompleted) {
            firstFetched.complete(keyString);
            await failFirst.future;
            throw AtLookUpException('AT0000', 'the atServer cannot be reached');
          }
          final value = remoteData[keyString];
          if (value == null) {
            throw AtKeyNotFoundException('$keyString not found');
          }
          return AtValue()..value = value;
        },
      );
      final one = Secret(namespace: 'myapp', name: 'one', value: 'v1');
      final two = Secret(namespace: 'myapp', name: 'two', value: 'v2');

      await sharerB.shareSecretWith(sharerA.myKeyPackage, one,
          inReplyTo: EnvelopeAddressing.unsolicited);
      final firstKey =
          await firstFetched.future.timeout(const Duration(seconds: 20));
      sharerB.sendWakeUpNotification = false;
      await sharerB.shareSecretWith(sharerA.myKeyPackage, two,
          inReplyTo: EnvelopeAddressing.unsolicited);
      final secondKey = remoteData.keys.singleWhere(
          (k) => k.contains('.${sharerA.kpid}.__ssenv.') && k != firstKey);
      wakeUpFor(secondKey);
      await pumpEventQueue();
      expect(readsByA, [false, true, true],
          reason: 'the second read, started after the latest wake-up, has '
              'listed both envelopes, and waits on the first read for the '
              'envelope that read is fetching');

      failFirst.complete();
      expect((await filed(second, 'the second private')).value, 'v2');
      await pumpEventQueue();
      expect(warningsAbout(firstKey), [contains('Could not read envelope')],
          reason: 'the premise: the first read could not fetch it');
      expect(remoteData.containsKey(firstKey), isTrue);
      expect(first.isCompleted, isFalse);

      await tick();

      expect(readsByA, [false, true, true, true],
          reason: 'the second read handled its own envelope but not the '
              'first, so a read of the atServer is still owed');
      expect((await filed(first, 'the first private')).value, 'v1');
    });

    test(
        'an envelope whose signer has no _apsk anywhere does not keep the '
        'atServer read owed', () async {
      final readsByA = runsNoSync(sharerA);
      final tick = await listenWithHeldTimer(sharerA);
      final key = await storedForA();
      expect(remoteData.remove(apskOfB), isNotNull,
          reason: 'the premise: B published its _apsk, and now it is gone');
      expect(
          remoteData.keys.where((k) => k.startsWith('public:_apsk.enroll-b.')),
          isEmpty,
          reason: 'and neither revocation nor deletion moved it elsewhere');

      await expectRefusedAndNotOwed(key,
          'enroll-b has no _apsk at .a.__e, .r.__e or .d.__e', readsByA, tick);
    });

    test(
        'an envelope whose signer\'s _apsk is not a string does not keep the '
        'atServer read owed', () async {
      final readsByA = runsNoSync(sharerA);
      final tick = await listenWithHeldTimer(sharerA);
      final key = await storedForA();
      getsAnswer(
          sharerA,
          (k) async => k == apskOfB
              ? (AtValue()..value = Uint8List.fromList([1]))
              : null);

      await expectRefusedAndNotOwed(
          key,
          'The _apsk of @alice enrollment enroll-b is not a string',
          readsByA,
          tick);
    });

    test(
        'an envelope that is not a signed envelope does not keep the atServer '
        'read owed', () async {
      final readsByA = runsNoSync(sharerA);
      final tick = await listenWithHeldTimer(sharerA);
      final key = await storedForA();
      remoteData[key] = 'not an envelope';

      await expectRefusedAndNotOwed(
          key, 'is not a signed envelope', readsByA, tick);
    });

    test(
        'an envelope whose signed body is not a secret envelope does not keep '
        'the atServer read owed', () async {
      final readsByA = runsNoSync(sharerA);
      final tick = await listenWithHeldTimer(sharerA);
      final key = await storedForA();
      remoteData[key] = await sharerB.wrapAndSignAndJsonEncode({'v': 99},
          type: EnvelopeType.secretEnvelope);

      await expectRefusedAndNotOwed(key, 'could not be opened', readsByA, tick);
    });

    test(
        'an envelope whose signer\'s _apsk was withdrawn does not keep the '
        'atServer read owed', () async {
      final readsByA = runsNoSync(sharerA);
      final tick = await listenWithHeldTimer(sharerA);
      final key = await storedForA();
      final apsk = remoteData.remove(apskOfB);
      expect(apsk, isNotNull);
      remoteData['public:_apsk.enroll-b.r.__e@alice'] = apsk!;

      await expectRefusedAndNotOwed(
          key,
          'The signing key of @alice enrollment enroll-b was revoked or '
          'superseded: the atServer moved its _apsk to .r.__e',
          readsByA,
          tick);
    });

    test(
        'the periodic sweep of a client that sets clientRunsSync false reads '
        'the atServer', () async {
      final readsByA = runsNoSync(sharerA);
      sharerA.clientRunsSync = false;
      final tick = await listenWithHeldTimer(sharerA);
      expect(readsByA, [true], reason: 'the start-up sweep reads the atServer');

      await tick();

      expect(readsByA, [true, true],
          reason: 'with no wake-up received, the periodic sweep of a client '
              'that runs no sync still reads the atServer');
    });

    test(
        'an envelope gone between the listing and its read neither keeps the '
        'atServer read owed nor is refused', () async {
      final readsByA = runsNoSync(sharerA);
      final tick = await listenWithHeldTimer(sharerA);
      final key = await storedForA();
      final read = Completer<void>();
      getsAnswer(sharerA, (k) async {
        if (k != key) return null;
        expect(remoteData.remove(key), isNotNull,
            reason: 'the premise: it was listed, and is gone before the get');
        read.complete();
        return null;
      });

      wakeUpFor(key);
      await read.future.timeout(const Duration(seconds: 20));
      await pumpEventQueue();
      expect(readsByA, [false, true]);

      await tick();

      expect(readsByA, [false, true, false],
          reason: 'nothing is left to read, so no read of the atServer is '
              'owed');
      expect(warningsAbout(key), isEmpty,
          reason: 'an envelope another read consumed is not a refusal');
    });

    test(
        'a read that could not fetch the signer\'s _apsk keeps the atServer '
        'read owed', () async {
      final readsByA = runsNoSync(sharerA);
      final [filing] = filings(sharerA, 1);
      final tick = await listenWithHeldTimer(sharerA);
      var apskReachable = false;
      var apskReads = 0;
      getsAnswer(sharerA, (k) async {
        if (k != apskOfB) return null;
        apskReads++;
        if (apskReachable) return null;
        throw AtLookUpException('AT0000', 'the atServer cannot be reached');
      });
      await sharerB.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));

      await sharerB.shareAllSecretsWith(sharerA.myKeyPackage);
      await untilWarned('Could not read envelope');
      await pumpEventQueue();
      expect(readsByA, [false, true]);
      expect(apskReads, 1,
          reason: 'the premise: the read fetched the envelope, and then '
              'failed fetching its signer\'s _apsk');
      expect(filing.isCompleted, isFalse);
      apskReachable = true;

      await tick();

      expect(readsByA, [false, true, true],
          reason: 'a retry could fetch the _apsk, so the read stays owed');
      expect((await filed(filing, 'the private')).value, 'v1');
    });

    test('a read of the local store leaves an owed read of the atServer owed',
        () async {
      final readsByA = runsNoSync(sharerA);
      final [filing] = filings(sharerA, 1);
      final tick = await listenWithHeldTimer(sharerA);
      await sharerB.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));
      atServerListable = false;
      await sharerB.shareAllSecretsWith(sharerA.myKeyPackage);
      await untilWarned('Background envelope sweep failed');
      expect(readsByA, [false, true]);
      atServerListable = true;

      expect(await sharerA.sweepOnce(), 0,
          reason: 'the app\'s own read of the local store completes');
      expect(readsByA, [false, true, false]);

      await tick();

      expect(readsByA, [false, true, false, true],
          reason: 'a read of the local store answers no wake-up');
      expect((await filed(filing, 'the private')).value, 'v1');
    });

    test('an owed read of the atServer survives a stop and start of listening',
        () async {
      final readsByA = runsNoSync(sharerA);
      final [filing] = filings(sharerA, 1);
      await listenWithHeldTimer(sharerA);
      await sharerB.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));
      atServerListable = false;
      await sharerB.shareAllSecretsWith(sharerA.myKeyPackage);
      await untilWarned('Background envelope sweep failed');
      expect(readsByA, [false, true]);
      atServerListable = true;

      sharerA.stopListening();
      final tick = await listenWithHeldTimer(sharerA);
      expect(readsByA, [false, true, false],
          reason: 'the start-up sweep reads where clientRunsSync says');

      await tick();

      expect(readsByA, [false, true, false, true],
          reason: 'the read the wake-up left owed is still owed');
      expect((await filed(filing, 'the private')).value, 'v1');
    });

    test(
        'a read that completes after a later read answered every wake-up does '
        'not owe the atServer another read', () async {
      final readsByA = runsNoSync(sharerA);
      final tick = await listenWithHeldTimer(sharerA);
      final firstListing = Completer<void>();
      heldListing = firstListing;

      wakeUpFor('one.0.${sharerA.kpid}.__ssenv.myapp@alice');
      await pumpEventQueue();
      expect(readsByA, [false, true],
          reason: 'the first wake-up\'s read is listing the atServer');
      wakeUpFor('two.0.${sharerA.kpid}.__ssenv.myapp@alice');
      await pumpEventQueue();
      expect(readsByA, [false, true, true],
          reason: 'the second wake-up\'s read listed nothing and completed');
      firstListing.complete();
      await pumpEventQueue();

      await tick();

      expect(readsByA, [false, true, true, false],
          reason: 'the second read answered both wake-ups, and the first, '
              'which started before the second wake-up, completing later '
              'does not undo that');
    });

    test(
        'a read waiting on an envelope another read was handling when the '
        'client stopped ends as that read did', () async {
      final readsByA = runsNoSync(sharerA);
      final key = await storedForA();
      final fetching = Completer<void>();
      final release = Completer<void>();
      getsAnswer(sharerA, (k) async {
        if (k != key) return null;
        fetching.complete();
        await release.future;
        throw StoppedException('the client stopped');
      });

      final claimant = sharerA.sweepOnce(fromRemote: true);
      await fetching.future.timeout(const Duration(seconds: 20));
      final waiter = sharerA.sweepOnce(fromRemote: true);
      await pumpEventQueue();
      expect(readsByA, [true, true],
          reason: 'both reads listed the envelope; the first is fetching it '
              'and the second waits on that');
      sharerA.stop();
      release.complete();

      final stopped = isA<StoppedException>()
          .having((e) => e.message, 'message', 'the client stopped');
      await expectLater(claimant, throwsA(stopped));
      await expectLater(waiter, throwsA(stopped),
          reason: 'the envelope it waited on was not handled, and the client '
              'has stopped');
    });

    test(
        'a wake-up the atServer holds from while the program\'s monitor was '
        'down is in the replay NotificationReplay.connect asks for, and the '
        'read it starts files the private', () async {
      final client = sharerA.atClient as MockAtClient;
      when(() => client.atSign).thenReturn(atSign.toAtsign());
      when(() => client.getPreferences()).thenReturn(AtClientPreference()
        ..namespace = 'myapp'
        ..monitorAutoStart = false
        ..notificationReplay = const NotificationReplay.connect());
      final service = await NotificationServiceImpl.create(client,
              monitor: _MonitorDown(),
              secondaryAddressFinder: defaultAtDirectory)
          as NotificationServiceImpl;
      addTearDown(service.stopAllSubscriptions);
      when(() => client.notificationService).thenReturn(service);
      final createdBy = DateTime.now().millisecondsSinceEpoch;
      final readsByA = runsNoSync(sharerA);
      final [filing] = filings(sharerA, 1);
      await listenWithHeldTimer(sharerA);

      // NOTE: the atServer stamps a notification when it takes it, and this
      // one must be later than the service's creation, as any real one is.
      while (DateTime.now().millisecondsSinceEpoch <= createdBy) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      final heldByAtServer = <({String key, int epochMillis})>[];
      final atServerTakes = notificationBus.stream.listen((n) => heldByAtServer
              .add((
            key: n.key,
            epochMillis: DateTime.now().millisecondsSinceEpoch
          )));
      addTearDown(atServerTakes.cancel);
      await sharerB.secretStore
          .putSecret(Secret(namespace: 'myapp', name: 'token', value: 'v1'));
      await sharerB.shareAllSecretsWith(sharerA.myKeyPackage);
      await pumpEventQueue();
      expect(heldByAtServer.map((n) => n.key),
          [contains('.${sharerA.kpid}.__ssenv.')],
          reason: 'B answered, and its wake-up is on the atServer');
      expect(readsByA, [false],
          reason: 'the monitor is down, so nothing has told A to read');
      expect(filing.isCompleted, isFalse);

      // The reconnect: the monitor asks for what came after the time the
      // service gives, and the atServer replays what it holds after it.
      final from = (await service.getLastNotificationTime())!;
      final replayed = heldByAtServer.where((n) => n.epochMillis > from);
      expect(
          replayed.map((n) => n.key), [contains('.${sharerA.kpid}.__ssenv.')],
          reason: 'under connect, a reconnect asks from no later than the '
              'service\'s creation, so a wake-up sent while the monitor was '
              'down is replayed');
      for (final n in replayed) {
        await service.handleNotificationReceipt('notification: ${jsonEncode({
              'id': 'replayed-${n.epochMillis}',
              'key': n.key,
              'from': atSign,
              'to': atSign,
              'epochMillis': n.epochMillis,
              'value': null,
              'operation': 'update',
              'messageType': 'MessageType.key',
              AtConstants.isEncrypted: false,
            })}');
      }

      expect((await filed(filing, 'the private')).value, 'v1');
      expect(readsByA, [false, true],
          reason: 'the replayed wake-up started the read that filed it');
    });
  });

  /// Catalogue: features/at_client/kem_keys_add_only.feature, rule "A running
  /// client holds what another process filed".
  group('A running client holds what another process filed', () {
    const enrollmentId = 'enroll-r';
    late WrittenAtKeysIo keysIo;

    /// The counting keyfile the group starts on, which [keysIo] is until a
    /// test moves it.
    late _ReadCountingKeysIo counting;
    late _ReloadCountingSharer running;

    /// The listener [running] registered with the client's sync service.
    SyncProgressListener? syncListener;

    setUp(() async {
      counting = _ReadCountingKeysIo();
      keysIo = counting;
      await keysIo.write(
          atSign,
          await keysHoldingApkam(
                  atSign, enrollmentId, pkamKeyPairFor(atSign, enrollmentId))
              .read(atSign));
    });

    tearDown(() => running.stopListening());

    /// A client of the enrollment on [keysIo], or on [on], whose KEM list is
    /// [algorithms].
    MockAtClient clientOnKeyfile(List<String> algorithms,
        {WrittenAtKeysIo? on}) {
      final client = buildMockClient(enrollmentId);
      when(() => client.atKeysIo).thenReturn(on ?? keysIo);
      when(() => client.getPreferences()).thenReturn(
          AtClientPreference(keyEstablishmentAlgorithms: algorithms));
      final sync = client.syncService;
      when(() => sync.addProgressListener(any())).thenAnswer((inv) {
        syncListener = inv.positionalArguments[0];
      });
      return client;
    }

    /// Files both halves of a fresh [algorithm] keypair for the enrollment,
    /// and returns its kid.
    Future<String> fileKey(String algorithm) async {
      final kem = SecretSharingAlgos.kemFor(algorithm)!;
      final seed = kem.newSeed();
      final publicKey = (await kem.keyPairFromSeed(seed)).publicKey;
      final kid = PackageKey.computeKid(base64Encode(publicKey));
      await keysIo.update(atSign.toAtsign(), (keys) {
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
      return kid;
    }

    /// Another process of the enrollment on the same keyfile, through [on]
    /// when given, whose KEM list is [algorithms]; each key package it
    /// publishes is added to [published].
    KeyPackageMinting anotherProcess(
            List<String> algorithms, List<KeyPackage> published,
            {WrittenAtKeysIo? on}) =>
        KeyPackageMinting(clientOnKeyfile(algorithms, on: on),
            updater: _RecordingUpdater((request) async => published.add(
                KeyPackage.fromPayload(
                    SignedEnvelope.fromJson(request.metadata!['keyPackage']
                            as Map<String, dynamic>)
                        .payload,
                    enrollmentId: enrollmentId))),
            directory: directory);

    /// Every periodic sweep timer [running] has created, in order: one per
    /// time it began listening.
    late List<({_HeldTimer timer, void Function() fire})> held;

    /// Starts [running] on the keyfile, listening with its sweep timers held
    /// rather than scheduled, and returns what fires the live one. Its keys
    /// come from the keyfile, or from [loadApkamKeys] when given.
    Future<void Function()> startRunning(
        {Future<PersistedApkamKeys?> Function()? loadApkamKeys}) async {
      running = _ReloadCountingSharer(
          clientOnKeyfile(const [SecretSharingAlgos.mlKem1024]))
        ..directory = directory
        ..requestAnswerJitter = Duration.zero
        ..sweepInterval = const Duration(days: 1)
        ..loadApkamKeys = loadApkamKeys;
      bindKeyPackageToAtKeys(running,
          keysIo: keysIo, atSign: atSign, enrollmentId: enrollmentId);
      directory.seed(enrollmentId, await running.register());
      held = [];
      await runZoned(running.startListening, zoneSpecification:
          ZoneSpecification(
              createPeriodicTimer: (self, parent, zone, period, callback) {
        final timer = _HeldTimer();
        held.add((
          timer: timer,
          fire: () {
            if (timer.isActive) zone.runUnary(callback, timer);
          }
        ));
        return timer;
      }));
      return () => held.lastWhere((t) => t.timer.isActive).fire();
    }

    /// Fires the periodic sweep through [tick], and returns once that sweep,
    /// or the reload ahead of it, has listed the envelopes it reads.
    Future<void> backgroundSweep(void Function() tick) async {
      final listings = scanRoutedRemote.length;
      tick();
      for (var i = 0; i < 200 && scanRoutedRemote.length == listings; i++) {
        await pumpEventQueue();
      }
      expect(scanRoutedRemote.length, greaterThan(listings),
          reason: 'the precondition: the background sweep listed envelopes');
    }

    test(
        'A running client holds a key another process added, at its next '
        'periodic sweep', () async {
      final mlKem = await fileKey(SecretSharingAlgos.mlKem1024);
      final tick = await startRunning();
      expect(running.heldStatuses, {mlKem: KeyEntryStatus.active},
          reason: 'the precondition: it holds the ML-KEM-1024 key alone');
      final published = <KeyPackage>[];
      await anotherProcess(
              const [SecretSharingAlgos.mlKem1024, SecretSharingAlgos.xWing],
              published)
          .reconcileKeyPackage();
      final xWing = published.single.keys
          .singleWhere((key) => key.alg == SecretSharingAlgos.xWing)
          .kid;
      expect(running.heldKpids, isNot(contains(xWing)),
          reason: 'the precondition: the other process filed and advertised '
              'an X-Wing key this client does not hold yet');

      await backgroundSweep(tick);

      expect(running.heldStatuses,
          {mlKem: KeyEntryStatus.active, xWing: KeyEntryStatus.active},
          reason: 'it holds the X-Wing key');
      expect(running.reloads, 1,
          reason: 'the control for "reloads nothing": a changed keyfile is '
              'reloaded once');
      expect(held, hasLength(2),
          reason: 'and listened at again, now at the new key\'s address too');
      final arrived =
          running.receivedEnvelopes.first.timeout(const Duration(seconds: 5));
      await sharerA.sendEnvelope(published.single, 'myapp', {'x': 'new key'});
      expect(remoteData.keys.where((k) => k.contains('.$xWing.__ssenv.')),
          hasLength(1),
          reason: 'the precondition: the sender sealed to the X-Wing key');
      expect((await arrived).payload, {'x': 'new key'},
          reason: 'it opens an envelope sealed to that key, without a '
              'restart: the wake-up reaches it at the address it now holds');
    });

    test(
        'A running client holds as retired a key another process retired, at '
        'its next periodic sweep', () async {
      final xWing = await fileKey(SecretSharingAlgos.xWing);
      final mlKem = await fileKey(SecretSharingAlgos.mlKem1024);
      final tick = await startRunning();
      sharerA.sendWakeUpNotification = false;
      await sharerA
          .sendEnvelope(running.myKeyPackage, 'myapp', {'x': 'sealed before'});
      expect(remoteData.keys.where((k) => k.contains('.$xWing.__ssenv.')),
          hasLength(1),
          reason: 'the precondition: an envelope sealed to the X-Wing key '
              'waits for the next sweep');
      await anotherProcess(const [SecretSharingAlgos.mlKem1024], [])
          .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing);
      expect(running.heldStatuses[xWing], KeyEntryStatus.active,
          reason: 'the precondition: another process retired the key this '
              'client holds active');
      final opened = <({Object? payload, KeyEntryStatus? xWingHeldAs})>[];
      final sub = running.receivedEnvelopes.listen((received) => opened.add((
            payload: received.payload,
            xWingHeldAs: running.heldStatuses[xWing]
          )));
      addTearDown(sub.cancel);

      await backgroundSweep(tick);
      for (var i = 0; i < 200 && opened.isEmpty; i++) {
        await pumpEventQueue();
      }

      expect(running.heldStatuses,
          {xWing: KeyEntryStatus.retired, mlKem: KeyEntryStatus.active},
          reason: 'it holds that key as retired');
      expect(
          opened.map((o) => o.payload),
          [
            {'x': 'sealed before'}
          ],
          reason: 'and still opens what was sealed to it');
      expect(opened.single.xWingHeldAs, KeyEntryStatus.retired,
          reason: 'holding it retired as it opens it');
    });

    test(
        'A running client on a keyfile in a file holds, at each periodic '
        'sweep, what another handle on that file added and then retired',
        () async {
      final dir = await Directory.systemTemp.createTemp('keyfile_');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/running.atKeys';
      final own = FileAtKeysIo(filePath: (_) => path);
      await own.write(atSign, await keysIo.read(atSign));
      keysIo = own;
      final other = FileAtKeysIo(filePath: (_) => path);
      final mlKem = await fileKey(SecretSharingAlgos.mlKem1024);
      final tick = await startRunning();
      expect(running.heldStatuses, {mlKem: KeyEntryStatus.active},
          reason: 'the precondition: it holds the ML-KEM-1024 key alone');

      final published = <KeyPackage>[];
      await anotherProcess(const [
        SecretSharingAlgos.mlKem1024,
        SecretSharingAlgos.xWing
      ], published, on: other)
          .reconcileKeyPackage();
      final xWing = published.single.keys
          .singleWhere((key) => key.alg == SecretSharingAlgos.xWing)
          .kid;
      expect(running.heldKpids, isNot(contains(xWing)),
          reason: 'the precondition: the other handle filed an X-Wing key '
              'this client does not hold yet');
      await backgroundSweep(tick);

      expect(running.heldStatuses,
          {mlKem: KeyEntryStatus.active, xWing: KeyEntryStatus.active},
          reason: 'it holds the key the other handle added');

      await anotherProcess(const [SecretSharingAlgos.mlKem1024], [], on: other)
          .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing);
      expect(running.heldStatuses[xWing], KeyEntryStatus.active,
          reason: 'the precondition: the other handle retired the key this '
              'client holds active');
      await backgroundSweep(tick);

      expect(running.heldStatuses,
          {mlKem: KeyEntryStatus.active, xWing: KeyEntryStatus.retired},
          reason: 'it holds the key as retired');
    });

    test('A running client whose keyfile has not changed reloads nothing',
        () async {
      await fileKey(SecretSharingAlgos.mlKem1024);
      final tick = await startRunning();
      final reads = counting.reads;

      await backgroundSweep(tick);

      expect(running.reloads, 0, reason: 'nothing is reloaded');
      expect(held, hasLength(1), reason: 'nor is its listener restarted');
      expect(counting.reads - reads, 1,
          reason: 'an unchanged keyfile costs one read of it per sweep');
    });

    test(
        'A running client does not read its keyfile on a wake-up or sync sweep',
        () async {
      final mlKem = await fileKey(SecretSharingAlgos.mlKem1024);
      final tick = await startRunning();
      expect(syncListener, isNotNull,
          reason: 'the precondition: the client listens to sync');
      final published = <KeyPackage>[];
      await anotherProcess(
              const [SecretSharingAlgos.mlKem1024, SecretSharingAlgos.xWing],
              published)
          .reconcileKeyPackage();
      final xWing = published.single.keys
          .singleWhere((key) => key.alg == SecretSharingAlgos.xWing)
          .kid;
      final reads = counting.reads;
      final listings = scanRoutedRemote.length;
      const bursts = 20;
      final envelopeKey = 'x.$mlKem.__ssenv.myapp$atSign';

      for (var i = 0; i < bursts; i++) {
        notificationBus.add(AtNotification.empty()
          ..id = 'wake-$i'
          ..key = envelopeKey
          ..from = atSign
          ..to = atSign);
        syncListener!.onSyncProgressEvent(SyncProgress()
          ..keyInfoList = [
            KeyInfo(envelopeKey, SyncDirection.remoteToLocal, CommitOp.UPDATE)
          ]);
      }
      for (var i = 0;
          i < 2000 && scanRoutedRemote.length < listings + 2 * bursts;
          i++) {
        await pumpEventQueue();
      }

      expect(counting.reads - reads, 0, reason: 'the keyfile is not read');
      expect(scanRoutedRemote.length - listings, 2 * bursts,
          reason: 'the precondition: every wake-up and every sync progress '
              'event started a sweep that listed envelopes');
      expect(running.heldKpids, isNot(contains(xWing)),
          reason: 'and the key another process added is not yet held');

      await backgroundSweep(tick);

      expect(running.heldStatuses,
          {mlKem: KeyEntryStatus.active, xWing: KeyEntryStatus.active},
          reason: 'the key is held from the next periodic sweep');
      expect(counting.reads - reads, 1, reason: 'which reads the keyfile once');
    });

    test(
        'Given a running client whose reload is still running, when the next '
        'periodic sweep arrives, then it starts no second reload and still '
        'sweeps', () async {
      await fileKey(SecretSharingAlgos.mlKem1024);
      final tick = await startRunning();
      final reads = counting.reads;
      final listings = scanRoutedRemote.length;
      final gate = Completer<void>();
      counting.gate = gate;

      tick();
      await pumpEventQueue();
      tick();
      for (var i = 0; i < 200 && scanRoutedRemote.length == listings; i++) {
        await pumpEventQueue();
      }

      expect(counting.reads - reads, 1,
          reason: 'the first tick\'s reload is waiting on the keyfile, and '
              'the second tick starts no reload of its own');
      expect(scanRoutedRemote.length - listings, 1,
          reason: 'the second tick still swept, with the keys held');

      gate.complete();
      for (var i = 0; i < 200 && scanRoutedRemote.length - listings < 2; i++) {
        await pumpEventQueue();
      }
      counting.gate = null;
      expect(scanRoutedRemote.length - listings, 2,
          reason: 'the precondition: the first tick swept once its reload '
              'finished');
      await backgroundSweep(tick);

      expect(counting.reads - reads, 2,
          reason: 'a tick after the reload finished reloads again');
    });

    test(
        'Given a running client whose keys come from its own loadApkamKeys, '
        'when the keyfile files other keys, then its background sweeps reload '
        'nothing and its listener keeps listening', () async {
      await fileKey(SecretSharingAlgos.mlKem1024);
      final tick = await startRunning(
          loadApkamKeys: () async =>
              PersistedApkamKeys.single(encSeed: base64Encode(seedC)));
      final holding = running.heldStatuses;

      await backgroundSweep(tick);
      await backgroundSweep(tick);

      expect(running.heldStatuses, holding,
          reason: 'it holds what its own loadApkamKeys answers');
      expect(running.reloads, 0,
          reason: 'a client compares what it holds with its own source of '
              'keys, so a keyfile it does not load from changes nothing');
      expect(held, hasLength(1),
          reason: 'and its listener is never torn down and set up again, '
              'which would miss what arrives while it is unsubscribed');
    });

    test(
        'Given a running client, when another process retires one of its '
        'keys, then its next periodic sweep holds it retired without '
        'restarting its listener', () async {
      final xWing = await fileKey(SecretSharingAlgos.xWing);
      final mlKem = await fileKey(SecretSharingAlgos.mlKem1024);
      final tick = await startRunning();
      await anotherProcess(const [SecretSharingAlgos.mlKem1024], [])
          .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing);

      await backgroundSweep(tick);

      expect(running.heldStatuses,
          {xWing: KeyEntryStatus.retired, mlKem: KeyEntryStatus.active},
          reason: 'the precondition: it holds the key as retired');
      expect(held, hasLength(1),
          reason: 'a retirement changes a status, not an address, so it '
              'goes on listening where it listened');
    });

    test(
        'Given a running client whose envelope reads fail, when another '
        'process adds a key, then its next periodic sweep holds the key and '
        'warns only that the sweep failed', () async {
      final mlKem = await fileKey(SecretSharingAlgos.mlKem1024);
      final tick = await startRunning();
      final published = <KeyPackage>[];
      await anotherProcess(
              const [SecretSharingAlgos.mlKem1024, SecretSharingAlgos.xWing],
              published)
          .reconcileKeyPackage();
      final xWing = published.single.keys
          .singleWhere((key) => key.alg == SecretSharingAlgos.xWing)
          .kid;
      when(() => running.atClient.getAtKeys(
              regex: any(named: 'regex'),
              showHiddenKeys: any(named: 'showHiddenKeys'),
              useRemoteAtServer: any(named: 'useRemoteAtServer')))
          .thenThrow(Exception('the atServer cannot be reached'));
      logs.records.clear();
      bool sweepFailed() => logs
          .at('WARNING')
          .any((m) => m.startsWith('Background envelope sweep failed'));

      tick();
      for (var i = 0; i < 200 && !sweepFailed(); i++) {
        await pumpEventQueue();
      }

      expect(running.heldStatuses,
          {mlKem: KeyEntryStatus.active, xWing: KeyEntryStatus.active},
          reason: 'it holds the key the other process added');
      expect(
          logs.at('WARNING'),
          [
            startsWith('Background envelope sweep failed'),
          ],
          reason: 'the one warning says the sweep failed; holding the key '
              'did not, so nothing says it could not');
    });

    test(
        'Given a running client whose keyfile cannot be read, then its '
        'background sweeps warn once while it stays unreadable, and again '
        'once it has been read', () async {
      await fileKey(SecretSharingAlgos.mlKem1024);
      final tick = await startRunning();
      Iterable<String> unread() => logs
          .at('WARNING')
          .where((m) => m.contains('the passphrase no longer opens it'));
      logs.records.clear();

      counting.failure = Exception('the passphrase no longer opens it');
      await backgroundSweep(tick);
      await backgroundSweep(tick);
      expect(unread(), hasLength(1),
          reason: 'a keyfile that stays unreadable is warned about once, '
              'not at every sweep');

      counting.failure = null;
      await backgroundSweep(tick);
      counting.failure = Exception('the passphrase no longer opens it');
      await backgroundSweep(tick);
      expect(unread(), hasLength(2),
          reason: 'once a sweep has read it, failing again is warned about '
              'again');
    });
  });
}

/// An atServer accepting every `enroll:update`, handing each to [onUpdate]
/// first.
class _RecordingUpdater extends Fake implements EnrollmentUpdater {
  _RecordingUpdater(this.onUpdate);

  final Future<void> Function(EnrollmentUpdateRequest request) onUpdate;

  @override
  Future<AtEnrollmentResponse> update(
      EnrollmentUpdateRequest request, AtLookUp atLookUp) async {
    await onUpdate(request);
    return AtEnrollmentResponse(
        request.enrollmentId, EnrollmentStatus.approved);
  }
}

/// An in-memory keyfile that counts every read of it, each of which throws
/// [failure] while it is set.
class _ReadCountingKeysIo extends InMemoryAtKeysIo {
  int reads = 0;
  Object? failure;

  /// While set, a read waits for it to complete.
  Completer<void>? gate;

  @override
  FutureOr<AtKeys> read(String atsign) {
    reads++;
    if (failure != null) throw failure!;
    final waiting = gate;
    if (waiting != null) return waiting.future.then((_) => super.read(atsign));
    return super.read(atsign);
  }
}

/// A [TestSharer] that counts how often a reload replaced the keys it holds:
/// a held key whose decapsulation key is not the same object as before was
/// expanded again.
class _ReloadCountingSharer extends TestSharer {
  _ReloadCountingSharer(super.atClient);

  int reloads = 0;

  List<Uint8List?> get _heldSecretKeys =>
      [for (final kid in heldKpids) encKeyFor(kid)?.secretKey];

  @override
  Future<void> reloadApkamKeys() async {
    final before = _heldSecretKeys;
    await super.reloadApkamKeys();
    final after = _heldSecretKeys;
    if (before.length != after.length ||
        [for (var i = 0; i < before.length; i++) identical(before[i], after[i])]
            .contains(false)) {
      reloads++;
    }
  }
}
