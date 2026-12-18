import 'dart:async' show FutureOr;
import 'dart:convert';
import 'dart:typed_data';

import 'package:at_auth/at_auth.dart'
    show
        AtEnrollmentResponse,
        AtKeys,
        CryptographicMaterial,
        CryptographicMaterialRole,
        InMemoryAtKeysIo,
        KeyEntryStatus,
        CryptographicMaterialStatus;
import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart'
    show EnrollmentUpdateRequest, EnrollmentUpdater;
import 'package:at_client/src/secret_sharing/enrollment_directory.dart'
    show EnrollmentDirectory, KeyPackageStatus, NamespaceMember;
import 'package:at_client/src/secret_sharing/key_package.dart'
    show KeyPackage, PackageKey;
import 'package:at_client/src/secret_sharing/key_package_minting.dart'
    show KeyPackageMinting;
import 'package:at_client/src/signing/envelope_signature.dart'
    show EnvelopeType, SignedEnvelope, verifyEnvelope;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/test_keypairs.dart';
import 'test_utils/ml_dsa_keyfile.dart';

class MockAtClient extends Mock implements AtClient {}

/// Answers `listForNamespace` from [members], or throws [failure].
class _Directory implements EnrollmentDirectory {
  List<NamespaceMember> members = [];
  Object? failure;
  final asked = <String>[];

  @override
  Future<List<NamespaceMember>> listForNamespace(String namespace,
      {Set<String> excludeEnrollmentIds = const {}}) async {
    asked.add(namespace);
    if (failure != null) throw failure!;
    return members;
  }

  @override
  Future<DateTime?> lastRevokedAt(String namespace) async => null;
}

class MockEnrollmentUpdater extends Mock implements EnrollmentUpdater {}

/// An in-memory keyfile that counts every write to it.
class _CountingKeysIo extends InMemoryAtKeysIo {
  int writes = 0;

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

/// An enrollment amending its own advertised key package.
///
/// Ordering is the property that matters most: an encapsulation key advertised
/// before its private half is filed makes every sender reading the
/// advertisement in that window seal data to a key nobody holds, and those
/// writes are durable — [heldWhenPublished] is what lets a test tell the two
/// orders apart rather than merely observe that both happened.
///
/// Catalogue: features/at_client/kem_keys_add_only.feature, rule "Start-up
/// only adds".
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

  void configure(List<String> algorithms) {
    when(() => atClient.getPreferences())
        .thenReturn(AtClientPreference(keyEstablishmentAlgorithms: algorithms));
  }

  setUpAll(() {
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
    when(() => enrollment.update(any(), any())).thenAnswer((i) async {
      updates.add(i.positionalArguments[0] as EnrollmentUpdateRequest);
      heldWhenPublished.add(await heldKpids());
      return AtEnrollmentResponse(enrollmentId, EnrollmentStatus.approved);
    });
  });

  KeyPackageMinting minter() =>
      KeyPackageMinting(atClient, updater: enrollment);

  group('what it does not do', () {
    test('an enrollment already holding what the list names does nothing',
        () async {
      await fileHeldKey(SecretSharingAlgos.xWing);

      final reconciled = await minter().reconcileKeyPackage();

      expect(reconciled.minted, isEmpty);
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

      expect(reconciled.minted, isEmpty);
      expect(updates, isEmpty);
    });

    test('an unenrolled client mints nothing', () async {
      // NOTE: enroll:update is self-only, so a client that can name no
      // enrollment can name no record to amend.
      when(() => atClient.enrollmentId).thenReturn(null);
      configure(const [SecretSharingAlgos.mlKem1024]);

      final reconciled = await minter().reconcileKeyPackage();

      expect(reconciled.minted, isEmpty);
      expect(updates, isEmpty);
      expect(await heldKpids(), isEmpty,
          reason: 'nothing may be filed either: a key this client cannot '
              'advertise is one no sender can reach');
    });
  });

  group('gaining a key', () {
    test('a second algorithm is minted, filed and advertised beside the first',
        () async {
      final first = await fileHeldKey(SecretSharingAlgos.xWing);
      configure(const [SecretSharingAlgos.xWing, SecretSharingAlgos.mlKem1024]);

      final reconciled = await minter().reconcileKeyPackage();

      expect(reconciled.minted, [SecretSharingAlgos.mlKem1024]);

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

      expect(reconciled.minted, [SecretSharingAlgos.mlKem1024],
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
          status: CryptographicMaterialStatus.of('revoked'));
      final live = await fileHeldKey(SecretSharingAlgos.mlKem1024);
      configure(const [SecretSharingAlgos.xWing, SecretSharingAlgos.mlKem1024]);

      final reconciled = await minter().reconcileKeyPackage();
      expect(reconciled.minted, [SecretSharingAlgos.xWing]);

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
      final held = await fileHeldKey(SecretSharingAlgos.xWing);
      configure(const [SecretSharingAlgos.mlKem1024]);

      final reconciled = await minter().reconcileKeyPackage();

      expect(reconciled.minted, [SecretSharingAlgos.mlKem1024]);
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
      expect(reconciled.minted, isEmpty);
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

      expect(reconciled.minted, isEmpty,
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
      expect(reconciled.minted, isEmpty);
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

  group('Start-up only adds', () {
    late _CountingKeysIo counting;
    late _Directory directory;

    setUp(() async {
      counting = _CountingKeysIo();
      await counting.write(atSign, await keysIo.read(atSign));
      keysIo = counting;
      when(() => atClient.atKeysIo).thenReturn(keysIo);
      directory = _Directory();
    });

    /// Makes the atServer serve [package] as this enrollment's key package.
    void serve(KeyPackage package) => directory.members = [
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
              updater: enrollment, directory: directory)
          .reconcileKeyPackage();
      if (updates.length > sent) serve(await advertised());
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
          for (final key in directory.members.single.keyPackage!.keys)
            key.kid: '${key.alg} ${key.status}'
        };

    test(
        'A client whose KEM list omits an algorithm the enrollment holds '
        'leaves both keys active', () async {
      final xWing = await fileHeldKey(SecretSharingAlgos.xWing, tagged: true);
      final mlKem =
          await fileHeldKey(SecretSharingAlgos.mlKem1024, tagged: true);
      await publishWhatIsFiled();
      final writesBefore = counting.writes;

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
      await keysIo.update(atSign.toAtsign(), (keys) {
        keys.retireKey(enrollmentId, retired);
        return true;
      });
      await publishWhatIsFiled();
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
}
