import 'dart:convert';
import 'dart:typed_data';

import 'package:at_base2e15/at_base2e15.dart';
import 'package:at_chops/at_chops.dart';
import 'package:at_chops/at_chops_ffi.dart'
    show XWingFfiAlgo, libCryptoSupportsMlKem768, tryLoadLibCrypto;
import 'package:at_client/at_client.dart' show GetRequestOptions;
import 'package:at_client/src/crypto/crypto.dart';
import 'package:at_client/src/crypto/nskey/nskey_records.dart'
    show ckSiblingCopyKey;
import 'package:at_client/src/secret_sharing/algo_ids.dart'
    show SecretSharingAlgos;
import 'package:at_client/src/secret_sharing/pq_envelope.dart'
    show pqSealToBase64;
import 'package:at_commons/at_commons.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';

/// One client's half of the data path: the two providers and the cache they
/// share, plus the nskey generation it was seeded with.
typedef _Client = ({
  NskeyProvider nskey,
  SymmetricAesGcmProvider data,
  ContentKeyCache cache,
  String nskeyKid,
});

/// The nskey data path, driven end to end with the namespace key supplied by a
/// fixture instead of the secret-sharing substrate.
///
/// Covers UC-A3.1: the two providers and the CK cache compose into a working
/// self-data round-trip.
void main() {
  const owner = '@alice';
  const namespace = 'app_1.my_apps';

  late CryptoContext context;
  late XWingKeyPair nskeyPair;

  /// A client of @alice authorised for the namespace: holds both halves.
  _Client authorisedClient() {
    final cache = ContentKeyCache();
    final ring = InMemoryNskeyKeyRing();
    final kid = ring.seedKeypair(owner, namespace,
        publicKey: nskeyPair.publicKeyBytes,
        privateKey: nskeyPair.privateKeyBytes);
    return (
      nskey: NskeyProvider(keyRing: ring, cache: cache),
      data: SymmetricAesGcmProvider(cache: cache),
      cache: cache,
      nskeyKid: kid,
    );
  }

  /// A conveyance record as it arrives on another client: the same addressing,
  /// carrying the appMetadata that names the generation it was sealed to.
  AtKey syncedConveyance(AtKey written) => AtKey()
    ..key = written.key
    ..namespace = written.namespace
    ..sharedBy = written.sharedBy
    ..sharedWith = written.sharedWith
    ..metadata = (Metadata()..appMetadata = written.metadata.appMetadata);

  /// Seals a CK into its conveyance record and then promotes it, as `CkManager`
  /// does around that write.
  ///
  /// Sealing alone does not promote: a CK becomes the key new writes use only
  /// once the record conveying it is durable.
  Future<String> conveyAsCurrent(
      _Client client, AtKey conveyanceKey, ContentKey ck) async {
    final sealed =
        await client.nskey.encrypt(context, conveyanceKey, ck.toBase64());
    client.cache.putAsCurrent(owner, namespace, ck, client.nskeyKid);
    return sealed;
  }

  AtKey ckConveyanceKey(String ckKid) => AtKey()
    ..key = '$ckKid.__ck'
    ..namespace = namespace
    ..sharedBy = owner
    ..metadata = Metadata();

  AtKey dataKey(String name) => AtKey()
    ..key = name
    ..namespace = namespace
    ..sharedBy = owner
    ..metadata = Metadata();

  setUpAll(() async {
    // One nskey keypair per (atSign, namespace), minted once for the suite.
    nskeyPair = await XWingKeyPair.generate();
    registerFallbackValue(AtKey());
  });

  setUp(() {
    final mockAtClient = MockAtClient();
    when(() => mockAtClient.getCurrentAtSign()).thenReturn(owner);
    context = CryptoContext(atClient: mockAtClient);
  });

  group('UC-A3.1 · self write/read, namespace key already exists', () {
    test('alice1 writes, alice2 syncs both records and round-trips plaintext',
        () async {
      const plaintext = 'the treaty text';

      final alice1 = authorisedClient();

      final ck = ContentKey(_randomKeyBytes());

      final conveyanceKey = ckConveyanceKey(ck.ckKid);
      final sealedCk = await conveyAsCurrent(alice1, conveyanceKey, ck);

      final valueKey = dataKey('treaty');
      final ciphertext =
          await alice1.data.encrypt(context, valueKey, plaintext);

      final alice2 = authorisedClient();
      expect(alice2.cache.get(owner, namespace, ck.ckKid), isNull,
          reason: 'alice2 must start without the content key');

      final recoveredCk = await alice2.nskey
          .decrypt(context, syncedConveyance(conveyanceKey), sealedCk);
      expect(recoveredCk, ck.toBase64());

      final syncedValueKey = dataKey('treaty')
        ..metadata.appMetadata = valueKey.metadata.appMetadata;
      final recovered =
          await alice2.data.decrypt(context, syncedValueKey, ciphertext);

      expect(recovered, plaintext, reason: 'round-trip must equal plaintext');
    });

    test('the data value cites a ckKid and carries no sealed key inline',
        () async {
      final alice1 = authorisedClient();
      final ck = ContentKey(_randomKeyBytes());
      await conveyAsCurrent(alice1, ckConveyanceKey(ck.ckKid), ck);

      final valueKey = dataKey('treaty');
      await alice1.data.encrypt(context, valueKey, 'the treaty text');

      final appMetadata = valueKey.metadata.appMetadata!;
      expect(appMetadata.providerId, symmetricAesGcmCryptoProviderId);
      expect(appMetadata.additional!['ckKid'], ck.ckKid);
      expect(appMetadata.additional!['iv'], isNotNull);
      expect(appMetadata.additional!.containsKey('sealedKey'), isFalse,
          reason: 'decision (a): the CK is conveyed once, never inline');
      expect(appMetadata.additional!['ns'], namespace,
          reason: 'the record states its own namespace — AtKey.fromString cuts '
              'at the last dot, so a reader can never recover a multi-segment '
              'one from the wire string (decisions.md 19)');
      expect(appMetadata.additional!['ckNs'], namespace,
          reason: 'nothing to walk up to here, so the CK lives at the value\'s '
              'own namespace');
    });

    test('the CK conveyance record is tagged at/nskey with recipientKind nskey',
        () async {
      final alice1 = authorisedClient();
      final ck = ContentKey(_randomKeyBytes());
      final conveyanceKey = ckConveyanceKey(ck.ckKid);
      await alice1.nskey.encrypt(context, conveyanceKey, ck.toBase64());

      final appMetadata = conveyanceKey.metadata.appMetadata!;
      expect(appMetadata.providerId, nskeyCryptoProviderId);
      expect(
          appMetadata.additional!['recipientKind'], NskeyRecipientKind.nskey);
      expect(appMetadata.additional!['ckKid'], ck.ckKid);
      expect(appMetadata.additional!.containsKey('iv'), isFalse,
          reason: 'the pqSeal envelope carries its own kemCt and nonce');
    });

    test('a client lacking the nskey private cannot decapsulate the CK',
        () async {
      final alice1 = authorisedClient();
      final ck = ContentKey(_randomKeyBytes());
      final conveyanceKey = ckConveyanceKey(ck.ckKid);
      final sealedCk =
          await alice1.nskey.encrypt(context, conveyanceKey, ck.toBase64());

      // An @alice client that holds no private half for this namespace.
      final outsider = NskeyProvider(
        keyRing: InMemoryNskeyKeyRing(),
        cache: ContentKeyCache(),
      );

      await expectLater(
        outsider.decrypt(context, syncedConveyance(conveyanceKey), sealedCk),
        throwsA(isA<AtDecryptionException>()),
      );
    });

    test('a wrong namespace key cannot open the conveyance', () async {
      final alice1 = authorisedClient();
      final ck = ContentKey(_randomKeyBytes());
      final conveyanceKey = ckConveyanceKey(ck.ckKid);
      final sealedCk =
          await alice1.nskey.encrypt(context, conveyanceKey, ck.toBase64());

      // A different nskey keypair under the same namespace name, so the info
      // bytes match on both sides.
      final wrongPair = await XWingKeyPair.generate();
      final wrongRing = InMemoryNskeyKeyRing()
        ..seedKeypair(owner, namespace,
            publicKey: wrongPair.publicKeyBytes,
            privateKey: wrongPair.privateKeyBytes);
      final wrongClient =
          NskeyProvider(keyRing: wrongRing, cache: ContentKeyCache());

      // The record names alice's generation, which this ring does not hold, so
      // the refusal lands at the ring rather than at the KEM.
      await expectLater(
        wrongClient.decrypt(context, syncedConveyance(conveyanceKey), sealedCk),
        throwsA(isA<AtDecryptionException>()),
      );
    });

    test('a read hands the key ring the atSign that wrote the record',
        () async {
      final alice1 = authorisedClient();
      final ck = ContentKey(_randomKeyBytes());
      final conveyanceKey = ckConveyanceKey(ck.ckKid);
      final sealedCk =
          await alice1.nskey.encrypt(context, conveyanceKey, ck.toBase64());
      final ring = _WriterRecordingRing();
      final reader = NskeyProvider(keyRing: ring, cache: ContentKeyCache());

      final ownRecord = syncedConveyance(conveyanceKey);
      final sharedByBob = syncedConveyance(conveyanceKey)
        ..sharedBy = '@bob'
        ..sharedWith = owner;
      for (final record in [ownRecord, sharedByBob]) {
        await expectLater(reader.decrypt(context, record, sealedCk),
            throwsA(isA<AtDecryptionException>()));
      }

      expect(ring.writers, [owner, '@bob'],
          reason: 'the ring pulls a generation no own advertisement names '
              'only for a record its own atSign wrote, so it has to be told '
              'who wrote each one');
    });
  });

  group('own keys are sealed to whether or not this client holds the private',
      () {
    test(
        'a served public half alone is sealed to, and a client holding its '
        'private opens it', () async {
      final ring = InMemoryNskeyKeyRing();
      final kid = ring.seedPublicOnly(owner, namespace,
          publicKey: nskeyPair.publicKeyBytes);
      final provider = NskeyProvider(keyRing: ring, cache: ContentKeyCache());
      final ck = ContentKey(_randomKeyBytes());
      final conveyanceKey = ckConveyanceKey(ck.ckKid);

      final sealed =
          await provider.encrypt(context, conveyanceKey, ck.toBase64());

      expect(conveyanceKey.metadata.appMetadata!.additional!['nskeyKid'], kid);
      expect(
          await authorisedClient()
              .nskey
              .decrypt(context, syncedConveyance(conveyanceKey), sealed),
          ck.toBase64(),
          reason: 'sealed to the advertised key, as a share is, so a client '
              'holding its private opens it');
    });

    test('a served public half alone is refused, by name, for a sibling copy',
        () async {
      final ring = InMemoryNskeyKeyRing();
      final kid = ring.seedPublicOnly(owner, namespace,
          publicKey: nskeyPair.publicKeyBytes);
      final provider = NskeyProvider(keyRing: ring, cache: ContentKeyCache());
      final ck = ContentKey(_randomKeyBytes());
      final copy =
          ckSiblingCopyKey(sender: owner, ckKid: ck.ckKid, ckNs: namespace)
            ..metadata.appMetadata = AppMetadata(
                providerId: nskeyCryptoProviderId,
                additional: {'destination': '@bob', 'ns': namespace});

      await expectLater(
          provider.encrypt(context, copy, ck.toBase64()),
          throwsA(isA<NskeyPrivateNotHeldException>()
              .having((e) => e.nskeyKid, 'nskeyKid', kid)
              .having((e) => e.message, 'message',
                  contains('has not yet been conveyed to this enrollment'))
              .having((e) => e, 'type',
                  isNot(isA<NamespaceKeyUnavailableException>()))),
          reason: 'the legacy fallback catches NamespaceKeyUnavailable, so '
              'this refusal must not be one or it would downgrade to RSA');
    });

    test('the same sibling copy with its private held is sealed to', () async {
      // NOTE: positive control — the refusal above is about the missing
      // private and nothing else.
      final alice1 = authorisedClient();
      final ck = ContentKey(_randomKeyBytes());
      final copy =
          ckSiblingCopyKey(sender: owner, ckKid: ck.ckKid, ckNs: namespace)
            ..metadata.appMetadata = AppMetadata(
                providerId: nskeyCryptoProviderId,
                additional: {'destination': '@bob', 'ns': namespace});
      final sealed = await alice1.nskey.encrypt(context, copy, ck.toBase64());
      expect(sealed, isNotEmpty);
    });

    test("a peer's key is sealed to from its public half alone", () async {
      final ring = InMemoryNskeyKeyRing()
        ..seedPublicOnly('@bob', namespace,
            publicKey: nskeyPair.publicKeyBytes);
      final provider = NskeyProvider(keyRing: ring, cache: ContentKeyCache());
      final ck = ContentKey(_randomKeyBytes());
      final share = AtKey()
        ..key = '${ck.ckKid}.__ck'
        ..namespace = namespace
        ..sharedBy = owner
        ..sharedWith = '@bob'
        ..metadata = Metadata();

      expect(await provider.encrypt(context, share, ck.toBase64()), isNotEmpty,
          reason: 'no client holds a peer\'s private, so the rule is for '
              'this atSign\'s own keys only');
    });
  });

  group('each value is encrypted under its own key', () {
    /// alice1 with a current CK, and alice2 already holding that CK.
    Future<(_Client, _Client, ContentKey)> twoClients() async {
      final alice1 = authorisedClient();
      final ck = ContentKey(_randomKeyBytes());
      await conveyAsCurrent(alice1, ckConveyanceKey(ck.ckKid), ck);
      final alice2 = authorisedClient();
      alice2.cache.put(owner, namespace, ck);
      return (alice1, alice2, ck);
    }

    AtKey withAdditional(String name, Map<String, dynamic> additional) =>
        dataKey(name)
          ..metadata.appMetadata = AppMetadata(
              providerId: symmetricAesGcmCryptoProviderId,
              additional: additional);

    test('two values under one content key carry different salts', () async {
      final (alice1, _, _) = await twoClients();
      final first = dataKey('a');
      final second = dataKey('b');
      await alice1.data.encrypt(context, first, 'same text');
      await alice1.data.encrypt(context, second, 'same text');

      String saltOf(AtKey k) =>
          k.metadata.appMetadata!.additional!['salt'] as String;
      expect(base64Decode(saltOf(first)),
          hasLength(SymmetricAesGcmProvider.saltLength));
      expect(saltOf(first), isNot(saltOf(second)),
          reason: 'one salt per value is what gives each value its own key');
    });

    test('a value with no salt, encrypted under the content key itself, reads',
        () async {
      final (_, alice2, ck) = await twoClients();
      final iv = InitialisationVector.random(12);
      final ciphertext = await AesGcm256EncryptionAlgo(AESKey(ck.toBase64()))
          .encrypt(
              Uint8List.fromList(utf8.encode('written by an earlier client')),
              iv: iv,
              aad:
                  utf8.encode('at/symmetric/AES/GCM:@alice::older.$namespace'));

      expect(
          await alice2.data.decrypt(
              context,
              withAdditional('older', {
                'ckKid': ck.ckKid,
                'iv': base64Encode(iv.ivBytes),
                'ns': namespace,
                'ckNs': namespace,
              }),
              base64Encode(ciphertext)),
          'written by an earlier client');
    });

    test('a value whose salt was altered does not decrypt', () async {
      final (alice1, alice2, _) = await twoClients();
      final written = dataKey('v');
      final ciphertext = await alice1.data.encrypt(context, written, 'text');
      final additional =
          Map<String, dynamic>.from(written.metadata.appMetadata!.additional!);

      // NOTE: positive control — unaltered, the same value decrypts.
      expect(
          await alice2.data
              .decrypt(context, withAdditional('v', additional), ciphertext),
          'text');

      final salt = base64Decode(additional['salt'] as String);
      salt[0] ^= 1;
      await expectLater(
          alice2.data.decrypt(
              context,
              withAdditional('v', {...additional, 'salt': base64Encode(salt)}),
              ciphertext),
          throwsA(isA<AtDecryptionException>()),
          reason: 'the salt chooses the key, so changing it must not decrypt');
    });

    test('a salt that is not base64 is refused as a decryption failure',
        () async {
      final (alice1, alice2, _) = await twoClients();
      final written = dataKey('v');
      final ciphertext = await alice1.data.encrypt(context, written, 'text');
      final additional =
          Map<String, dynamic>.from(written.metadata.appMetadata!.additional!);

      await expectLater(
          alice2.data.decrypt(
              context,
              withAdditional('v', {...additional, 'salt': '!!not base64!!'}),
              ciphertext),
          throwsA(isA<AtDecryptionException>()
              .having((e) => e.message, 'message', contains('not base64'))));
    });

    test('a salt of the wrong length is refused by name', () async {
      final (alice1, alice2, _) = await twoClients();
      final written = dataKey('v');
      final ciphertext = await alice1.data.encrypt(context, written, 'text');
      final additional =
          Map<String, dynamic>.from(written.metadata.appMetadata!.additional!);

      await expectLater(
          alice2.data.decrypt(
              context,
              withAdditional('v', {
                ...additional,
                'salt': base64Encode(List<int>.filled(16, 1)),
              }),
              ciphertext),
          throwsA(isA<AtDecryptionException>()
              .having((e) => e.message, 'message', contains('16-byte salt'))));
    });
  });

  group('CK resolution & ordering', () {
    test(
        'a data value arriving before its conveyance defers rather than '
        'failing silently', () async {
      final alice1 = authorisedClient();
      final ck = ContentKey(_randomKeyBytes());
      await conveyAsCurrent(alice1, ckConveyanceKey(ck.ckKid), ck);
      final valueKey = dataKey('treaty');
      final ciphertext =
          await alice1.data.encrypt(context, valueKey, 'the treaty text');

      // alice2 has the namespace key but the __ck record has not synced yet.
      final alice2 = authorisedClient();
      final syncedValueKey = dataKey('treaty')
        ..metadata.appMetadata = valueKey.metadata.appMetadata;

      await expectLater(
        alice2.data.decrypt(context, syncedValueKey, ciphertext),
        throwsA(isA<ContentKeyUnavailableException>()
            .having((e) => e.ckKid, 'ckKid', ck.ckKid)),
        reason: 'a cache miss is the deferred state, not a wrong plaintext — '
            'and it is typed, so a caller can tell retry-later from give-up',
      );

      final reseal = await _seal(alice1, ck);
      await alice2.nskey
          .decrypt(context, syncedConveyance(reseal.key), reseal.sealed);
      expect(await alice2.data.decrypt(context, syncedValueKey, ciphertext),
          'the treaty text');
    });

    test('a conveyance already in local storage is opened on demand', () async {
      final alice1 = authorisedClient();
      final ck = ContentKey(_randomKeyBytes());
      final conveyanceKey = ckConveyanceKey(ck.ckKid);
      final sealedCk = await conveyAsCurrent(alice1, conveyanceKey, ck);
      final valueKey = dataKey('treaty');
      final ciphertext =
          await alice1.data.encrypt(context, valueKey, 'the treaty text');

      // alice2 has the __ck record locally but has never opened it, so its
      // cache is cold.
      final alice2 = authorisedClient();
      final mockAtClient = MockAtClient();
      when(() => mockAtClient.getCurrentAtSign()).thenReturn(owner);
      when(() => mockAtClient.get(any())).thenAnswer((invocation) async {
        final requested = invocation.positionalArguments.first as AtKey;
        expect(requested.key, '${ck.ckKid}.__ck');
        expect(requested.namespace, namespace);
        expect(requested.sharedBy, owner);
        // Reading a record brings its stored appMetadata with it.
        requested.metadata.appMetadata = conveyanceKey.metadata.appMetadata;
        await alice2.nskey.decrypt(context, requested, sealedCk);
        return AtValue();
      });
      final localContext = CryptoContext(atClient: mockAtClient);

      final syncedValueKey = dataKey('treaty')
        ..metadata.appMetadata = valueKey.metadata.appMetadata;
      expect(
          await alice2.data.decrypt(localContext, syncedValueKey, ciphertext),
          'the treaty text');
    });

    /// "Has not synced yet" and "is there but will not open" are different
    /// answers — the first says retry, the second give up — so folding a
    /// corrupt envelope into the first hides the only integrity alarm.
    test('a conveyance that will not open is an integrity failure, not a wait',
        () async {
      final alice1 = authorisedClient();
      final ck = ContentKey(_randomKeyBytes());
      final conveyanceKey = ckConveyanceKey(ck.ckKid);
      final sealedCk = await conveyAsCurrent(alice1, conveyanceKey, ck);
      final valueKey = dataKey('treaty');
      final ciphertext =
          await alice1.data.encrypt(context, valueKey, 'the treaty text');

      // The record is present, but a byte of its envelope was flipped.
      final tampered = base64Decode(sealedCk);
      tampered[tampered.length - 1] ^= 0x01;
      final corruptCk = base64Encode(tampered);

      final alice2 = authorisedClient();
      final mockAtClient = MockAtClient();
      when(() => mockAtClient.getCurrentAtSign()).thenReturn(owner);
      when(() => mockAtClient.get(any())).thenAnswer((invocation) async {
        final requested = invocation.positionalArguments.first as AtKey;
        requested.metadata.appMetadata = conveyanceKey.metadata.appMetadata;
        await alice2.nskey.decrypt(context, requested, corruptCk);
        return AtValue();
      });
      final localContext = CryptoContext(atClient: mockAtClient);

      final syncedValueKey = dataKey('treaty')
        ..metadata.appMetadata = valueKey.metadata.appMetadata;

      await expectLater(
        alice2.data.decrypt(localContext, syncedValueKey, ciphertext),
        throwsA(isA<AtDecryptionException>().having(
            (e) => e,
            'not a wait-and-retry',
            isNot(isA<ContentKeyUnavailableException>()))),
        reason: 'a failed AEAD on the conveyance must not be reported as a '
            'conveyance that has not arrived',
      );
    });

    test('an older conveyance opened later does not become the write key',
        () async {
      final alice1 = authorisedClient();
      final oldCk = ContentKey(_randomKeyBytes());
      final newCk = ContentKey(_randomKeyBytes());

      await conveyAsCurrent(alice1, ckConveyanceKey(oldCk.ckKid), oldCk);
      final resealOld = await _seal(alice1, oldCk);
      await conveyAsCurrent(alice1, ckConveyanceKey(newCk.ckKid), newCk);
      expect(alice1.cache.current(owner, namespace)!.ckKid, newCk.ckKid);

      // Sync has no order, so the older conveyance can arrive afterwards.
      await alice1.nskey
          .decrypt(context, syncedConveyance(resealOld.key), resealOld.sealed);

      expect(alice1.cache.current(owner, namespace)!.ckKid, newCk.ckKid,
          reason: 'an arriving conveyance is cached, never made current — '
              'otherwise new writes silently roll back onto a superseded CK');
      expect(alice1.cache.get(owner, namespace, oldCk.ckKid), isNotNull,
          reason: 'the old CK still resolves for data written under it');
    });

    test(
        'the CK cache is keyed by (owner, namespace, ckKid), never ckKid alone',
        () {
      final cache = ContentKeyCache();
      final ck = ContentKey(_randomKeyBytes());
      cache.put(owner, namespace, ck);

      expect(cache.get(owner, namespace, ck.ckKid), isNotNull);
      expect(cache.get(owner, 'app_2.my_apps', ck.ckKid), isNull,
          reason: 'kids are unique within a namespace, not across them');
      expect(cache.get('@bob', namespace, ck.ckKid), isNull,
          reason: 'identity is (owner, id), never id alone');
    });

    test('two different CKs claiming one kid is refused, not silently merged',
        () {
      final cache = ContentKeyCache();
      final ck = ContentKey(_randomKeyBytes());
      cache.put(owner, namespace, ck);

      // Re-delivery of the same CK is ordinary and must stay idempotent.
      cache.put(owner, namespace, ContentKey(Uint8List.fromList(ck.bytes)));
      expect(cache.get(owner, namespace, ck.ckKid), isNotNull);

      // A genuine kid collision would make the displaced CK's data
      // undecryptable, so it fails loudly instead.
      expect(() => cache.put(owner, namespace, _CollidingKey(ck.ckKid)),
          throwsA(isA<StateError>()));
    });

    test('evicting a rotated CK makes its data undecryptable, by design', () {
      final cache = ContentKeyCache();
      final ck = ContentKey(_randomKeyBytes());
      cache.putAsCurrent(owner, namespace, ck, 'gen-a');
      expect(cache.current(owner, namespace), isNotNull);

      cache.evict(owner, namespace, ck.ckKid);

      expect(cache.get(owner, namespace, ck.ckKid), isNull);
      expect(cache.current(owner, namespace), isNull);
    });
  });

  group('envelope and payload handling', () {
    test('the same nskey cannot open a conveyance sealed for another namespace',
        () async {
      // One keypair, two namespaces — isolating the HPKE info binding from the
      // KEM.
      final ring = InMemoryNskeyKeyRing()
        ..seedKeypair(owner, namespace,
            publicKey: nskeyPair.publicKeyBytes,
            privateKey: nskeyPair.privateKeyBytes)
        ..seedKeypair(owner, 'app_2.my_apps',
            publicKey: nskeyPair.publicKeyBytes,
            privateKey: nskeyPair.privateKeyBytes);
      final provider = NskeyProvider(keyRing: ring, cache: ContentKeyCache());

      final ck = ContentKey(_randomKeyBytes());
      final sealedForApp1 = await provider.encrypt(
          context, ckConveyanceKey(ck.ckKid), ck.toBase64());

      final asApp2 = AtKey()
        ..key = '${ck.ckKid}.__ck'
        ..namespace = 'app_2.my_apps'
        ..sharedBy = owner
        ..metadata = Metadata();

      await expectLater(
        provider.decrypt(context, asApp2, sealedForApp1),
        throwsA(isA<AtDecryptionException>()),
        reason: 'info binds the key schedule to (owner, namespace), so the '
            'same private cannot reinterpret the envelope as another namespace',
      );
    });

    test('a malformed envelope surfaces as AtDecryptionException', () async {
      final alice = authorisedClient();
      for (final bad in [
        'not base64 at all!',
        base64Encode([1, 2, 3])
      ]) {
        await expectLater(
          alice.nskey
              .decrypt(context, ckConveyanceKey('deadbeefdeadbeef'), bad),
          throwsA(isA<AtDecryptionException>()),
          reason: 'the provider contract holds whatever the envelope is',
        );
      }
    });

    // Catalogue: features/at_client/content_key_length_refused.feature
    test(
        'A content key record whose key is not 32 bytes is refused as a '
        'decryption failure', () async {
      const sharer = '@bob';
      final suite =
          SecretSharingAlgos.suiteForKeyAlgo(SecretSharingAlgos.xWing)!;

      /// A client holding the namespace key, and a record from [sharer] whose
      /// envelope is sealed correctly to it and carries [length] bytes.
      Future<({Future<String> Function() open, _RecordingCache cache})>
          received(int length) async {
        final cache = _RecordingCache();
        final ring = InMemoryNskeyKeyRing();
        final kid = ring.seedKeypair(owner, namespace,
            publicKey: nskeyPair.publicKeyBytes,
            privateKey: nskeyPair.privateKeyBytes);
        final envelope = await pqSealToBase64(
          SecretSharingAlgos.kemFor(SecretSharingAlgos.xWing)!,
          nskeyPair.publicKeyBytes,
          Uint8List(length),
          info: Uint8List.fromList(utf8.encode('at/nskey:$sharer:$namespace')),
          version: SecretSharingAlgos.sealVersionFor(suite)!,
        );
        final record = ckConveyanceKey('deadbeefdeadbeef')
          ..sharedBy = sharer
          ..sharedWith = owner;
        record.metadata.appMetadata = AppMetadata(
          providerId: nskeyCryptoProviderId,
          additional: {'nskeyKid': kid, 'ns': namespace},
        );
        final reader = NskeyProvider(keyRing: ring, cache: cache);
        return (
          open: () => reader.decrypt(context, record, envelope),
          cache: cache,
        );
      }

      // NOTE: positive control. At 32 bytes the same record opens and is
      // cached, so only the length is wrong below.
      final control = await received(32);
      expect(await control.open(), base64Encode(Uint8List(32)));
      expect(control.cache.cached, hasLength(1));

      for (final length in [16, 33]) {
        final refused = await received(length);
        await expectLater(
          refused.open(),
          throwsA(isA<AtDecryptionException>()
              .having((e) => e.message, 'message', contains('$length bytes'))),
        );
        expect(refused.cache.cached, isEmpty);
      }
    });

    /// A content key covers every record in its `(owner, namespace)` scope, so
    /// without the record address bound as AAD a valid ciphertext could be
    /// moved between records in that scope and still authenticate.
    test('a ciphertext cannot be relocated to another record in the same scope',
        () async {
      final alice = authorisedClient();
      final ck = ContentKey(_randomKeyBytes());
      await conveyAsCurrent(alice, ckConveyanceKey(ck.ckKid), ck);

      final yes = dataKey('answer-a');
      final ciphertext = await alice.data.encrypt(context, yes, 'yes');

      // Same CK, same namespace, same owner — only the key name differs.
      final relocated = dataKey('answer-b')
        ..metadata.appMetadata = yes.metadata.appMetadata;

      await expectLater(
        alice.data.decrypt(context, relocated, ciphertext),
        throwsA(isA<AtDecryptionException>()),
        reason: 'the record address is authenticated, so a value lifted into '
            'another record must not open',
      );

      // The control: in its own record it still opens, so the rejection above
      // is the binding and not a broken round-trip.
      expect(await alice.data.decrypt(context, yes, ciphertext), 'yes');
    });

    test('a value shared with one recipient cannot be re-read as another\'s',
        () async {
      final alice = authorisedClient();
      final ck = ContentKey(_randomKeyBytes());
      await conveyAsCurrent(alice, ckConveyanceKey(ck.ckKid), ck);

      final toSelf = dataKey('treaty');
      final ciphertext = await alice.data.encrypt(context, toSelf, 'the text');

      final readdressed = dataKey('treaty')
        ..sharedWith = '@bob'
        ..metadata.appMetadata = toSelf.metadata.appMetadata;

      await expectLater(
        alice.data.decrypt(context, readdressed, ciphertext),
        throwsA(isA<AtException>()),
        reason: 'sharedWith is part of the record address and is bound too',
      );
    });

    test('a binary value round-trips byte-exact', () async {
      final alice1 = authorisedClient();
      final ck = ContentKey(_randomKeyBytes());
      await conveyAsCurrent(alice1, ckConveyanceKey(ck.ckKid), ck);

      // Every byte value, plus a length that does not fall on a 15-bit boundary.
      final bytes = Uint8List.fromList(
          [for (var i = 0; i < 256; i++) i, 0x00, 0xff, 0x7f]);
      final asString = Base2e15.encode(bytes);

      final valueKey = dataKey('blob')..metadata.isBinary = true;
      final ciphertext = await alice1.data.encrypt(context, valueKey, asString);

      final alice2 = authorisedClient();
      final reseal = await _seal(alice1, ck);
      await alice2.nskey
          .decrypt(context, syncedConveyance(reseal.key), reseal.sealed);
      final synced = dataKey('blob')
        ..metadata.isBinary = true
        ..metadata.appMetadata = valueKey.metadata.appMetadata;

      final recovered = await alice2.data.decrypt(context, synced, ciphertext);
      expect(Base2e15.decode(recovered), bytes,
          reason: 'binary must survive the round-trip byte for byte');
      expect(recovered, asString);
    });
  });

  group('Given a value whose salt is malformed', () {
    test(
        'when it is read, then it fails with AtDecryptionException before its '
        'content key is looked up', () async {
      final alice1 = authorisedClient();
      final ck = ContentKey(_randomKeyBytes());
      await conveyAsCurrent(alice1, ckConveyanceKey(ck.ckKid), ck);
      final written = dataKey('v');
      final ciphertext = await alice1.data.encrypt(context, written, 'text');
      final additional =
          Map<String, dynamic>.from(written.metadata.appMetadata!.additional!);

      final cache = _CountingCache();
      final reader = SymmetricAesGcmProvider(cache: cache);
      final mockAtClient = MockAtClient();
      when(() => mockAtClient.getCurrentAtSign()).thenReturn(owner);
      when(() => mockAtClient.get(any(),
              getRequestOptions: any(named: 'getRequestOptions')))
          .thenThrow(AtKeyNotFoundException('not here'));
      final readerContext = CryptoContext(atClient: mockAtClient);

      for (final (salt, refusal) in [
        (42, 'not a string'),
        ('!!not base64!!', 'not base64'),
        (base64Encode(List<int>.filled(16, 1)), '16-byte salt'),
      ]) {
        await expectLater(
            reader.decrypt(
                readerContext,
                dataKey('v')
                  ..metadata.appMetadata = AppMetadata(
                      providerId: symmetricAesGcmCryptoProviderId,
                      additional: {...additional, 'salt': salt}),
                ciphertext),
            throwsA(isA<AtDecryptionException>()
                .having((e) => e.message, 'message', contains(refusal))),
            reason: 'the salt is refused for what it is: $salt');
      }
      expect(cache.lookups, 0,
          reason: 'a salt that cannot key the value is refused before the CK '
              'is looked up');
      verifyNever(() => mockAtClient.get(any(),
          getRequestOptions: any(named: 'getRequestOptions')));

      // NOTE: positive control — with its own salt the same value does reach
      // the lookups, so the zeros above are not counters that never count.
      await expectLater(
          reader.decrypt(
              readerContext,
              dataKey('v')
                ..metadata.appMetadata = AppMetadata(
                    providerId: symmetricAesGcmCryptoProviderId,
                    additional: additional),
              ciphertext),
          throwsA(isA<ContentKeyUnavailableException>()));
      expect(cache.lookups, greaterThan(0));
      final reads = verify(() => mockAtClient.get(captureAny(),
          getRequestOptions: captureAny(named: 'getRequestOptions'))).captured;
      final ckKid = additional['ckKid'];
      expect([
        for (var i = 0; i < reads.length; i += 2)
          '${reads[i]}'
              '${(reads[i + 1] as GetRequestOptions?)?.useRemoteAtServer == true ? ' (remote)' : ''}'
      ], [
        '$ckKid.__ck.$namespace$owner',
        '$owner:$ckKid.__ck.$namespace$owner',
        '$ckKid.__ck.$namespace$owner (remote)',
        '$owner:$ckKid.__ck.$namespace$owner (remote)',
      ],
          reason: 'the one name and the name at_client 4.0 to 4.2 used, each '
              'locally, then each remotely');
    });
  });

  group(
      'Given a KEM that fails with a StateError, as the OpenSSL backend does '
      'on a malformed key or ciphertext', () {
    /// A reader holding @alice's nskey for [namespace], opening with [kem].
    NskeyProvider readerWith(AtKemAlgorithm kem) {
      final ring = InMemoryNskeyKeyRing()
        ..seedKeypair(owner, namespace,
            publicKey: nskeyPair.publicKeyBytes,
            privateKey: nskeyPair.privateKeyBytes);
      return NskeyProvider(keyRing: ring, cache: ContentKeyCache(), kem: kem);
    }

    test(
        'when a content-key conveyance is opened, then the read fails with '
        'AtDecryptionException', () async {
      final ck = ContentKey(_randomKeyBytes());
      final conveyanceKey = ckConveyanceKey(ck.ckKid);
      final sealedCk = await authorisedClient()
          .nskey
          .encrypt(context, conveyanceKey, ck.toBase64());

      await expectLater(
          readerWith(_StateErrorKem())
              .decrypt(context, syncedConveyance(conveyanceKey), sealedCk),
          throwsA(isA<AtDecryptionException>().having(
              (e) => e.message, 'message', contains('EVP_PKEY_derive failed'))),
          reason: 'a KEM failure is a decryption failure whichever backend '
              'raised it, and the message names the KEM as its cause');
    });

    test(
        'when a content key is sealed to it, then sealing fails with '
        'PqSealException', () async {
      final ck = ContentKey(_randomKeyBytes());

      await expectLater(
          readerWith(_StateErrorKem())
              .encrypt(context, ckConveyanceKey(ck.ckKid), ck.toBase64()),
          throwsA(isA<PqSealException>().having((e) => e.message, 'message',
              contains('EVP_PKEY_fromdata failed'))),
          reason: 'pqSealToBase64 promises every failure as PqSealException');
    });

    final libCrypto = tryLoadLibCrypto();
    final opensslXWing =
        libCrypto != null && libCryptoSupportsMlKem768(libCrypto);

    test(
        'when a conveyance whose X-Wing ciphertext carries a low-order X25519 '
        'half is opened, then the read fails with AtDecryptionException, as it '
        'does in pure Dart', () async {
      final ck = ContentKey(_randomKeyBytes());
      final conveyanceKey = ckConveyanceKey(ck.ckKid);
      final sealedCk = await authorisedClient()
          .nskey
          .encrypt(context, conveyanceKey, ck.toBase64());
      final openssl = readerWith(XWingFfiAlgo.fromLib(libCrypto!));

      // NOTE: positive control — untouched, the envelope opens under OpenSSL,
      // so the refusal below is about the X25519 half and nothing else.
      expect(
          await openssl.decrypt(
              context, syncedConveyance(conveyanceKey), sealedCk),
          ck.toBase64());

      // NOTE: the envelope is ver(1) || ctLen(2) || kemCt || body, the X25519
      // half is kemCt's last 32 bytes, and all zeros is a low-order point.
      final envelope = base64Decode(sealedCk);
      final kemCtEnd = 3 + ((envelope[1] << 8) | envelope[2]);
      envelope.fillRange(kemCtEnd - 32, kemCtEnd, 0);
      final lowOrder = base64Encode(envelope);

      await expectLater(
          readerWith(XWingPureDartAlgo.instance)
              .decrypt(context, syncedConveyance(conveyanceKey), lowOrder),
          throwsA(isA<AtDecryptionException>()),
          reason: 'the reference: pure Dart refuses it as an AEAD failure');
      await expectLater(
          openssl.decrypt(context, syncedConveyance(conveyanceKey), lowOrder),
          throwsA(isA<AtDecryptionException>()),
          reason: 'OpenSSL must refuse it as pure Dart does');
    },
        skip: opensslXWing
            ? false
            : 'the loaded libcrypto does not do X-Wing, so there is no OpenSSL '
                'backend to compare with pure Dart');
  });
}

/// A [ContentKeyCache] that counts how often a content key is looked up.
class _CountingCache extends ContentKeyCache {
  int lookups = 0;

  @override
  ContentKey? get(String owner, String namespace, String ckKid) {
    lookups++;
    return super.get(owner, namespace, ckKid);
  }
}

class _RecordingCache extends ContentKeyCache {
  final cached = <ContentKey>[];

  @override
  void put(String owner, String namespace, ContentKey ck) {
    cached.add(ck);
    super.put(owner, namespace, ck);
  }
}

/// A KEM that fails as the OpenSSL backend does on a malformed key or
/// ciphertext: with a raw [StateError].
class _StateErrorKem extends Fake implements AtKemAlgorithm {
  @override
  Future<({Uint8List ciphertext, Uint8List sharedSecret})> encapsulate(
          Uint8List publicKey) async =>
      throw StateError('EVP_PKEY_fromdata failed');

  @override
  Future<Uint8List> decapsulate(
          Uint8List secretKey, Uint8List ciphertext) async =>
      throw StateError('EVP_PKEY_derive failed');
}

/// A [ContentKey] forced to claim a kid it did not derive, so the cache's
/// collision guard can be exercised — a real 64-bit collision is unreachable.
class _CollidingKey implements ContentKey {
  @override
  final String ckKid;

  @override
  final Uint8List bytes = _randomKeyBytes();

  _CollidingKey(this.ckKid);

  @override
  String toBase64() => base64Encode(bytes);
}

/// Re-seal [ck] so a second client can consume its own copy of the conveyance,
/// returning the envelope together with the record the writer stamped.
Future<({String sealed, AtKey key})> _seal(
  ({
    NskeyProvider nskey,
    SymmetricAesGcmProvider data,
    ContentKeyCache cache,
    String nskeyKid,
  }) client,
  ContentKey ck,
) async {
  final key = AtKey()
    ..key = '${ck.ckKid}.__ck'
    ..namespace = 'app_1.my_apps'
    ..sharedBy = '@alice'
    ..metadata = Metadata();
  final mockAtClient = MockAtClient();
  when(() => mockAtClient.getCurrentAtSign()).thenReturn('@alice');
  final sealed = await client.nskey
      .encrypt(CryptoContext(atClient: mockAtClient), key, ck.toBase64());
  return (sealed: sealed, key: key);
}

Uint8List _randomKeyBytes() =>
    Uint8List.fromList(base64Decode(AESKey.generate(32).key));

/// A ring holding nothing, which records the writer each lookup names.
class _WriterRecordingRing extends InMemoryNskeyKeyRing {
  final writers = <String?>[];

  @override
  Future<NskeyDecapsulationKey?> privateHalf(
      String owner, String namespace, String nskeyKid,
      {String? writtenBy}) async {
    writers.add(writtenBy);
    return null;
  }
}
