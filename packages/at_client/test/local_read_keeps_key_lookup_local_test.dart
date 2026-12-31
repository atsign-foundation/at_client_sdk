/// Catalogue: features/at_client/local_read_keeps_key_lookup_local.feature
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/crypto/legacy/string_crypto.dart'
    show encryptStringToBase64;
import 'package:at_client/src/transformer/response_transformer/notification_response_transformer.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_demo_data/at_demo_data.dart' as demo;
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show AtData, AtKeyValueStore, AtMetaData;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/no_keys.dart';
import 'test_utils/transport.dart';

const _alice = '@alice';
const _bob = '@bob';
const _ns = 'todos';
const _plaintext = 'buy milk';

class _FakeVerbBuilder extends Fake implements VerbBuilder {}

class _MockKeyStore extends Mock
    implements AtKeyValueStore<String, AtData, AtMetaData?> {}

/// A record under its full name, with the metadata it is stored with.
typedef _Record = ({String name, String value, Metadata metadata});

/// A sealed value and the record conveying the content key it names.
typedef _Sealed = ({_Record value, _Record key});

/// alice's client, its local storage, and every command it sends.
typedef _Reader = ({
  AtClient client,
  MockRemoteSecondary remote,
  List<String> sent
});

void main() {
  AtSignLogger.root_level = 'shout';

  late XWingKeyPair aliceNskey;

  setUpAll(() async {
    aliceNskey = await XWingKeyPair.generate();
    registerFallbackValue(AtKey());
    registerFallbackValue(_FakeVerbBuilder());
  });

  setUp(AtClientImpl.atClientInstanceMap.clear);

  InMemoryNskeyKeyRing aliceRing() => InMemoryNskeyKeyRing()
    ..seedKeypair(_alice, _ns,
        publicKey: aliceNskey.publicKeyBytes,
        privateKey: aliceNskey.privateKeyBytes);

  Metadata sealedMetadata(AtKey written, {bool cached = false}) => Metadata()
    ..isEncrypted = true
    ..isCached = cached
    ..appMetadata = written.metadata.appMetadata;

  /// [_plaintext] sealed by [from] under a new content key, and that key's
  /// record sealed to alice's namespace key: a share with alice when [from] is
  /// another atSign, in which case both names are those of alice's cached
  /// copies, and alice's own value otherwise.
  Future<_Sealed> seal(String from) async {
    final shared = from != _alice;
    final cache = ContentKeyCache();
    final ring = aliceRing();
    final writer = MockAtClient();
    when(() => writer.getCurrentAtSign()).thenReturn(from);
    final context = CryptoContext(atClient: writer);
    final ck =
        ContentKey(Uint8List.fromList(base64Decode(AESKey.generate(32).key)));
    final value = AtKey()
      ..key = 'treaty'
      ..namespace = _ns
      ..sharedBy = from
      ..sharedWith = shared ? _alice : null;
    final conveyance =
        SymmetricAesGcmProvider.conveyanceKeyFor(value, ck.ckKid, _ns);
    final sealedKey = await NskeyProvider(keyRing: ring, cache: cache)
        .encrypt(context, conveyance, ck.toBase64());
    cache.putAsCurrent(
        _alice, _ns, ck, (await ring.currentPublic(_alice, _ns))!.nskeyKid);
    final ciphertext = await SymmetricAesGcmProvider(cache: cache)
        .encrypt(context, value, _plaintext);
    final cached = shared ? 'cached:' : '';
    return (
      value: (
        name: '$cached$value',
        value: ciphertext,
        metadata: sealedMetadata(value, cached: shared),
      ),
      key: (
        name: '$cached$conveyance',
        value: sealedKey,
        metadata: sealedMetadata(conveyance, cached: shared),
      ),
    );
  }

  /// The name [record]'s original has on its writer's atServer.
  String original(_Record record) => record.name.replaceFirst('cached:', '');

  /// alice's client with no content key, whose local storage holds [local] and
  /// whose atServer answers for [atServer], each by the name a command asks
  /// for, and each command in [answers] with its response. [ring], when
  /// given, makes its namespace key ring in place of one holding alice's key.
  Future<_Reader> reader({
    List<_Record> local = const [],
    List<_Record> atServer = const [],
    Map<String, String> answers = const {},
    RemoteLocalPref? remoteLocalPref,
    NskeyKeyRing Function(AtClient client)? ring,
  }) async {
    final sent = <String>[];
    final remote = MockRemoteSecondary();
    when(() => remote.executeCommand(any(), auth: any(named: 'auth')))
        .thenAnswer((inv) async {
      sent.add((inv.positionalArguments[0] as String).trim());
      return 'data:null';
    });
    when(() => remote.executeVerb(any())).thenAnswer((inv) async {
      final builder = inv.positionalArguments[0] as VerbBuilder;
      final command = builder.buildCommand().trim();
      sent.add(command);
      final answer = answers[command];
      if (answer != null) return answer;
      for (final record in atServer) {
        // A lookup names another atSign's record without its recipient.
        final asked = record.name.startsWith('cached:')
            ? 'lookup:all:${original(record).replaceFirst('$_alice:', '')}'
            : 'llookup:all:${record.name}';
        if (command == asked) {
          return 'data:${jsonEncode({
                'key': original(record),
                'data': record.value,
                'metaData': {
                  'isEncrypted': true,
                  'appMetadata':
                      Metadata.encodeAppMetadata(record.metadata.appMetadata!),
                },
              })}';
        }
      }
      throw KeyNotFoundException('$command: not found');
    });

    final preference = AtClientPreference(posture: PqPosture.pqReady)
      ..crypto = CryptoConfig.nskey(keyRing: aliceRing());
    if (remoteLocalPref != null) preference.remoteLocalPref = remoteLocalPref;
    final client = await AtClientImpl.create(_alice, _ns, preference,
            lookUps: loopbackLookUps(),
            secondaryAddressFinder: await refusingAtDirectory(),
            atKeysIo: noKeysFor(_alice),
            remoteSecondary: remote,
            storage:
                InMemoryAtClientStorage(atSign: _alice, closedByClient: true))
        as AtClientImpl;
    addTearDown(client.stop);
    if (ring != null) {
      client.getPreferences()!.crypto =
          CryptoConfig.nskey(keyRing: ring(client));
    }

    final keyStore = client.getLocalSecondary()!.keyStore!;
    for (final record in local) {
      await keyStore.put(
          record.name,
          AtData()
            ..data = record.value
            ..metaData =
                AtMetaData.fromCommonsMetadata(record.metadata, _alice));
    }
    sent.clear();
    clearInteractions(remote);
    return (client: client, remote: remote, sent: sent);
  }

  /// The key an app reads [record] by.
  AtKey keyOf(_Record record) => AtKey.fromString(record.name);

  GetRequestOptions keptLocal() =>
      GetRequestOptions()..useRemoteAtServer = false;

  void expectNothingSent(_Reader alice) {
    expect(alice.sent, isEmpty);
    verifyZeroInteractions(alice.remote);
  }

  test(
      'A read kept to local storage does not ask an atServer for its content '
      'key', () async {
    final share = await seal(_bob);
    final alice = await reader(local: [share.value], atServer: [share.key]);

    await expectLater(
        alice.client.get(keyOf(share.value), getRequestOptions: keptLocal()),
        throwsA(isA<ContentKeyUnavailableException>()));
    expectNothingSent(alice);
  });

  test(
      'A read kept to local storage opens a value whose content key record is '
      'in local storage', () async {
    final share = await seal(_bob);
    final alice = await reader(local: [share.value, share.key]);

    final read = await alice.client
        .get(keyOf(share.value), getRequestOptions: keptLocal());

    expect(read.value, _plaintext);
    expectNothingSent(alice);
  });

  test(
      'A read kept to local storage tries both names of an own content key '
      'locally and neither on the atServer', () async {
    final own = await seal(_alice);
    final alice = await reader(local: [own.value], atServer: [own.key]);
    final local = alice.client.getLocalSecondary()!;
    final held = local.keyStore!;
    final asked = <String>[];
    final watched = _MockKeyStore();
    when(() => watched.getMeta(any())).thenAnswer((inv) {
      asked.add(inv.positionalArguments[0] as String);
      return held.getMeta(inv.positionalArguments[0] as String);
    });
    when(() => watched.get(any()))
        .thenAnswer((inv) => held.get(inv.positionalArguments[0] as String));
    local.keyStore = watched;
    addTearDown(() => local.keyStore = held);

    await expectLater(
        alice.client.get(keyOf(own.value), getRequestOptions: keptLocal()),
        throwsA(isA<ContentKeyUnavailableException>()));
    expect(asked, containsAll([own.key.name, '$_alice:${own.key.name}']));
    expectNothingSent(alice);
  });

  test(
      'A read kept to local storage stays local under a preference that routes '
      'reads to the atServer', () async {
    final share = await seal(_bob);
    final alice = await reader(
        local: [share.value],
        atServer: [share.key],
        remoteLocalPref: RemoteLocalPref.remoteOnly);

    await expectLater(
        alice.client.get(keyOf(share.value), getRequestOptions: keptLocal()),
        throwsA(isA<ContentKeyUnavailableException>()));
    expectNothingSent(alice);
  });

  test(
      'A read that names no routing still fetches a missing content key from '
      'the atServer', () async {
    final share = await seal(_bob);
    final alice = await reader(local: [share.value], atServer: [share.key]);

    final read = await alice.client.get(keyOf(share.value));

    expect(read.value, _plaintext);
    expect(alice.sent, contains(startsWith('lookup:')),
        reason: 'the control: the content key came from the atServer');
  });

  test(
      'A notification\'s value still fetches a missing content key from the '
      'atServer', () async {
    final share = await seal(_bob);
    final alice = await reader(atServer: [share.key]);
    final notification = AtNotification(
        '1', original(share.value), _bob, _alice, 0, 'MessageType.key', true,
        value: share.value.value,
        metadata: Metadata()
          ..isEncrypted = true
          ..appMetadata = share.value.metadata.appMetadata);

    final delivered =
        await NotificationResponseTransformer(alice.client).transform(Tuple()
          ..one = notification
          ..two = (NotificationConfig()..shouldDecrypt = true));

    expect(delivered.value, _plaintext);
    expect(alice.sent, contains(startsWith('lookup:')),
        reason: 'the control: the content key came from the atServer');
  });

  test(
      'A read kept to local storage does not fetch or ask for this Atsign\'s '
      'own namespace key', () async {
    final share = await seal(_bob);
    final alice = await reader(
        local: [share.value, share.key],
        ring: (client) => PublishedNskeyKeyRing(client)
          ..rememberOwn(
              _alice,
              _ns,
              NskeyAdvertisement.single(
                  publicKey: aliceNskey.publicKeyBytes,
                  alg: SecretSharingAlgos.xWing)));

    await expectLater(
        alice.client.get(keyOf(share.value), getRequestOptions: keptLocal()),
        throwsA(isA<NskeyPrivateUnavailableException>()));
    expectNothingSent(alice);
  });

  test('A read kept to local storage still looks up a legacy shared key',
      () async {
    final sharedKey = AESKey.generate(32).key;
    final wrappedForAlice = await encryptStringToBase64(
        sharedKey,
        RsaEncryptionAlgo()
          ..atPublicKey =
              AtPublicKey.fromString(demo.encryptionPublicKeyMap['@alice🛠']!));
    final value = (
      name: 'cached:$_alice:treaty.$_ns$_bob',
      value: await encryptStringToBase64(
          _plaintext, AESEncryptionAlgo(AESKey(sharedKey)),
          iv: InitialisationVector.legacy()),
      metadata: Metadata()
        ..isEncrypted = true
        ..isCached = true,
    );
    final alice = await reader(local: [
      value,
      (
        name: AtConstants.atEncryptionPrivateKey,
        value: demo.encryptionPrivateKeyMap['@alice🛠']!,
        metadata: Metadata(),
      ),
      (
        name: '${AtConstants.atEncryptionPublicKey}$_alice',
        value: demo.encryptionPublicKeyMap['@alice🛠']!,
        metadata: Metadata(),
      ),
    ], answers: {
      'lookup:${AtConstants.atEncryptionSharedKey}$_bob':
          'data:$wrappedForAlice',
    });

    final read =
        await alice.client.get(keyOf(value), getRequestOptions: keptLocal());

    expect(read.value, _plaintext);
    expect(alice.sent,
        contains('lookup:${AtConstants.atEncryptionSharedKey}$_bob'),
        reason: 'the control: the shared key came from the atServer');
  });

  test(
      'A get that had to look the value up on the atServer still fetches its '
      'keys', () async {
    final share = await seal(_bob);
    final alice = await reader(atServer: [share.value, share.key]);

    final read = await alice.client.get(AtKey.fromString(original(share.value)),
        getRequestOptions: keptLocal());

    expect(read.value, _plaintext);
    expect(alice.sent, contains(startsWith('lookup:all:treaty.')),
        reason: 'the control: the value came from the atServer');
  });
}
