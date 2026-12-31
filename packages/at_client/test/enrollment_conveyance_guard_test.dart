import 'dart:convert';

import 'package:at_auth/at_auth.dart';
import 'package:at_chops/at_chops.dart' show MlDsa65PureDartAlgo, XWingKeyPair;
import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/src/crypto/nskey/nskey_seeding.dart'
    show NskeySeeding;
import 'package:at_client/src/enroll/privilege_resolver.dart'
    show EnrollmentPrivilegeResolver;
import 'package:at_client/src/service/enrollment_service_impl.dart';
import 'package:at_client/src/service/envelope_enrollment_conveyance.dart';
import 'package:at_lookup/at_lookup.dart' show AtLookUp;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'package:at_client/src/signing/envelope_signature.dart'
    show SignedEnvelope, apskUri;

import 'test_utils/envelope_tamper.dart';
import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/remote_backed_client.dart';
import 'test_utils/test_keypairs.dart';

/// An approver that counts as fully privileged, so the conveyance under test
/// is the key package read and nothing else.
class _AlwaysPrivileged implements EnrollmentPrivilegeResolver {
  @override
  Future<bool> isFullyPrivileged() async => true;

  @override
  Future<bool> isEnrollmentFullyPrivileged(String enrollmentId) async => true;
}

class _RecordingAtEnrollment extends Mock implements AtEnrollment {
  final List<EnrollmentRequestDecision> approvals = [];

  @override
  Future<AtEnrollmentResponse> approve(
      EnrollmentRequestDecision decision, AtLookUp atLookUp,
      {required ApproverKeyMaterial approverKeys}) async {
    approvals.add(decision);
    return AtEnrollmentResponse(
        decision.enrollmentId, EnrollmentStatus.approved);
  }
}

/// Generation 1 of a root filed under the algorithm this build mints.
final rootSlot1 =
    '${PqSigningRoot.keyIdPrefixFor(PqSigningRoot.rootKeyAlgoToken)}1';

/// Conveying an enrollment's symmetric key seals it from the *approver's* own
/// key package, so an approver that never registered one cannot do it.
void main() {
  const atSign = '@alice';
  const enrolleeId = 'enrollee-1';
  late Map<String, String> remoteData;
  final logs = RecordedLogs();

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(AtKey());
  });
  setUp(() => remoteData = {});

  MockAtClient buildMockClient(String enrollmentId, {PqPosture? posture}) {
    final atClient = buildRemoteBackedMockClient(
        atSign: atSign,
        enrollmentId: enrollmentId,
        remoteData: remoteData,
        posture: posture);
    stubApproverKeys(atClient);
    return atClient;
  }

  /// Stubs `enroll:list` to return one pending enrollment granted [grants] and
  /// carrying [keyPackage] and **no** `encryptedAPKAMSymmetricKey` — the shape
  /// that asks this approver to mint and convey — and, given [approverGrants],
  /// the approver's own record.
  void stubPendingEnrollment(AtClient approver, Object keyPackage,
      {Map<String, String> grants = const {'buzz': 'rw'},
      Map<String, String>? approverGrants}) {
    final key = '$enrolleeId.new.enrollments.__manage$atSign';
    // NOTE: resolve the secondaries first — nesting the call inside `when`
    // would register the stub against the getter itself.
    final secondary = approver.getRemoteSecondary()!;
    if (approverGrants != null) {
      final local = approver.getLocalSecondary()!;
      when(() => local.getEnrollmentDetails())
          .thenAnswer((_) async => enrollmentHolding(approverGrants));
    }
    stubApproveListReads(
        secondary,
        'data:${jsonEncode({
              key: {
                'appName': 'buzz',
                'deviceName': 'pixel',
                'namespace': grants,
                'metadata': {'keyPackage': keyPackage},
              },
              if (approverGrants != null)
                '${approver.enrollmentId}.new.enrollments.__manage$atSign': {
                  'appName': 'at_activate',
                  'deviceName': 'cli',
                  'namespace': approverGrants,
                },
            })}');
  }

  /// An enrollee that has registered, so its `_apsk` is published and the
  /// package it advertises verifies against it.
  Future<SignedEnvelope> advertisedKeyPackage() async {
    final enrollee =
        AtClientSecretSharing.forClient(buildMockClient(enrolleeId));
    await enrollee.register();
    return await enrollee.signedKeyPackagePayload();
  }

  Future<AtEnrollmentResponse> approveWith(AtClient approver,
          {_RecordingAtEnrollment? enrollment}) =>
      EnrollmentServiceImpl(approver, enrollment ?? _RecordingAtEnrollment())
          .approve(EnrollmentRequestDecision.approved(
              enrollmentId: enrolleeId,
              apkamSymmetricKey: AtBytes.fromString(''),
              atSign: atSign));

  group('a key package that is not a key package', () {
    test('is refused before the approval, which cannot be taken back',
        () async {
      final approver = buildMockClient('approver-7');
      await AtClientSecretSharing.forClient(approver).register();
      stubPendingEnrollment(approver, 'this is not an envelope at all');
      final enrollment = _RecordingAtEnrollment();

      await expectLater(
          approveWith(approver, enrollment: enrollment),
          throwsA(isA<AtEnrollmentException>()
              .having((e) => e.message, 'message', contains('is not one'))));

      expect(enrollment.approvals, isEmpty,
          reason: 'nothing can be sealed to it, so approving would spend the '
              'request on a device that could never decrypt anything');
      expect(remoteData.keys.where((k) => k.contains('.__ssenv.')), isEmpty);
    });

    test('a package a newer client wrote is left alone, not refused', () async {
      final approver = buildMockClient('approver-8');
      await AtClientSecretSharing.forClient(approver).register();
      // A signed envelope this version reads, carrying a payload it does not:
      // the shape a client one version ahead advertises. Driven at the
      // conveyance, because the approval that follows checks the signature
      // and this payload is deliberately not the signed one.
      final advertised = (await advertisedKeyPackage()).toJson();
      advertised['payload'] = base64Url
          .encode(utf8.encode(jsonEncode({'v': 99, 'somethingNew': true})))
          .replaceAll('=', '');
      final enrollment = Enrollment()
        ..enrollmentId = enrolleeId
        ..appName = 'buzz'
        ..deviceName = 'pixel'
        ..namespace = {'buzz': 'rw'}
        ..metadata = {'keyPackage': advertised};

      await expectLater(
          EnvelopeEnrollmentConveyance(approver,
                  listEnrollments: ({enrollmentListParams}) async => [],
                  privilege: _AlwaysPrivileged())
              .conveyMintedApkamSymmetricKey(enrollment, 'MINTED'),
          completes,
          reason: 'a version skew is nothing this approver can fix, and '
              'refusing would block approvals across one');
      expect(remoteData.keys.where((k) => k.contains('.__ssenv.')), isEmpty,
          reason: 'and nothing was sealed to a package it cannot read');
    });
  });

  /// The atServer writes the enrollee's `_apsk` at approval, so the check of
  /// the advertised package can miss it once and find it a moment later.
  group('a key package whose _apsk fetch fails transiently', () {
    /// Fails the approver's fetch of the enrollee's `_apsk` for the first
    /// [failures] attempts, then serves what the atServer holds.
    int Function() failApskFetches(MockAtClient approver,
        {required int failures}) {
      var fetches = 0;
      final apsk = apskUri(atSign, enrolleeId);
      when(() => approver.get(
          any(that: predicate<AtKey>((k) => k.toString() == apsk)),
          getRequestOptions: any(named: 'getRequestOptions'))).thenAnswer((_) {
        fetches++;
        if (fetches <= failures) {
          throw AtConnectException(
              'The connection was closed by this client before a response '
              'arrived');
        }
        return Future.value(AtValue()..value = remoteData[apsk]);
      });
      when(() => approver.isStopped).thenReturn(false);
      return () => fetches;
    }

    setUp(() => EnvelopeEnrollmentConveyance.verifyRetryPause = Duration.zero);
    tearDown(() => EnvelopeEnrollmentConveyance.verifyRetryPause =
        const Duration(seconds: 1));

    test('is checked again, and conveyed to once the fetch answers', () async {
      final approver = buildMockClient('approver-5');
      await AtClientSecretSharing.forClient(approver).register();
      stubPendingEnrollment(approver, (await advertisedKeyPackage()).toJson());
      final fetches = failApskFetches(approver, failures: 2);

      await expectLater(approveWith(approver), completes,
          reason: 'two fetches failed and the third answered, all within '
              'the attempts the check is given');
      expect(fetches(), greaterThanOrEqualTo(3),
          reason: 'two failed, the third answered; the conveyance that '
              'follows reads the record again on its own account');
      expect(remoteData.keys.where((k) => k.contains('.__ssenv.')), isNotEmpty,
          reason: 'the secrets were conveyed once the package verified');
    });

    test('is reported unverified once the attempts are spent (control)',
        () async {
      final approver = buildMockClient('approver-6');
      await AtClientSecretSharing.forClient(approver).register();
      stubPendingEnrollment(approver, (await advertisedKeyPackage()).toJson());
      final fetches = failApskFetches(approver, failures: 1000);

      await expectLater(
          approveWith(approver),
          throwsA(isA<EnrollmentConveyanceException>().having(
              (e) => e.keyPackageStatus,
              'keyPackageStatus',
              KeyPackageStatus.unverified)));
      expect(fetches(), EnvelopeEnrollmentConveyance.verifyAttempts,
          reason: 'every attempt was spent before the check was given up');
      expect(
          remoteData.keys.where((k) => k.contains('.__ssenv.')), hasLength(1),
          reason: 'only the minted symmetric key, conveyed before the '
              'approval; nothing that waits on the check went');
    });
  });

  /// Approval seals the approver's own encryption private key and
  /// self-encryption key for the enrollee, so a client that cannot read both
  /// has nothing to seal.
  group('a client that cannot read its own key material', () {
    test('refuses, and leaves the request pending', () async {
      // No `stubApproverKeys` here: this client has no local secondary at all,
      // which is what a client built without a key source looks like.
      final approver = buildRemoteBackedMockClient(
          atSign: atSign, enrollmentId: 'approver-1', remoteData: remoteData);
      stubPendingEnrollment(approver, (await advertisedKeyPackage()).toJson());

      await expectLater(
          approveWith(approver),
          throwsA(isA<AtClientException>().having((e) => e.message, 'message',
              contains('cannot read both of them'))));

      expect(remoteData.keys.where((k) => k.contains('.__ssenv.')), isEmpty,
          reason: 'and nothing was conveyed - at_auth used to refuse this, '
              'and the refusal has to stay on this side of the call now that '
              'approverKeys is required');
    });
  });

  /// A client whose posture configures no post-quantum providers has neither
  /// the providers to mint, seal and convey nor a reason to.
  ///
  /// Approving anyway would flip the record to approved and then fail, leaving
  /// a device authorised and holding none of the material it was authorised
  /// for, with the request spent.
  group('a client configuring no post-quantum providers', () {
    test('refuses a request that asks it to mint, and leaves it pending',
        () async {
      final approver = buildMockClient('approver-1', posture: PqPosture.legacy);
      await AtClientSecretSharing.forClient(approver).register();
      stubPendingEnrollment(approver, (await advertisedKeyPackage()).toJson());

      await expectLater(
          approveWith(approver),
          throwsA(isA<AtClientException>().having((e) => e.message, 'message',
              contains('no post-quantum providers'))));

      expect(remoteData.keys.where((k) => k.contains('.__ssenv.')), isEmpty,
          reason: 'and nothing was conveyed — a refusal that had already '
              'approved would be worse than no refusal at all');
    });

    test('but still approves a request that carries its own wrapped key',
        () async {
      final approver = buildMockClient('approver-2', posture: PqPosture.legacy);
      final secondary = approver.getRemoteSecondary()!;
      stubApproveListReads(
          secondary,
          'data:${jsonEncode({
                '$enrolleeId.new.enrollments.__manage$atSign': {
                  'appName': 'buzz',
                  'deviceName': 'pixel',
                  'namespace': {'buzz': 'rw'},
                  'encryptedAPKAMSymmetricKey': 'rsa-wrapped',
                }
              })}');

      await expectLater(approveWith(approver), completes);
    });

    test('refuses the unanchored-enrollment sweep', () async {
      final sweeper = buildMockClient('sweeper-1', posture: PqPosture.legacy);

      await expectLater(
          EnrollmentServiceImpl(sweeper, _RecordingAtEnrollment())
              .sweepUnanchoredEnrollments(),
          throwsA(isA<AtClientException>().having((e) => e.message, 'message',
              contains('no post-quantum providers'))),
          reason: 'refused in the service rather than only gated in the '
              'startup, because this is a public method a caller reaches '
              'directly — which is how the sweep is driven outside a start');
    });

    test('and a PQ-capable posture is refused neither', () async {
      final approver = buildMockClient('approver-3');
      await AtClientSecretSharing.forClient(approver).register();
      stubPendingEnrollment(approver, (await advertisedKeyPackage()).toJson());

      await expectLater(approveWith(approver), completes);
      await expectLater(
          EnrollmentServiceImpl(approver, _RecordingAtEnrollment())
              .sweepUnanchoredEnrollments(),
          completes);
    });
  });

  test('an approver with no key package is told what to call', () async {
    final approver = buildMockClient('approver-1');
    stubPendingEnrollment(approver, (await advertisedKeyPackage()).toJson());

    await expectLater(
        approveWith(approver),
        throwsA(isA<AtEnrollmentException>()
            .having((e) => e.message, 'message', contains('register()'))),
        reason: 'the approver cannot convey the key the approval would '
            'encrypt under, so the error has to name the fix rather than '
            'surface a Bad state from inside the substrate');
  });

  group('the namespace the envelopes go in', () {
    /// Approves an enrollee granted [grants] as an approver granted
    /// [approverGrants] whose preference namespace is `at_activate`, and
    /// answers the namespaces the envelopes were written in.
    Future<Set<String>> envelopeNamespaces(Map<String, String> grants,
        {required Map<String, String> approverGrants,
        _RecordingAtEnrollment? enrollment}) async {
      final approver = buildMockClient('approver-ns');
      approver.getPreferences().namespace = 'at_activate';
      await AtClientSecretSharing.forClient(approver).register();
      stubPendingEnrollment(approver, (await advertisedKeyPackage()).toJson(),
          grants: grants, approverGrants: approverGrants);

      await approveWith(approver, enrollment: enrollment);

      return {
        for (final key in remoteData.keys)
          if (key.contains('.__ssenv.'))
            key.split('.__ssenv.').last.split('@').first
      };
    }

    test(
        'an enrollment granted only * is conveyed in the approver\'s namespace',
        () async {
      expect(
          await envelopeNamespaces(const {'*': 'rw'},
              approverGrants: const {'*': 'rw', '__manage': 'rw'}),
          {'at_activate'},
          reason: 'a * enrollment may read any namespace, and * itself names '
              'no namespace an envelope can be written in');
    });

    test('an enrollment\'s own namespace comes first', () async {
      expect(
          await envelopeNamespaces(const {'*': 'rw', 'buzz': 'rw'},
              approverGrants: const {'*': 'rw', '__manage': 'rw'}),
          {'buzz'},
          reason: 'the control: the same approver, for an enrollment that '
              'could read at_activate too, writes in the namespace the grant '
              'names rather than in its own');
    });

    test(
        'an approver that may not write its own namespace uses one it was '
        'granted', () async {
      expect(
          await envelopeNamespaces(const {'*': 'rw'},
              approverGrants: const {'__manage': 'rw', 'my_app': 'rw'}),
          {'my_app'},
          reason: 'at_activate is not this approver\'s to write, and the '
              'atServer would refuse the envelope there');
    });

    test(
        'a grant sharing no namespace with the approver is refused before '
        'the approval', () async {
      final enrollment = _RecordingAtEnrollment();
      await expectLater(
          envelopeNamespaces(const {'other': 'rw'},
              approverGrants: const {'__manage': 'rw', 'my_app': 'rw'},
              enrollment: enrollment),
          throwsA(isA<AtEnrollmentException>().having((e) => e.message,
              'message', contains('may read no namespace this approver'))));
      expect(enrollment.approvals, isEmpty,
          reason: 'an approval spent on a device that can be sent nothing '
              'cannot be taken back');
    });
  });

  group('a namespace the approver may not write', () {
    /// Refuses every envelope [approver] writes in [namespace], as the
    /// atServer does for an approver granted only `r` there, and answers the
    /// envelope keys it tried to write, in order.
    List<String> refuseEnvelopesIn(MockAtClient approver, String namespace) {
      final attempted = <String>[];
      when(() => approver.put(any(), any(),
              putRequestOptions: any(named: 'putRequestOptions')))
          .thenAnswer((inv) async {
        final key = inv.positionalArguments[0].toString();
        if (key.contains('.__ssenv.')) attempted.add(key);
        if (key.contains('.__ssenv.$namespace@')) {
          throw AtClientException.message('write to $key refused');
        }
        remoteData[key] = inv.positionalArguments[1];
        return true;
      });
      return attempted;
    }

    MockAtClient approverInAtActivate() {
      final approver = buildMockClient('approver-ns');
      approver.getPreferences().namespace = 'at_activate';
      return approver;
    }

    test('is tried by neither route when its grants say so', () async {
      final approver = approverInAtActivate();
      final sharing = AtClientSecretSharing.forClient(approver);
      await sharing.register();
      final filing =
          NskeyPrivateFiling(keysIo: approver.atKeysIo!, atSign: atSign);
      final pair = await XWingKeyPair.generate();
      for (final namespace in ['shared', 'at_activate']) {
        await filing.store(
            namespace: namespace,
            nskeyKid: nskeyKidOf(pair.publicKeyBytes),
            seed: NskeySeed(pair.privateKeyBytes));
      }
      await NskeySeeding(
              atClient: approver,
              ring: PublishedNskeyKeyRing(approver, privateFiling: filing),
              sharing: sharing,
              privateFiling: filing)
          .hydrateStoreFromFiling(sharing);
      expect(sharing.secretStore.listSecrets(namespace: 'shared'), isNotEmpty,
          reason: 'the control: the approver holds the shared private in its '
              'secret store as well as its keyfile, so each route has it');

      final attempted = refuseEnvelopesIn(approver, 'shared');
      stubPendingEnrollment(approver, (await advertisedKeyPackage()).toJson(),
          grants: const {'*': 'rw'},
          approverGrants: const {'shared': 'r', '*': 'rw', '__manage': 'rw'});

      await expectLater(approveWith(approver), completes,
          reason: 'an approval has already landed when the secrets are '
              'conveyed, so a write the atServer refuses must not fail it');
      expect(attempted.where((k) => k.contains('.__ssenv.shared@')), isEmpty,
          reason: 'the approver holds only r on shared, so neither the '
              'keyfile route nor the secret-store route may try a write '
              'there');
      expect(attempted.where((k) => k.contains('.__ssenv.at_activate@')),
          isNotEmpty,
          reason: 'the control: the approver still conveys in at_activate');
    });

    test('refused by the atServer does not stop the secrets after it',
        () async {
      final approver = approverInAtActivate();
      final sharing = AtClientSecretSharing.forClient(approver);
      await sharing.register();
      await sharing.secretStore.putIfNewer(
          Secret(namespace: 'shared', name: '__nskey.kid1', value: 'c2VlZA=='));
      await sharing.secretStore.putIfNewer(
          Secret(namespace: 'at_activate', name: 'app-secret', value: 'v'));

      final attempted = refuseEnvelopesIn(approver, 'shared');
      // NOTE: the approver's own grants cover every namespace, so nothing is
      // skipped up front: the atServer's refusal is what it meets.
      stubPendingEnrollment(approver, (await advertisedKeyPackage()).toJson(),
          grants: const {'*': 'rw'});

      await expectLater(approveWith(approver), completes,
          reason: 'an approval has already landed when the secrets are '
              'conveyed, so a write the atServer refuses must not fail it');
      final refusedAt =
          attempted.indexWhere((k) => k.contains('.__ssenv.shared@'));
      expect(refusedAt, isNot(-1),
          reason: 'the control: the shared secret was tried, and refused');
      expect(
          attempted
              .skip(refusedAt + 1)
              .where((k) => k.contains('.__ssenv.at_activate@')),
          isNotEmpty,
          reason: 'the secret queued after the refused one still goes');
    });
  });

  test('An approver whose own enrollment record is missing conveys nothing',
      () async {
    final approver = buildMockClient('approver-gone');
    await AtClientSecretSharing.forClient(approver).register();
    final local = approver.getLocalSecondary()!;
    // NOTE: what the local store throws when the keys store records no grants
    // and the atServer has no record for this enrollment.
    when(() => local.getEnrollmentDetails()).thenThrow(AtKeyNotFoundException(
        'Failed to fetch the enrollment record for approver-gone from the '
        'atServer'));
    stubPendingEnrollment(approver, (await advertisedKeyPackage()).toJson());
    final enrollment = _RecordingAtEnrollment();

    await expectLater(approveWith(approver, enrollment: enrollment),
        throwsA(isA<AtException>()));

    expect(remoteData.keys.where((k) => k.contains('.__ssenv.')), isEmpty);
    expect(enrollment.approvals, isEmpty);

    stubApproveListReads(
        approver.getRemoteSecondary()!,
        'data:${jsonEncode({
              '$enrolleeId.new.enrollments.__manage$atSign': {
                'appName': 'buzz',
                'deviceName': 'pixel',
                'namespace': {'buzz': 'rw'},
                'encryptedAPKAMSymmetricKey': 'rsa-wrapped',
                'metadata': {
                  'keyPackage': (await advertisedKeyPackage()).toJson()
                },
              }
            })}');

    await expectLater(
        approveWith(approver, enrollment: enrollment),
        throwsA(isA<EnrollmentConveyanceException>().having(
            (e) => e.response.enrollStatus,
            'approval',
            EnrollmentStatus.approved)));
    expect(enrollment.approvals, hasLength(1),
        reason: 'the control: a request carrying its own key is approved '
            'before anything is conveyed');
    expect(remoteData.keys.where((k) => k.contains('.__ssenv.')), isEmpty);
  });

  test('an approver that has registered conveys the key', () async {
    final approver = buildMockClient('approver-1');
    await AtClientSecretSharing.forClient(approver).register();
    stubPendingEnrollment(approver, (await advertisedKeyPackage()).toJson());

    await approveWith(approver);

    final envelopes = remoteData.keys.where((k) => k.contains('.__ssenv.'));
    expect(envelopes, isNotEmpty,
        reason: 'this is the whole point of the reversal — without an '
            'envelope the enrollment authenticates and can decrypt nothing');
  });

  test('a received per-enrollment secret is never forwarded on', () async {
    final approver = buildMockClient('approver-1');
    final sharing = AtClientSecretSharing.forClient(approver);
    await sharing.register();

    await sharing.secretStore.putSecret(
        Secret(
            namespace: 'buzz',
            name: enrollmentApkamSymmetricKeySecretName,
            value: 'this-enrollment-only'),
        allowReservedName: true);
    await sharing.secretStore.putSecret(
        Secret(namespace: 'buzz', name: 'app-secret', value: 'shareable'));

    final recipient =
        AtClientSecretSharing.forClient(buildMockClient('enrollee-2'));
    final shared = await sharing.shareAllSecretsWith(await recipient.register(),
        approvedNamespaces: {'buzz': 'rw'});

    // NOTE: the envelopes are sealed, so their bodies cannot show whether the
    // secret was forwarded — the count is the observable.
    expect(shared, 1,
        reason: 'the app secret goes and the per-enrollment one does not — '
            'material addressed to a single enrollment must not reach the '
            'next one it approves, and the namespace check alone would let it '
            'through since both live in buzz');
  });

  group('the signing root private', () {
    /// An approver that genuinely holds a published root's private, so a test
    /// of the privilege gate cannot pass merely because there was nothing to
    /// convey; with [holdsRoot] false, its keyfile holds no root private.
    Future<MockAtClient> rootHoldingApprover({bool holdsRoot = true}) async {
      final approver = buildMockClient('approver-1');
      final root = await MlDsa65PureDartAlgo().generateKeyPair();
      remoteData['public:${PqSigningRoot.recordName}$atSign'] =
          jsonEncode(apskAdvertisement(keys: [
        ApskSigningKey.forPublicKey(
            alg: PqSigningRoot.rootKeyAlgo, pub: base64Encode(root.publicKey))
      ]));
      final authentication = pkamKeyPairFor(atSign, 'approver-1');
      final keys = AtKeys();
      if (holdsRoot) {
        keys.addKey(CryptographicMaterial(
          keyId: rootSlot1,
          role: CryptographicMaterialRole.privateSigning,
          algorithm: CryptographicMaterialAlgorithm.mlDsa65,
          bytes: AtBytes(root.secretKey),
          createdAt: DateTime.now().toUtc(),
        ));
      }
      keys.fileApkamMaterial(
          enrollmentId: 'approver-1',
          algorithm: CryptographicMaterialAlgorithm.rsa2048,
          publicKey: authentication.atPublicKey.publicKey,
          privateKey: authentication.atPrivateKey.privateKey);
      final io = InMemoryAtKeysIo();
      await io.write(atSign, keys);
      when(() => approver.atKeysIo).thenReturn(io);
      await AtClientSecretSharing.forClient(approver).register();
      return approver;
    }

    /// Approves an enrollment granted [namespaces] and returns how many
    /// envelopes were sealed to it.
    Future<int> envelopeCountFor(Map<String, String> namespaces,
        {bool recordPublished = true, bool holdsRoot = true}) async {
      remoteData.clear();
      final approver = await rootHoldingApprover(holdsRoot: holdsRoot);
      if (!recordPublished) {
        remoteData.remove('public:${PqSigningRoot.recordName}$atSign');
      }
      final key = '$enrolleeId.new.enrollments.__manage$atSign';
      // NOTE: built once — `enroll:list` is read twice per approval, and a
      // fresh enrollee each time would publish a different `_apsk` and sign
      // the package with a different key.
      final keyPackage = await advertisedKeyPackage();
      final secondary = approver.getRemoteSecondary()!;
      stubApproveListReads(
          secondary,
          'data:${jsonEncode({
                key: {
                  'appName': 'buzz',
                  'deviceName': 'pixel',
                  'namespace': namespaces,
                  'encryptedAPKAMSymmetricKey': 'rsa-wrapped',
                  'metadata': {'keyPackage': keyPackage},
                }
              })}');

      await EnrollmentServiceImpl(approver, _RecordingAtEnrollment()).approve(
          EnrollmentRequestDecision.approved(
              enrollmentId: enrolleeId,
              apkamSymmetricKey:
                  AtBytes.fromString(base64Encode(utf8.encode('wrapped'))),
              atSign: atSign));

      return remoteData.keys.where((k) => k.contains('.__ssenv.')).length;
    }

    test('reaches a fully privileged enrollment and no other', () async {
      final privileged =
          await envelopeCountFor({'*': 'rw', '__manage': 'rw', 'buzz': 'rw'});
      final scoped = await envelopeCountFor({'buzz': 'rw'});

      expect(privileged, scoped + 1,
          reason: 'the root vouches for every enrollment on the atSign, so a '
              'namespace-scoped one must never hold it — and the approver '
              'held a private in both runs, so the difference is the privilege '
              'gate rather than there having been nothing to send');
    });

    test('is reported as not sent when no active root is listed', () async {
      const privileged = {'*': 'rw', '__manage': 'rw', 'buzz': 'rw'};
      Iterable<String> unsent() => logs
          .at('WARNING')
          .where((m) => m.startsWith('Did not convey the signing root'));
      logs.records.clear();
      final withRecord = await envelopeCountFor(privileged);
      expect(unsent(), isEmpty,
          reason: 'the control: the record lists the root, so the private '
              'is sent and nothing is reported');

      final withoutRecord =
          await envelopeCountFor(privileged, recordPublished: false);

      expect(withoutRecord, withRecord - 1,
          reason: 'the root private is the envelope that is not sent');
      expect(unsent(), hasLength(1),
          reason: 'the approver holds a root private and sent none, so it '
              'says so');
      expect(unsent().single, contains('at its next start'));

      logs.records.clear();
      final holdingNone = await envelopeCountFor(privileged,
          recordPublished: false, holdsRoot: false);
      expect(holdingNone, withoutRecord,
          reason: 'the same approval ran, conveying everything but the root');
      expect(unsent(), isEmpty,
          reason: 'an approver holding no root private has nothing it could '
              'have sent, so it reports nothing');
    });

    test('classifies privilege from the granted namespaces', () {
      expect(
          EnrollmentServiceImpl.isFullyPrivileged(
              {'*': 'rw', '__manage': 'rw'}),
          isTrue);
      expect(EnrollmentServiceImpl.isFullyPrivileged({'*': 'rw'}), isFalse,
          reason: 'approving is a __manage power; * alone is not the class '
              'that holds the root');
      expect(
          EnrollmentServiceImpl.isFullyPrivileged({'*': 'r', '__manage': 'rw'}),
          isFalse,
          reason: 'read-only on * is not full privilege');
      expect(EnrollmentServiceImpl.isFullyPrivileged(null), isFalse);
    });
  });

  test('a tampered key package is refused through the real conveyance',
      () async {
    final approver = buildMockClient('approver-1');
    await AtClientSecretSharing.forClient(approver).register();
    // NOTE: the verifier reads the signature inside the signatures entry, so
    // overwriting a top-level `signature` member would leave the real one
    // intact and the "tampered" package would still verify.
    final tampered = (await advertisedKeyPackage())
        .withEntryMember('signature', b64u('not the signature'));
    stubPendingEnrollment(approver, tampered.toJson());

    await expectLater(
        approveWith(approver),
        throwsA(isA<EnrollmentConveyanceException>().having(
            (e) => e.keyPackageStatus,
            'keyPackageStatus',
            KeyPackageStatus.rejected)),
        reason: 'this drives the whole chain — the real verification '
            'classifies the tampered signature as rejected, the real '
            'conveyance reports it, and approve() refuses with the response '
            'riding — where the seam test above it only pins the policy '
            'against a fake');
  });

  test('the guard does not fire when there is nothing to convey', () async {
    final approver = buildMockClient('approver-1');
    final key = '$enrolleeId.new.enrollments.__manage$atSign';
    final secondary = approver.getRemoteSecondary()!;
    stubApproveListReads(
        secondary,
        'data:${jsonEncode({
              key: {
                'appName': 'buzz',
                'deviceName': 'pixel',
                'namespace': {'buzz': 'rw'},
                'encryptedAPKAMSymmetricKey': 'rsa-wrapped',
              }
            })}');

    await expectLater(approveWith(approver), completes,
        reason: 'an unregistered approver must still be able to approve a '
            'legacy enrollment exactly as before — the new requirement '
            'applies only where conveyance actually happens');
  });
}
