import 'dart:async' show Completer, FutureOr, TimeoutException;
import 'dart:convert';
import 'dart:typed_data';

import 'package:at_auth/at_auth.dart'
    show
        AtEnrollmentResponse,
        AtKeys,
        AtKeysIo,
        CryptographicMaterial,
        CryptographicMaterialRole,
        GeneratedAtKeysIo,
        InMemoryAtKeysIo,
        KeyEntryStatus,
        CryptographicMaterialStatus;
import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart'
    show AtClientSecretSharing, EnrollmentUpdateRequest, EnrollmentUpdater;
import 'package:at_client/src/secret_sharing/enrollment_directory.dart'
    show EnrollmentDirectory, KeyPackageStatus, NamespaceMember;
import 'package:at_client/src/secret_sharing/key_package.dart'
    show KeyPackage, PackageKey;
import 'package:at_client/src/secret_sharing/key_package_minting.dart'
    show KeyPackageMinting;
import 'package:at_client/src/secret_sharing/key_package_persistence.dart'
    show bindKeyPackageToAtKeys;
import 'package:at_client/src/secret_sharing/key_package_registration.dart'
    show PersistedApkamKeys, PersistedEncKey;
import 'package:at_client/src/signing/envelope_signature.dart'
    show EnvelopeType, SignedEnvelope, verifyEnvelope;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/test_keypairs.dart';
import 'test_utils/ml_dsa_keyfile.dart';

class MockAtClient extends Mock implements AtClient {}

/// Answers `listForNamespace` from [members], or throws [failure], once it
/// has run [afterNextList], as another program acting while the atServer
/// answers would.
class _Directory implements EnrollmentDirectory {
  List<NamespaceMember> members = [];
  Object? failure;
  Future<void> Function()? afterNextList;
  final asked = <String>[];

  @override
  Future<List<NamespaceMember>> listForNamespace(String namespace,
      {Set<String> excludeEnrollmentIds = const {}}) async {
    asked.add(namespace);
    if (failure != null) throw failure!;
    final answer = members;
    final after = afterNextList;
    afterNextList = null;
    await after?.call();
    return answer;
  }

  @override
  Future<DateTime?> lastRevokedAt(String namespace) async => null;
}

class MockEnrollmentUpdater extends Mock implements EnrollmentUpdater {}

/// An in-memory keyfile that counts every read of it, every update of it and
/// every write to it. It runs [beforeNextUpdate] once, ahead of the next
/// [update], as another process holding the keyfile's lock first would, and
/// [afterNextUpdate] once, after it, as another process taking the lock next
/// would. [betweenRunsOfNextUpdate] makes the next [update] run its change
/// twice, as a store may: once on a copy, then, after the callback, on a
/// fresh read.
class _CountingKeysIo extends InMemoryAtKeysIo {
  int reads = 0;
  int updates = 0;
  int writes = 0;
  Future<void> Function()? beforeNextUpdate;
  Future<void> Function()? afterNextUpdate;
  Future<void> Function()? betweenRunsOfNextUpdate;

  @override
  FutureOr<AtKeys> read(String atsign) {
    reads++;
    return super.read(atsign);
  }

  @override
  Future<void> update(
      Atsign atsign, FutureOr<bool> Function(AtKeys keys) mutate) async {
    updates++;
    final first = beforeNextUpdate;
    beforeNextUpdate = null;
    await first?.call();
    final between = betweenRunsOfNextUpdate;
    betweenRunsOfNextUpdate = null;
    if (between != null) {
      final stored = await super.read(atsign.toString());
      await mutate(AtKeys.fromJson(
          jsonDecode(jsonEncode(stored.toJson())) as Map<String, dynamic>));
      await between();
    }
    await super.update(atsign, mutate);
    final after = afterNextUpdate;
    afterNextUpdate = null;
    await after?.call();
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

/// A key source that generates keys rather than persisting them.
class _GeneratedKeysIo extends GeneratedAtKeysIo {
  @override
  AtKeys read(String atsign) => AtKeys();

  @override
  AtKeys generateKeys(String publicKeyId) => AtKeys();
}

/// An enrollment amending its own advertised key package.
///
/// Ordering is the property that matters most: an encapsulation key advertised
/// before its private half is filed makes every sender reading the
/// advertisement in that window seal data to a key nobody holds, and those
/// writes are durable — [heldWhenPublished] is what lets a test tell the two
/// orders apart rather than merely observe that both happened.
///
/// Catalogue: features/at_client/kem_keys_add_only.feature, rules "Start-up
/// only adds" and "A program retires a KEM key by asking".
void main() {
  const atSign = '@alice';
  const enrollmentId = 'enroll-a';

  late MockAtClient atClient;
  late MockEnrollmentUpdater enrollment;
  late MockAtLookUp atLookUp;
  late RsaKeyPair apkamPair;
  late InMemoryAtKeysIo keysIo;

  late List<EnrollmentUpdateRequest> updates;

  /// The kpids the keyfile held when each update was sent, so a test can tell
  /// "advertised, then filed" from "filed, then advertised".
  late List<Set<String>> heldWhenPublished;

  Future<List<CryptographicMaterial>> encMaterials(
      {String part = CryptographicMaterialRole.publicEncapsulation}) async {
    final keys = await keysIo.read(atSign);
    // NOTE: not scoped by enrollment id: [fileHeldKey] files a pair untagged
    // unless asked, and anything minted later is tagged.
    return keys.keys.where((m) => m.role == part).toList();
  }

  Future<Set<String>> heldKpids() async =>
      (await encMaterials()).map((m) => m.keyId).toSet();

  /// The key package the last `enroll:update` advertised, verified against
  /// `_apsk` the way a peer does before sealing anything to it.
  ///
  /// The enrollment holds no signing key of its own in these rows, so `_apsk`
  /// is the bare APKAM public key.
  Future<KeyPackage> advertised() async {
    final envelope = SignedEnvelope.fromJson(
        updates.last.metadata!['keyPackage'] as Map<String, dynamic>);
    await verifyEnvelope(envelope,
        signerAtSign: atSign,
        signerPublicKey: apkamPair.atPublicKey.publicKey,
        expecting: EnvelopeType.keyPackage);
    return KeyPackage.fromPayload(envelope.payload, enrollmentId: enrollmentId);
  }

  /// Files an already-held encapsulation keypair, as an enrollment created
  /// under [algorithm] would carry.
  ///
  /// [tagged] false files the pair without an enrollment id, the shape only
  /// an older keyfile holds: every submit path files a first key package
  /// under the enrollment id the atServer assigns.
  Future<String> fileHeldKey(String algorithm,
      {bool tagged = false,
      CryptographicMaterialStatus status =
          CryptographicMaterialStatus.active}) async {
    final kem = SecretSharingAlgos.kemFor(algorithm)!;
    final seed = kem.newSeed();
    final pair = await kem.keyPairFromSeed(seed);
    final kpid = PackageKey.computeKid(base64Encode(pair.publicKey));
    final materialAlgo = SecretSharingAlgos.materialAlgoFor(algorithm)!;
    await keysIo.update(atSign.toAtsign(), (keys) {
      keys.addKey(CryptographicMaterial(
        enrollmentId: tagged ? enrollmentId : null,
        keyId: kpid,
        role: CryptographicMaterialRole.publicEncapsulation,
        algorithm: materialAlgo,
        bytes: AtBytes(pair.publicKey),
        createdAt: DateTime.now().toUtc(),
        status: status,
      ));
      keys.addKey(CryptographicMaterial(
        enrollmentId: tagged ? enrollmentId : null,
        keyId: kpid,
        role: CryptographicMaterialRole.privateDecapsulation,
        algorithm: materialAlgo,
        bytes: AtBytes(seed),
        createdAt: DateTime.now().toUtc(),
        status: status,
      ));
      return true;
    });
    return kpid;
  }

  /// The atServer accepting an `enroll:update`, recording what it carried.
  Future<AtEnrollmentResponse> accept(Invocation i) async {
    updates.add(i.positionalArguments[0] as EnrollmentUpdateRequest);
    heldWhenPublished.add(await heldKpids());
    return AtEnrollmentResponse(enrollmentId, EnrollmentStatus.approved);
  }

  void configure(List<String> algorithms) {
    when(() => atClient.getPreferences())
        .thenReturn(AtClientPreference(keyEstablishmentAlgorithms: algorithms));
  }

  final logs = RecordedLogs();

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(AtKey());
    registerFallbackValue(EnrollmentUpdateRequest(
        enrollmentId: 'fallback', metadata: const {'a': 'b'}));
    registerFallbackValue(MockAtLookUp());
  });

  setUp(() async {
    apkamPair = pkamKeyPairFor(atSign, enrollmentId);
    // Flat, as an OTP-enrolled rsa2048 keyfile is: the enrollment's typed
    // section starts empty, and filling it is what the minter does.
    keysIo = keysHoldingApkam(atSign, null, apkamPair);
    updates = [];
    heldWhenPublished = [];

    atClient = MockAtClient();
    when(() => atClient.getCurrentAtSign()).thenReturn(atSign);
    when(() => atClient.atKeysIo).thenReturn(keysIo);
    configure(const [SecretSharingAlgos.xWing]);

    final remoteSecondary = MockRemoteSecondary();
    atLookUp = MockAtLookUp();
    when(() => atClient.getRemoteSecondary()).thenReturn(remoteSecondary);
    when(() => remoteSecondary.atLookUp).thenReturn(atLookUp);
    when(() => atClient.enrollmentId).thenReturn(enrollmentId);

    enrollment = MockEnrollmentUpdater();
    when(() => enrollment.update(any(), any())).thenAnswer(accept);
  });

  KeyPackageMinting minter() =>
      KeyPackageMinting(atClient, updater: enrollment);

  group('what it does not do', () {
    test('an enrollment already holding what the list names does nothing',
        () async {
      await fileHeldKey(SecretSharingAlgos.xWing);

      final reconciled = await minter().reconcileKeyPackage();

      expect(reconciled, isEmpty);
      expect(updates, isEmpty,
          reason: 'this is every start after the first, and a package '
              'republished on each one is a durable record rewritten to say '
              'what it already says');
    });

    test('a client with no key source mints nothing', () async {
      // NOTE: a minted key that cannot be filed is one peers seal to and this
      // client can never open.
      when(() => atClient.atKeysIo).thenReturn(null);
      configure(const [SecretSharingAlgos.mlKem1024]);

      final reconciled = await minter().reconcileKeyPackage();

      expect(reconciled, isEmpty);
      expect(updates, isEmpty);
    });

    test('an unenrolled client mints nothing', () async {
      // NOTE: enroll:update is self-only, so a client that can name no
      // enrollment can name no record to amend.
      when(() => atClient.enrollmentId).thenReturn(null);
      configure(const [SecretSharingAlgos.mlKem1024]);

      final reconciled = await minter().reconcileKeyPackage();

      expect(reconciled, isEmpty);
      expect(updates, isEmpty);
      expect(await heldKpids(), isEmpty,
          reason: 'nothing may be filed either: a key this client cannot '
              'advertise is one no sender can reach');
    });
  });

  group('gaining a key', () {
    test('a second algorithm is minted, filed and advertised beside the first',
        () async {
      final first = await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      configure(const [SecretSharingAlgos.xWing, SecretSharingAlgos.mlKem1024]);

      final reconciled = await minter().reconcileKeyPackage();

      expect(reconciled, [SecretSharingAlgos.mlKem1024]);

      final package = await advertised();
      expect(package.keys.map((k) => k.alg).toSet(),
          {SecretSharingAlgos.xWing, SecretSharingAlgos.mlKem1024});
      expect(
          package.keys.every((k) => k.status == KeyEntryStatus.active), isTrue);
      expect(package.keys.map((k) => k.kid), contains(first),
          reason: 'the key already advertised keeps its address — an '
              'enrollment that gained a key has not moved');
      expect(await heldKpids(), hasLength(2));
    });

    test('an amendment conveys nothing over the wire', () async {
      // NOTE: `put` is stubbed to record rather than left unstubbed — an
      // unstubbed call throws, and the failure would name the mock rather
      // than a conveyance.
      final written = <String>[];
      when(() => atClient.put(any(), any())).thenAnswer((i) async {
        written.add((i.positionalArguments[0] as AtKey).toString());
        return true;
      });

      await fileHeldKey(SecretSharingAlgos.xWing);
      configure(const [SecretSharingAlgos.xWing, SecretSharingAlgos.mlKem1024]);

      final reconciled = await minter().reconcileKeyPackage();

      expect(reconciled, [SecretSharingAlgos.mlKem1024],
          reason: 'the control: the amendment must actually have happened, or '
              'writing nothing is not evidence of anything');
      expect(written, isEmpty,
          reason: 'an amendment files locally and advertises through '
              'enroll:update — it must not write a record. A conveyance here '
              'would re-seal to a holder that already has the plaintext');
    });

    test('the private half is filed BEFORE the advertisement goes out',
        () async {
      await fileHeldKey(SecretSharingAlgos.xWing);
      configure(const [SecretSharingAlgos.xWing, SecretSharingAlgos.mlKem1024]);

      await minter().reconcileKeyPackage();

      expect(heldWhenPublished, hasLength(1));
      final advertisedKids =
          (await advertised()).keys.map((k) => k.kid).toSet();
      expect(heldWhenPublished.single, containsAll(advertisedKids),
          reason: 'every kid the advertisement names was already in the '
              'keyfile at the moment it was sent');
    });

    test('the minted private half re-derives the advertised public key',
        () async {
      // NOTE: a filed seed that does not reproduce the advertised key is an
      // address this client answers at and cannot open, and it looks healthy
      // until the first secret arrives.
      configure(const [SecretSharingAlgos.mlKem1024]);

      await minter().reconcileKeyPackage();

      final privates = await encMaterials(
          part: CryptographicMaterialRole.privateDecapsulation);
      final seed = Uint8List.fromList(privates.single.bytes.bytes);
      final pair =
          await SecretSharingAlgos.kemFor(SecretSharingAlgos.mlKem1024)!
              .keyPairFromSeed(seed);

      expect(
          base64Encode(pair.publicKey), (await advertised()).keys.single.pub);
    });

    test('the advertisement is signed by the key _apsk names', () async {
      // NOTE: advertised() throws unless the signature verifies, so reaching
      // a package at all is the assertion.
      configure(const [SecretSharingAlgos.mlKem1024]);

      await minter().reconcileKeyPackage();

      expect((await advertised()).keys, hasLength(1));
    });

    test(
        "Every envelope at_client signs names its signer's Atsign: a key "
        'package at enroll:update through KeyPackageMinting', () async {
      configure(const [SecretSharingAlgos.mlKem1024]);

      await minter().reconcileKeyPackage();

      final envelope = SignedEnvelope.fromJson(
          updates.last.metadata!['keyPackage'] as Map<String, dynamic>);
      expect(envelope.signatures.map((s) => s.iss).toSet(), {atSign});
      expect(envelope.signerAtSign, atSign);
    });

    test('only metadata is named, so the grant cannot widen', () async {
      configure(const [SecretSharingAlgos.mlKem1024]);

      await minter().reconcileKeyPackage();

      final request = updates.single;
      expect(request.enrollmentId, enrollmentId);
      expect(request.metadata!.keys, ['keyPackage']);
      expect(request.apkamPublicKey, isNull);
      expect(request.signingKeys, isNull);
      expect(request.apskLegacy, isNull);
    });
  });

  group('a key the list omits, or that is not active', () {
    test('a keyfile status this build cannot read is republished verbatim',
        () async {
      // NOTE: the advertisement is rewritten whole on every reconcile, so a
      // status token this build cannot read must cross unchanged rather than
      // be narrowed to one of the two values it knows.
      final unreadable = await fileHeldKey(SecretSharingAlgos.xWing,
          tagged: true, status: CryptographicMaterialStatus.of('revoked'));
      final live =
          await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      configure(const [SecretSharingAlgos.xWing, SecretSharingAlgos.mlKem1024]);

      final reconciled = await minter().reconcileKeyPackage();
      expect(reconciled, [SecretSharingAlgos.xWing]);

      final package = await advertised();
      final byKid = {for (final k in package.keys) k.kid: k};
      expect(byKid.keys, contains(unreadable));
      expect(byKid[unreadable]!.status, 'revoked',
          reason: 'raw literal: the token the keyfile holds is the token the '
              'record gets, so an older build cannot weaken it');
      expect(byKid[unreadable]!.offeredForNewOperations, isFalse);
      expect(byKid[live]!.status, KeyEntryStatus.active);
      expect(package.bestKeyFor(const [SecretSharingAlgos.xWing])!.kid,
          isNot(unreadable),
          reason: 'and nothing new is sealed to it - the freshly minted '
              'X-Wing key is the address for that algorithm now');
    });

    test(
        'a list naming only an algorithm the enrollment lacks adds its key and '
        'leaves the held one active', () async {
      final held = await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      configure(const [SecretSharingAlgos.mlKem1024]);

      final reconciled = await minter().reconcileKeyPackage();

      expect(reconciled, [SecretSharingAlgos.mlKem1024]);
      final package = await advertised();
      expect({
        for (final k in package.keys) k.alg: k.status
      }, {
        'x-wing': 'active',
        'ml-kem-1024': 'active',
      });
      expect(package.keys.map((k) => k.kid), contains(held),
          reason: 'the held key keeps its address: a start adds keys and '
              'retires none, so what peers already seal to still reaches '
              'this enrollment');
    });
  });

  group('a published package that does not match the keyfile', () {
    late _Directory directory;

    KeyPackageMinting checking() =>
        KeyPackageMinting(atClient, updater: enrollment, directory: directory);

    NamespaceMember member(String id, KeyPackageStatus status,
            {KeyPackage? keyPackage}) =>
        NamespaceMember(
            enrollmentId: id,
            access: 'rw',
            keyPackage: keyPackage,
            keyPackageStatus: status);

    /// The package the atServer serves for this enrollment, naming exactly
    /// what the keyfile holds, or [keys] in its place.
    Future<KeyPackage> served({List<PackageKey>? keys}) async => KeyPackage(
          enrollmentId: enrollmentId,
          createdAt: DateTime.utc(2026),
          keys: keys ??
              KeyPackageMinting.advertisedKeysIn(
                  await keysIo.read(atSign), enrollmentId),
        );

    setUp(() {
      directory = _Directory();
      when(() => atClient.getPreferences()).thenReturn(AtClientPreference(
          keyEstablishmentAlgorithms: const [SecretSharingAlgos.xWing])
        ..namespace = 'buzz');
    });

    test('is signed again with the same keys, under the key _apsk names',
        () async {
      final kpid = await fileHeldKey(SecretSharingAlgos.xWing);
      directory.members = [member(enrollmentId, KeyPackageStatus.rejected)];

      final reconciled = await checking().reconcileKeyPackage();

      expect(directory.asked, ['buzz'],
          reason: 'read through the client\'s own namespace, where its '
              'package is registered');
      expect(updates, hasLength(1),
          reason: 'a package every peer refuses leaves the enrollment '
              'unreachable, so it is republished rather than left');
      expect((await advertised()).keys.map((k) => k.kid), [kpid],
          reason: 'the same key, now under a signature that verifies — '
              'advertised() throws unless it does');
      expect(await heldKpids(), {kpid}, reason: 'nothing is minted');
      expect(reconciled, isEmpty);
    });

    test('control: a package naming what the keyfile holds is left alone',
        () async {
      await fileHeldKey(SecretSharingAlgos.xWing);
      directory.members = [
        member(enrollmentId, KeyPackageStatus.present,
            keyPackage: await served())
      ];

      await checking().reconcileKeyPackage();

      expect(directory.asked, ['buzz']);
      expect(updates, isEmpty);
    });

    test('a key filed but never published is published', () async {
      await fileHeldKey(SecretSharingAlgos.xWing);
      final advertisedBefore = await served();
      final added = await fileHeldKey(SecretSharingAlgos.mlKem1024);
      when(() => atClient.getPreferences()).thenReturn(AtClientPreference(
          keyEstablishmentAlgorithms: const [
            SecretSharingAlgos.xWing,
            SecretSharingAlgos.mlKem1024
          ])
        ..namespace = 'buzz');
      directory.members = [
        member(enrollmentId, KeyPackageStatus.present,
            keyPackage: advertisedBefore)
      ];

      final reconciled = await checking().reconcileKeyPackage();

      expect(reconciled, isEmpty,
          reason: 'the keyfile already holds the key, so nothing is minted');
      expect(updates, hasLength(1),
          reason: 'a stop between filing and publishing left the '
              'advertisement behind the keyfile, and peers never seal to the '
              'key it is missing');
      expect((await advertised()).keys.map((k) => k.kid), contains(added));
    });

    test(
        'a package naming a status the keyfile has moved on from is '
        'published', () async {
      await fileHeldKey(SecretSharingAlgos.xWing);
      final kpid = await fileHeldKey(SecretSharingAlgos.mlKem1024,
          status: CryptographicMaterialStatus.retired);
      final servedKeys = [
        for (final key in (await served()).keys)
          key.kid == kpid
              ? PackageKey(
                  kid: key.kid,
                  use: key.use,
                  alg: key.alg,
                  pub: key.pub,
                  status: KeyEntryStatus.active)
              : key
      ];
      directory.members = [
        member(enrollmentId, KeyPackageStatus.present,
            keyPackage: await served(keys: servedKeys))
      ];

      await checking().reconcileKeyPackage();

      expect(updates, hasLength(1),
          reason: 'peers still seal to a key the keyfile has retired');
    });

    test('an enrollment publishing no package is given one', () async {
      await fileHeldKey(SecretSharingAlgos.xWing);
      directory.members = [member(enrollmentId, KeyPackageStatus.absent)];

      await checking().reconcileKeyPackage();

      expect(updates, hasLength(1));
    });

    test('a package that could not be checked is left alone', () async {
      await fileHeldKey(SecretSharingAlgos.xWing);
      directory.members = [member(enrollmentId, KeyPackageStatus.unverified)];

      await checking().reconcileKeyPackage();

      expect(updates, isEmpty,
          reason: 'unverified means its _apsk could not be fetched, which '
              'says nothing about the signature');
    });

    test('another enrollment\'s rejected package is not this one\'s to sign',
        () async {
      await fileHeldKey(SecretSharingAlgos.xWing);
      directory.members = [
        member('someone-else', KeyPackageStatus.rejected),
        member(enrollmentId, KeyPackageStatus.present,
            keyPackage: await served()),
      ];

      await checking().reconcileKeyPackage();

      expect(updates, isEmpty);
    });

    test('a failed read does not fail the reconcile', () async {
      await fileHeldKey(SecretSharingAlgos.xWing);
      directory.failure = StateError('the atServer did not answer');

      final reconciled = await checking().reconcileKeyPackage();

      expect(updates, isEmpty);
      expect(reconciled, isEmpty);
    });

    test(
        'a client naming no namespace checks through one its enrollment is '
        'granted', () async {
      await fileHeldKey(SecretSharingAlgos.xWing);
      configure(const [SecretSharingAlgos.xWing]);
      final enrollments = MockEnrollmentService();
      when(() => atClient.enrollmentService).thenReturn(enrollments);
      when(() => enrollments.fetchEnrollmentRequests(
              enrollmentListParams: any(named: 'enrollmentListParams')))
          .thenAnswer((_) async => [
                Enrollment()
                  ..enrollmentId = enrollmentId
                  ..namespace = {'__manage': 'rw', 'wavi': 'rw'}
              ]);
      directory.members = [member(enrollmentId, KeyPackageStatus.rejected)];

      await checking().reconcileKeyPackage();

      expect(directory.asked, ['wavi'],
          reason: 'a package is listed under every namespace its enrollment '
              'may read, and `__manage` is not a namespace data lives in');
      expect(updates, hasLength(1));
    });

    test('a client with no namespace anywhere does not check', () async {
      await fileHeldKey(SecretSharingAlgos.xWing);
      configure(const [SecretSharingAlgos.xWing]);
      final enrollments = MockEnrollmentService();
      when(() => atClient.enrollmentService).thenReturn(enrollments);
      when(() => enrollments.fetchEnrollmentRequests(
              enrollmentListParams: any(named: 'enrollmentListParams')))
          .thenAnswer((_) async => [
                Enrollment()
                  ..enrollmentId = enrollmentId
                  ..namespace = {'__manage': 'rw'}
              ]);
      directory.members = [member(enrollmentId, KeyPackageStatus.rejected)];

      await checking().reconcileKeyPackage();

      expect(directory.asked, isEmpty);
      expect(updates, isEmpty);
    });
  });

  late _CountingKeysIo counting;
  late _Directory listing;

  /// Moves the keyfile behind a [_CountingKeysIo] and gives the atServer an
  /// empty namespace listing.
  Future<void> countKeyfileWrites() async {
    counting = _CountingKeysIo();
    await counting.write(atSign, await keysIo.read(atSign));
    keysIo = counting;
    when(() => atClient.atKeysIo).thenReturn(keysIo);
    listing = _Directory();
  }

  /// Makes the atServer serve [package] as this enrollment's key package.
  void serve(KeyPackage package) => listing.members = [
        NamespaceMember(
            enrollmentId: enrollmentId, access: 'rw', keyPackage: package)
      ];

  /// Publishes what the keyfile holds, as the enrollment's last start or a
  /// retire did.
  Future<void> publishWhatIsFiled() async => serve(KeyPackage(
      enrollmentId: enrollmentId,
      createdAt: DateTime.utc(2026),
      keys: KeyPackageMinting.advertisedKeysIn(
          await keysIo.read(atSign), enrollmentId)));

  /// A client of this enrollment, on this keyfile, whose KEM list is
  /// [algorithms].
  MockAtClient clientListing(List<String> algorithms) {
    final remote = atClient.getRemoteSecondary();
    final client = MockAtClient();
    when(() => client.getCurrentAtSign()).thenReturn(atSign);
    when(() => client.atKeysIo).thenReturn(keysIo);
    when(() => client.enrollmentId).thenReturn(enrollmentId);
    when(() => client.getRemoteSecondary()).thenReturn(remote);
    when(() => client.isStopped).thenReturn(false);
    when(() => client.getPreferences()).thenReturn(
        AtClientPreference(keyEstablishmentAlgorithms: algorithms)
          ..namespace = 'buzz');
    return client;
  }

  /// One start-up reconcile of a client whose KEM list is [algorithms];
  /// whatever it publishes is what the atServer serves afterwards.
  Future<void> start(List<String> algorithms) async {
    final sent = updates.length;
    await KeyPackageMinting(clientListing(algorithms),
            updater: enrollment, directory: listing)
        .reconcileKeyPackage();
    if (updates.length > sent) serve(await advertised());
  }

  /// The retire call of a client whose KEM list is [algorithms], asking to
  /// retire [algorithm]; whatever it publishes is what the atServer serves
  /// afterwards.
  Future<void> retire(List<String> algorithms, String algorithm) async {
    final sent = updates.length;
    try {
      await KeyPackageMinting(clientListing(algorithms),
              updater: enrollment, directory: listing)
          .retireKeyEstablishmentAlgorithm(algorithm);
    } finally {
      if (updates.length > sent) serve(await advertised());
    }
  }

  /// Each encapsulation key the keyfile holds for this enrollment, by kid,
  /// as '<algorithm> <status>' over both of its halves.
  Future<Map<String, String>> inKeyfile() async {
    final byKid = <String, Set<String>>{};
    for (final material in (await keysIo.read(atSign)).keys) {
      if (material.enrollmentId != enrollmentId) continue;
      if (material.role != CryptographicMaterialRole.publicEncapsulation &&
          material.role != CryptographicMaterialRole.privateDecapsulation) {
        continue;
      }
      byKid
          .putIfAbsent(material.keyId, () => {})
          .add('${SecretSharingAlgos.keyAlgoForMaterial(material.algorithm)} '
              '${material.status}');
    }
    return {for (final e in byKid.entries) e.key: e.value.join(' | ')};
  }

  /// Each key the published key package names, by kid, as
  /// '<algorithm> <status>'.
  Map<String, String> inPublished() => {
        for (final key in listing.members.single.keyPackage!.keys)
          key.kid: '${key.alg} ${key.status}'
      };

  /// A running client of this enrollment whose KEM list is [algorithms],
  /// holding what the keyfile files for it.
  Future<AtClientSecretSharing> holding(List<String> algorithms) async {
    final holder = AtClientSecretSharing(clientListing(algorithms));
    bindKeyPackageToAtKeys(holder,
        keysIo: keysIo, atSign: atSign, enrollmentId: enrollmentId);
    await holder.reloadApkamKeys();
    return holder;
  }

  group('Start-up only adds', () {
    setUp(countKeyfileWrites);

    test(
        'A client whose KEM list omits an algorithm the enrollment holds '
        'leaves both keys active', () async {
      final xWing = await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      final mlKem =
          await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await publishWhatIsFiled();
      final writesBefore = counting.writes;
      final updatesBefore = counting.updates;

      await start(const [SecretSharingAlgos.mlKem1024]);

      final both = {xWing: 'x-wing active', mlKem: 'ml-kem-1024 active'};
      expect(await inKeyfile(), both,
          reason: 'a start retires nothing: the X-Wing key its list omits '
              'stays active in the keyfile');
      expect(inPublished(), both,
          reason: 'and stays active in the published key package, so peers '
              'go on sealing to it');
      expect(counting.writes, writesBefore,
          reason: 'with nothing to add, the keyfile is not written');
      expect(counting.updates, updatesBefore,
          reason: 'nor is its update entered, which takes the keyfile\'s '
              'lock and reads it again: this is every start after the first');
    });

    test(
        'A client whose KEM list omits an algorithm the enrollment holds '
        'active logs, once for that key, that it stays and how to retire it',
        () async {
      await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await fileHeldKey(SecretSharingAlgos.xWing,
          tagged: true, status: CryptographicMaterialStatus.retired);
      await publishWhatIsFiled();
      Iterable<String> omitted() => logs
          .at('INFO')
          .where((m) => m.contains('keyEstablishmentAlgorithms omits'));
      logs.records.clear();

      await start(const [SecretSharingAlgos.mlKem1024]);

      expect(omitted(), hasLength(1),
          reason: 'one line, for the one active key whose algorithm the list '
              'omits');
      expect(omitted().single, contains('x-wing'));
      expect(omitted().single, contains('stays advertised'));
      expect(omitted().single, contains('retireKeyEstablishmentAlgorithm'));

      logs.records.clear();
      await start(
          const [SecretSharingAlgos.mlKem1024, SecretSharingAlgos.xWing]);
      expect(omitted(), isEmpty,
          reason: 'the control: a list that names every active key\'s '
              'algorithm logs none');
    });

    test(
        'A client whose KEM list names an algorithm the enrollment lacks adds '
        'a key for it', () async {
      final mlKem =
          await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await publishWhatIsFiled();
      Future<List<String>> mlKemHalves() async => [
            for (final material in (await keysIo.read(atSign)).keys)
              if (material.keyId == mlKem)
                '${material.role} ${material.status} '
                    '${base64Encode(material.bytes.bytes)}'
          ];
      final mlKemBefore = await mlKemHalves();

      await start(
          const [SecretSharingAlgos.mlKem1024, SecretSharingAlgos.xWing]);

      final filed = await inKeyfile();
      final added = filed.keys.where((kid) => kid != mlKem).toList();
      expect(added, hasLength(1),
          reason: 'the keyfile gains one key: the X-Wing key the list names');
      expect(
          filed, {mlKem: 'ml-kem-1024 active', added.single: 'x-wing active'});
      expect(inPublished(), filed,
          reason: 'the published key package gains the same active X-Wing '
              'key and still names the ML-KEM-1024 one');
      expect(await mlKemHalves(), mlKemBefore,
          reason: 'the ML-KEM-1024 key is unchanged: both halves keep their '
              'bytes and status');
    });

    test(
        'Two clients with different KEM lists on one keyfile settle on one '
        'active key per algorithm', () async {
      await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await publishWhatIsFiled();

      for (var round = 0; round < 3; round++) {
        await start(const [SecretSharingAlgos.mlKem1024]);
        await start(const [SecretSharingAlgos.xWing]);
      }

      expect((await inKeyfile()).values,
          unorderedEquals(['ml-kem-1024 active', 'x-wing active']),
          reason: 'exactly one active key of each algorithm and no retired '
              'one: neither start retires what the other\'s list names, so '
              'neither has to mint it again');
      expect(inPublished().values,
          unorderedEquals(['ml-kem-1024 active', 'x-wing active']));
    });

    test(
        'A client whose KEM list names an algorithm that was retired adds a '
        'new key for it', () async {
      final retired = await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await publishWhatIsFiled();
      await retire(
          const [SecretSharingAlgos.mlKem1024], SecretSharingAlgos.xWing);
      expect(inPublished()[retired], 'x-wing retired',
          reason: 'the precondition: the X-Wing key was retired and the '
              'retirement published');

      await start(const [SecretSharingAlgos.xWing]);

      final filed = await inKeyfile();
      final fresh = [
        for (final e in filed.entries)
          if (e.value == 'x-wing active') e.key
      ];
      expect(fresh, hasLength(1), reason: 'a new active X-Wing key is filed');
      expect(fresh.single, isNot(retired));
      expect(inPublished()[fresh.single], 'x-wing active',
          reason: 'and advertised');
      expect(filed[retired], 'x-wing retired',
          reason: 'the retired key stays retired in the keyfile');
      expect(inPublished()[retired], 'x-wing retired',
          reason: 'and stays listed as retired in the published package, so '
              'a peer holding an envelope sealed to it can see whose key it '
              'was');
      final retiredPrivate = (await encMaterials(
              part: CryptographicMaterialRole.privateDecapsulation))
          .singleWhere((m) => m.keyId == retired);
      expect(retiredPrivate.bytes.bytes, isNotEmpty,
          reason: 'its private half is kept, which is the only thing that '
              'opens what was already sealed to it');
    });

    test(
        'A client with nothing to add publishes a key package that differs '
        'from the keyfile again', () async {
      await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await publishWhatIsFiled();
      await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      final filed = await inKeyfile();
      expect(inPublished(), isNot(filed),
          reason: 'the precondition: an X-Wing key was filed and not '
              'published, as a stop between the two leaves it');

      await start(const [SecretSharingAlgos.mlKem1024]);

      expect(updates, hasLength(1));
      expect(inPublished(), filed,
          reason: 'the key package is published again from the keyfile as '
              'the start found it: every key it holds, at the status it '
              'holds it');
    });
  });

  group('Given two starts on one keyfile whose lists both name x-wing', () {
    setUp(countKeyfileWrites);

    test(
        'when the other files its X-Wing key between this start\'s read and '
        'its update, then this start adds nothing, holds the other\'s key and '
        'publishes nothing of its own', () async {
      final mlKem =
          await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await publishWhatIsFiled();
      const both = [SecretSharingAlgos.mlKem1024, SecretSharingAlgos.xWing];
      final holder = await holding(both);
      expect(holder.heldStatuses, {mlKem: KeyEntryStatus.active},
          reason: 'the precondition: it holds the ML-KEM-1024 key alone');
      var writesBefore = counting.writes;
      counting.beforeNextUpdate = () async {
        await start(const [SecretSharingAlgos.xWing]);
        writesBefore = counting.writes;
      };
      final sentBefore = updates.length;

      final reconciled = await KeyPackageMinting(clientListing(both),
              updater: enrollment, directory: listing, holder: holder)
          .reconcileKeyPackage();

      final filed = await inKeyfile();
      final xWing = filed.keys.singleWhere((kid) => kid != mlKem);
      expect(filed, {mlKem: 'ml-kem-1024 active', xWing: 'x-wing active'},
          reason: 'one X-Wing key, the other start\'s: the key this start '
              'minted is discarded, not filed beside it');
      expect(reconciled, isEmpty,
          reason: 'it decided inside the update, from the keys that update '
              'read, that there was nothing left to add');
      expect(counting.writes, writesBefore,
          reason: 'so its update writes nothing back');
      expect(holder.heldStatuses,
          {mlKem: KeyEntryStatus.active, xWing: KeyEntryStatus.active},
          reason: 'it holds what is filed, the other start\'s key included');
      expect(updates.length, sentBefore + 1,
          reason: 'the other start published once, and this one, finding '
              'that publish up to date, publishes nothing');
      expect(inPublished(), filed);
    });

    test(
        'when this start held an X-Wing key the keyfile lacked and the other '
        'files its own first, then it holds the other\'s key in place of its '
        'own, which was never advertised', () async {
      final mlKem =
          await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await publishWhatIsFiled();
      const both = [SecretSharingAlgos.xWing, SecretSharingAlgos.mlKem1024];
      final unfiled =
          SecretSharingAlgos.kemFor(SecretSharingAlgos.xWing)!.newSeed();
      final holder = await holding(both);
      holder.loadApkamKeys = () async => PersistedApkamKeys(encKeys: [
            PersistedEncKey(encSeed: base64Encode(unfiled)),
            PersistedEncKey(
                encSeed: base64Encode((await keysIo.read(atSign))
                    .keys
                    .singleWhere((m) =>
                        m.keyId == mlKem &&
                        m.role ==
                            CryptographicMaterialRole.privateDecapsulation)
                    .bytes
                    .bytes),
                keyAlgo: SecretSharingAlgos.mlKem1024),
          ]);
      await holder.reloadApkamKeys();
      final ownXWing = holder.heldStatuses.keys.singleWhere((k) => k != mlKem);
      holder.loadApkamKeys = null;
      bindKeyPackageToAtKeys(holder,
          keysIo: keysIo, atSign: atSign, enrollmentId: enrollmentId);
      counting.beforeNextUpdate = () => start(const [SecretSharingAlgos.xWing]);

      await KeyPackageMinting(clientListing(both),
              updater: enrollment, directory: listing, holder: holder)
          .reconcileKeyPackage();

      final filed = await inKeyfile();
      final othersXWing = filed.keys.singleWhere((kid) => kid != mlKem);
      expect(othersXWing, isNot(ownXWing),
          reason: 'the precondition: the other start filed its X-Wing key '
              'first, so this start filed none of its own');
      expect(holder.heldStatuses,
          {mlKem: KeyEntryStatus.active, othersXWing: KeyEntryStatus.active},
          reason: 'it holds what is filed, the key it held unfiled dropped');
      final advertisedKids = [
        for (final update in updates)
          for (final key in KeyPackage.fromPayload(
                  SignedEnvelope.fromJson(update.metadata!['keyPackage']
                          as Map<String, dynamic>)
                      .payload,
                  enrollmentId: enrollmentId)
              .keys)
            key.kid
      ];
      expect(advertisedKids, isNot(contains(ownXWing)),
          reason: 'no publish ever named the key it dropped, so no sender '
              'sealed anything to it: a responder seals a reply only to a '
              'requester key the published package names');
    });
  });

  group('Given a start that adds a key, and another program on the keyfile',
      () {
    setUp(countKeyfileWrites);

    test(
        'when the other retires a key after this start filed its own, then '
        'this start publishes that key retired', () async {
      final xWing = await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      await publishWhatIsFiled();
      counting.afterNextUpdate = () => retire(
          const [SecretSharingAlgos.mlKem1024], SecretSharingAlgos.xWing);

      await start(
          const [SecretSharingAlgos.xWing, SecretSharingAlgos.mlKem1024]);

      expect((await inKeyfile())[xWing], 'x-wing retired',
          reason: 'the precondition: the other program retired the X-Wing '
              'key once this start had filed its ML-KEM-1024 key');
      expect(inPublished(), await inKeyfile(),
          reason: 'this start publishes last, and what it publishes is the '
              'keyfile as it stands then, so it does not advertise the '
              'retired key as active again');
    });

    test(
        'when the other retires a key while this start, with nothing to add, '
        'checks its published key package, then this start publishes that '
        'key retired', () async {
      final xWing = await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      await publishWhatIsFiled();
      await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      listing.afterNextList = () => retire(
          const [SecretSharingAlgos.mlKem1024], SecretSharingAlgos.xWing);

      await start(
          const [SecretSharingAlgos.xWing, SecretSharingAlgos.mlKem1024]);

      expect((await inKeyfile())[xWing], 'x-wing retired',
          reason: 'the precondition: the other program retired the X-Wing '
              'key while this start read the stale published package');
      expect(inPublished(), await inKeyfile(),
          reason: 'this start publishes last, and what it publishes is the '
              'keyfile as it stands then');
    });

    test(
        'when the other adds a key of another algorithm after this start '
        'filed its own, then this start publishes both', () async {
      counting.afterNextUpdate = () => start(const [SecretSharingAlgos.xWing]);

      await start(const [SecretSharingAlgos.mlKem1024]);

      final filed = await inKeyfile();
      expect(filed.values,
          unorderedEquals(['ml-kem-1024 active', 'x-wing active']),
          reason: 'the precondition: each start filed a key of its own '
              'algorithm');
      expect(inPublished(), filed,
          reason: 'this start publishes last, and what it publishes is the '
              'keyfile as it stands then, so the other start\'s key stays '
              'advertised');
    });
  });

  group('A program retires a KEM key by asking', () {
    setUp(countKeyfileWrites);

    /// A [StateError] whose message contains [text].
    Matcher refusal(String text) => throwsA(
        isA<StateError>().having((e) => e.message, 'message', contains(text)));

    test(
        'The retire call refuses an algorithm the client\'s own KEM list names',
        () async {
      await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await publishWhatIsFiled();
      final filed = await inKeyfile();
      final writes = counting.writes;

      await expectLater(
          retire(const [SecretSharingAlgos.mlKem1024, SecretSharingAlgos.xWing],
              SecretSharingAlgos.xWing),
          refusal("this client's own keyEstablishmentAlgorithms names x-wing"));

      expect(await inKeyfile(), filed, reason: 'nothing is written');
      expect(counting.writes, writes);
      expect(updates, isEmpty, reason: 'and nothing is published');
    });

    test('The retire call acts only after the client\'s start-up has finished',
        () async {
      final xWing = await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await publishWhatIsFiled();
      final sent = <String>[];
      when(() => atLookUp.executeCommand(any(), auth: true))
          .thenAnswer((i) async {
        sent.add(i.positionalArguments[0] as String);
        return 'data:{"enrollmentId":"$enrollmentId","status":"approved"}';
      });
      final startup = Completer<void>();
      final sharing = AtClientSecretSharing(
          clientListing(const [SecretSharingAlgos.mlKem1024]))
        ..clientStartupComplete = startup.future;
      final reads = counting.reads;
      final writes = counting.writes;

      var returned = false;
      final call = sharing
          .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing)
          .whenComplete(() => returned = true);
      await pumpEventQueue();

      expect(returned, isFalse,
          reason: 'the call waits while start-up is unfinished');
      expect(counting.reads, reads,
          reason: 'and has not read the keyfile meanwhile');
      expect(counting.writes, writes, reason: 'nor written it');
      expect(sent, isEmpty, reason: 'nor published');

      startup.complete();
      await call;

      expect((await inKeyfile())[xWing], 'x-wing retired',
          reason: 'it acts once start-up has finished');
      expect(sent.single, startsWith('enroll:update:'),
          reason: 'and publishes the key package');
    });

    test(
        'Given an instance built with the plain constructor, when its client '
        'has stopped, then the retire call throws StoppedException, and the '
        'keyfile and the published key package are left as they were',
        () async {
      await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await publishWhatIsFiled();
      final filed = await inKeyfile();
      final published = inPublished();
      final writes = counting.writes;
      final client = clientListing(const [SecretSharingAlgos.mlKem1024]);
      when(() => client.isStopped).thenReturn(true);

      await expectLater(
          AtClientSecretSharing(client)
              .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing),
          throwsA(isA<StoppedException>()));

      expect(await inKeyfile(), filed, reason: 'the keyfile is as it was');
      expect(counting.writes, writes);
      expect(inPublished(), published, reason: 'and so is the published one');
      expect(updates, isEmpty, reason: 'nothing is published');
    });

    test('The retire call refuses the enrollment\'s last active key', () async {
      await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      await fileHeldKey(SecretSharingAlgos.mlKem1024,
          tagged: true, status: CryptographicMaterialStatus.retired);
      await publishWhatIsFiled();
      final filed = await inKeyfile();
      final writes = counting.writes;

      await expectLater(
          retire(
              const [SecretSharingAlgos.mlKem1024], SecretSharingAlgos.xWing),
          refusal('it is its last active encapsulation key'));

      expect(await inKeyfile(), filed, reason: 'nothing is written');
      expect(counting.writes, writes);
      expect(updates, isEmpty, reason: 'and nothing is published');
    });

    test('Asking again finishes a retire whose publish failed', () async {
      final xWing = await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      final mlKem =
          await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await publishWhatIsFiled();
      when(() => enrollment.update(any(), any()))
          .thenThrow(TimeoutException('enroll:update'));
      await expectLater(
          retire(
              const [SecretSharingAlgos.mlKem1024], SecretSharingAlgos.xWing),
          throwsA(isA<TimeoutException>()));
      expect((await inKeyfile())[xWing], 'x-wing retired',
          reason: 'the precondition: the retire wrote the keyfile');
      expect(inPublished()[xWing], 'x-wing active',
          reason: 'and then failed to publish');
      when(() => enrollment.update(any(), any())).thenAnswer(accept);
      final writes = counting.writes;

      await retire(
          const [SecretSharingAlgos.mlKem1024], SecretSharingAlgos.xWing);

      expect(updates, hasLength(1));
      expect(
          inPublished(), {xWing: 'x-wing retired', mlKem: 'ml-kem-1024 active'},
          reason: 'the key package is published with the key retired');
      expect(counting.writes, writes,
          reason: 'the keyfile already held the retirement');
    });

    group('Given a retire whose publish failed', () {
      late String xWing;
      late String mlKem;

      setUp(() async {
        xWing = await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
        mlKem = await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
        await publishWhatIsFiled();
        when(() => enrollment.update(any(), any()))
            .thenThrow(TimeoutException('enroll:update'));
        await expectLater(
            retire(
                const [SecretSharingAlgos.mlKem1024], SecretSharingAlgos.xWing),
            throwsA(isA<TimeoutException>()));
        when(() => enrollment.update(any(), any())).thenAnswer(accept);
      });

      test(
          'when asking again cannot read the published key package, then it '
          'publishes the key package from the keyfile', () async {
        listing.failure = Exception('enroll:listns failed');

        await retire(
            const [SecretSharingAlgos.mlKem1024], SecretSharingAlgos.xWing);

        expect(updates, hasLength(1),
            reason: 'a check that could not see the published key package '
                'is not an up-to-date one, so the retirement is published '
                'rather than reported done');
        expect(inPublished(),
            {xWing: 'x-wing retired', mlKem: 'ml-kem-1024 active'});
      });

      test(
          'when asking again names no namespace to check through, then it '
          'publishes the key package from the keyfile', () async {
        final client = clientListing(const [SecretSharingAlgos.mlKem1024]);
        when(() => client.getPreferences()).thenReturn(AtClientPreference(
            keyEstablishmentAlgorithms: const [SecretSharingAlgos.mlKem1024]));
        final enrollments = MockEnrollmentService();
        when(() => client.enrollmentService).thenReturn(enrollments);
        when(() => enrollments.fetchEnrollmentRequests(
                enrollmentListParams: any(named: 'enrollmentListParams')))
            .thenAnswer((_) async => [
                  Enrollment()
                    ..enrollmentId = enrollmentId
                    ..namespace = {'__manage': 'rw'}
                ]);

        await KeyPackageMinting(client, updater: enrollment, directory: listing)
            .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing);

        expect(listing.asked, isEmpty,
            reason: 'the precondition: there was no namespace to list '
                'through, so the published key package could not be seen');
        expect(updates, hasLength(1),
            reason: 'a key package that could not be seen is not an '
                'up-to-date one, so the retirement is published rather than '
                'reported done');
        expect(await inKeyfile(),
            {xWing: 'x-wing retired', mlKem: 'ml-kem-1024 active'});
        serve(await advertised());
        expect(inPublished(), await inKeyfile());
      });

      test(
          'when asking again finds the enrollment not listed, then it '
          'publishes the key package from the keyfile', () async {
        listing.members = [];

        await retire(
            const [SecretSharingAlgos.mlKem1024], SecretSharingAlgos.xWing);

        expect(updates, hasLength(1));
        expect(inPublished(),
            {xWing: 'x-wing retired', mlKem: 'ml-kem-1024 active'});
      });
    });

    test(
        'The retire call changes nothing when no key of the algorithm is '
        'active', () async {
      await fileHeldKey(SecretSharingAlgos.xWing,
          tagged: true, status: CryptographicMaterialStatus.retired);
      await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await publishWhatIsFiled();
      final filed = await inKeyfile();
      final writes = counting.writes;

      await retire(
          const [SecretSharingAlgos.mlKem1024], SecretSharingAlgos.xWing);

      expect(listing.asked, isNotEmpty,
          reason: 'it compared the published key package with the keyfile');
      expect(await inKeyfile(), filed, reason: 'nothing is written');
      expect(counting.writes, writes);
      expect(updates, isEmpty,
          reason: 'and the key package, already up to date, is not '
              'published');
    });

    test(
        'The retire call refuses a client that runs as the primary enrollment '
        'or cannot write its keys', () async {
      await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      final writes = counting.writes;

      for (final String? id in [
        null,
        '',
        EnrollmentConstants.primaryEnrollmentId
      ]) {
        final primary = clientListing(const [SecretSharingAlgos.mlKem1024]);
        when(() => primary.enrollmentId).thenReturn(id);
        await expectLater(
            AtClientSecretSharing(primary)
                .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing),
            refusal('runs as the primary enrollment'),
            reason: 'with enrollment id ${id == null ? 'null' : '"$id"'}');
      }

      for (final AtKeysIo? io in [_GeneratedKeysIo(), null]) {
        final unwritable = clientListing(const [SecretSharingAlgos.mlKem1024]);
        when(() => unwritable.atKeysIo).thenReturn(io);
        await expectLater(
            AtClientSecretSharing(unwritable)
                .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing),
            refusal('AtKeysIo cannot write its keys'),
            reason: 'with ${io.runtimeType}');
      }

      expect(counting.writes, writes);
      expect(updates, isEmpty);
    });

    test(
        'the retire call decides from the keyfile under its lock, not from '
        'an earlier read', () async {
      final xWing = await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      final mlKem =
          await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await publishWhatIsFiled();
      counting.beforeNextUpdate = () => retire(
          const [SecretSharingAlgos.xWing], SecretSharingAlgos.mlKem1024);

      await expectLater(
          retire(
              const [SecretSharingAlgos.mlKem1024], SecretSharingAlgos.xWing),
          refusal('it is its last active encapsulation key'),
          reason: 'another program retired the ML-KEM-1024 key first, so the '
              'X-Wing key is the last active one by the time this call holds '
              'the keyfile');
      expect(await inKeyfile(),
          {xWing: 'x-wing active', mlKem: 'ml-kem-1024 retired'});
    });

    test(
        'when the keyfile update runs its change again on a read where '
        'another program has already retired the key, then the call '
        'publishes nothing of its own', () async {
      final xWing = await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      final mlKem =
          await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await publishWhatIsFiled();
      counting.betweenRunsOfNextUpdate = () => retire(
          const [SecretSharingAlgos.mlKem1024], SecretSharingAlgos.xWing);

      await retire(
          const [SecretSharingAlgos.mlKem1024], SecretSharingAlgos.xWing);

      expect(await inKeyfile(),
          {xWing: 'x-wing retired', mlKem: 'ml-kem-1024 active'});
      expect(updates, hasLength(1),
          reason: 'only the other program published: the run of the change '
              'the store kept found nothing to retire, and the published key '
              'package already names the key retired');
    });

    test("a key filed in the atSign's own material is retired there", () async {
      final xWing = await fileHeldKey(SecretSharingAlgos.xWing);
      await fileHeldKey(SecretSharingAlgos.mlKem1024);
      await publishWhatIsFiled();

      await retire(
          const [SecretSharingAlgos.mlKem1024], SecretSharingAlgos.xWing);

      final xWingHalves = [
        for (final material in (await keysIo.read(atSign)).keys)
          if (material.keyId == xWing) material
      ];
      expect(xWingHalves.map((m) => (m.enrollmentId, m.status)), [
        (null, CryptographicMaterialStatus.retired),
        (null, CryptographicMaterialStatus.retired),
      ]);
      expect(inPublished()[xWing], 'x-wing retired');
    });

    test('the retire call refuses an algorithm this build does not have',
        () async {
      await expectLater(
          retire(const [SecretSharingAlgos.mlKem1024], 'kyber-512'),
          throwsArgumentError);
      expect(updates, isEmpty);
    });

    group('Given a running client that cannot load its keys again', () {
      test(
          'when it retires a key, then the call returns once the key package '
          'is published, and warns that the client goes on holding the key '
          'active', () async {
        final xWing = await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
        final mlKem =
            await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
        await publishWhatIsFiled();
        final holder = await holding(const [SecretSharingAlgos.mlKem1024]);
        holder.loadApkamKeys =
            () async => throw Exception('the keychain is locked');
        logs.records.clear();

        await KeyPackageMinting(
                clientListing(const [SecretSharingAlgos.mlKem1024]),
                updater: enrollment,
                directory: listing,
                holder: holder)
            .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing);
        serve(await advertised());

        expect(inPublished(),
            {xWing: 'x-wing retired', mlKem: 'ml-kem-1024 active'},
            reason: 'the retirement is filed and published, so the call '
                'reports success');
        expect(holder.heldStatuses,
            {xWing: KeyEntryStatus.active, mlKem: KeyEntryStatus.active});
        expect(
            logs
                .at('WARNING')
                .where((m) => m.contains('the keychain is locked')),
            hasLength(1),
            reason: 'what it could not do after the publish is warned about, '
                'not thrown as if the retirement had failed');
      });
    });

    group('Given a running client whose periodic reload is still running', () {
      test(
          'when the retire call files its retirement before it finishes, then '
          'the client ends holding the retired key as retired, as the key '
          'package says', () async {
        final xWing = await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
        final mlKem =
            await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
        await publishWhatIsFiled();
        final holder = await holding(const [SecretSharingAlgos.mlKem1024]);
        final load = holder.loadApkamKeys!;
        final read = Completer<void>();
        final release = Completer<void>();
        var first = true;
        holder.loadApkamKeys = () async {
          final loaded = await load();
          if (first) {
            first = false;
            read.complete();
            await release.future;
          }
          return loaded;
        };

        final periodic = holder.reloadApkamKeys();
        await read.future;
        final retiring = KeyPackageMinting(
                clientListing(const [SecretSharingAlgos.mlKem1024]),
                updater: enrollment,
                directory: listing,
                holder: holder)
            .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing);
        for (var i = 0; i < 50; i++) {
          await pumpEventQueue();
        }
        expect((await inKeyfile())[xWing], 'x-wing retired',
            reason: 'the precondition: the retire call filed the retirement '
                'after the periodic reload read the keyfile');
        release.complete();
        await periodic;
        await retiring;
        serve(await advertised());

        expect(holder.heldStatuses,
            {xWing: KeyEntryStatus.retired, mlKem: KeyEntryStatus.active},
            reason: 'the reload that read the keyfile first must not put its '
                'older read back over the retirement');
        expect(holder.heldKpids, inPublished().keys.toSet());
        expect(holder.kpid, mlKem,
            reason: 'the client is addressed at the key the published key '
                'package names as active');
      });
    });

    group('Given a running client whose retire fails to publish', () {
      test(
          'when the call throws, then until its next background sweep the '
          'client still holds the key active, as peers still see it', () async {
        final xWing = await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
        final mlKem =
            await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
        await publishWhatIsFiled();
        final holder = await holding(const [SecretSharingAlgos.mlKem1024]);
        when(() => enrollment.update(any(), any()))
            .thenThrow(TimeoutException('enroll:update'));

        await expectLater(
            KeyPackageMinting(
                    clientListing(const [SecretSharingAlgos.mlKem1024]),
                    updater: enrollment,
                    directory: listing,
                    holder: holder)
                .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing),
            throwsA(isA<TimeoutException>()));

        expect((await inKeyfile())[xWing], 'x-wing retired',
            reason: 'the precondition: the keyfile holds the retirement');
        expect(inPublished()[xWing], 'x-wing active',
            reason: 'and the published key package does not');
        expect(holder.heldStatuses,
            {xWing: KeyEntryStatus.active, mlKem: KeyEntryStatus.active},
            reason: 'the call holds what is filed only after the publish, so '
                'a publish that fails leaves the client holding what it held, '
                'as the published key package still says, until a background '
                'sweep loads what is filed');
      });
    });
  });
}
