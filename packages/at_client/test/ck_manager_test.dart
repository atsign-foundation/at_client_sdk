import 'dart:async' show Completer;
import 'dart:convert' show base64Decode, utf8;
import 'dart:typed_data' show Uint8List;

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/memory.dart' show InMemoryAtClientStorage;
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_client/src/crypto/nskey/current_ck_pointer.dart';
import 'package:at_client/src/service/sync_service_impl.dart';
import 'package:at_client/src/transformer/request_transformer/put_request_transformer.dart';
import 'package:at_commons/at_builders.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/memory_sync_queue.dart';
import 'test_utils/mocks.dart';

/// A [CurrentCkPointer] backed by a plain map, standing in for the records
/// the real one writes, one per filing level and seal level, and surviving a
/// simulated restart.
class InMemoryCkPointer extends CurrentCkPointer {
  final Map<String, CurrentCk?> _remembered = {};

  InMemoryCkPointer() : super();

  static String _at(String owner, String ckNs, String sealNs) =>
      sealNs == ckNs ? '$owner|$ckNs' : '$owner|$ckNs|$sealNs';

  @override
  Future<({CurrentCk? ck, bool absent, Object? failure})> readRecord(
      AtClient atClient, String owner, String ckNs,
      {required String sealNs}) async {
    final at = _at(owner, ckNs, sealNs);
    return (
      ck: _remembered[at],
      absent: !_remembered.containsKey(at),
      failure: null,
    );
  }

  @override
  Future<void> write(AtClient atClient, String owner, String ckNs, String ckKid,
          String nskeyKid,
          {required String sealNs, String? ownNskeyKid}) async =>
      _remembered[_at(owner, ckNs, sealNs)] = (
        ckKid: ckKid,
        nskeyKid: nskeyKid,
        ownNskeyKid: ownNskeyKid,
        ownRecorded: true,
      );

  /// Whether [retire] throws, as a pointer the atServer cannot be written
  /// would.
  bool failRetire = false;

  @override
  Future<void> retire(AtClient atClient, String owner, String ckNs,
      {required String sealNs}) async {
    if (failRetire) {
      throw SecondaryConnectException('pointer write failed');
    }
    _remembered[_at(owner, ckNs, sealNs)] = null;
  }

  /// Overwrite what is remembered for `(owner, ckNs)` sealed at [ckNs], as an
  /// earlier version or a sibling's write would leave it.
  void remember(String owner, String ckNs, CurrentCk pointer) =>
      _remembered[_at(owner, ckNs, ckNs)] = pointer;
}

/// An [InMemoryNskeyKeyRing] whose advertisement for a namespace can gain a
/// second algorithm's entry after the fact.
///
/// Widening retains the entry already published and the generation's own mint
/// time: replacing either would be a rotation, and every record sealed to the
/// old entry would need conveying again.
class _WidenableRing extends InMemoryNskeyKeyRing {
  final Map<String, NskeyAdvertisement> _widened = {};

  /// Republish `(owner, namespace)` carrying [added] beside what it already
  /// advertises, listed **first** — where a reader walking the record's own
  /// order rather than its own preference would find it.
  ///
  /// Holds [privateKey] for it, as a client that publishes a key it minted
  /// does.
  Future<void> widen(String owner, String namespace, PackageKey added,
      {required Uint8List privateKey}) async {
    final published = (await super.currentPublic(owner, namespace))!;
    seedKeypair(owner, namespace,
        publicKey: base64Decode(added.pub),
        privateKey: privateKey,
        keyAlgo: added.alg);
    _widened['$owner|$namespace'] = NskeyAdvertisement(
        v: published.v,
        createdAt: published.createdAt,
        keys: [added, ...published.keys]);
  }

  @override
  Future<NskeyAdvertisement?> currentPublic(
          String owner, String namespace) async =>
      _widened['$owner|$namespace'] ??
      await super.currentPublic(owner, namespace);
}

/// An [InMemoryNskeyKeyRing] that can go on answering with the advertisement it
/// held when [pin] was called, as a client does while sync has yet to land a
/// newer one.
class _PinnableRing extends InMemoryNskeyKeyRing {
  final Map<String, NskeyAdvertisement> _pinned = {};

  Future<void> pin(String owner, String namespace) async =>
      _pinned['$owner|$namespace'] =
          (await super.currentPublic(owner, namespace))!;

  void unpin(String owner, String namespace) =>
      _pinned.remove('$owner|$namespace');

  @override
  Future<NskeyAdvertisement?> currentPublic(
          String owner, String namespace) async =>
      _pinned['$owner|$namespace'] ??
      await super.currentPublic(owner, namespace);
}

/// An [InMemoryNskeyKeyRing] that records every advertisement lookup, as the
/// `owner|namespace` it asked for.
class _CountingRing extends InMemoryNskeyKeyRing {
  final List<String> lookups = [];

  @override
  Future<NskeyAdvertisement?> currentPublic(
      String owner, String namespace) async {
    lookups.add('$owner|$namespace');
    return super.currentPublic(owner, namespace);
  }
}

/// The CK manager — the step that makes `put` work at all on the nskey path.
///
/// Content keys are scoped per recipient, so "no current CK" fires on the first
/// write to every new destination and again whenever that destination rotates;
/// minting one writes a conveyance record, which is why this runs before the
/// write pipeline rather than inside `encrypt`.
void main() {
  const owner = '@alice';
  const bob = '@bob';
  const namespace = 'app_1.my_apps';

  late XWingKeyPair aliceNskey;
  late XWingKeyPair bobNskey;

  setUpAll(() async {
    aliceNskey = await XWingKeyPair.generate();
    bobNskey = await XWingKeyPair.generate();
    registerFallbackValue(AtKey());
    registerFallbackValue(Duration.zero);
  });

  /// A client whose `put` routes through the real providers, the way the put
  /// pipeline does: the conveyance record is encrypted by `at/nskey`, which
  /// seals the CK and marks it current.
  ///
  /// [failWrites] fails the first N conveyance writes *after* the record has
  /// been encrypted, and [keyRing] replaces the ring the fixture would build.
  /// `holdWrites` makes every later write wait on a hold once it is recorded.
  /// [sealsToKeyAlgorithms] and [nskeyKeyAlgo] move together: the manager
  /// stamps a provider id chosen from the destination's advertisement, and the
  /// runtime dispatches the conveyance write to it.
  ({
    CkManager manager,
    CryptoContext context,
    Future<AtValue> Function(AtKey) serve,
    InMemoryNskeyKeyRing ring,
    ContentKeyCache cache,
    List<AtKey> written,
    List<AtKey> deleted,
    List<String?> providerIds,
    List<bool?> routings,
    InMemoryCkPointer pointer,
    Map<String, String> conveyed,
    CkManager Function(ContentKeyCache,
        {CkRotationPolicy ckRotationPolicy}) coldManager,
    void Function() failNextWrite,
    void Function(Future<void> Function(AtKey key)? hold) holdWrites,
  }) client(
      {int failWrites = 0,
      int? deletesBeforeFailing,
      bool deletesReachRemote = true,
      InMemoryNskeyKeyRing? keyRing,
      List<String> sealsToKeyAlgorithms = SecretSharingAlgos.keyAlgos,
      String nskeyKeyAlgo = SecretSharingAlgos.xWing,
      CkRotationPolicy ckRotationPolicy = rotateCkAfterOneWeek}) {
    var writesLeftToFail = failWrites;
    var deletesLeft = deletesBeforeFailing;
    final cache = ContentKeyCache();
    final ring = keyRing ?? InMemoryNskeyKeyRing();
    final nskey =
        NskeyProvider(keyRing: ring, cache: cache, keyAlgo: nskeyKeyAlgo);
    final pointer = InMemoryCkPointer();
    final manager = CkManager(
        cache: cache,
        keyRing: ring,
        pointer: pointer,
        sealsToKeyAlgorithms: sealsToKeyAlgorithms,
        ckRotationPolicy: ckRotationPolicy);
    // NOTE: provider and manager share one cache in production, so a cold
    // manager needs a cold provider with it, and reads must decrypt through
    // whichever is live.
    var activeNskey = nskey;
    // Conveyance ciphertexts, so a read can be served the way sync would.
    final conveyed = <String, String>{};
    // NOTE: the key as well as the value — encrypt stamps the sealed-to nskey
    // generation onto its appMetadata, and decrypt needs that same key back to
    // tell which generation to open.
    final conveyedKeys = <String, AtKey>{};
    final written = <AtKey>[];
    final deleted = <AtKey>[];
    // Deleted from local storage while the atServer still holds them.
    final goneLocally = <String>{};
    final providerIds = <String?>[];
    final routings = <bool?>[];
    Future<void> Function(AtKey key)? hold;

    final mockAtClient = MockAtClient();
    when(() => mockAtClient.getCurrentAtSign()).thenReturn(owner);
    // NOTE: only an enrollment's conveyance states a cut time, which a resume
    // needs.
    when(() => mockAtClient.enrollmentId).thenReturn('enr-1');
    final context = CryptoContext(atClient: mockAtClient);
    // NOTE: the manager seals a sibling copy through the runtime, which finds
    // the provider in the client's config, so the rig's has to be registered.
    void register(NskeyProvider provider) =>
        mockAtClient.getPreferences().crypto = CryptoConfig(
            defaultProviderId: symmetricAesGcmCryptoProviderId,
            providers: [provider]);
    register(nskey);

    when(() => mockAtClient.put(any(), any(),
            putRequestOptions: any(named: 'putRequestOptions')))
        .thenAnswer((inv) async {
      final key = inv.positionalArguments[0] as AtKey;
      final value = inv.positionalArguments[1] as String;
      final options =
          inv.namedArguments[#putRequestOptions] as PutRequestOptions?;
      written.add(key);
      providerIds.add(options?.cryptoProviderId);
      routings.add(options?.useRemoteAtServer);
      // A sibling copy arrives sealed, and the pipeline sends it as it is.
      conveyed[key.toString()] = (options?.shouldEncrypt ?? true)
          ? await nskey.encrypt(context, key, value)
          : value;
      conveyedKeys[key.toString()] = key;
      final held = hold;
      if (held != null) await held(key);
      if (writesLeftToFail > 0) {
        writesLeftToFail--;
        throw SecondaryConnectException('conveyance write failed');
      }
      return true;
    });

    when(() => mockAtClient.delete(any(),
            deleteRequestOptions: any(named: 'deleteRequestOptions')))
        .thenAnswer((inv) async {
      final key = inv.positionalArguments[0] as AtKey;
      final left = deletesLeft;
      if (left != null) {
        if (left == 0) {
          throw SecondaryConnectException('conveyance delete failed');
        }
        deletesLeft = left - 1;
      }
      deleted.add(key);
      if (!deletesReachRemote) {
        goneLocally.add(key.toString());
        return true;
      }
      conveyed.remove(key.toString());
      conveyedKeys.remove(key.toString());
      return true;
    });

    /// A read of a conveyance, served the way sync would leave it.
    Future<AtValue> serve(AtKey key) {
      final ciphertext = conveyed[key.toString()];
      if (ciphertext == null) throw AtKeyNotFoundException('$key not found');
      // at/nskey decapsulates and caches the CK as a side effect, which is what
      // the production read path relies on.
      return activeNskey
          .decrypt(CryptoContext(atClient: mockAtClient),
              conveyedKeys[key.toString()]!, ciphertext)
          .then((plain) => AtValue()
            ..value = plain
            ..metadata = (Metadata()
              ..createdAt = DateTime.now().toUtc()
              ..appMetadata =
                  conveyedKeys[key.toString()]!.metadata.appMetadata));
    }

    Future<AtValue> serveFrom(AtKey key, GetRequestOptions? options) =>
        options?.useRemoteAtServer != true &&
                goneLocally.contains(key.toString())
            ? throw AtKeyNotFoundException('$key not found locally')
            : serve(key);

    when(() => mockAtClient.get(any(),
            getRequestOptions: any(named: 'getRequestOptions')))
        .thenAnswer((inv) => serveFrom(inv.positionalArguments[0] as AtKey,
            inv.namedArguments[#getRequestOptions] as GetRequestOptions?));
    when(() => mockAtClient.get(any())).thenAnswer(
        (inv) => serveFrom(inv.positionalArguments[0] as AtKey, null));

    return (
      manager: manager,
      context: context,
      serve: serve,
      ring: ring,
      cache: cache,
      pointer: pointer,
      conveyed: conveyed,
      coldManager: (ContentKeyCache c,
          {CkRotationPolicy ckRotationPolicy = rotateCkAfterOneWeek}) {
        activeNskey =
            NskeyProvider(keyRing: ring, cache: c, keyAlgo: nskeyKeyAlgo);
        register(activeNskey);
        return CkManager(
            cache: c,
            keyRing: ring,
            pointer: pointer,
            sealsToKeyAlgorithms: sealsToKeyAlgorithms,
            ckRotationPolicy: ckRotationPolicy);
      },
      written: written,
      deleted: deleted,
      providerIds: providerIds,
      routings: routings,
      failNextWrite: () => writesLeftToFail = 1,
      holdWrites: (h) => hold = h,
    );
  }

  AtKey selfValue(String name) => AtKey()
    ..key = name
    ..namespace = namespace
    ..sharedBy = owner
    ..metadata = Metadata();

  AtKey sharedValue(String name) => AtKey()
    ..key = name
    ..namespace = namespace
    ..sharedBy = owner
    ..sharedWith = bob
    ..metadata = Metadata();

  /// Writes [text] as [value] the way a put does: the data provider prepares
  /// the write, then encrypts under whatever key is current.
  Future<String> write(CkManager manager, CryptoContext context, AtKey value,
      String text) async {
    final data =
        SymmetricAesGcmProvider(cache: manager.cache, ckManager: manager);
    await data.prepareForWrite(context, value);
    return data.encrypt(context, value, text);
  }

  /// What @bob reads of [value]: he opens the conveyance it cites with
  /// [bobPair], his namespace key, and then the value.
  Future<String> bobReads(List<AtKey> written, Map<String, String> conveyed,
      AtKey value, String ciphertext, XWingKeyPair bobPair) async {
    final ckKid = value.metadata.appMetadata!.additional!['ckKid'];
    final conveyance = written.lastWhere(
        (k) => k.key == '$ckKid.__ck' && k.sharedWith == bob,
        orElse: () => fail('no conveyance of $ckKid was written to @bob'));
    final bobClient = MockAtClient();
    when(() => bobClient.getCurrentAtSign()).thenReturn(bob);
    final bobContext = CryptoContext(atClient: bobClient);
    final cache = ContentKeyCache();
    final ring = InMemoryNskeyKeyRing()
      ..seedKeypair(bob, namespace,
          publicKey: bobPair.publicKeyBytes,
          privateKey: bobPair.privateKeyBytes);
    await NskeyProvider(keyRing: ring, cache: cache)
        .decrypt(bobContext, conveyance, conveyed[conveyance.toString()]!);
    return SymmetricAesGcmProvider(cache: cache)
        .decrypt(bobContext, value, ciphertext);
  }

  group('ensureCurrent', () {
    test('mints and conveys a CK when the destination has none', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);

      await c.manager.ensureCurrent(c.context, selfValue('treaty'));

      expect(c.written, hasLength(1));
      expect(c.written.single.key, endsWith('.__ck'));
      expect(c.written.single.namespace, namespace);
      expect(c.providerIds.single, nskeyCryptoProviderId,
          reason: 'the conveyance must be routed to at/nskey explicitly, not '
              'left to the preference default');
      expect(c.cache.current(owner, namespace), isNotNull,
          reason: 'the data provider reads exactly this on the next step');
    });

    test(
        'does nothing when the current CK already matches the advertised '
        'generation', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);

      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      await c.manager.ensureCurrent(c.context, selfValue('other'));

      expect(c.written, hasLength(1),
          reason: 'a CK is long-lived per destination — it is not re-cut per '
              'write, only when there is none or the generation moved');
    });

    test('cuts a fresh CK when the destination has rotated its nskey',
        () async {
      final c = client();
      final firstGen = c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      expect(c.cache.currentNskeyKid(owner, namespace), firstGen);

      final rotated = await XWingKeyPair.generate();
      final secondGen = c.ring.seedKeypair(owner, namespace,
          publicKey: rotated.publicKeyBytes,
          privateKey: rotated.privateKeyBytes);
      expect(secondGen, isNot(firstGen));

      await c.manager.ensureCurrent(c.context, selfValue('treaty'));

      expect(c.written, hasLength(2),
          reason: 'sealing to a superseded generation is what a revoked '
              'enrollment can still open — the re-check is the whole point');
      expect(c.cache.currentNskeyKid(owner, namespace), secondGen);
    });

    test('an algorithm added to the advertisement is nothing to re-seal',
        () async {
      // NOTE: counted over THIS client alone. A sibling enrollment that missed
      // the push does pull the added private at its next start, by design, and
      // counting that would read correct behaviour as a violation.
      final ring = _WidenableRing();
      final c = client(keyRing: ring);
      ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      final published = (await ring.currentPublic(owner, namespace))!;

      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      final ckKid = c.cache.current(owner, namespace)!.ckKid;
      final sealedTo = c.cache.currentNskeyKid(owner, namespace);

      final mlKem = SecretSharingAlgos.kemFor(SecretSharingAlgos.mlKem1024)!;
      final second = await mlKem.keyPairFromSeed(mlKem.newSeed());
      final added = PackageKey.fromBytes(
          use: SecretSharingAlgos.useEnc,
          alg: SecretSharingAlgos.mlKem1024,
          pub: second.publicKey);
      await ring.widen(owner, namespace, added, privateKey: second.secretKey);

      // The control: these three checks say the widening actually landed, so
      // the absences below are read against a changed advertisement.
      final republished = (await ring.currentPublic(owner, namespace))!;
      expect(republished.keys.map((k) => k.alg),
          [SecretSharingAlgos.mlKem1024, SecretSharingAlgos.xWing]);
      expect(republished.keys.last.kid, sealedTo);
      expect(republished.createdAt, published.createdAt,
          reason: 'an ADD rather than a re-mint: the entry already published '
              'and the generation\'s own mint time both survive it, which is '
              'what separates widening from rotating');

      await c.manager.ensureCurrent(c.context, selfValue('other'));

      expect(c.written, hasLength(1),
          reason: 'the conveyance from before the widening is still the only '
              'one — an added algorithm gives the publisher nothing to '
              're-seal and nobody to re-convey to');
      expect(c.cache.current(owner, namespace)!.ckKid, ckKid,
          reason: 'and values written after it encrypt under the content key '
              'that was already current');
      expect(c.cache.currentNskeyKid(owner, namespace), sealedTo,
          reason: 'sealed to the entry it was sealed to before, so nothing in '
              'this client\'s own state records that its advertisement grew');
    });

    test('a restarted sender resumes the key it shares, from the sibling copy',
        () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final cut = c.cache.current(bob, namespace)!.ckKid;
      final conveyed = c.written.length;

      final coldCache = ContentKeyCache();
      await c
          .coldManager(coldCache)
          .ensureCurrent(c.context, sharedValue('pact'));

      expect(c.written, hasLength(conveyed),
          reason: 'bob\'s conveyance is sealed to bob, so a restart that '
              'reads it cuts a key and leaves another conveyance behind');
      expect(coldCache.current(bob, namespace)?.ckKid, cut);
    });

    test('a restart with nothing in local storage resumes from the atServer',
        () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      final cut = c.cache.current(owner, namespace)!.ckKid;
      final conveyed = c.written.length;

      // An ephemeral store: local reads find nothing, the atServer has it all.
      when(() => c.context.atClient
              .get(any(), getRequestOptions: any(named: 'getRequestOptions')))
          .thenAnswer((inv) {
        final options =
            inv.namedArguments[#getRequestOptions] as GetRequestOptions?;
        if (options?.useRemoteAtServer != true) {
          throw AtKeyNotFoundException('local storage is empty');
        }
        return c.serve(inv.positionalArguments[0] as AtKey);
      });
      final coldCache = ContentKeyCache();
      await c
          .coldManager(coldCache)
          .ensureCurrent(c.context, selfValue('treaty'));

      expect(c.written, hasLength(conveyed));
      expect(coldCache.current(owner, namespace)?.ckKid, cut);
    });

    test('an offline restart resumes from local storage', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      final cut = c.cache.current(owner, namespace)!.ckKid;
      final conveyed = c.written.length;

      when(() => c.context.atClient
              .get(any(), getRequestOptions: any(named: 'getRequestOptions')))
          .thenAnswer((inv) {
        final options =
            inv.namedArguments[#getRequestOptions] as GetRequestOptions?;
        if (options?.useRemoteAtServer == true) {
          throw SecondaryConnectException('the atServer is unreachable');
        }
        return c.serve(inv.positionalArguments[0] as AtKey);
      });
      final coldCache = ContentKeyCache();
      await c
          .coldManager(coldCache)
          .ensureCurrent(c.context, selfValue('treaty'));

      expect(c.written, hasLength(conveyed));
      expect(coldCache.current(owner, namespace)?.ckKid, cut);
    });

    test(
        'every path through the pre-pass hands back the level and the content '
        'key\'s namespace the write is sealed at', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      const chosen = (namespace: namespace, ckNs: namespace);

      expect(
          await c.manager.ensureCurrent(c.context, selfValue('treaty')), chosen,
          reason: 'a key cut and conveyed');
      expect(
          await c.manager.ensureCurrent(c.context, selfValue('treaty')), chosen,
          reason: 'a key already current');
      expect(
          await c
              .coldManager(ContentKeyCache())
              .ensureCurrent(c.context, selfValue('treaty')),
          chosen,
          reason: 'a key resumed after a restart');
    });

    test('ensureCurrent hands back the record type its callers name', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);

      // NOTE: the declared type is the pin: a return type that gains or loses
      // a field stops this file compiling.
      final ({String namespace, String ckNs})? chosen =
          await c.manager.ensureCurrent(c.context, selfValue('treaty'));

      expect(chosen, (namespace: namespace, ckNs: namespace));
    });

    test('a restart after the widening resumes rather than cutting another',
        () async {
      // The durable half of the same absence: what a client remembers about a
      // destination is a generation kid, and the widened advertisement must
      // still resolve to it.
      final ring = _WidenableRing();
      final c = client(keyRing: ring);
      ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      final valueKey = selfValue('treaty');

      await c.manager.ensureCurrent(c.context, valueKey);
      final ckKid = c.cache.current(owner, namespace)!.ckKid;

      final mlKem = SecretSharingAlgos.kemFor(SecretSharingAlgos.mlKem1024)!;
      final second = await mlKem.keyPairFromSeed(mlKem.newSeed());
      await ring.widen(
          owner,
          namespace,
          PackageKey.fromBytes(
              use: SecretSharingAlgos.useEnc,
              alg: SecretSharingAlgos.mlKem1024,
              pub: second.publicKey),
          privateKey: second.secretKey);
      expect((await ring.currentPublic(owner, namespace))!.keys, hasLength(2),
          reason: 'the control: the record really did gain an entry, so the '
              'absence below is measured against a widening rather than '
              'against a ring that ignored the call');

      // Same durable state, empty cache — a restart, with the wider
      // advertisement now the one it reads.
      final cold = c.coldManager(ContentKeyCache());
      await cold.ensureCurrent(c.context, valueKey);

      expect(c.written, hasLength(1),
          reason: 'the pointer still names a generation the advertisement '
              'offers, so the CK it was already writing under is recovered '
              'from its own conveyance record rather than replaced');
      expect(cold.cache.current(owner, namespace)!.ckKid, ckKid,
          reason: 'and it is the same key, so nothing written before the '
              'widening needs a second conveyance to stay readable');
    });

    test(
        'a narrowed writer seals to the algorithm it added to its own '
        'advertisement', () async {
      // The destination is @alice herself, so the advertisement the write
      // consults is the one this atSign widened: the resolver finds an entry on
      // the narrowed list and the refusal under that lookup is never reached.
      final ring = _WidenableRing();
      final c = client(
          keyRing: ring,
          sealsToKeyAlgorithms: const [SecretSharingAlgos.mlKem1024],
          nskeyKeyAlgo: SecretSharingAlgos.mlKem1024);
      ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);

      final mlKem = SecretSharingAlgos.kemFor(SecretSharingAlgos.mlKem1024)!;
      final second = await mlKem.keyPairFromSeed(mlKem.newSeed());
      final added = PackageKey.fromBytes(
          use: SecretSharingAlgos.useEnc,
          alg: SecretSharingAlgos.mlKem1024,
          pub: second.publicKey);
      await ring.widen(owner, namespace, added, privateKey: second.secretKey);
      expect(
          (await ring.currentPublic(owner, namespace))!.keys.map((k) => k.alg),
          [SecretSharingAlgos.mlKem1024, SecretSharingAlgos.xWing],
          reason: 'the fixture control: everything below is measured against '
              'an advertisement that really did gain the entry, not against '
              'one that stayed as seeding left it');

      await expectLater(
          c.manager.ensureCurrent(c.context, selfValue('treaty')), completes,
          reason: 'the sender and the advertisement belong to the same '
              'atSign, so there is no skew between them for a refusal to '
              'catch');

      expect(c.written, hasLength(1));
      expect(c.providerIds.single, mlKemNskeyCryptoProviderId,
          reason: 'and the conveyance went to the algorithm the narrowing '
              'names — completing while sealing under x-wing would be this '
              'same absence of a refusal with none of the behaviour');
      expect(c.cache.currentNskeyKid(owner, namespace), added.kid,
          reason: 'sealed to the added entry by kid, so what the write '
              'followed is the published advertisement rather than the '
              'client\'s own configuration');
    });

    test('the same narrowing refuses where nothing added the algorithm',
        () async {
      // The control for the arm above: the same narrowing over an
      // advertisement that was never widened, so the refusal fires.
      final c =
          client(sealsToKeyAlgorithms: const [SecretSharingAlgos.mlKem1024]);
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);

      await expectLater(
        c.manager.ensureCurrent(c.context, selfValue('treaty')),
        throwsA(allOf(
          isA<AtEncryptionException>().having(
              (e) => e.message,
              'message',
              allOf(contains('advertises x-wing'),
                  contains('will seal to ml-kem-1024'))),
          isNot(isA<NamespaceKeyUnavailableException>()),
        )),
        reason: 'both sides of the mismatch are named, and it is NOT the '
            'cold-start exception: a client that narrowed itself must not '
            'read its own configuration as the owner having published '
            'nothing',
      );
      expect(c.written, isEmpty,
          reason: 'refused before a content key is cut, so there is no '
              'orphan conveyance to reconcile afterwards');
    });

    test('the default policy leaves a fresh content key alone', () async {
      // The control for the arm below: a key cut a moment ago is not a year
      // old, so the policy a manager built without one asks re-cuts nothing.
      final c = client(
          ckRotationPolicy: CkManager(
                  cache: ContentKeyCache(), keyRing: InMemoryNskeyKeyRing())
              .ckRotationPolicy);
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);

      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      await c.manager.ensureCurrent(c.context, selfValue('other'));

      expect(c.written, hasLength(1));
    });

    test('a policy that says yes cuts a fresh content key', () async {
      final asked = <CkRotationContext>[];
      final c = client(ckRotationPolicy: (ck) {
        asked.add(ck);
        return true;
      });
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);

      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      final first = c.cache.current(owner, namespace)!.ckKid;
      expect(asked, isEmpty,
          reason: 'there was no content key to have an opinion about — the '
              'first call cuts one, and asking would be asking about nothing');

      await c.manager.ensureCurrent(c.context, selfValue('other'));

      expect(c.written, hasLength(2),
          reason: 'the second write found a current CK against an unchanged '
              'generation, which is exactly the case the policy decides');
      expect(c.cache.current(owner, namespace)!.ckKid, isNot(first));

      expect(asked, hasLength(1));
      expect(asked.single.destination, owner);
      expect(asked.single.namespace, namespace);
      expect(asked.single.ckKid, first,
          reason: 'the policy is told which key it is deciding about, or an '
              'application cannot answer differently for different ones');
      expect(asked.single.age.isNegative, isFalse,
          reason: 'and how old it is, measured against a now the caller passes '
              'so a policy needs no clock of its own');
    });

    test('the namespace-key hook is asked only where this atSign owns the key',
        () async {
      // A content key is sealed to the DESTINATION's namespace key, so a
      // sender cannot replace a peer's.
      final asked = <String>[];
      final c = client();
      c.manager.rotateOwnNamespaceKeyIfAsked = (ns) async {
        asked.add(ns);
        return false;
      };
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);

      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      expect(asked, isEmpty,
          reason: 'the destination is @bob, whose namespace key is his');

      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      expect(asked, [namespace],
          reason: 'and asked once for this atSign\'s own, which it can act on');
    });

    test('scopes the CK to the recipient, not the sender', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);

      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      await c.manager.ensureCurrent(c.context, sharedValue('treaty'));

      expect(c.written, hasLength(3),
          reason: 'alice-to-self and alice-to-bob are different destinations, '
              'so they get different content keys, and bob\'s is conveyed to '
              'him and to alice');
      expect(c.cache.current(owner, namespace)!.ckKid,
          isNot(c.cache.current(bob, namespace)!.ckKid));

      final toBob = c.written[1];
      expect(toBob.sharedWith, bob);
      expect(toBob.sharedBy, owner);
    });

    /// The update command [key] builds, through the transformer every put
    /// goes through.
    Future<String> commandFor(AtKey key) async =>
        (await PutRequestTransformer().transform(
                Tuple<AtKey, dynamic>()
                  ..one = key
                  ..two = 'sealed',
                requestOptions: PutRequestOptions()..shouldEncrypt = false))
            .buildCommand();

    test('a share\'s conveyance is sent with ttr -1 and ccd — raw literal',
        () async {
      final c = client();
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);

      await c.manager.ensureCurrent(c.context, sharedValue('treaty'));

      expect(await commandFor(c.written.single),
          startsWith('update:ttr:-1:ccd:true:'),
          reason: 'the sender\'s atServer passes the stored ttr on in its '
              'notification, which is what makes the recipient\'s atServer '
              'cache the conveyance; ccd deletes that copy with the original');
    });

    test('a self conveyance is sent with neither — the control', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);

      await c.manager.ensureCurrent(c.context, selfValue('treaty'));

      expect(await commandFor(c.written.single),
          startsWith('update:isEncrypted:false:'),
          reason: 'no other atServer holds a copy of a self conveyance');
    });

    test('a failed conveyance write leaves no current CK', () async {
      final c = client(failWrites: 1);
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);

      await expectLater(c.manager.ensureCurrent(c.context, selfValue('treaty')),
          throwsA(isA<SecondaryConnectException>()));

      expect(c.cache.current(owner, namespace), isNull,
          reason: 'the conveyance record does not exist, so nothing may claim '
              'to be the key new writes encrypt under');
    });

    test('a retry after a failed conveyance write conveys a fresh CK',
        () async {
      final c = client(failWrites: 1);
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);

      await expectLater(c.manager.ensureCurrent(c.context, selfValue('treaty')),
          throwsA(isA<SecondaryConnectException>()));
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));

      expect(c.written, hasLength(2),
          reason: 'the first conveyance never landed, so the retry must cut '
              'and convey another rather than reuse the orphan');
      expect(c.cache.current(owner, namespace), isNotNull);
      expect(c.cache.current(owner, namespace)!.ckKid,
          c.written.last.key.replaceAll('.__ck', ''),
          reason: 'the current CK must be the one whose conveyance landed');
    });

    test(
        'a restart resumes the CK it was writing under rather than cutting '
        'another', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      final valueKey = selfValue('treaty');

      await c.manager.ensureCurrent(c.context, valueKey);
      expect(c.written, hasLength(1), reason: 'the first write cuts a CK');
      final firstKid = c.cache.current(owner, namespace)!.ckKid;

      // Same durable state, empty cache — a restart.
      final cold = c.coldManager(ContentKeyCache());
      final resumed = await c.pointer
          .read(c.context.atClient, owner, namespace, sealNs: namespace);
      expect(resumed, isNotNull,
          reason: 'the control arm: the pointer is what survives the restart, '
              'so if it held nothing the recovery below would be measuring a '
              'cache that was never cold');
      await cold.ensureCurrent(c.context, valueKey);

      expect(c.written, hasLength(1),
          reason: 'the CK it was already writing under is recovered from its '
              'own conveyance record, so no second record is written');
      expect(cold.cache.current(owner, namespace)!.ckKid, firstKid,
          reason: 'and it is the same key, so readers of data written before '
              'the restart and after it need only the one');
    });

    test('the conveyance follows the outer write to the remote atServer',
        () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);

      await c.manager.ensureCurrent(c.context, selfValue('treaty'),
          useRemoteAtServer: true);

      expect(c.routings.single, isTrue,
          reason: 'a value written remote-only must not cite a conveyance that '
              'only exists locally');
    });

    test('the conveyance follows a local-first outer write too', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);

      await c.manager.ensureCurrent(c.context, selfValue('treaty'));

      expect(c.routings.single, isFalse,
          reason: 'with no override the conveyance takes the same default '
              'route the value takes');
    });

    test('refuses, by name, when the destination has no nskey at all',
        () async {
      final c = client();
      // No seeding: @bob has never used this namespace.
      await expectLater(
        c.manager.ensureCurrent(c.context, sharedValue('treaty')),
        throwsA(isA<NamespaceKeyUnavailableException>()
            .having((e) => e.atSign, 'atSign', bob)
            .having((e) => e.namespace, 'namespace', namespace)),
        reason: 'an app has to be able to say "@bob has not enabled this" '
            'rather than surface an encryption error',
      );
      expect(c.written, isEmpty);
    });
  });

  group('Given no content key yet shared with @bob', () {
    test(
        'when two first writes start at once, then they cut one key, which '
        '@bob opens', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);

      final pact = sharedValue('pact');
      final other = sharedValue('other');
      final [pactText, otherText] = await Future.wait([
        write(c.manager, c.context, pact, 'the pact'),
        write(c.manager, c.context, other, 'the other'),
      ]);

      final cut = c.cache.current(bob, namespace)!.ckKid;
      expect(c.written.map((k) => k.key).toSet(), {'$cut.__ck'},
          reason: 'one key, conveyed once to @bob and once as its sibling '
              'copy; a second cut would leave a key no write uses');
      expect(await bobReads(c.written, c.conveyed, pact, pactText, bobNskey),
          'the pact');
      expect(await bobReads(c.written, c.conveyed, other, otherText, bobNskey),
          'the other');
    });
  });

  group(
      'Given a content key shared with @bob, whose sibling copy rests on this '
      'enrollment\'s own generation G1', () {
    /// The sibling copy written for [ckKid]: the sender's own record of the
    /// key, which carries no recipient.
    AtKey siblingCopyOf(List<AtKey> written, String ckKid) =>
        written.lastWhere((k) => k.key == '$ckKid.__ck' && k.sharedWith == null,
            orElse: () => fail('no sibling copy of $ckKid was written'));

    /// Whether [privateKey] opens the sibling copy of [ckKid], as an enrollment
    /// holding only that private would try to.
    Future<bool> opensSiblingCopy(Map<String, String> conveyed,
        List<AtKey> written, String ckKid, Uint8List privateKey) async {
      final copy = siblingCopyOf(written, ckKid);
      try {
        await pqOpen(XWingPureDartAlgo.instance, privateKey,
            base64Decode(conveyed[copy.toString()]!),
            info:
                Uint8List.fromList(utf8.encode('at/nskey:$owner:$namespace')));
        return true;
      } on PqOpenException {
        return false;
      }
    }

    test(
        'when this enrollment comes to hold its own generation G2, then its '
        'next write cuts a fresh key sealed to G2, which G1 does not open',
        () async {
      final c = client();
      final g1 = c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final first = c.cache.current(bob, namespace)!.ckKid;
      expect(c.cache.currentOwnNskeyKid(bob, namespace), g1,
          reason: 'the control: the key records the generation its copy is '
              'sealed to');

      final rotated = await XWingKeyPair.generate();
      final g2 = c.ring.seedKeypair(owner, namespace,
          publicKey: rotated.publicKeyBytes,
          privateKey: rotated.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));

      final second = c.cache.current(bob, namespace)!.ckKid;
      expect(second, isNot(first),
          reason: 'the key in use rests on the generation this enrollment '
              'now holds');
      expect(c.cache.currentOwnNskeyKid(bob, namespace), g2);
      expect(
          siblingCopyOf(c.written, second)
              .metadata
              .appMetadata!
              .additional!['nskeyKid'],
          g2);
      expect(
          await opensSiblingCopy(
              c.conveyed, c.written, second, aliceNskey.privateKeyBytes),
          isFalse);
      expect(
          await opensSiblingCopy(
              c.conveyed, c.written, second, rotated.privateKeyBytes),
          isTrue,
          reason: 'the positive control for the open above');
      expect(c.cache.currentNskeyKid(bob, namespace),
          (await c.ring.currentPublic(bob, namespace))!.nskeyKid,
          reason: '@bob did not rotate; only this side moved');
    });

    test(
        'when G2 is advertised but its private has not reached this '
        'enrollment, then its next write keeps the current key', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final first = c.cache.current(bob, namespace)!.ckKid;
      final conveyed = c.written.length;

      final rotated = await XWingKeyPair.generate();
      c.ring
          .seedPublicOnly(owner, namespace, publicKey: rotated.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));

      expect(c.written, hasLength(conveyed),
          reason: 'a copy sealed to G2 is one this enrollment cannot seal yet');
      expect(c.cache.current(bob, namespace)!.ckKid, first);

      c.ring.seedKeypair(owner, namespace,
          publicKey: rotated.publicKeyBytes,
          privateKey: rotated.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));

      expect(c.cache.current(bob, namespace)!.ckKid, isNot(first),
          reason: 'once the private arrives, the next write moves to G2');
    });

    test(
        'when G2\'s private arrives before its advertisement, then the key is '
        'kept until G2 is advertised too', () async {
      final ring = _PinnableRing();
      final c = client(keyRing: ring);
      ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final first = c.cache.current(bob, namespace)!.ckKid;

      await ring.pin(owner, namespace);
      final rotated = await XWingKeyPair.generate();
      final g2 = ring.seedKeypair(owner, namespace,
          publicKey: rotated.publicKeyBytes,
          privateKey: rotated.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      expect(c.cache.current(bob, namespace)!.ckKid, first);

      ring.unpin(owner, namespace);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));

      expect(c.cache.current(bob, namespace)!.ckKid, isNot(first));
      expect(c.cache.currentOwnNskeyKid(bob, namespace), g2);
    });

    test(
        'when two writes start at once after G2 arrives, then they cut one '
        'fresh key, which @bob opens', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final first = c.cache.current(bob, namespace)!.ckKid;
      final rotated = await XWingKeyPair.generate();
      c.ring.seedKeypair(owner, namespace,
          publicKey: rotated.publicKeyBytes,
          privateKey: rotated.privateKeyBytes);
      final conveyed = c.written.length;

      final pact = sharedValue('pact');
      final other = sharedValue('other');
      final [pactText, otherText] = await Future.wait([
        write(c.manager, c.context, pact, 'the pact'),
        write(c.manager, c.context, other, 'the other'),
      ]);

      final fresh = c.cache.current(bob, namespace)!.ckKid;
      expect(fresh, isNot(first),
          reason: 'the control: the move to G2 did cut a fresh key');
      expect(
          c.written.skip(conveyed).map((k) => k.key).toSet(), {'$fresh.__ck'},
          reason: 'one key, conveyed once to @bob and once as its sibling '
              'copy; a second cut would leave a key no write uses');
      expect(await bobReads(c.written, c.conveyed, pact, pactText, bobNskey),
          'the pact');
      expect(await bobReads(c.written, c.conveyed, other, otherText, bobNskey),
          'the other');
    });

    test(
        'when a write begins once G2\'s private arrives, while an earlier '
        'write is still cutting a key sealed to G1, then the later write cuts '
        'its own fresh key, sealed to G2', () async {
      final c = client();
      final g1 = c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final bobRotated = await XWingKeyPair.generate();
      c.ring
          .seedPublicOnly(bob, namespace, publicKey: bobRotated.publicKeyBytes);

      // The earlier write stops once its sibling copy is sealed, before its
      // key is made current.
      AtKey? copyInFlight;
      final release = Completer<void>();
      final sealed = Completer<void>();
      c.holdWrites((key) async {
        if (key.sharedWith != null || sealed.isCompleted) return;
        copyInFlight = key;
        sealed.complete();
        await release.future;
      });
      final earlier = write(c.manager, c.context, sharedValue('pact'), 'one');
      await sealed.future;
      c.holdWrites(null);
      expect(copyInFlight!.metadata.appMetadata!.additional!['nskeyKid'], g1,
          reason: 'the control: the earlier write\'s key is sealed to G1');

      final rotated = await XWingKeyPair.generate();
      final g2 = c.ring.seedKeypair(owner, namespace,
          publicKey: rotated.publicKeyBytes,
          privateKey: rotated.privateKeyBytes);
      final laterKey = sharedValue('other');
      final later = write(c.manager, c.context, laterKey, 'two');
      await pumpEventQueue();
      release.complete();
      await earlier;
      await later;

      final cutEarlier = copyInFlight!.key.replaceAll('.__ck', '');
      final cutLater = laterKey.metadata.appMetadata!.additional!['ckKid'];
      expect(cutLater, isNot(cutEarlier),
          reason: 'the later write began holding G2, so the key the earlier '
              'write sealed to G1 is not one it may take');
      expect(
          siblingCopyOf(c.written, cutLater)
              .metadata
              .appMetadata!
              .additional!['nskeyKid'],
          g2);
      expect(c.cache.currentOwnNskeyKid(bob, namespace), g2);
    });

    test(
        'when @bob rotates and two writes start at once, then they cut one '
        'fresh key, sealed to @bob\'s new generation', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final first = c.cache.current(bob, namespace)!.ckKid;
      final bobRotated = await XWingKeyPair.generate();
      final b2 = c.ring
          .seedPublicOnly(bob, namespace, publicKey: bobRotated.publicKeyBytes);
      final conveyed = c.written.length;

      final pact = sharedValue('pact');
      final other = sharedValue('other');
      final [pactText, otherText] = await Future.wait([
        write(c.manager, c.context, pact, 'the pact'),
        write(c.manager, c.context, other, 'the other'),
      ]);

      final fresh = c.cache.current(bob, namespace)!.ckKid;
      expect(fresh, isNot(first),
          reason: 'the control: @bob\'s rotation did cut a fresh key');
      expect(
          c.written.skip(conveyed).map((k) => k.key).toSet(), {'$fresh.__ck'},
          reason: 'one key, conveyed once to @bob and once as its sibling '
              'copy; a second cut would leave a key no write uses');
      expect(c.cache.currentNskeyKid(bob, namespace), b2);
      expect(await bobReads(c.written, c.conveyed, pact, pactText, bobRotated),
          'the pact');
      expect(
          await bobReads(c.written, c.conveyed, other, otherText, bobRotated),
          'the other');
    });

    test(
        'when a write queued behind a cut sealed to @bob\'s old generation '
        'begins after @bob rotates, then it cuts its own key, sealed to the '
        'new one', () async {
      var rotateNext = false;
      final c = client(ckRotationPolicy: (_) => rotateNext);
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      final b1 = c.ring
          .seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));

      // The earlier write stops once its key is sealed to @bob, before it is
      // made current.
      AtKey? toBobInFlight;
      final release = Completer<void>();
      final sealed = Completer<void>();
      c.holdWrites((key) async {
        if (key.sharedWith != bob || sealed.isCompleted) return;
        toBobInFlight = key;
        sealed.complete();
        await release.future;
      });
      rotateNext = true;
      final earlier = write(c.manager, c.context, sharedValue('pact'), 'one');
      await sealed.future;
      rotateNext = false;
      c.holdWrites(null);
      expect(toBobInFlight!.metadata.appMetadata!.additional!['nskeyKid'], b1,
          reason: 'the control: the earlier write\'s key is sealed to @bob\'s '
              'old generation');

      final bobRotated = await XWingKeyPair.generate();
      final b2 = c.ring
          .seedPublicOnly(bob, namespace, publicKey: bobRotated.publicKeyBytes);
      final laterKey = sharedValue('other');
      final later = write(c.manager, c.context, laterKey, 'two');
      await pumpEventQueue();
      release.complete();
      await earlier;
      final laterText = await later;

      final cutEarlier = toBobInFlight!.key.replaceAll('.__ck', '');
      final cutLater = laterKey.metadata.appMetadata!.additional!['ckKid'];
      expect(cutLater, isNot(cutEarlier),
          reason: 'the key the earlier write sealed to @bob\'s old generation '
              'is not one a write that began after his rotation may take');
      expect(c.cache.currentNskeyKid(bob, namespace), b2);
      expect(
          await bobReads(
              c.written, c.conveyed, laterKey, laterText, bobRotated),
          'two');
    });

    test(
        'when putAsCurrent is given no own generation, then the cache records '
        'none', () {
      final cache = ContentKeyCache()
        ..putAsCurrent(bob, namespace,
            ContentKey(Uint8List.fromList(List<int>.filled(32, 1))), 'bob-1',
            ownNskeyKid: 'g1');
      expect(cache.currentOwnNskeyKid(bob, namespace), 'g1',
          reason: 'the control: the key in place rests on G1');

      cache.putAsCurrent(bob, namespace,
          ContentKey(Uint8List.fromList(List<int>.filled(32, 2))), 'bob-1');

      expect(cache.currentOwnNskeyKid(bob, namespace), isNull,
          reason: 'the key now current has no sibling copy, so G1 is not what '
              'it rests on');
    });

    test(
        'when the rotation policy always answers no, then a move to G2 still '
        'cuts a fresh key', () async {
      final asked = <CkRotationContext>[];
      final c = client(ckRotationPolicy: (ck) {
        asked.add(ck);
        return false;
      });
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final first = c.cache.current(bob, namespace)!.ckKid;
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      expect(asked, hasLength(1),
          reason: 'the control: the policy is asked while nothing moved');

      final rotated = await XWingKeyPair.generate();
      c.ring.seedKeypair(owner, namespace,
          publicKey: rotated.publicKeyBytes,
          privateKey: rotated.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));

      expect(c.cache.current(bob, namespace)!.ckKid, isNot(first));
      expect(asked, hasLength(1),
          reason: 'a move of the sender\'s own generation replaces the key '
              'whatever the policy answers');
    });

    test(
        'when this enrollment restarts, then it resumes the key only while '
        'its pointer names the own generation it holds', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final first = c.cache.current(bob, namespace)!.ckKid;
      final conveyed = c.written.length;

      final resumedCache = ContentKeyCache();
      await c
          .coldManager(resumedCache)
          .ensureCurrent(c.context, sharedValue('pact'));
      expect(c.written, hasLength(conveyed));
      expect(resumedCache.current(bob, namespace)?.ckKid, first);

      final rotated = await XWingKeyPair.generate();
      final g2 = c.ring.seedKeypair(owner, namespace,
          publicKey: rotated.publicKeyBytes,
          privateKey: rotated.privateKeyBytes);
      final restartedCache = ContentKeyCache();
      await c
          .coldManager(restartedCache)
          .ensureCurrent(c.context, sharedValue('pact'));

      expect(restartedCache.current(bob, namespace)?.ckKid, isNot(first));
      expect(restartedCache.currentOwnNskeyKid(bob, namespace), g2);
    });

    test(
        'when its pointer was written before the own generation was '
        'recorded, then a restart cuts a fresh key', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final first = c.cache.current(bob, namespace)!.ckKid;
      c.pointer.remember(bob, namespace, (
        ckKid: first,
        nskeyKid: c.cache.currentNskeyKid(bob, namespace)!,
        ownNskeyKid: null,
        ownRecorded: false,
      ));

      final coldCache = ContentKeyCache();
      await c
          .coldManager(coldCache)
          .ensureCurrent(c.context, sharedValue('pact'));

      expect(coldCache.current(bob, namespace)?.ckKid, isNot(first),
          reason: 'a pointer that names no own generation cannot show which '
              'one the key rests on');
    });
  });

  group(
      'Given G2 is advertised but its private has not reached this '
      'enrollment', () {
    AtKey siblingCopyOf(List<AtKey> written, String ckKid) =>
        written.lastWhere((k) => k.key == '$ckKid.__ck' && k.sharedWith == null,
            orElse: () => fail('no sibling copy of $ckKid was written'));

    String? sealedTo(List<AtKey> written, String ckKid) =>
        siblingCopyOf(written, ckKid)
            .metadata
            .appMetadata!
            .additional!['nskeyKid'] as String?;

    test(
        'when @bob rotates and the next write needs a fresh key, then it '
        'succeeds with a sibling copy sealed to G1', () async {
      final c = client();
      final g1 = c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final first = c.cache.current(bob, namespace)!.ckKid;

      final rotated = await XWingKeyPair.generate();
      c.ring
          .seedPublicOnly(owner, namespace, publicKey: rotated.publicKeyBytes);
      final bobRotated = await XWingKeyPair.generate();
      c.ring
          .seedPublicOnly(bob, namespace, publicKey: bobRotated.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));

      final second = c.cache.current(bob, namespace)!.ckKid;
      expect(second, isNot(first),
          reason: 'the control: @bob\'s rotation did cut a fresh key');
      expect(sealedTo(c.written, second), g1,
          reason: 'the generation its keys already rest on, which it holds');
      expect(c.cache.currentOwnNskeyKid(bob, namespace), g1);

      final g2 = c.ring.seedKeypair(owner, namespace,
          publicKey: rotated.publicKeyBytes,
          privateKey: rotated.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));

      final third = c.cache.current(bob, namespace)!.ckKid;
      expect(third, isNot(second));
      expect(sealedTo(c.written, third), g2);
    });

    test(
        'when it first writes to another destination, then that key\'s '
        'sibling copy rests on G1 too', () async {
      const carol = '@carol';
      final c = client();
      final g1 = c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      final carolNskey = await XWingKeyPair.generate();
      c.ring.seedPublicOnly(carol, namespace,
          publicKey: carolNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));

      final rotated = await XWingKeyPair.generate();
      c.ring
          .seedPublicOnly(owner, namespace, publicKey: rotated.publicKeyBytes);
      await c.manager.ensureCurrent(
          c.context,
          AtKey()
            ..key = 'note'
            ..namespace = namespace
            ..sharedBy = owner
            ..sharedWith = carol
            ..metadata = Metadata());

      final toCarol = c.cache.current(carol, namespace)!.ckKid;
      expect(sealedTo(c.written, toCarol), g1);
    });

    test(
        'when nothing in the namespace records an own generation, then the '
        'share goes without a sibling copy, and a key with one follows G2',
        () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      final rotated = await XWingKeyPair.generate();
      c.ring
          .seedPublicOnly(owner, namespace, publicKey: rotated.publicKeyBytes);

      await c.manager.ensureCurrent(c.context, sharedValue('pact'));

      final first = c.cache.current(bob, namespace)!.ckKid;
      expect(
          c.written
              .where((k) => k.key == '$first.__ck' && k.sharedWith == null),
          isEmpty);
      expect(c.cache.currentOwnNskeyKid(bob, namespace), isNull);

      final g2 = c.ring.seedKeypair(owner, namespace,
          publicKey: rotated.publicKeyBytes,
          privateKey: rotated.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));

      final second = c.cache.current(bob, namespace)!.ckKid;
      expect(second, isNot(first));
      expect(sealedTo(c.written, second), g2);
    });

    test(
        'when it restarts with no own generation held, then it resumes a '
        'pointer that names G1', () async {
      final c = client();
      final g1 = c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final first = c.cache.current(bob, namespace)!.ckKid;
      final conveyed = c.written.length;
      expect(
          (await c.pointer
                  .read(c.context.atClient, bob, namespace, sealNs: namespace))!
              .ownNskeyKid,
          g1,
          reason: 'the control: the pointer names G1');
      final rotated = await XWingKeyPair.generate();
      c.ring
          .seedPublicOnly(owner, namespace, publicKey: rotated.publicKeyBytes);

      final coldCache = ContentKeyCache();
      await c
          .coldManager(coldCache)
          .ensureCurrent(c.context, sharedValue('pact'));

      expect(coldCache.current(bob, namespace)?.ckKid, first,
          reason: 'no own generation is held to compare the pointer\'s with, '
              'and a null never replaces a key');
      expect(coldCache.currentOwnNskeyKid(bob, namespace), g1);
      expect(c.written, hasLength(conveyed));
    });

    test(
        'when it restarts with a pointer written before the own generation '
        'was recorded, then it cuts a fresh key rather than resuming',
        () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final first = c.cache.current(bob, namespace)!.ckKid;
      c.pointer.remember(bob, namespace, (
        ckKid: first,
        nskeyKid: c.cache.currentNskeyKid(bob, namespace)!,
        ownNskeyKid: null,
        ownRecorded: false,
      ));
      final rotated = await XWingKeyPair.generate();
      c.ring
          .seedPublicOnly(owner, namespace, publicKey: rotated.publicKeyBytes);

      final coldCache = ContentKeyCache();
      await c
          .coldManager(coldCache)
          .ensureCurrent(c.context, sharedValue('pact'));

      expect(coldCache.current(bob, namespace)?.ckKid, isNot(first),
          reason: 'what the earlier version\'s key rests on is unknown, and '
              'no own generation this client holds can vouch for it');
    });
  });

  group('Given this enrollment holds no namespace key of its own', () {
    test(
        'when it shares with @bob, then the key records no own generation, '
        'and none replaces it', () async {
      final c = client();
      when(() => c.context.atClient
              .ensureReachable(any(), timeout: any(named: 'timeout')))
          .thenAnswer((_) async =>
              const AtReachabilityResult(AtReachability.postureDoesNotSeed));
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);

      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final first = c.cache.current(bob, namespace)!.ckKid;
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));

      expect(c.cache.currentOwnNskeyKid(bob, namespace), isNull);
      expect(c.cache.current(bob, namespace)!.ckKid, first);
    });

    test('when it shares with @bob, then it looks nothing of its own up',
        () async {
      final ring = _CountingRing();
      final c = client(keyRing: ring);
      ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      List<String> ownLookups() =>
          ring.lookups.where((l) => l.startsWith('$owner|')).toList();

      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));

      expect(ring.lookups.where((l) => l.startsWith('$bob|')), isNotEmpty,
          reason: 'the control: the shares looked bob\'s key up');
      expect(ownLookups(), isEmpty,
          reason: 'its own level is read from the namespaces it holds, and it '
              'holds none, so there is nothing of its own to ask about');
    });

    test(
        'when its own key moves from G1 to G2, then the next share cuts a fresh '
        'key sealed to G2', () async {
      final c = client();
      final g1 = c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final first = c.cache.current(bob, namespace)!.ckKid;
      expect(c.cache.currentOwnNskeyKid(bob, namespace), g1,
          reason: 'the control: the share sealed its copy to G1');

      final rotated = await XWingKeyPair.generate();
      final g2 = c.ring.seedKeypair(owner, namespace,
          publicKey: rotated.publicKeyBytes,
          privateKey: rotated.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));

      expect(c.cache.current(bob, namespace)!.ckKid, isNot(first),
          reason: 'its own generation moved, so the copy must rest on G2');
      expect(c.cache.currentOwnNskeyKid(bob, namespace), g2);
    });
  });

  group('termination', () {
    test('the conveyance write does not itself need preparing', () {
      final cache = ContentKeyCache();
      final nskey =
          NskeyProvider(keyRing: InMemoryNskeyKeyRing(), cache: cache);

      expect(nskey, isNot(isA<PreparesWrites>()),
          reason: 'if at/nskey ever needed preparing, minting a CK would '
              'recurse without bound');
      expect(SymmetricAesGcmProvider(cache: cache), isA<PreparesWrites>(),
          reason: 'the data provider is the one that needs a CK in place');
    });

    test('CryptoRuntime.prepareForPut skips a provider that does not prepare',
        () async {
      final cache = ContentKeyCache();
      final mockAtClient = MockAtClient();
      when(() => mockAtClient.getCurrentAtSign()).thenReturn(owner);
      mockAtClient.getPreferences().crypto = CryptoConfig(
        defaultProviderId: nskeyCryptoProviderId,
        providers: [
          NskeyProvider(keyRing: InMemoryNskeyKeyRing(), cache: cache),
        ],
      );

      // No put is stubbed, so anything that tried to write would throw.
      await CryptoRuntime(mockAtClient)
          .prepareForPut(selfValue('treaty'), nskeyCryptoProviderId);
    });

    test('prepareForPut is a no-op for an unregistered provider id', () async {
      final mockAtClient = MockAtClient();
      when(() => mockAtClient.getCurrentAtSign()).thenReturn(owner);
      await CryptoRuntime(mockAtClient)
          .prepareForPut(selfValue('treaty'), 'at/not-registered');
    });
  });

  group('CryptoConfig.nskey', () {
    /// A client wired the way an app would wire it: one line of config, and the
    /// SDK owns the assembly.
    ({MockAtClient client, List<AtKey> written}) configured(
        InMemoryNskeyKeyRing ring) {
      final mockAtClient = MockAtClient();
      when(() => mockAtClient.getCurrentAtSign()).thenReturn(owner);
      final config = CryptoConfig.nskey(keyRing: ring);
      mockAtClient.getPreferences().crypto = config;

      final written = <AtKey>[];
      when(() => mockAtClient.put(any(), any(),
              putRequestOptions: any(named: 'putRequestOptions')))
          .thenAnswer((inv) async {
        final key = inv.positionalArguments[0] as AtKey;
        final options =
            inv.namedArguments[#putRequestOptions] as PutRequestOptions?;
        written.add(key);
        // Mirror the pipeline: route the conveyance through the runtime, which
        // resolves at/nskey out of the very config under test.
        await CryptoRuntime(mockAtClient).encryptForPut(
            key
              ..metadata.appMetadata =
                  AppMetadata(providerId: options!.cryptoProviderId!),
            inv.positionalArguments[1]);
        return true;
      });
      return (client: mockAtClient, written: written);
    }

    test('defaults writes to the data provider and registers both', () {
      final config = CryptoConfig.nskey(keyRing: InMemoryNskeyKeyRing());
      expect(config.defaultProviderId, symmetricAesGcmCryptoProviderId);
      expect(config.lookup(nskeyCryptoProviderId), isA<NskeyProvider>());
      expect(config.lookup(symmetricAesGcmCryptoProviderId),
          isA<SymmetricAesGcmProvider>());
    });

    test('hands every part the same cache', () async {
      // A conveyance caches a CK the data provider must then find; separate
      // caches would fail silently at the first write.
      final ring = InMemoryNskeyKeyRing()
        ..seedKeypair(owner, namespace,
            publicKey: aliceNskey.publicKeyBytes,
            privateKey: aliceNskey.privateKeyBytes);
      final c = configured(ring);
      final valueKey = selfValue('treaty');

      await CryptoRuntime(c.client)
          .prepareForPut(valueKey, symmetricAesGcmCryptoProviderId);
      // The transformer stamps the routing id before encrypting; CryptoRuntime
      // resolves the provider from it, so the test has to do the same.
      valueKey.metadata.appMetadata =
          AppMetadata(providerId: symmetricAesGcmCryptoProviderId);
      final ciphertext =
          await CryptoRuntime(c.client).encryptForPut(valueKey, 'the treaty');

      expect(c.written, hasLength(1), reason: 'one conveyance was written');
      expect(ciphertext, isNotEmpty);
      expect(valueKey.metadata.appMetadata!.providerId,
          symmetricAesGcmCryptoProviderId);
      expect(valueKey.metadata.appMetadata!.additional!['ckKid'], isNotNull);
    });

    test('gives each call its own state, so two clients cannot share', () {
      final ring = InMemoryNskeyKeyRing();
      final a = CryptoConfig.nskey(keyRing: ring);
      final b = CryptoConfig.nskey(keyRing: ring);
      expect(
          identical(
              a.lookup(nskeyCryptoProviderId), b.lookup(nskeyCryptoProviderId)),
          isFalse,
          reason: 'these providers hold per-client state; sharing one set '
              'across clients would cross their content keys');
    });
  });

  group('rotateContentKey', () {
    test('cuts a successor and leaves the superseded conveyance in place',
        () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      final superseded = c.cache.current(owner, namespace)!;

      final rotated =
          await c.manager.rotateContentKey(c.context, selfValue('treaty'));

      expect(rotated.ckKid, isNot(superseded.ckKid));
      expect(c.cache.current(owner, namespace)!.ckKid, rotated.ckKid,
          reason: 'new writes encrypt under the successor');
      expect(c.deleted, isEmpty,
          reason: 'a rotation deletes nothing itself: a superseded key goes '
              'only through the collection, which keeps it while a record '
              'cites it');
      expect(c.cache.get(owner, namespace, superseded.ckKid), isNotNull,
          reason: 'and data written under it still decrypts');
    });

    test('deleteSuperseded removes the old conveyance and evicts the key',
        () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      final superseded = c.cache.current(owner, namespace)!;

      await c.manager.rotateContentKey(c.context, selfValue('treaty'),
          deleteSuperseded: true);

      expect(
          c.deleted.map((k) => k.toString()),
          [
            '${superseded.ckKid}.__ck.app_1.my_apps@alice',
            '@alice:${superseded.ckKid}.__ck.app_1.my_apps@alice',
          ],
          reason: 'the record carrying the old CK is what makes it '
              'unwrappable — the nskey private cannot help once no sealed '
              'copy survives — and at_client 4.0 to 4.2 filed an own key under '
              'the @alice: name when an @alice: value cut it');
      expect(c.cache.get(owner, namespace, superseded.ckKid), isNull,
          reason: 'and this client must stop using the copy it already '
              'unwrapped, or the deletion closes off nobody');
    });

    test('deleting a shared key deletes its sibling copy too', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final superseded = c.cache.current(bob, namespace)!;

      await c.manager.rotateContentKey(c.context, sharedValue('pact'),
          deleteSuperseded: true);

      expect(
          c.deleted.map((k) => k.toString()),
          [
            '@bob:${superseded.ckKid}.__ck.app_1.my_apps@alice',
            '${superseded.ckKid}.__ck.app_1.my_apps@alice',
          ],
          reason: 'the sibling copy left behind is a sealed copy every '
              'enrollment of alice can still open');
      expect(c.cache.get(bob, namespace, superseded.ckKid), isNull);
    });

    test('deletes before cutting the successor, and the next write cuts one',
        () async {
      // A stop or failure between the two then leaves no current key, which
      // the next write repairs, where the other order could leave the
      // superseded conveyance readable for good.
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      final superseded = c.cache.current(owner, namespace)!;
      c.failNextWrite();

      await expectLater(
          c.manager.rotateContentKey(c.context, selfValue('treaty'),
              deleteSuperseded: true),
          throwsA(isA<SecondaryConnectException>()));

      expect(
          c.deleted.map((k) => k.toString()),
          [
            '${superseded.ckKid}.__ck.app_1.my_apps@alice',
            '@alice:${superseded.ckKid}.__ck.app_1.my_apps@alice',
          ],
          reason: 'the superseded conveyance goes before anything is cut, '
              'under both names an own key may be filed at');
      expect(c.cache.current(owner, namespace), isNull);

      await c.manager.ensureCurrent(c.context, selfValue('treaty'));

      expect(c.cache.current(owner, namespace)!.ckKid, isNot(superseded.ckKid),
          reason: 'the pointer still names the deleted key, whose record is '
              'gone, so the next write cuts a fresh one rather than being '
              'left with nothing to write under');
    });

    test('a delete that fails throws, and nothing is cut', () async {
      final c = client(deletesBeforeFailing: 0);
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      final superseded = c.cache.current(owner, namespace)!;
      final writtenBefore = c.written.length;

      await expectLater(
          c.manager.rotateContentKey(c.context, selfValue('treaty'),
              deleteSuperseded: true),
          throwsA(isA<SecondaryConnectException>()),
          reason: 'a caller that rotated for forward secrecy has to learn it '
              'did not get it');
      expect(c.written.length, writtenBefore, reason: 'nothing is cut');

      await c.manager.ensureCurrent(c.context, selfValue('treaty'));

      expect(c.cache.current(owner, namespace)!.ckKid, isNot(superseded.ckKid),
          reason: 'the pointer was retired before the delete, so the next '
              'write cuts a fresh key, as the rotation asked');
    });

    test(
        'a share whose sibling-copy delete fails is not resumed, and the next '
        'write cuts one', () async {
      final c = client(deletesBeforeFailing: 1);
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      c.ring.seedPublicOnly(bob, namespace, publicKey: bobNskey.publicKeyBytes);
      await c.manager.ensureCurrent(c.context, sharedValue('pact'));
      final superseded = c.cache.current(bob, namespace)!;

      await expectLater(
          c.manager.rotateContentKey(c.context, sharedValue('pact'),
              deleteSuperseded: true),
          throwsA(isA<SecondaryConnectException>()));
      expect(c.deleted.map((k) => k.toString()),
          ['@bob:${superseded.ckKid}.__ck.app_1.my_apps@alice'],
          reason: 'bob\'s record went and the sibling copy, which a resume '
              'opens, is still there');

      await c.manager.ensureCurrent(c.context, sharedValue('pact'));

      expect(c.cache.current(bob, namespace)!.ckKid, isNot(superseded.ckKid),
          reason: 'a key whose record bob can no longer read is not resumed '
              'from its sibling copy');
    });

    test(
        'an own key deleted from local storage only is not resumed from the '
        'atServer, and the next write cuts one', () async {
      final c = client(deletesBeforeFailing: 1, deletesReachRemote: false);
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      final superseded = c.cache.current(owner, namespace)!;

      await expectLater(
          c.manager.rotateContentKey(c.context, selfValue('treaty'),
              deleteSuperseded: true),
          throwsA(isA<SecondaryConnectException>()));
      await expectLater(
          c.serve(
              AtKey.fromString('${superseded.ckKid}.__ck.app_1.my_apps@alice')),
          completes,
          reason: 'the atServer still holds the one name until sync carries '
              'the delete');

      await c.manager.ensureCurrent(c.context, selfValue('treaty'));

      expect(c.cache.current(owner, namespace)!.ckKid, isNot(superseded.ckKid),
          reason: 'a key whose delete has begun is not resumed from the leg '
              'the delete has not reached');
    });

    test(
        'a pointer that cannot be retired fails the rotation before anything '
        'is deleted, and the next write keeps the key', () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      final superseded = c.cache.current(owner, namespace)!;
      c.pointer.failRetire = true;

      await expectLater(
          c.manager.rotateContentKey(c.context, selfValue('treaty'),
              deleteSuperseded: true),
          throwsA(isA<SecondaryConnectException>()));
      expect(c.deleted, isEmpty);

      await c.manager.ensureCurrent(c.context, selfValue('treaty'));

      expect(c.cache.current(owner, namespace)!.ckKid, superseded.ckKid,
          reason: 'nothing was deleted and the pointer still names the key, '
              'so the next write resumes it');
    });

    test(
        'a delete that fails after the first leaves no current key, and the '
        'next write cuts one', () async {
      final c = client(deletesBeforeFailing: 1);
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      final superseded = c.cache.current(owner, namespace)!;

      await expectLater(
          c.manager.rotateContentKey(c.context, selfValue('treaty'),
              deleteSuperseded: true),
          throwsA(isA<SecondaryConnectException>()));
      expect(c.deleted.map((k) => k.toString()),
          ['${superseded.ckKid}.__ck.app_1.my_apps@alice'],
          reason: 'the one name went, and the delete of the name at_client '
              '4.0 to 4.2 used is the one that failed');

      await c.manager.ensureCurrent(c.context, selfValue('treaty'));

      expect(c.cache.current(owner, namespace)!.ckKid, isNot(superseded.ckKid),
          reason: 'the key whose record is gone is no longer current, so the '
              'next write cuts a fresh one rather than writing under it');
    });

    test('supersedes the CK a previous process cut, read off the pointer',
        () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      final superseded = c.cache.current(owner, namespace)!;

      // A restart: a fresh cache and manager, with only the pointer surviving.
      final coldCache = ContentKeyCache();
      final cold = c.coldManager(coldCache);

      await cold.rotateContentKey(c.context, selfValue('treaty'),
          deleteSuperseded: true);

      expect(
          c.deleted.map((k) => k.toString()),
          [
            '${superseded.ckKid}.__ck.app_1.my_apps@alice',
            '@alice:${superseded.ckKid}.__ck.app_1.my_apps@alice',
          ],
          reason: 'without the pointer a rotation from a freshly started '
              'client supersedes nothing and leaves the old conveyance live — '
              'the FS it was asked for silently not done');
    });

    test('a stop while reading or recording the pointer is not swallowed',
        () async {
      final atClient = MockAtClient();
      final stopped = StoppedException('the client has stopped');
      when(() => atClient.getCurrentAtSign()).thenReturn(owner);
      when(() => atClient.enrollmentId).thenReturn('enr-1');
      when(() => atClient.get(any(),
              getRequestOptions: any(named: 'getRequestOptions')))
          .thenThrow(stopped);
      when(() => atClient.put(any(), any(),
              putRequestOptions: any(named: 'putRequestOptions')))
          .thenThrow(stopped);

      await expectLater(
          const CurrentCkPointer()
              .read(atClient, owner, namespace, sealNs: namespace),
          throwsA(isA<StoppedException>()),
          reason: 'an unreadable pointer reads as nothing to resume, and '
              'cutting a fresh key over a stop conveys a record for nobody');
      await expectLater(
          const CurrentCkPointer().write(
              atClient, owner, namespace, 'ck-1', 'nskey-1',
              sealNs: namespace),
          throwsA(isA<StoppedException>()));
    });

    test('a stop while reading the remembered conveyance cuts no fresh key',
        () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      final conveyed = c.written.length;
      final cold = c.coldManager(ContentKeyCache());
      // NOTE: this rig keeps the pointer in memory, so the only read that
      // meets the stop is the resume reading the remembered record.
      when(() => c.context.atClient
              .get(any(), getRequestOptions: any(named: 'getRequestOptions')))
          .thenThrow(StoppedException('the client has stopped'));

      await expectLater(cold.ensureCurrent(c.context, selfValue('treaty')),
          throwsA(isA<StoppedException>()));
      expect(c.written, hasLength(conveyed));
    });

    test('a resumed content key takes its age from the record, not this clock',
        () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      // NOTE: a fixed date — this device's clock, and the record's createdAt,
      // cannot match it.
      final cutAt = DateTime.utc(2026, 3, 4, 5, 6, 7);
      c.written.single.metadata.appMetadata!.additional!['cutAt'] =
          cutAt.toIso8601String();

      // A restart: a fresh cache and manager, with only the pointer surviving.
      final asked = <CkRotationContext>[];
      final cold = c.coldManager(ContentKeyCache(), ckRotationPolicy: (ck) {
        asked.add(ck);
        return false;
      });

      await cold.ensureCurrent(c.context, selfValue('treaty'));
      expect(asked, isEmpty, reason: 'the resume itself decides nothing');

      await cold.ensureCurrent(c.context, selfValue('other'));

      expect(asked.single.cutAt, cutAt,
          reason: 'the cut time the record that carries the key states. '
              'Taking this process\'s clock instead would report a key cut '
              'weeks ago as brand new, and a policy measured in days would '
              'never fire on any client that restarts');
    });

    test('a destination with no published nskey cannot be rotated', () async {
      final c = client();

      await expectLater(
          c.manager.rotateContentKey(c.context, sharedValue('treaty')),
          throwsA(isA<NamespaceKeyUnavailableException>()),
          reason: 'there is nothing to seal the successor to, and unlike a '
              'write there is no legacy path to reroute a rotation onto');
    });
  });

  // Catalogue: features/at_client/content_key_age_from_cut.feature
  group('the age of a resumed content key', () {
    DateTime ago(Duration d) => DateTime.now().toUtc().subtract(d);

    /// [conveyance]'s metadata as a store holds it once a sync pull has just
    /// written it.
    Future<Metadata> pulled(AtKey conveyance) async {
      final storage = InMemoryAtClientStorage(atSign: owner);
      await storage.openBackend();
      addTearDown(storage.closeBackend);
      final puller = MockAtClient();
      when(() => puller.getCurrentAtSign()).thenReturn(owner);
      final local = LocalSecondary(puller,
          syncQueue: memorySyncQueue(owner), keyStore: storage.keyStore);
      final update = UpdateVerbBuilder()
        ..atKey = AtKey.fromString('$conveyance')
        ..value = 'sealed'
        ..operation = AtConstants.updateAll;
      SyncServiceImpl.setMetadataFromCommitEntry(update.atKey.metadata, {
        'metadata': {
          'appMetadata':
              Metadata.encodeAppMetadata(conveyance.metadata.appMetadata!),
        }
      });
      await local.executeVerb(update, cameFromServer: true);
      final stored = (await storage.keyStore.getMeta('$conveyance'))!;
      return Metadata()
        ..createdAt = stored.createdAt
        ..appMetadata = stored.appMetadata;
    }

    /// Cuts an enrollment's content key, dates the cut [cutAt], restarts and
    /// writes twice, with the default rotation policy.
    ///
    /// [answer] gives the metadata a read of the conveyance returns by each
    /// route, or null when that route does not find it.
    Future<({List<DateTime> handed, bool replaced})> writesTwiceAfterRestart(
        DateTime cutAt,
        Future<Metadata?> Function(AtKey conveyance, {required bool remote})
            answer) async {
      final c = client();
      final atClient = c.context.atClient;
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      final conveyance = c.written.single;
      conveyance.metadata.appMetadata!.additional!['cutAt'] =
          cutAt.toIso8601String();
      when(() => atClient.get(any(),
              getRequestOptions: any(named: 'getRequestOptions')))
          .thenAnswer((inv) async {
        final key = inv.positionalArguments[0] as AtKey;
        final options =
            inv.namedArguments[#getRequestOptions] as GetRequestOptions?;
        final metadata = await answer(conveyance,
            remote: options?.useRemoteAtServer == true);
        if (metadata == null) throw AtKeyNotFoundException('$key not found');
        return (await c.serve(key))..metadata = metadata;
      });

      final handed = <DateTime>[];
      final cold = c.coldManager(ContentKeyCache(), ckRotationPolicy: (ck) {
        handed.add(ck.cutAt);
        return rotateCkAfterOneYear(ck);
      });
      await cold.ensureCurrent(c.context, selfValue('treaty'));
      expect(c.written, hasLength(1),
          reason: 'the first write resumes the key rather than cutting one');
      await cold.ensureCurrent(c.context, selfValue('other'));
      return (handed: handed, replaced: c.written.length == 2);
    }

    test('A pulled key keeps its age', () async {
      final cutAt = ago(const Duration(days: 400));

      final seen = await writesTwiceAfterRestart(cutAt, (conveyance,
          {required remote}) async {
        final stored = await pulled(conveyance);
        expect(stored.createdAt!.isAfter(ago(const Duration(days: 1))), isTrue,
            reason: 'the store dates the record from the pull');
        return stored;
      });

      expect(seen.handed, [cutAt]);
      expect(seen.replaced, isTrue);
    });

    test('Local and remote reads agree', () async {
      final cutAt = ago(const Duration(days: 40));
      final localCreatedAt = ago(const Duration(days: 1));
      final remoteCreatedAt = ago(const Duration(days: 20));

      for (final onlyOnTheAtServer in [false, true]) {
        final seen = await writesTwiceAfterRestart(cutAt, (conveyance,
            {required remote}) async {
          if (!remote && onlyOnTheAtServer) return null;
          return Metadata()
            ..createdAt = remote ? remoteCreatedAt : localCreatedAt
            ..appMetadata = conveyance.metadata.appMetadata;
        });

        expect(seen.handed, [cutAt],
            reason: 'resumed from '
                '${onlyOnTheAtServer ? 'the atServer' : 'local storage'}');
      }
    });

    test('Control', () async {
      final cutAt = ago(const Duration(hours: 1));

      final seen = await writesTwiceAfterRestart(
          cutAt,
          (conveyance, {required remote}) async => Metadata()
            ..createdAt = cutAt
            ..appMetadata = conveyance.metadata.appMetadata);

      expect(seen.handed, [cutAt]);
      expect(seen.replaced, isFalse);
    });

    test('A current key with no recorded cut time is replaced', () async {
      final c = client(ckRotationPolicy: rotateCkAfterOneYear);
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      await c.manager.ensureCurrent(c.context, selfValue('treaty'));
      final undated = c.written.single;
      undated.metadata.appMetadata!.additional!.remove('cutAt');
      final old = c.cache.current(owner, namespace)!.ckKid;

      Future<String> writtenUnderAfterRestart() async {
        final cache = ContentKeyCache();
        await c
            .coldManager(cache, ckRotationPolicy: rotateCkAfterOneYear)
            .ensureCurrent(c.context, selfValue('treaty'));
        return cache.current(owner, namespace)!.ckKid;
      }

      final fresh = await writtenUnderAfterRestart();

      expect(c.written, hasLength(2), reason: 'a fresh key is cut');
      expect(fresh, isNot(old), reason: 'and used');
      expect(c.deleted, isEmpty);
      expect(c.conveyed.keys, contains('$undated'));
      expect(
          (await c.pointer.read(c.context.atClient, owner, namespace,
                  sealNs: namespace))!
              .ckKid,
          fresh);
      expect(await writtenUnderAfterRestart(), fresh,
          reason: 'the next restart resumes the fresh key');
      expect(c.written, hasLength(2));
    });
  });

  group('the manager and the data provider compose', () {
    test('a value encrypts straight after ensureCurrent, with no manual convey',
        () async {
      final c = client();
      c.ring.seedKeypair(owner, namespace,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
      final data =
          SymmetricAesGcmProvider(cache: c.cache, ckManager: c.manager);

      final valueKey = selfValue('treaty');
      await data.prepareForWrite(c.context, valueKey);
      final ciphertext =
          await data.encrypt(c.context, valueKey, 'the treaty text');

      expect(ciphertext, isNotEmpty);
      expect(valueKey.metadata.appMetadata!.additional!['ckKid'],
          c.cache.current(owner, namespace)!.ckKid);
    });

    test('without the manager the data provider still refuses, as before',
        () async {
      final c = client();
      final data = SymmetricAesGcmProvider(cache: c.cache);
      await data.prepareForWrite(c.context, selfValue('treaty'));
      await expectLater(
        data.encrypt(c.context, selfValue('treaty'), 'x'),
        throwsA(isA<AtEncryptionException>()),
      );
    });
  });
}
