/// Catalogue: features/at_client/pq_mint_lock_release.feature
library;

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart' show AtClientEnvelopeSigner;
import 'package:at_client/src/client/server_mutex.dart'
    show retimedServerMutexLease;
import 'package:at_client/src/crypto/nskey/mint_lock.dart' show MintLock;
import 'package:at_client/src/crypto/nskey/nskey_records.dart'
    show nskeyMintLockKey, pqSigningRootRecordName;
import 'package:at_client/src/secret_sharing/key_package.dart' show PackageKey;
import 'package:at_client/src/signing/envelope_signature.dart'
    show EnvelopeType;
import 'package:at_commons/at_builders.dart';
import 'package:at_lookup/at_lookup.dart' show AtLookUpException;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/ml_dsa_keyfile.dart' show keysHoldingApkam;
import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/test_keypairs.dart';

/// A bare mock, shadowing the shared one in `test_utils/mocks.dart` whose
/// concrete `getPreferences()` override cannot be stubbed.
class MockAtClient extends Mock implements AtClient {}

/// A releasing mint lock whose lease is the one it took, re-timed by [retime].
class _RetimedLeaseLock extends MintLock {
  _RetimedLeaseLock(super.atClient, this.retime)
      : super(releasesOnReturn: true);

  final ServerMutexLease Function(ServerMutexLease taken) retime;

  @override
  Future<ServerMutexLease?> acquire(AtKey lockKey, Duration ttl) async {
    final taken = await super.acquire(lockKey, ttl);
    return taken == null ? null : retime(taken);
  }
}

/// Alice's atServer as her clients' mint locks and advertisements meet it.
class _AtServer {
  /// Immutable lock records by name, valued as their taker wrote them.
  final Map<String, String> locks = {};

  /// What is published at `public:__nskey.<ns>@alice`, by namespace.
  final Map<String, String> advertised = {};

  /// Every verb a client sent, in order, with the enrollment that sent it.
  final List<({String enrollment, Object builder})> verbs = [];

  /// The enrollment whose `_apsk` has moved to `.r.__e`, as a revocation
  /// leaves it.
  String? revoked;

  /// What a lookup of a lock answers in place of its value.
  String? lockReadsAs;

  bool lockReadFails = false;
  bool lockDeleteFails = false;

  /// What a lookup of a lock throws, when set.
  Exception? lockReadThrows;

  /// Runs as a lock's create arrives, before the atServer stores it.
  Future<void> Function()? onTake;

  Iterable<DeleteVerbBuilder> get deletes =>
      verbs.map((v) => v.builder).whereType<DeleteVerbBuilder>();

  Iterable<UpdateVerbBuilder> advertisementWrites(String enrollment) => verbs
      .where((v) => v.enrollment == enrollment)
      .map((v) => v.builder)
      .whereType<UpdateVerbBuilder>()
      .where((b) => b.atKey.key == '__nskey');

  static bool _isLock(AtKey key) =>
      key.key == '_nskeylock' || key.key == '_rootlock';

  Future<String> handle(String enrollment, Object builder) async {
    verbs.add((enrollment: enrollment, builder: builder));
    if (builder is UpdateVerbBuilder) {
      final key = builder.atKey;
      if (_isLock(key)) {
        await onTake?.call();
        if (locks.containsKey('$key')) {
          throw IllegalStateException('Immutable records may not be updated');
        }
        locks['$key'] = builder.value as String;
      } else if (key.key == '__nskey') {
        advertised[key.namespace!] = builder.value as String;
      }
      return 'data:1';
    }
    if (builder is LLookupVerbBuilder && _isLock(builder.atKey)) {
      if (lockReadFails) {
        throw AtLookUpException('AT0011', 'connection closed');
      }
      if (lockReadThrows != null) throw lockReadThrows!;
      final value = lockReadsAs ?? locks['${builder.atKey}'];
      if (value == null) throw KeyNotFoundException('${builder.atKey}');
      return 'data:$value';
    }
    if (builder is DeleteVerbBuilder && _isLock(builder.atKey)) {
      if (lockDeleteFails) {
        throw AtLookUpException('AT0011', 'connection closed');
      }
      locks.remove('${builder.atKey}');
      return 'data:1';
    }
    throw StateError('this atServer does not answer $builder');
  }
}

void main() {
  const atSign = '@alice';
  const namespace = 'sshnp';
  const lockName = '_nskeylock.$namespace$atSign';

  final logs = RecordedLogs();
  final pair = pkamKeyPairFor(atSign, 'enroll-a');

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(AtKey());
    registerFallbackValue(FakeUpdateVerbBuilder());
  });

  setUp(logs.records.clear);

  /// A client of alice as [enrollment], against [server].
  MockAtClient client(_AtServer server, {String enrollment = 'enroll-a'}) {
    final atClient = MockAtClient();
    final remote = MockRemoteSecondary();
    final local = MockLocalSecondary();
    final lookUp = MockAtLookUp();

    when(() => atClient.getCurrentAtSign()).thenReturn(atSign);
    when(() => atClient.enrollmentId).thenReturn(enrollment);
    when(() => atClient.atKeysIo)
        .thenAnswer((_) => keysHoldingApkam(atSign, enrollment, pair));
    when(() => atClient.getLocalSecondary()).thenReturn(local);
    when(() => local.getPkamPublicKey())
        .thenAnswer((_) async => pair.atPublicKey.publicKey);
    when(() => local.getPkamPrivateKey())
        .thenAnswer((_) async => pair.atPrivateKey.privateKey);
    when(() => local.executeVerb(any(),
            cameFromServer: any(named: 'cameFromServer')))
        .thenAnswer((_) async => 'data:1');
    when(() => atClient.getRemoteSecondary()).thenReturn(remote);
    when(() => remote.atLookUp).thenReturn(lookUp);
    when(() => remote.executeCommand(any(that: startsWith('enroll:listns')),
        auth: any(named: 'auth'))).thenAnswer((_) async => 'data:[]');
    when(() => remote.executeVerb(any())).thenAnswer(
        (inv) => server.handle(enrollment, inv.positionalArguments[0]));
    when(() => atClient.getAtKeys(
            regex: any(named: 'regex'),
            showHiddenKeys: any(named: 'showHiddenKeys'),
            useRemoteAtServer: any(named: 'useRemoteAtServer')))
        .thenAnswer((_) async => []);
    when(() => atClient.get(any(),
            getRequestOptions: any(named: 'getRequestOptions')))
        .thenAnswer((inv) async {
      final key = inv.positionalArguments[0] as AtKey;
      final name = key.toString();
      if (key.key == '__nskey') {
        final served = server.advertised[key.namespace];
        if (served == null) throw AtKeyNotFoundException(name);
        return AtValue()..value = served;
      }
      if (key.key == pqSigningRootRecordName) throw KeyNotFoundException(name);
      if (server.revoked != null &&
          name == 'public:_apsk.${server.revoked}.a.__e$atSign') {
        throw AtKeyNotFoundException(name);
      }
      return AtValue()..value = pair.atPublicKey.publicKey;
    });
    return atClient;
  }

  Future<PublishedNskeyKeyRing> ring(MockAtClient atClient,
      {MintLock? mintLock}) async {
    final io = InMemoryAtKeysIo();
    await io.write(atSign, AtKeys());
    return PublishedNskeyKeyRing(atClient,
        mintLock: mintLock,
        privateFiling: NskeyPrivateFiling(keysIo: io, atSign: atSign));
  }

  /// [advertisement] signed as another client of alice, [enrollment],
  /// publishes it.
  Future<String> signedBy(
      String enrollment, NskeyAdvertisement advertisement) async {
    final signer =
        AtClientEnvelopeSigner(client(_AtServer(), enrollment: enrollment));
    return await signer.wrapAndSignAndJsonEncode(advertisement.toPayload(),
        type: EnvelopeType.nskeyRing);
  }

  /// An advertisement of a fresh key signed by [enrollment], as another
  /// client of alice publishes it.
  ///
  /// [published] and [createdAt] fix the key and the generation's stamp.
  Future<({String payload, String kid})> publishedBy(String enrollment,
      {XWingKeyPair? published, DateTime? createdAt}) async {
    published ??= await XWingKeyPair.generate();
    final payload = await signedBy(
        enrollment,
        NskeyAdvertisement.single(
          publicKey: published.publicKeyBytes,
          alg: SecretSharingAlgos.xWing,
          createdAt: createdAt,
          suites:
              SecretSharingAlgos.openableSuitesFor(SecretSharingAlgos.xWing),
        ));
    return (payload: payload, kid: nskeyKidOf(published.publicKeyBytes));
  }

  int indexOf(_AtServer server, bool Function(Object builder) where) =>
      server.verbs.indexWhere((v) => where(v.builder));

  bool isDelete(Object b) => b is DeleteVerbBuilder;
  bool isAdvertisement(Object b) =>
      b is UpdateVerbBuilder && b.atKey.key == '__nskey';

  test('A client releases the lock once it has published a key', () async {
    final server = _AtServer();

    final minted = await (await ring(client(server))).mintAndPublish(namespace);

    expect(server.advertised[namespace], isNotNull,
        reason: 'A client releases the lock once it has published a key: the '
            'control, a key was published');
    expect(server.deletes.map((d) => d.buildCommand()),
        ['delete:nc:force:$lockName\n'],
        reason: 'A client releases the lock once it has published a key: one '
            'forced delete of its own lock, with no commit entry');
    expect(indexOf(server, isDelete),
        greaterThan(indexOf(server, isAdvertisement)),
        reason: 'A client releases the lock once it has published a key: '
            'after the key is published');
    expect(server.locks, isEmpty);

    final next = await MintLock(client(server, enrollment: 'enroll-b'),
            releasesOnReturn: true)
        .withLock(nskeyMintLockKey(atSign, namespace), (_) async => 'taken');
    expect(next, 'taken',
        reason: 'A client releases the lock once it has published a key: '
            'another client of alice can take the lock at once');
    expect(minted.nskeyKid, isNotEmpty);
  });

  test('A client that finds a key already published releases the lock',
      () async {
    final server = _AtServer();
    final sibling = await publishedBy('enroll-sibling');
    server.onTake = () async => server.advertised[namespace] = sibling.payload;

    final adopted =
        await (await ring(client(server))).mintAndPublish(namespace);

    expect(adopted.nskeyKid, sibling.kid,
        reason: 'A client that finds a key already published releases the '
            'lock: it adopts that key');
    expect(server.advertisementWrites('enroll-a'), isEmpty,
        reason: 'A client that finds a key already published releases the '
            'lock: it mints nothing');
    expect(server.deletes, hasLength(1),
        reason: 'A client that finds a key already published releases the '
            'lock: it deletes the mint lock');
    expect(server.locks, isEmpty);
  });

  test('Too little of the lease left by elapsed time, and the lock is kept',
      () async {
    final server = _AtServer();
    final atClient = client(server);
    final lock = _RetimedLeaseLock(
        atClient,
        (taken) => retimedServerMutexLease(
            taken,
            DateTime.now().add(const Duration(minutes: 2)),
            Stopwatch()..start(),
            const Duration(seconds: 59)));

    await (await ring(atClient, mintLock: lock)).mintAndPublish(namespace);

    expect(server.advertised[namespace], isNotNull,
        reason: 'the control: the key was published under the lease');
    expect(server.verbs.map((v) => v.builder).whereType<LLookupVerbBuilder>(),
        hasLength(1),
        reason: 'the control: the re-timed lease still names this client, so '
            'it read the lock and only the margin kept it');
    expect(logs.at('INFO'),
        contains(contains('Not releasing $lockName: less than')),
        reason: 'the control: the margin is what kept it, not the holder '
            'check');
    expect(server.deletes, isEmpty,
        reason: 'Too little of the lease left by elapsed time, and the lock '
            'is kept: 59 s left by its stopwatch, two minutes by the wall '
            'clock, and it does not delete the mint lock');
    expect(server.locks.keys, [lockName], reason: 'it expires with its ttl');
  });

  test('Too little of the lease left by the wall clock, and the lock is kept',
      () async {
    final server = _AtServer();
    final atClient = client(server);
    final lock = _RetimedLeaseLock(
        atClient,
        (taken) => retimedServerMutexLease(
            taken,
            DateTime.now().add(const Duration(seconds: 59)),
            Stopwatch()..start(),
            const Duration(minutes: 2)));

    await (await ring(atClient, mintLock: lock)).mintAndPublish(namespace);

    expect(server.advertised[namespace], isNotNull,
        reason: 'the control: the key was published under the lease');
    expect(server.verbs.map((v) => v.builder).whereType<LLookupVerbBuilder>(),
        hasLength(1),
        reason: 'the control: the re-timed lease still names this client, so '
            'it read the lock and only the margin kept it');
    expect(logs.at('INFO'),
        contains(contains('Not releasing $lockName: less than')),
        reason: 'the control: the margin is what kept it, not the holder '
            'check');
    expect(server.deletes, isEmpty,
        reason: 'Too little of the lease left by the wall clock, and the lock '
            'is kept: two minutes left by its stopwatch, 59 s before the lock '
            'expires by the wall clock, and it does not delete the mint lock');
    expect(server.locks.keys, [lockName]);
  });

  test('A lock that no longer names this client is not deleted', () async {
    final server = _AtServer()..lockReadsAs = 'enroll-b:0123456789abcdef';

    await (await ring(client(server))).mintAndPublish(namespace);

    expect(server.advertised[namespace], isNotNull,
        reason: 'the control: the key was published');
    expect(
        server.verbs
            .map((v) => v.builder)
            .whereType<LLookupVerbBuilder>()
            .map((b) => '${b.atKey}'),
        [lockName],
        reason: 'the control: it read the lock before deciding');
    expect(server.deletes, isEmpty,
        reason: 'A lock that no longer names this client is not deleted: it '
            'deletes nothing');
    expect(logs.at('WARNING'),
        contains(contains('Not releasing $lockName: it no longer names')),
        reason: 'and says so at warning: the lock was lost while this client '
            'held it');
  });

  test('A lock taken again by a second ring of this process is not deleted',
      () async {
    final server = _AtServer();
    final atClient = client(server);
    final first = await ring(atClient);
    final second = await ring(atClient);
    const ttl = Duration(minutes: 2);

    await first.mintAndPublish(namespace, conveyFirst: (_) async {
      server.locks.clear();
      expect(
          await second.mintLock
              .acquire(nskeyMintLockKey(atSign, namespace, ttl: ttl), ttl),
          isNotNull,
          reason: 'the control: the second ring took the lock the first lost');
    });

    expect(server.advertised[namespace], isNotNull,
        reason: 'the control: the first ring published');
    expect(server.deletes, isEmpty,
        reason: 'A lock that no longer names this client is not deleted: the '
            'second ring\'s lock, taken by the same enrollment in the same '
            'process, names a different lease');
    expect(server.locks.keys, [lockName]);
  });

  test('A lock already gone when released is not a failure', () async {
    for (final arm in ['absent', 'expired']) {
      final server = _AtServer();
      if (arm == 'absent') {
        server.lockReadThrows = KeyNotFoundException(lockName);
      } else {
        server.lockReadsAs = 'null';
      }
      logs.records.clear();

      final minted =
          await (await ring(client(server))).mintAndPublish(namespace);

      expect(minted.nskeyKid, isNotEmpty);
      expect(server.deletes, isEmpty, reason: 'nothing to delete ($arm)');
      expect(logs.at('INFO'),
          contains(contains('Not releasing $lockName: it is no longer held')),
          reason: 'A lock that cannot be read or deleted leaves the mint '
              'successful: a lock already gone is logged as no longer held '
              '($arm)');
      expect(logs.at('WARNING').where((m) => m.contains(lockName)), isEmpty,
          reason: 'and not as a failure ($arm)');
    }
  });

  test('A client stopped while releasing the lock stops', () async {
    final server = _AtServer()
      ..lockReadThrows = StoppedException('the client was stopped');

    await expectLater((await ring(client(server))).mintAndPublish(namespace),
        throwsA(isA<StoppedException>()),
        reason: 'a stop during the release is the client being stopped, not '
            'a release that failed, so it is rethrown');
    expect(server.advertised[namespace], isNotNull,
        reason: 'the control: the stop came after the key was published');
    expect(server.deletes, isEmpty);
  });

  test('A failed turn keeps the lock to its ttl', () async {
    final server = _AtServer();
    final failure = StateError('the conveyance failed');

    await expectLater(
        (await ring(client(server)))
            .mintAndPublish(namespace, conveyFirst: (_) async => throw failure),
        throwsA(same(failure)),
        reason: 'A failed turn keeps the lock to its ttl: the failure is '
            'reported as before');
    expect(server.advertised[namespace], isNull,
        reason: 'it failed before the key was published');
    expect(server.deletes, isEmpty,
        reason: 'A failed turn keeps the lock to its ttl: the mint lock is not '
            'deleted');
    expect(server.locks.keys, [lockName]);
  });

  test('A lock that cannot be read or deleted leaves the mint successful',
      () async {
    for (final arm in ['read', 'delete']) {
      final server = _AtServer()
        ..lockReadFails = arm == 'read'
        ..lockDeleteFails = arm == 'delete';
      logs.records.clear();

      final minted =
          await (await ring(client(server))).mintAndPublish(namespace);

      expect(server.advertised[namespace], isNotNull);
      expect(minted.nskeyKid, isNotEmpty,
          reason: 'A lock that cannot be read or deleted leaves the mint '
              'successful: with its $arm failing, the mint returns the '
              'published key');
      expect(server.locks.keys, [lockName],
          reason: 'the lock is left to its ttl ($arm failing)');
      expect(
          logs.at('WARNING'),
          contains(allOf(contains('Could not release $lockName'),
              contains('connection closed'))),
          reason: 'with a warning ($arm failing)');
    }
  });

  test('A revoked signer no longer blocks the atSign\'s other clients',
      () async {
    final server = _AtServer();
    final first =
        await (await ring(client(server, enrollment: 'enroll-minter')))
            .mintAndPublish(namespace);
    server.revoked = 'enroll-minter';

    final next = await (await ring(client(server))).mintAndPublish(namespace);

    expect(server.advertisementWrites('enroll-a'), hasLength(1),
        reason: 'A revoked signer no longer blocks the atSign\'s other '
            'clients: it takes the lock and mints a new key at once, without '
            'being refused');
    expect(next.nskeyKid, isNot(first.nskeyKid));
    expect(server.advertised[namespace],
        server.advertisementWrites('enroll-a').single.value);
  });

  test('A rotation whose key was replaced while it waited stands down',
      () async {
    final server = _AtServer();
    final keyRing = await ring(client(server));
    final decided = await keyRing.mintAndPublish(namespace);
    final replacement = await publishedBy('enroll-sibling');
    server.onTake =
        () async => server.advertised[namespace] = replacement.payload;
    final deletesBefore = server.deletes.length;

    await expectLater(
        keyRing.rotate(namespace),
        throwsA(isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
                contains('rotation of $atSign:$namespace did not happen'),
                contains('the key it meant to replace, ${decided.nskeyKid}, '
                    'was already replaced'),
                contains(replacement.kid)))),
        reason: 'A rotation whose key was replaced while it waited stands '
            'down: it reports that the rotation did not happen because the '
            'key it meant to replace was already replaced');
    expect(server.advertisementWrites('enroll-a'), hasLength(1),
        reason: 'it mints nothing: the one write is the first mint');
    expect(server.advertised[namespace], replacement.payload);
    expect(server.deletes.length, deletesBefore + 1,
        reason: 'and releases the lock');
    expect(server.locks, isEmpty);
  });

  test(
      'A rotation decided on a key another client has since rotated stands '
      'down', () async {
    final server = _AtServer();
    final ringA = await ring(client(server));
    final ringB = await ring(client(server, enrollment: 'enroll-b'));
    final n = await ringA.mintAndPublish(namespace);
    final decided = await ringB.publishedAdvertisement(atSign, namespace);
    expect(decided!.nskeyKid, n.nskeyKid,
        reason: 'the control: B decided on generation N');
    final rotated = (await ringA.rotate(namespace)).rotated;
    expect(server.locks, isEmpty,
        reason: 'the control: A rotated N to N+1 and released the lock');

    await expectLater(
        ringB.rotate(namespace, decidedOn: decided),
        throwsA(isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
                contains('the key it meant to replace, ${n.nskeyKid}, was '
                    'already replaced: another client published '
                    '${rotated.nskeyKid} first'),
                contains('rotation of $atSign:$namespace did not happen')))),
        reason: 'A rotation whose key was replaced while it waited stands '
            'down: B decided on N, A rotated N to N+1 before B began, and B '
            'stands down rather than rotating N+1');
    expect(server.advertisementWrites('enroll-b'), isEmpty,
        reason: 'B mints nothing');
    expect(server.locks, isEmpty, reason: 'and releases the lock');
  });

  test('A rotation stands down for a new generation that kept the same key',
      () async {
    final server = _AtServer();
    final keyRing = await ring(client(server));
    final key = await XWingKeyPair.generate();
    final decided = await publishedBy('enroll-sibling',
        published: key, createdAt: DateTime.utc(2026, 1, 1));
    final republished = await publishedBy('enroll-sibling',
        published: key, createdAt: DateTime.utc(2026, 2, 1));
    expect(republished.kid, decided.kid,
        reason: 'the control: the two generations name the same key');
    server.advertised[namespace] = decided.payload;
    server.onTake =
        () async => server.advertised[namespace] = republished.payload;

    await expectLater(keyRing.rotate(namespace), throwsA(isA<StateError>()),
        reason: 'A rotation whose key was replaced while it waited stands '
            'down: the generation, not only the key a sender prefers, is '
            'what must be unchanged');
    expect(server.advertisementWrites('enroll-a'), isEmpty);
  });

  test('A rotation stands down when another client added to its generation',
      () async {
    final server = _AtServer();
    final keyRing = await ring(client(server));
    final key = await XWingKeyPair.generate();
    final createdAt = DateTime.utc(2026, 1, 1);
    final decided = await publishedBy('enroll-sibling',
        published: key, createdAt: createdAt);
    final mlKem = SecretSharingAlgos.kemFor(SecretSharingAlgos.mlKem1024)!;
    final added = (await mlKem.keyPairFromSeed(mlKem.newSeed())).publicKey;
    final grown = NskeyAdvertisement(
        v: nskeyAdvertisementVersion,
        createdAt: createdAt,
        keys: [
          for (final (alg, pub) in [
            (SecretSharingAlgos.xWing, key.publicKeyBytes),
            (SecretSharingAlgos.mlKem1024, added),
          ])
            PackageKey.fromBytes(
                use: SecretSharingAlgos.useEnc, alg: alg, pub: pub)
        ]);
    expect(grown.nskeyKid, decided.kid,
        reason: 'the control: the generation gained a key, and the key a '
            'sender prefers is unchanged');
    server.advertised[namespace] = decided.payload;
    final grownPayload = await signedBy('enroll-sibling', grown);
    server.onTake = () async => server.advertised[namespace] = grownPayload;

    await expectLater(
        keyRing.rotate(namespace),
        throwsA(isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
                contains('the generation it meant to replace, ${decided.kid}, '
                    'had its key set changed: another client published first'),
                isNot(contains('already replaced'))))),
        reason: 'A rotation whose key was replaced while it waited stands '
            'down: a generation another client added to is reported as '
            'changed, not as replaced by the same key');
    expect(server.advertisementWrites('enroll-a'), isEmpty);
    expect(server.locks, isEmpty, reason: 'and the lock is released');
  });

  test(
      'A rotation stands down when another client\'s add changed the key a '
      'sender prefers', () async {
    final server = _AtServer();
    final keyRing = await ring(client(server));
    final createdAt = DateTime.utc(2026, 1, 1);
    final mlKem = SecretSharingAlgos.kemFor(SecretSharingAlgos.mlKem1024)!;
    final mlKemKey = PackageKey.fromBytes(
        use: SecretSharingAlgos.useEnc,
        alg: SecretSharingAlgos.mlKem1024,
        pub: (await mlKem.keyPairFromSeed(mlKem.newSeed())).publicKey);
    final xWingKey = PackageKey.fromBytes(
        use: SecretSharingAlgos.useEnc,
        alg: SecretSharingAlgos.xWing,
        pub: (await XWingKeyPair.generate()).publicKeyBytes);
    final decided = NskeyAdvertisement(
        v: nskeyAdvertisementVersion, createdAt: createdAt, keys: [mlKemKey]);
    final grown = NskeyAdvertisement(
        v: nskeyAdvertisementVersion,
        createdAt: createdAt,
        keys: [mlKemKey, xWingKey]);
    expect(grown.nskeyKid, isNot(decided.nskeyKid),
        reason: 'the control: adding X-Wing to an ML-KEM-only generation '
            'changes the key a sender prefers');
    server.advertised[namespace] = await signedBy('enroll-sibling', decided);
    final grownPayload = await signedBy('enroll-sibling', grown);
    server.onTake = () async => server.advertised[namespace] = grownPayload;

    await expectLater(
        keyRing.rotate(namespace),
        throwsA(isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
                contains('the generation it meant to replace, '
                    '${decided.nskeyKid}, had its key set changed: another '
                    'client published first'),
                isNot(contains('already replaced'))))),
        reason: 'A rotation whose key was replaced while it waited stands '
            'down: a generation another client added to keeps its createdAt, '
            'and is reported as changed even when the key a sender prefers '
            'moved');
    expect(server.advertisementWrites('enroll-a'), isEmpty);
    expect(server.locks, isEmpty, reason: 'and the lock is released');
  });

  test('A rotation whose key is gone when it takes the lock stands down',
      () async {
    final server = _AtServer();
    final keyRing = await ring(client(server));
    final published = await publishedBy('enroll-sibling');
    server.advertised[namespace] = published.payload;
    server.onTake = () async => server.advertised.remove(namespace);

    await expectLater(
        keyRing.rotate(namespace),
        throwsA(isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
                contains('the key it meant to replace, ${published.kid}, is '
                    'no longer published there in a form that verifies'),
                isNot(contains('another client'))))),
        reason: 'A rotation whose key was replaced while it waited stands '
            'down: with nothing that verifies published under the lock, the '
            'mint path, not a rotation, replaces it');
    expect(server.advertisementWrites('enroll-a'), isEmpty,
        reason: 'it mints nothing');
    expect(server.locks, isEmpty, reason: 'and releases the lock');
  });

  test('A rotation whose key is unchanged goes ahead', () async {
    final server = _AtServer();
    final keyRing = await ring(client(server));
    final decided = await keyRing.mintAndPublish(namespace);
    server.verbs.clear();

    final outcome = await keyRing.rotate(namespace);

    expect(outcome.superseded.nskeyKid, decided.nskeyKid);
    expect(outcome.rotated.nskeyKid, isNot(decided.nskeyKid),
        reason: 'A rotation whose key is unchanged goes ahead: it mints a '
            'successor');
    expect(server.advertisementWrites('enroll-a'), hasLength(1),
        reason: 'and publishes it');
    expect(server.deletes, hasLength(1));
    expect(indexOf(server, isDelete),
        greaterThan(indexOf(server, isAdvertisement)),
        reason: 'and then releases the lock');
    expect(server.locks, isEmpty);
  });

  test('The signing root\'s mint lock is still released only by its ttl',
      () async {
    final server = _AtServer();
    final io = InMemoryAtKeysIo();
    await io.write(atSign, AtKeys());

    // NOTE: a lock as long as a namespace key's, so the release margin alone
    // would not keep it.
    final root = await PqSigningRoot(client(server),
            keysIo: io, lockTtl: const Duration(minutes: 2))
        .mintIfAbsent(isFullyPrivileged: true);

    expect(root, isNotNull, reason: 'the control: the root was minted');
    expect(server.deletes, isEmpty,
        reason: 'The signing root\'s mint lock is still released only by its '
            'ttl: it does not delete the signing root\'s mint lock');
    expect(server.locks.keys, ['_rootlock$atSign'],
        reason: 'the lock was taken, and is left to its ttl');
  });
}
