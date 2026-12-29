import 'dart:convert';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/src/crypto/legacy/legacy_encryption.dart';
import 'package:at_client/src/transformer/response_transformer/get_response_transformer.dart';
import 'package:at_commons/at_builders.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';

const _alice = '@alice';
const _bob = '@bob';
const _ns = 'todos';

typedef _Record = ({AtKey key, String value});

/// A value another atSign shared with this client opens when the key read
/// names only its sharer, as it does when the key names the reader.
///
/// Catalogue: features/at_client/pq_received_without_sharedwith.feature
void main() {
  late XWingKeyPair aliceNskey;
  late XWingKeyPair bobNskey;

  setUpAll(() async {
    aliceNskey = await XWingKeyPair.generate();
    bobNskey = await XWingKeyPair.generate();
    registerFallbackValue(AtKey());
    registerFallbackValue(PutRequestOptions());
    registerFallbackValue(GetRequestOptions());
  });

  /// A client of [atSign] at pqActive whose post-quantum providers use
  /// [ring], and whose puts are sealed as the put pipeline seals them and
  /// kept in [written] by name.
  MockAtClient writer(
      String atSign, NskeyKeyRing ring, Map<String, _Record> written) {
    final client = MockAtClient(posture: PqPosture.pqActive);
    final config = CryptoConfig.nskey(keyRing: ring);
    client.getPreferences().crypto = config;
    when(() => client.getCurrentAtSign()).thenReturn(atSign);
    when(() => client.put(any(), any(),
            putRequestOptions: any(named: 'putRequestOptions')))
        .thenAnswer((inv) async {
      final key = inv.positionalArguments[0] as AtKey;
      final value = inv.positionalArguments[1] as String;
      final options =
          inv.namedArguments[#putRequestOptions] as PutRequestOptions?;
      written[key.toString()] = (
        key: key,
        value: options?.alreadyEncrypted == true
            ? value
            : await config
                .lookup(nskeyCryptoProviderId)!
                .encrypt(CryptoContext(atClient: client), key, value),
      );
      return true;
    });
    return client;
  }

  /// [key] sealed by [client] on the write path, returning its ciphertext.
  Future<String> seal(AtClient client, AtKey key, String plaintext) async {
    final runtime = CryptoRuntime(client);
    await runtime.prepareWrite(key);
    return runtime.encryptForPut(key, plaintext);
  }

  /// Alice's client at pqActive, holding her own namespace key and no content
  /// key, whose atServer holds [server] and serves a cached copy by its
  /// original's name. Records the name of every read in [reads].
  ({AtClient client, ContentKeyCache cache}) reader(
      Map<String, _Record> server, List<String> reads) {
    final ring = InMemoryNskeyKeyRing()
      ..seedKeypair(_alice, _ns,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
    final config = CryptoConfig.nskey(keyRing: ring);
    final client = MockAtClient(posture: PqPosture.pqActive);
    client.getPreferences().crypto = config;
    when(() => client.getCurrentAtSign()).thenReturn(_alice);
    when(() => client.get(any(),
            getRequestOptions: any(named: 'getRequestOptions')))
        .thenAnswer((inv) async {
      final asked = (inv.positionalArguments[0] as AtKey).toString();
      reads.add(asked);
      final stored = server[asked.replaceFirst('cached:', '')];
      if (stored == null) throw AtKeyNotFoundException(asked);
      return AtValue()
        ..value = await CryptoRuntime(client)
            .decryptForGet(asRead(stored.key), stored.value);
    });
    return (client: client, cache: config.ckManager!.cache);
  }

  /// What bob's atServer and alice's hold after bob shares
  /// `@alice:x.todos@bob`, sealed post-quantum: the value's appMetadata, its
  /// ciphertext, and the records whose names start `@alice:`.
  Future<({AppMetadata stamped, String ciphertext, Map<String, _Record> held})>
      bobShares(String plaintext) async {
    final ring = InMemoryNskeyKeyRing()
      ..seedKeypair(_bob, _ns,
          publicKey: bobNskey.publicKeyBytes,
          privateKey: bobNskey.privateKeyBytes)
      ..seedPublicOnly(_alice, _ns, publicKey: aliceNskey.publicKeyBytes);
    final written = <String, _Record>{};
    final bob = writer(_bob, ring, written);
    final key = AtKey()
      ..key = 'x'
      ..namespace = _ns
      ..sharedBy = _bob
      ..sharedWith = _alice;
    final ciphertext = await seal(bob, key, plaintext);
    return (
      stamped: key.metadata.appMetadata!,
      ciphertext: ciphertext,
      held: {
        for (final e in written.entries)
          if (e.key.startsWith('$_alice:')) e.key: e.value
      },
    );
  }

  /// `x.todos@bob` as alice's application names it: the sharer and no
  /// recipient, carrying the metadata the atServer served.
  AtKey sharerOnly(AppMetadata stamped) => AtKey()
    ..key = 'x'
    ..namespace = _ns
    ..sharedBy = _bob
    ..metadata = (Metadata()
      ..appMetadata = stamped
      ..isEncrypted = true);

  test('A shared value read without naming the reader opens', () async {
    final share = await bobShares('buy milk');
    final reads = <String>[];
    final alice = reader(share.held, reads);
    final ckKid = share.stamped.additional!['ckKid'] as String;
    expect(alice.cache.get(_alice, _ns, ckKid), isNull,
        reason: 'A shared value read without naming the reader opens: the '
            'reader starts without the content key, or no conveyance is read');

    final opened = await CryptoRuntime(alice.client)
        .decryptForGet(sharerOnly(share.stamped), share.ciphertext);

    expect(opened, 'buy milk',
        reason: 'A shared value read without naming the reader opens');
    expect(reads.first, 'cached:$_alice:$ckKid.__ck.$_ns$_bob',
        reason: 'A shared value read without naming the reader opens: the '
            'content key is read from the copy conveyed to alice');
    expect(alice.cache.get(_alice, _ns, ckKid), isNotNull,
        reason: "A shared value read without naming the reader opens: the "
            "content key is held in alice's scope");
  });

  test(
      'A shared value read without naming the reader opens on the get path, '
      'whichever record the atServer serves it from', () async {
    final share = await bobShares('buy milk');
    for (final served in [
      '$_alice:x.$_ns$_bob',
      'cached:$_alice:x.$_ns$_bob',
    ]) {
      final alice = reader(share.held, []);
      final passed = AtKey()
        ..key = 'x'
        ..namespace = _ns
        ..sharedBy = _bob;
      final response = 'data:${jsonEncode({
            'key': served,
            'data': share.ciphertext,
            'metaData': {
              'isEncrypted': true,
              'appMetadata': Metadata.encodeAppMetadata(share.stamped),
            },
          })}';

      final read =
          await GetResponseTransformer(alice.client, keepKeyLookupsLocal: false)
              .transform(Tuple<AtKey, String>()
                ..one = passed
                ..two = response);

      expect(read.value, 'buy milk',
          reason: 'A shared value read without naming the reader opens, '
              'served as $served');
      expect(passed.metadata.isCached, served.startsWith('cached:'),
          reason: 'A shared value read without naming the reader opens: the '
              'get response transformer marks the caller\'s key cached when '
              'the atServer served a cached copy, served as $served');
    }
  });

  test('A shared value read naming the reader opens as before', () async {
    final share = await bobShares('buy milk');
    final alice = reader(share.held, []);

    final opened = await CryptoRuntime(alice.client).decryptForGet(
        sharerOnly(share.stamped)..sharedWith = _alice, share.ciphertext);

    expect(opened, 'buy milk',
        reason: 'A shared value read naming the reader opens as before');
  });

  test('The key the application passed is not changed', () async {
    final share = await bobShares('buy milk');
    final alice = reader(share.held, []);
    final passed = sharerOnly(share.stamped);

    expect(
        await CryptoRuntime(alice.client)
            .decryptForGet(passed, share.ciphertext),
        'buy milk',
        reason: 'The key the application passed is not changed: the read '
            'must open, or nothing was asked of the key');
    expect(passed.sharedWith, isNull,
        reason: 'The key the application passed is not changed');
    expect(passed.toString(), 'x.todos$_bob',
        reason: 'The key the application passed is not changed');
  });

  test('An own value read without a recipient is read as before', () async {
    final ring = InMemoryNskeyKeyRing()
      ..seedKeypair(_alice, _ns,
          publicKey: aliceNskey.publicKeyBytes,
          privateKey: aliceNskey.privateKeyBytes);
    final written = <String, _Record>{};
    final own = AtKey()
      ..key = 'x'
      ..namespace = _ns
      ..sharedBy = _alice;
    final ciphertext =
        await seal(writer(_alice, ring, written), own, 'my list');
    final alice = reader(written, []);

    final read = AtKey()
      ..key = 'x'
      ..namespace = _ns
      ..sharedBy = _alice
      ..metadata = (Metadata()
        ..appMetadata = own.metadata.appMetadata
        ..isEncrypted = true);

    expect(await CryptoRuntime(alice.client).decryptForGet(read, ciphertext),
        'my list',
        reason: 'An own value read without a recipient is read as before');
  });

  test('A legacy value read without naming the reader opens as before',
      () async {
    final aliceRsa = RsaKeyPair.generate();
    final bobRsa = RsaKeyPair.generate();

    final bob = MockAtClient();
    final bobLocal = MockLocalSecondary();
    final bobRemote = MockRemoteSecondary();
    when(() => bob.getCurrentAtSign()).thenReturn(_bob);
    when(() => bob.getLocalSecondary()).thenReturn(bobLocal);
    when(() => bob.getRemoteSecondary()).thenReturn(bobRemote);
    when(() => bobLocal.getEncryptionPublicKey(_bob))
        .thenAnswer((_) async => bobRsa.atPublicKey.publicKey);
    when(() => bobLocal.executeVerb(any(),
        cameFromServer: any(named: 'cameFromServer'))).thenAnswer((inv) async {
      if (inv.positionalArguments.first is UpdateVerbBuilder) return 'data:1';
      throw KeyNotFoundException('${inv.positionalArguments.first}');
    });
    when(() => bobRemote.executeVerb(any())).thenAnswer((inv) async {
      final builder = inv.positionalArguments.first;
      if (builder is UpdateVerbBuilder) return 'data:1';
      if (builder is PLookupVerbBuilder &&
          builder.atKey.toString() == 'publickey$_alice') {
        return 'data:${aliceRsa.atPublicKey.publicKey}';
      }
      throw KeyNotFoundException('$builder');
    });
    final shared = AtKey()
      ..key = 'y'
      ..namespace = _ns
      ..sharedBy = _bob
      ..sharedWith = _alice;
    final ciphertext =
        await SharedKeyEncryption(bob).encrypt(shared, 'water plants');

    final alice = MockAtClient(posture: PqPosture.pqActive);
    final aliceLocal = MockLocalSecondary();
    when(() => alice.getCurrentAtSign()).thenReturn(_alice);
    when(() => alice.getLocalSecondary()).thenReturn(aliceLocal);
    when(() => aliceLocal.getEncryptionPublicKey(_alice))
        .thenAnswer((_) async => aliceRsa.atPublicKey.publicKey);
    when(() => aliceLocal.getEncryptionPrivateKey())
        .thenAnswer((_) async => aliceRsa.atPrivateKey.privateKey);
    final read = AtKey()
      ..key = 'y'
      ..namespace = _ns
      ..sharedBy = _bob
      ..metadata = shared.metadata;
    expect(read.metadata.appMetadata, isNull,
        reason: 'A legacy value read without naming the reader opens as '
            'before: the value names no provider, so it routes to legacy');

    expect(await CryptoRuntime(alice).decryptForGet(read, ciphertext),
        'water plants',
        reason: 'A legacy value read without naming the reader opens as '
            'before');
  });
}

/// [stored] as the atServer serves it: the same name and appMetadata, and
/// the value flagged encrypted.
AtKey asRead(AtKey stored) => AtKey()
  ..key = stored.key
  ..namespace = stored.namespace
  ..sharedBy = stored.sharedBy
  ..sharedWith = stored.sharedWith
  ..metadata = (Metadata()
    ..appMetadata = stored.metadata.appMetadata
    ..isEncrypted = true);
