import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart'
    show AtClientEnvelopeSigner, Secret;
import 'package:at_client/src/crypto/nskey/mint_lock.dart' show MintLock;
import 'package:at_client/src/crypto/nskey/nskey_records.dart'
    show nskeyMintLockKey;
import 'package:at_client/src/signing/envelope_signature.dart'
    show EnvelopeType, SignedEnvelope;
import 'package:at_commons/at_builders.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';
import 'test_utils/mocks.dart';
import 'test_utils/test_keypairs.dart';
import 'test_utils/ml_dsa_keyfile.dart' show keysHoldingApkam;

/// A bare mock, shadowing the shared one in `test_utils/mocks.dart` whose
/// concrete `getPreferences()` override cannot be stubbed.
class MockAtClient extends Mock implements AtClient {}

/// A lock that is taken successfully and hands out a lease that has already
/// run out — the slow-winner case, without waiting for a real ttl.
class _SpentLeaseLock extends MintLock {
  _SpentLeaseLock(super.atClient) : super(releasesOnReturn: false);

  @override
  Future<T?> withLock<T>(
          AtKey lockKey, Future<T> Function(ServerMutexLease lease) mint) =>
      mint(ServerMutexLease(
          lockKey, DateTime.now().subtract(const Duration(seconds: 1))));
}

/// A lock that is taken successfully and hands out a lease of [length].
class _ShortLeaseLock extends MintLock {
  _ShortLeaseLock(super.atClient, this.length) : super(releasesOnReturn: false);

  final Duration length;

  /// The lease most recently handed out.
  ServerMutexLease? lease;

  @override
  Future<T?> withLock<T>(
          AtKey lockKey, Future<T> Function(ServerMutexLease lease) mint) =>
      mint(lease = ServerMutexLease(lockKey, DateTime.now().add(length)));
}

/// Holds a verification once it has been asked for.
class _HeldVerifier implements AdvertisedKeyVerifier {
  _HeldVerifier(this._inner);

  final AdvertisedKeyVerifier _inner;
  ({Completer<void> taken, Completer<void> release})? _hold;

  ({Completer<void> taken, Completer<void> release}) holdNext() =>
      _hold = (taken: Completer<void>(), release: Completer<void>());

  @override
  Future<NskeyAdvertisement> verify(String owner, String payload) async {
    final hold = _hold;
    _hold = null;
    hold?.taken.complete();
    await hold?.release.future;
    return _inner.verify(owner, payload);
  }
}

/// Minting a namespace key: the interlock between an atSign's own
/// enrollments, and the ordering that stops a key being published before
/// anyone can open it.
void main() {
  const atSign = '@alice';
  const namespace = 'app_1.my_apps';

  setUpAll(() {
    registerFallbackValue(AtKey());
    registerFallbackValue(FakeUpdateVerbBuilder());
  });

  /// A client whose remote verbs succeed, recording what was sent, and serving
  /// back whatever has been published to the one record these tests turn on.
  /// [lockAlreadyHeld] makes the lock's immutable create fail, which is how the
  /// atServer reports that another client already holds it.
  ({
    MockAtClient client,
    List<AtKey> verbs,
    List<Object> builders,
    Map<String, String?> values,
    Map<String, DateTime> verbTimes,
    Map<String, String> advertised,

    /// The `updatedAt` the atServer serves with the advertisement record, by
    /// namespace. Absent unless a test sets one.
    Map<String, DateTime> advertisedStamps,
    List<GetRequestOptions?> advertisementReads,

    /// Every write handed to local storage.
    List<({UpdateVerbBuilder builder, bool cameFromServer})> filedLocally,

    /// [takeDelay] makes the lock's own take slow, which is the only way to
    /// tell a lease stamped BEFORE the request from one stamped after it.
  }) client(
      {bool lockAlreadyHeld = false, Duration takeDelay = Duration.zero}) {
    final atClient = MockAtClient();
    final secondary = MockRemoteSecondary();
    final lookUp = MockAtLookUp();
    final verbs = <AtKey>[];
    // NOTE: every builder, not only the updates — a recorder that kept only
    // updates cannot tell an absent delete from an unrecorded one.
    final builders = <Object>[];
    final values = <String, String?>{};
    final verbTimes = <String, DateTime>{};
    // The atServer's copy of `public:__nskey.<ns>@alice`, by namespace.
    final advertised = <String, String>{};
    final advertisedStamps = <String, DateTime>{};
    final advertisementReads = <GetRequestOptions?>[];
    final filedLocally = <({UpdateVerbBuilder builder, bool cameFromServer})>[];
    final local = MockLocalSecondary();
    when(() => atClient.getLocalSecondary()).thenReturn(local);
    when(() => local.executeVerb(any(),
        cameFromServer: any(named: 'cameFromServer'))).thenAnswer((inv) async {
      filedLocally.add((
        builder: inv.positionalArguments[0] as UpdateVerbBuilder,
        cameFromServer: inv.namedArguments[#cameFromServer] as bool,
      ));
      return 'data:1';
    });
    final pair = pkamKeyPairFor(atSign, 'enroll-a');
    when(() => local.getPkamPublicKey())
        .thenAnswer((_) async => pair.atPublicKey.publicKey);
    when(() => local.getPkamPrivateKey())
        .thenAnswer((_) async => pair.atPrivateKey.privateKey);

    when(() => atClient.getCurrentAtSign()).thenReturn(atSign);
    when(() => atClient.getRemoteSecondary()).thenReturn(secondary);
    when(() => secondary.atLookUp).thenReturn(lookUp);
    when(() => atClient.enrollmentId).thenReturn('enroll-a');
    when(() => atClient.atKeysIo).thenAnswer(
        (_) => keysHoldingApkam(atSign, atClient.enrollmentId, pair));
    // NOTE: an EMPTY roster, and said rather than left unstubbed. A read miss
    // broadcasts a pull to the namespace's other enrollments, and here there
    // are none - which is the situation these tests are in. Matched on the
    // command so no other verb is answered by accident;
    // `listForNamespace` refuses to read an unparseable response as an empty
    // roster on purpose, because that would withhold key material from every
    // member of the namespace.
    when(() => secondary.executeCommand(any(that: startsWith('enroll:listns')),
        auth: any(named: 'auth'))).thenAnswer((_) async => 'data:[]');
    // NOTE: no conveyance record is waiting, and said rather than left
    // unstubbed: a miss on a private fetches them before it asks.
    when(() => atClient.getAtKeys(
            regex: any(named: 'regex'),
            showHiddenKeys: any(named: 'showHiddenKeys'),
            useRemoteAtServer: any(named: 'useRemoteAtServer')))
        .thenAnswer((_) async => []);
    when(() => atClient.put(any(), any(),
            putRequestOptions: any(named: 'putRequestOptions')))
        .thenAnswer((_) async => true);
    when(() => atClient.get(any(),
            getRequestOptions: any(named: 'getRequestOptions')))
        .thenAnswer((inv) async {
      final key = inv.positionalArguments[0] as AtKey;
      // Anything that is not the advertisement is the `_apsk` its signature is
      // checked against — one key for every enrollment of this atSign, so an
      // advertisement signed by the fixture verifies whichever enrollment it
      // claims.
      if (key.key != '__nskey') {
        return AtValue()..value = pair.atPublicKey.publicKey;
      }
      advertisementReads
          .add(inv.namedArguments[#getRequestOptions] as GetRequestOptions?);
      final serving = advertised[key.namespace];
      if (serving == null) throw AtKeyNotFoundException('$key');
      final stamp = advertisedStamps[key.namespace];
      return AtValue()
        ..value = serving
        ..metadata = stamp == null ? null : (Metadata()..updatedAt = stamp);
    });

    when(() => secondary.executeVerb(any())).thenAnswer((inv) async {
      final builder = inv.positionalArguments[0] as Object;
      builders.add(builder);
      if (builder is UpdateVerbBuilder) {
        verbs.add(builder.atKey);
        verbTimes[builder.atKey.key] = DateTime.now();
        values[builder.atKey.key] = builder.value;
        if (builder.atKey.key == '_nskeylock' && takeDelay > Duration.zero) {
          await Future<void>.delayed(takeDelay);
        }
        if (builder.atKey.key == '_nskeylock' && lockAlreadyHeld) {
          // What the atServer says to the loser of the race.
          throw IllegalStateException('Immutable records may not be updated');
        }
        if (builder.atKey.key == '__nskey') {
          advertised[builder.atKey.namespace!] = builder.value as String;
        }
      }
      return 'data:1';
    });
    return (
      client: atClient,
      verbs: verbs,
      builders: builders,
      values: values,
      verbTimes: verbTimes,
      advertised: advertised,
      advertisedStamps: advertisedStamps,
      advertisementReads: advertisementReads,
      filedLocally: filedLocally,
    );
  }

  Future<NskeyPrivateFiling> filing() async {
    final io = InMemoryAtKeysIo();
    await io.write(atSign, AtKeys());
    return NskeyPrivateFiling(keysIo: io, atSign: atSign);
  }

  test('a read that began before a rotation published does not undo it',
      () async {
    final c = client();
    final verifier = _HeldVerifier(ApkamSignedAdvertisedKeys(c.client));
    final ring = PublishedNskeyKeyRing(c.client,
        verifier: verifier, privateFiling: await filing());
    final old = await ring.mintAndPublish(namespace);
    late final Future<NskeyAdvertisement?> read;
    late final Completer<void> release;

    final rotated = await ring.rotate(namespace, conveyFirst: (_) async {
      final hold = verifier.holdNext();
      read = ring.publishedAdvertisement(atSign, namespace);
      await hold.taken.future;
      release = hold.release;
    });
    release.complete();

    expect((await read)?.nskeyKid, old.nskeyKid, reason: 'the premise');
    expect((await ring.currentPublic(atSign, namespace))?.nskeyKid,
        rotated.rotated.nskeyKid);
  });

  test('the advertisement is published to the atServer, never by a local put',
      () async {
    final c = client();
    final filer = await filing();
    final ring = PublishedNskeyKeyRing(c.client, privateFiling: filer);

    final advertisement = await ring.mintAndPublish(namespace);

    expect(c.values['__nskey'], isNotNull);
    expect(c.advertised[namespace], c.values['__nskey']);
    expect(advertisement.nskeyKid, isNotEmpty);

    // NOTE: a local put would queue the key's name for a sync push that sends
    // whatever local storage holds when it drains, putting the superseded
    // generation back on the atServer.
    verifyNever(() => c.client
        .put(any(), any(), putRequestOptions: any(named: 'putRequestOptions')));
  });

  test(
      "Every envelope at_client signs names its signer's Atsign: its nskey "
      'advertisement through PublishedNskeyKeyRing.mintAndPublish', () async {
    final c = client();
    final ring = PublishedNskeyKeyRing(c.client, privateFiling: await filing());

    await ring.mintAndPublish(namespace);

    final envelope = SignedEnvelope.fromJson(
        jsonDecode(c.values['__nskey']!) as Map<String, dynamic>);
    expect(envelope.signatures.map((s) => s.iss).toSet(), {atSign});
    expect(envelope.signerAtSign, atSign);
  });

  test('a mint files what it published locally, without queueing a push',
      () async {
    final c = client();
    final ring = PublishedNskeyKeyRing(c.client, privateFiling: await filing());

    await ring.mintAndPublish(namespace);

    final advertisements =
        c.filedLocally.where((f) => f.builder.atKey.key == '__nskey').toList();
    expect(advertisements, hasLength(1),
        reason: 'a local-first re-read would otherwise find whatever '
            'generation local storage held before, until sync pulled this '
            'one down');
    expect(advertisements.single.builder.buildCommand().split(' ').first,
        'update:isEncrypted:false:public:__nskey.app_1.my_apps@alice');
    expect(advertisements.single.builder.value, c.advertised[namespace]);
    expect(advertisements.single.cameFromServer, isTrue,
        reason: 'a queued local write carries only the key\'s name, and a '
            'drain sends whatever local storage holds by then');
  });

  test('the private is durable before the public half is published', () async {
    final c = client();
    final filer = await filing();
    final ring = PublishedNskeyKeyRing(c.client, privateFiling: filer);

    final advertisement = await ring.mintAndPublish(namespace);

    expect(await filer.read(namespace, advertisement.nskeyKid), isNotNull,
        reason: 'a key published ahead of its private leaves every sender '
            'sealing to something nobody can open, and rotation replaces the '
            'key rather than decrypting what was written meanwhile');
    final published = c.verbs.where((k) => k.key.startsWith('__nskey') == true);
    expect(published, hasLength(1));
  });

  group('UC-A3.7 · Given nothing published for the namespace', () {
    test(
        'when this client filed a generation it then failed to publish, then '
        'its next mint publishes a fresh one and retires the filed one',
        () async {
      final c = client();
      final filer = await filing();
      final secondary = c.client.getRemoteSecondary()!;
      var refuse = true;
      when(() => secondary.executeVerb(any(
          that: isA<UpdateVerbBuilder>().having(
              (b) => b.atKey.key, 'key', '__nskey')))).thenAnswer((inv) async {
        if (refuse) throw StoppedException('the client stopped');
        final builder = inv.positionalArguments[0] as UpdateVerbBuilder;
        c.advertised[builder.atKey.namespace!] = builder.value as String;
        return 'data:1';
      });
      await expectLater(
          PublishedNskeyKeyRing(c.client, privateFiling: filer)
              .mintAndPublish(namespace),
          throwsA(isA<StoppedException>()));
      final filed = await filer.filedFor(namespace);
      expect(filed, hasLength(1), reason: 'the stop landed after the filing');

      refuse = false;
      final conveyed = <List<String>>[];
      final advertisement =
          await PublishedNskeyKeyRing(c.client, privateFiling: filer)
              .mintAndPublish(namespace,
                  conveyFirst: (kids) async => conveyed.add(kids));

      expect(advertisement.nskeyKid, isNot(filed.single.nskeyKid),
          reason: 'a cold-start mint publishes only what it minted itself');
      expect(conveyed, [
        [advertisement.nskeyKid]
      ]);
      expect((await filer.filedFor(namespace)).map((f) => f.nskeyKid),
          [advertisement.nskeyKid],
          reason: 'the filed generation is retired before the mint');
      expect(await filer.readSeed(namespace, filed.single.nskeyKid), isNotNull,
          reason: 'retired, not removed: anything sealed to it still opens');
    });

    test(
        'when another enrollment conveyed this client a generation and never '
        'published it, then this client\'s mint publishes a fresh one and '
        'retires the conveyed one', () async {
      final c = client();
      final filer = await filing();
      final kem = SecretSharingAlgos.kemFor(SecretSharingAlgos.xWing)!;
      final seed = kem.newSeed();
      final conveyedKid =
          nskeyKidOf((await kem.keyPairFromSeed(seed)).publicKey);
      expect(
          await filer.file(Secret(
              namespace: namespace,
              name: '${NskeyPrivateFiling.secretNamePrefix}$conveyedKid',
              value: base64Encode(seed))),
          isTrue);
      expect((await filer.filedFor(namespace)).map((f) => f.nskeyKid),
          [conveyedKid],
          reason: 'the control: the conveyed private is filed active, under '
              'the kid its seed derives, before the mint runs');

      final advertisement =
          await PublishedNskeyKeyRing(c.client, privateFiling: filer)
              .mintAndPublish(namespace);

      expect(advertisement.keys.map((k) => k.kid), isNot(contains(conveyedKid)),
          reason: 'a cold-start mint publishes only what it minted itself, '
              'whoever minted what is filed');
      expect((await filer.filedFor(namespace)).map((f) => f.nskeyKid),
          [advertisement.nskeyKid]);
      expect(await filer.readSeed(namespace, conveyedKid), isNotNull);
    });

    test(
        'when a second process of this enrollment mints while the first is '
        'conveying, then it mints and retires nothing, and a fresh process '
        'seals to what the first published', () async {
      final c = client();
      // NOTE: the lock as the atServer keeps it: the first create wins, every
      // later one is refused until the ttl, which outlasts this test, and a
      // read serves the value the winner wrote, as llookup:all does.
      final secondary = c.client.getRemoteSecondary()!;
      String? lockValue;
      when(() => secondary.executeVerb(any(
              that: isA<UpdateVerbBuilder>()
                  .having((b) => b.atKey.key, 'key', '_nskeylock'))))
          .thenAnswer((inv) async {
        if (lockValue != null) {
          throw IllegalStateException('Immutable records may not be updated');
        }
        lockValue =
            (inv.positionalArguments[0] as UpdateVerbBuilder).value as String;
        return 'data:1';
      });
      when(() => secondary.executeVerb(any(
              that: isA<LLookupVerbBuilder>()
                  .having((b) => b.atKey.key, 'key', '_nskeylock'))))
          .thenAnswer((inv) async => 'data:${jsonEncode({
                    'key':
                        '${(inv.positionalArguments[0] as LLookupVerbBuilder).atKey}',
                    'data': lockValue,
                    'metaData': {
                      'expiresAt': DateTime.now()
                          .toUtc()
                          .add(const Duration(minutes: 2))
                          .toIso8601String()
                    },
                  })}');
      // NOTE: one keyfile, as two processes of one enrollment share it.
      final filer = await filing();
      PublishedNskeyKeyRing process() => PublishedNskeyKeyRing(c.client,
          privateFiling: filer,
          requestConveyance: (ns, name) async {},
          fetchConveyance: () async {});
      final conveying = Completer<List<String>>();
      final release = Completer<void>();
      final firstMint =
          process().mintAndPublish(namespace, conveyFirst: (kids) async {
        conveying.complete(kids);
        await release.future;
      });
      final first = (await conveying.future).single;

      await expectLater(
          process().mintAndPublish(namespace),
          throwsA(isA<StateError>().having((e) => e.message, 'message',
              contains('has published no advertisement yet'))),
          reason: 'the first process holds the mint lock, and every refusal '
              'is contention, whichever client took the lock');
      expect((await filer.filedFor(namespace)).map((f) => f.nskeyKid), [first],
          reason: 'the first process\'s generation, filed and not yet '
              'published, is still active in the shared keyfile');

      release.complete();
      expect((await firstMint).nskeyKid, first);
      expect(c.advertised[namespace], isNotNull);

      final fresh = process();
      expect(await fresh.heldPublic(atSign, namespace, first), isNotNull,
          reason: 'a fresh process holds the published generation as one it '
              'can seal to');
      final ck =
          ContentKey(Uint8List.fromList(base64Decode(AESKey.generate(32).key)));
      final conveyance = AtKey()
        ..key = '${ck.ckKid}.__ck'
        ..namespace = namespace
        ..sharedBy = atSign
        ..metadata = Metadata();
      await NskeyProvider(keyRing: fresh, cache: ContentKeyCache()).encrypt(
          CryptoContext(atClient: c.client), conveyance, ck.toBase64());
      expect(conveyance.metadata.appMetadata?.additional?['nskeyKid'], first,
          reason: 'its write seals to the generation the first process '
              'published');
    });
  });

  test('a ring built from the client alone files into the client\'s keyfile',
      () async {
    final c = client();
    final io = InMemoryAtKeysIo();
    final pair = pkamKeyPairFor(atSign, 'enroll-a');
    await io.write(
        atSign,
        AtKeys()
          ..fileLegacyMaterial(
              apkamPublicKey: pair.atPublicKey.publicKey,
              apkamPrivateKey: pair.atPrivateKey.privateKey));
    when(() => c.client.atKeysIo).thenReturn(io);

    final ring = PublishedNskeyKeyRing(c.client);
    expect(ring.privateFiling, isNotNull,
        reason: 'the mechanism: a ring given no filing derives one from the '
            'client. Without this the read below could pass on the ring\'s '
            'own in-memory copy and prove nothing about durability');

    final advertisement = await ring.mintAndPublish(namespace);

    // Read through a SEPARATE filing over the same key source, standing for
    // the next process: what is asserted is that the seed reached the keyfile,
    // not that the ring that minted it remembers it.
    expect(
        await NskeyPrivateFiling(keysIo: io, atSign: atSign)
            .read(namespace, advertisement.nskeyKid),
        isNotNull);
  });

  test('the published advertisement emits its exact wire shape — raw literals',
      () async {
    // NOTE: raw strings deliberately — an assertion made through the constants
    // that define these values follows a change silently, so only this pin
    // fails when the wire moves. The entry spelling `{use, alg, pub, kid}`
    // inside `{v, createdAt, keys, suites}` is shared with the `_apsk`
    // advertisement and the enrollment key package, so a field renamed here is
    // a field renamed in three records.
    final c = client();
    final ring = PublishedNskeyKeyRing(c.client, privateFiling: await filing());

    final advertisement = await ring.mintAndPublish(namespace);

    final envelope = jsonDecode(c.values['__nskey']!) as Map<String, dynamic>;
    expect(envelope.keys.toList(), ['payload', 'signatures'],
        reason: 'the envelope — RFC 7515 general JSON serialization, pinned '
            'as shape documentation');
    final payload = (SignedEnvelope.fromJson(envelope).payload as Map)
        .cast<String, dynamic>();
    expect(payload.keys.toList(), ['v', 'createdAt', 'keys', 'suites'],
        reason: 'the payload — frozen forever');
    expect(payload['v'], 1);
    expect(payload['suites'], ['x-wing-rfc9180-v1']);

    final keys = (payload['keys'] as List).cast<Map<String, dynamic>>();
    expect(keys, hasLength(1),
        reason: 'a mint advertises one key; the list is what lets a second '
            'algorithm be added beside it later');
    expect(keys.single.keys.toList(), ['kid', 'use', 'alg', 'pub'],
        reason: 'the entry — the vocabulary all three advertising records use');
    expect(keys.single['use'], 'enc');
    expect(keys.single['alg'], 'x-wing');
    expect(keys.single['kid'], advertisement.nskeyKid);
  });

  test('what a mint, a rotation and an add send carries — raw literals',
      () async {
    final c = client();
    final ring = PublishedNskeyKeyRing(c.client, privateFiling: await filing());
    await ring.mintAndPublish(namespace);
    await ring.rotate(namespace);
    c.advertisedStamps[namespace] = DateTime.utc(2026, 3, 4);
    when(() => c.client.getPreferences())
        .thenReturn(AtClientPreference(keyEstablishmentAlgorithms: const [
      SecretSharingAlgos.xWing,
      SecretSharingAlgos.mlKem1024,
    ]));
    await ring.add(namespace);

    List<String> sent(String record) => c.builders
        .whereType<UpdateVerbBuilder>()
        .where((b) => b.atKey.key == record)
        .map((b) => b.buildCommand().split(' ').first)
        .toList();
    expect(
        sent('__nskey'),
        [
          'update:isEncrypted:false:public:__nskey.app_1.my_apps@alice',
          'update:isEncrypted:false:public:__nskey.app_1.my_apps@alice',
          'update:uAt:2026-03-04T00:00:00.000000Z:isEncrypted:false:'
              'public:__nskey.app_1.my_apps@alice',
        ],
        reason: 'no ttr, or a reader\'s atServer may serve its copy after a '
            'rotation; no ttl, or the key every sender seals to expires');
    expect(
        sent('_nskeylock'),
        List.filled(
            3,
            'update:nc:ttl:120000:isEncrypted:false:immutable:true:'
            '_nskeylock.app_1.my_apps@alice'),
        reason: 'the ttl is what releases a lock its holder does not delete, '
            'and the atServer\'s refusal of a second immutable create is the '
            'interlock');
  });

  group('the record stamp says when the generation was minted', () {
    // `updatedAt` on `public:__nskey.<ns>@alice` only means "when this
    // generation was minted" because an add puts the atServer's own previous
    // value back while a rotation lets it stamp afresh.
    const stamped = '2026-03-04T05:06:07.000008Z';
    final stamp = DateTime.parse(stamped);

    /// The `update` command each `__nskey` write emitted, in order.
    List<String> advertisementCommands(List<Object> builders) => builders
        .whereType<UpdateVerbBuilder>()
        .where((b) => b.atKey.key == '__nskey')
        .map((b) => b.buildCommand())
        .toList();

    test('an add asserts it back — raw literal', () async {
      final c = client();
      final ring =
          PublishedNskeyKeyRing(c.client, privateFiling: await filing());
      await ring.mintAndPublish(namespace);
      // The atServer's stamp on what was just published.
      c.advertisedStamps[namespace] = stamp;
      when(() => c.client.getPreferences())
          .thenReturn(AtClientPreference(keyEstablishmentAlgorithms: const [
        SecretSharingAlgos.xWing,
        SecretSharingAlgos.mlKem1024,
      ]));

      final widened = await ring.add(namespace);

      expect(widened?.keys, hasLength(2),
          reason: 'the add really added, so the command below is an add\'s and '
              'not a second mint\'s');
      final commands = advertisementCommands(c.builders);
      expect(commands, hasLength(2));
      expect(commands.last, contains(':uAt:$stamped'),
          reason: 'the at-protocol fragment, raw: `:uAt:` is what the atServer '
              'parses, and it carries the value the record already had');
    });

    test('and a rotation does not — the control', () async {
      final c = client();
      final ring =
          PublishedNskeyKeyRing(c.client, privateFiling: await filing());
      await ring.mintAndPublish(namespace);
      c.advertisedStamps[namespace] = stamp;

      await ring.rotate(namespace);

      final commands = advertisementCommands(c.builders);
      expect(commands, hasLength(2));
      expect(commands.last, isNot(contains(':uAt:')),
          reason: 'a rotation takes a fresh server stamp, which is what makes '
              'the comparison mean anything. Same fixture, same served stamp, '
              'same record as the arm above — only the operation differs');
    });
  });

  test('a mint that cannot store its private publishes nothing', () async {
    final c = client();
    // Key storage with nothing in it for this atSign: `read` throws, so
    // `store` cannot persist.
    final ring = PublishedNskeyKeyRing(c.client,
        privateFiling:
            NskeyPrivateFiling(keysIo: InMemoryAtKeysIo(), atSign: atSign));

    await expectLater(
        ring.mintAndPublish(namespace), throwsA(isA<StateError>()));
    expect(c.verbs.where((k) => k.key.startsWith('__nskey') == true), isEmpty,
        reason: 'the advertisement is the promise that a private exists; '
            'making it when one does not is the failure this ordering exists '
            'to prevent');
  });

  test(
      'a mint, a rotation and an add convey their new privates before the '
      'advertisement naming them is published', () async {
    final c = client();
    final ring = PublishedNskeyKeyRing(c.client, privateFiling: await filing());
    final conveyed = <({List<String> kids, String? advertisedThen})>[];
    Future<void> record(List<String> kids) async =>
        conveyed.add((kids: kids, advertisedThen: c.advertised[namespace]));

    final minted = await ring.mintAndPublish(namespace, conveyFirst: record);
    final afterMint = c.advertised[namespace];
    final rotated = await ring.rotate(namespace, conveyFirst: record);
    final afterRotate = c.advertised[namespace];
    c.advertisedStamps[namespace] = DateTime.utc(2026, 3, 4);
    when(() => c.client.getPreferences())
        .thenReturn(AtClientPreference(keyEstablishmentAlgorithms: const [
      SecretSharingAlgos.xWing,
      SecretSharingAlgos.mlKem1024,
    ]));
    final added = await ring.add(namespace, conveyFirst: record);

    expect(conveyed.map((c) => c.kids), [
      [minted.nskeyKid],
      [rotated.rotated.nskeyKid],
      [
        for (final key in added!.keys)
          if (key.alg == SecretSharingAlgos.mlKem1024) key.kid
      ],
    ]);
    expect(
        conveyed.map((c) => c.advertisedThen), [null, afterMint, afterRotate],
        reason: 'publishing is the commit point: each conveyance ran while '
            'the atServer still served the previous advertisement, so every '
            'listed enrollment holds a private before any sender can seal to '
            'it');
    expect(c.advertised[namespace], isNot(afterRotate));
  });

  test('a conveyance that throws publishes nothing', () async {
    final c = client();
    final ring = PublishedNskeyKeyRing(c.client, privateFiling: await filing());

    await expectLater(
        ring.mintAndPublish(namespace,
            conveyFirst: (_) async =>
                throw StateError('a revocation touched the namespace')),
        throwsA(isA<StateError>().having((e) => e.message, 'message',
            contains('a revocation touched the namespace'))));
    expect(c.verbs.where((k) => k.key.startsWith('__nskey') == true), isEmpty);
  });

  test('a conveyance that outlasts the lease publishes nothing', () async {
    final c = client();
    final lock = _ShortLeaseLock(c.client, const Duration(seconds: 2));
    final ring = PublishedNskeyKeyRing(c.client,
        mintLock: lock, privateFiling: await filing());
    var leaseLiveWhenConveying = false;

    await expectLater(
        ring.mintAndPublish(namespace, conveyFirst: (_) async {
          leaseLiveWhenConveying = !lock.lease!.isSpent;
          while (!lock.lease!.isSpent) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        }),
        throwsA(isA<StateError>().having((e) => e.message, 'message',
            contains('expired while this client was minting'))));
    expect(leaseLiveWhenConveying, isTrue,
        reason: 'the precondition: the lease ran out during the conveyance, '
            'not before it');
    expect(c.verbs.where((k) => k.key == '__nskey'), isEmpty,
        reason: 'the lease is checked after the conveyance, so a mint whose '
            'conveyance ran past it does not publish over the enrollment that '
            'has since won the next election');
  });

  group('Given a mint whose afterPublish rotates', () {
    test(
        'when the mint publishes, then the rotation publishes under the same '
        'lock, conveyed through what it is handed', () async {
      final c = client();
      final ring =
          PublishedNskeyKeyRing(c.client, privateFiling: await filing());
      final conveyed = <({List<String> kids, String? advertisedThen})>[];
      NskeyAdvertisement? handed;
      String? firstPayload;

      final result = await ring.mintAndPublish(namespace,
          afterPublish: (published, rotate) async {
        handed = published;
        firstPayload = c.advertised[namespace];
        return rotate(
            conveyFirst: (kids) async => conveyed
                .add((kids: kids, advertisedThen: c.advertised[namespace])));
      });

      expect(c.verbs.where((k) => k.key == '_nskeylock'), hasLength(1),
          reason: 'the rotation runs under the lock the mint took, never a '
              'second take');
      expect(c.verbs.where((k) => k.key == '__nskey'), hasLength(2));
      expect(result.nskeyKid, isNot(handed!.nskeyKid));
      expect(conveyed.single.kids, [result.nskeyKid]);
      expect(conveyed.single.advertisedThen, firstPayload,
          reason: 'conveyed after the mint published and before the rotation '
              'did');
      expect(c.advertised[namespace], isNot(firstPayload));
    });

    test(
        'when the lease runs out before the rotation publishes, then the '
        'rotation publishes nothing', () async {
      final c = client();
      final ring = PublishedNskeyKeyRing(c.client,
          mintLock:
              _ShortLeaseLock(c.client, const Duration(milliseconds: 300)),
          privateFiling: await filing());

      await expectLater(
          ring.mintAndPublish(namespace,
              afterPublish: (published, rotate) async {
            await Future<void>.delayed(const Duration(milliseconds: 400));
            return rotate();
          }),
          throwsA(isA<StateError>().having((e) => e.message, 'message',
              contains('expired while this client was minting'))));
      expect(c.verbs.where((k) => k.key == '__nskey'), hasLength(1),
          reason: 'the mint published inside its lease; the rotation, past '
              'it, did not');
    });
  });

  test('a mint, a rotation and an add take the lock with the ttl handed them',
      () async {
    final c = client();
    final ring = PublishedNskeyKeyRing(c.client, privateFiling: await filing());

    await ring.mintAndPublish(namespace,
        lockTtl: const Duration(minutes: 3, seconds: 7));
    await ring.rotate(namespace, lockTtl: const Duration(minutes: 4));
    c.advertisedStamps[namespace] = DateTime.utc(2026, 3, 4);
    when(() => c.client.getPreferences())
        .thenReturn(AtClientPreference(keyEstablishmentAlgorithms: const [
      SecretSharingAlgos.xWing,
      SecretSharingAlgos.mlKem1024,
    ]));
    expect(await ring.add(namespace, lockTtl: const Duration(minutes: 5)),
        isNotNull,
        reason: 'the add had work to do, so it took the lock');

    expect(
        c.verbs.where((k) => k.key == '_nskeylock').map((k) => k.metadata.ttl),
        [187000, 240000, 300000],
        reason: 'the ceiling sized from the roster is the lock\'s ttl, so a '
            'minter that has spent it does not publish');
  });

  test('the lock is taken remotely, before anything is published', () async {
    final c = client();
    final ring = PublishedNskeyKeyRing(c.client, privateFiling: await filing());

    await ring.mintAndPublish(namespace);

    expect(c.verbs.first.key, '_nskeylock',
        reason: 'the atServer refusing a second immutable create is the only '
            'thing serialising two enrollments — a local-first put would let '
            'both believe they won and collide at sync');
    expect(c.verbs.first.metadata.immutable, isTrue);
    expect(c.verbs.first.metadata.ttl, isNotNull,
        reason: 'a holder that dies mid-mint must not block its atSign for '
            'good');
  });

  test('a lock key with no ttl is refused outright', () async {
    final c = client();

    await expectLater(
        MintLock(c.client, releasesOnReturn: false).withLock(
            AtKey()
              ..key = '_nskeylock'
              ..sharedBy = atSign
              ..metadata = (Metadata()..immutable = true),
            (_) async => 'minted'),
        throwsA(isA<ArgumentError>()),
        reason: 'a holder that fails leaves only the ttl to release it, so a '
            'lock without a ttl is not a lock held too long — it is one held '
            'for good');
    expect(c.verbs, isEmpty,
        reason: 'and it is refused before the take goes out, so the '
            'unreleasable record is never created in the first place');
  });

  test('a loser with nothing published fails rather than minting', () async {
    final c = client(lockAlreadyHeld: true);
    final ring = PublishedNskeyKeyRing(c.client, privateFiling: await filing());

    await expectLater(
        ring.mintAndPublish(namespace),
        throwsA(isA<StateError>().having((e) => e.message, 'message',
            allOf(contains('holds the mint lock'), contains('must not mint')))),
        reason: 'a put waiting on a namespace key fails loudly rather than '
            'hanging on another device that may have crashed mid-mint');
    expect(c.verbs.where((k) => k.key.startsWith('__nskey') == true), isEmpty);
  });

  test('the lease is stamped BEFORE the take goes out, not after', () async {
    // UC-B5.7 rests its safety on the DIRECTION of the error: the atServer
    // starts the ttl when it stores the record, at or after the moment this
    // client sent the request, so a deadline taken from the send makes the
    // client give up slightly EARLY. One taken from the reply would have it
    // believe it still held a lock the atServer had already released — and
    // publish over the enrollment that legitimately won the next election.
    const ttl = Duration(seconds: 20);
    const takeDelay = Duration(milliseconds: 400);
    final c = client(takeDelay: takeDelay);

    final before = DateTime.now();
    late DateTime deadline;
    final result = await MintLock(c.client, releasesOnReturn: false)
        .withLock(nskeyMintLockKey(atSign, namespace, ttl: ttl), (lease) async {
      deadline = lease.expiresAt;
      return 'minted';
    });

    expect(result, 'minted',
        reason: 'the take succeeded, so the lease under '
            'test is a real one rather than a refusal path');
    expect(c.verbs.where((k) => k.key == '_nskeylock'), hasLength(1),
        reason: 'the control that the delay was actually paid: the take is '
            'the verb it was attached to, and it went out exactly once');

    // A deadline stamped from before the send is at most `before + ttl`; one
    // stamped from the reply is at least `before + takeDelay + ttl`, so the
    // bound sits between the two.
    expect(deadline.isBefore(before.add(ttl + takeDelay ~/ 2)), isTrue,
        reason: 'the deadline does NOT include the ${takeDelay.inMilliseconds}'
            'ms the take spent in flight — it was stamped before the request '
            'went out, which is the direction that errs early');
    expect(deadline.isAfter(before.add(ttl - takeDelay)), isTrue,
        reason: 'and it is not trivially early either: it is a full ttl from '
            'the send, so the assertion above is about WHERE the stamp was '
            'taken and not about the lease being short');
  });

  test('the keygen and the signature happen BEFORE the lock is taken',
      () async {
    // A mint lock is a window bounded by a ttl: everything done while holding
    // it is time in which no other enrollment of this atSign can mint and this
    // one can still lose its lease, so the section holds the writes that must
    // be serialised and as little else as possible.
    final c = client();
    final ring = PublishedNskeyKeyRing(c.client, privateFiling: await filing());

    final startedAt = DateTime.now();
    await ring.mintAndPublish(namespace);

    final lockTakenAt = c.verbTimes['_nskeylock'];
    final advertisedAt = c.verbTimes['__nskey'];
    expect(lockTakenAt, isNotNull,
        reason: 'the control: the lock take and the advertisement are the two '
            'verbs this measures between, so a fixture that recorded neither '
            'would make the comparison below vacuous');
    expect(advertisedAt, isNotNull);

    final beforeLock = lockTakenAt!.difference(startedAt);
    final inLock = advertisedAt!.difference(lockTakenAt);

    expect(inLock, lessThan(beforeLock),
        reason: 'more work happens before the lock than inside it. Under the '
            'previous arrangement the ratio is the other way round and by a '
            'wide margin — 53ms in the lock against 2.6ms before it — so this '
            'discriminates by roughly 20x in one direction and 8x in the '
            'other, which is far more than a loaded machine moves it. '
            'Reverting the hoist reddens this');
  });

  test('a mint that overruns its lease publishes nothing', () async {
    // The election bounds when the enrollments ATTEMPT, not how long the
    // winner TAKES: a slow winner would otherwise publish over the enrollment
    // that legitimately won the next election.
    final c = client();
    final ring = PublishedNskeyKeyRing(c.client,
        mintLock: _SpentLeaseLock(c.client), privateFiling: await filing());

    await expectLater(
        ring.mintAndPublish(namespace),
        throwsA(isA<StateError>().having((e) => e.message, 'message',
            contains('expired while this client was minting'))));
    expect(c.verbs.where((k) => k.key.startsWith('__nskey') == true), isEmpty,
        reason: 'the advertisement is what another enrollment would be '
            'overwritten by, so a holder whose lease has run out must not '
            'write it');
  });

  /// The winner's advertisement as it sits **on the atServer** — signed, so it
  /// goes through the same verify a peer's would.
  Future<String> publishedByAnother(
          MockAtClient client, XWingKeyPair winner) async =>
      AtClientEnvelopeSigner(client).wrapAndSignAndJsonEncode(
          NskeyAdvertisement.single(
            publicKey: winner.publicKeyBytes,
            alg: SecretSharingAlgos.xWing,
            suites:
                SecretSharingAlgos.openableSuitesFor(SecretSharingAlgos.xWing),
          ).toPayload(),
          type: EnvelopeType.nskeyRing);

  test('UC-G2.6 c6 · the added document is re-signed by the ADDING enrollment',
      () async {
    final c = client();
    // Same keypair as the fixture, which serves one `_apsk` for every
    // enrollment, so this signature verifies while claiming a different kid.
    final other = MockAtClient();
    final otherSecondary = MockRemoteSecondary();
    final otherLookUp = MockAtLookUp();
    final otherLocal = MockLocalSecondary();
    final pair = pkamKeyPairFor(atSign, 'enroll-a');
    when(() => other.getLocalSecondary()).thenReturn(otherLocal);
    when(() => otherLocal.getPkamPublicKey())
        .thenAnswer((_) async => pair.atPublicKey.publicKey);
    when(() => otherLocal.getPkamPrivateKey())
        .thenAnswer((_) async => pair.atPrivateKey.privateKey);
    when(() => other.getCurrentAtSign()).thenReturn(atSign);
    when(() => other.getRemoteSecondary()).thenReturn(otherSecondary);
    when(() => otherSecondary.atLookUp).thenReturn(otherLookUp);
    when(() => other.enrollmentId).thenReturn('enroll-minter');
    when(() => other.atKeysIo)
        .thenAnswer((_) => keysHoldingApkam(atSign, other.enrollmentId, pair));

    final xWing = SecretSharingAlgos.kemFor(SecretSharingAlgos.xWing)!;
    final minted = await xWing.keyPairFromSeed(xWing.newSeed());
    c.advertised[namespace] =
        await AtClientEnvelopeSigner(other).wrapAndSignAndJsonEncode(
            NskeyAdvertisement.single(
              publicKey: minted.publicKey,
              alg: SecretSharingAlgos.xWing,
              suites: SecretSharingAlgos.openableSuitesFor(
                  SecretSharingAlgos.xWing),
            ).toPayload(),
            type: EnvelopeType.nskeyRing);

    expect(
        SignedEnvelope.fromJson(
                jsonDecode(c.advertised[namespace]!) as Map<String, dynamic>)
            .signerEnrollmentId,
        'enroll-minter',
        reason: 'the control: the generation starts out signed by somebody '
            'else, so the assertion below measures a change rather than a '
            'constant');

    // This client implements an algorithm the generation lacks, so it has
    // something to add.
    when(() => c.client.getPreferences()).thenReturn(AtClientPreference(
        keyEstablishmentAlgorithms: const [
          SecretSharingAlgos.xWing,
          SecretSharingAlgos.mlKem1024
        ],
        posture: PqPosture.pqReady));

    final added = await PublishedNskeyKeyRing(c.client).add(namespace);
    expect(added, isNotNull, reason: 'the add had work to do');

    expect(
        SignedEnvelope.fromJson(
                jsonDecode(c.values['__nskey']!) as Map<String, dynamic>)
            .signerEnrollmentId,
        'enroll-a',
        reason: 'c6: the republished document is signed by the ADDING '
            'enrollment. A reader resolves the signer from the envelope\'s own '
            'kid and verifies against THAT enrollment\'s _apsk, so a document '
            'still claiming the minter would be checked against the wrong key');
  });

  test('every advertisement read on the mint path goes to the atServer',
      () async {
    // NOTE: the mint path only — `currentPublic`, which every put reaches
    // through `CkManager.ensureCurrent`, stays local-first on purpose.
    final c = client();
    final ring = PublishedNskeyKeyRing(c.client, privateFiling: await filing());

    await ring.mintAndPublish(namespace);

    expect(c.advertisementReads, isNotEmpty,
        reason: 'the mint asks whether a generation is already published');
    expect(c.advertisementReads.map((o) => o?.useRemoteAtServer),
        everyElement(isTrue),
        reason: 'a local-first read answers out of storage that a sibling '
            'enrollment\'s publication has not synced into yet, and reading '
            'that absence as a cold start is what publishes a second key over '
            'the first');
  });

  test('the loser of the race adopts the winner\'s advertisement', () async {
    final c = client(lockAlreadyHeld: true);
    final winner = await XWingKeyPair.generate();
    final ring = PublishedNskeyKeyRing(c.client, privateFiling: await filing());
    // On the atServer, not in this client's memory: a fixture that seeded it
    // locally would be testing the wrong absence.
    c.advertised[namespace] = await publishedByAnother(c.client, winner);

    final adopted = await ring.mintAndPublish(namespace);

    expect(adopted.nskeyKid, nskeyKidOf(winner.publicKeyBytes),
        reason: 'minting a second key would rotate the first out from under '
            'every peer that had already fetched it');
    expect(c.verbs.where((k) => k.key.startsWith('__nskey') == true), isEmpty,
        reason: 'and the loser publishes nothing at all');
  });

  test('a winner that published while this client took the lock is adopted',
      () async {
    // This client WINS the race, so nothing refuses it — but a sibling
    // published in the window between the decision to mint and the lock being
    // taken, and the record is mutable.
    final c = client();
    final winner = await XWingKeyPair.generate();
    final ring = PublishedNskeyKeyRing(c.client, privateFiling: await filing());
    c.advertised[namespace] = await publishedByAnother(c.client, winner);

    final adopted = await ring.mintAndPublish(namespace);

    expect(adopted.nskeyKid, nskeyKidOf(winner.publicKeyBytes),
        reason: 'a different kid means this client minted its own generation '
            'over the sibling\'s, which is the overwrite the re-read under the '
            'lock exists to prevent');
    expect(c.verbs.where((k) => k.key == '_nskeylock'), hasLength(1),
        reason: 'the lock was taken — this client is the winner, and the '
            're-read under it is what stops it overwriting the sibling');
    expect(c.verbs.where((k) => k.key.startsWith('__nskey') == true), isEmpty,
        reason: 'and nothing is published over the generation already there');
  });
}
