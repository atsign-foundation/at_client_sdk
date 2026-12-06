import 'dart:convert';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/src/crypto/nskey/current_ck_pointer.dart';
import 'package:at_client/src/crypto/nskey/start_up_seeding.dart';
import 'package:at_client/src/signing/envelope_signature.dart'
    show ApkamSigningKeys, EnvelopeType, SignedEnvelope, signEnvelope;
import 'package:at_client/src/transformer/request_transformer/notify_request_transformer.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/test_keypairs.dart';

const _alice = '@alice';
const _bob = '@bob';

typedef _Held = ({AtKey key, String value, bool sealed});

/// What a value write handed back: the key as stamped, and its ciphertext.
typedef _Written = ({AtKey key, String ciphertext});

/// The atServer every client here writes to and reads from, by name.
class _Server {
  final Map<String, _Held> records = {};
  final List<String> written = [];
  final List<String> asked = [];
  final List<String> deleted = [];
}

/// One enrollment of @alice: its client, key ring and data provider.
class _Client {
  final MockAtClient client;
  final NskeyKeyRing ring;
  final SymmetricAesGcmProvider data;
  final CryptoContext context;

  _Client(this.client, this.ring, this.data)
      : context = CryptoContext(atClient: client);
}

/// Accepts an advertisement while [accepts], reading it from its envelope,
/// and otherwise refuses it as a signature that does not verify; the seam a
/// share verifies a peer's advertisement through.
class _Verifier implements AdvertisedKeyVerifier {
  bool accepts;
  final List<String> asked = [];

  _Verifier({required this.accepts});

  @override
  Future<NskeyAdvertisement> verify(String owner, String payload) async {
    asked.add(owner);
    if (!accepts) {
      throw AtSigningVerificationException(
          'the advertised nskey for $owner does not verify');
    }
    return NskeyAdvertisement.fromPayload(
        SignedEnvelope.fromJson(jsonDecode(payload) as Map).payload);
  }
}

/// A write to the client's own Atsign seals as a share does, whether or not
/// the client holds the private of the key it seals to.
///
/// Catalogue: features/at_client/pq_own_seal_like_share.feature
void main() {
  late XWingKeyPair todos;
  late _Server server;

  setUpAll(() async {
    todos = await XWingKeyPair.generate();
    registerFallbackValue(AtKey());
    registerFallbackValue(PutRequestOptions());
    registerFallbackValue(GetRequestOptions());
    registerFallbackValue(DeleteRequestOptions());
  });

  setUp(() => server = _Server());

  /// A client of @alice on [enrollmentId] granted [grants], whose start-up
  /// seeds those grants and has finished, over the ring [ringFor] builds,
  /// writing to and reading from [server].
  _Client clientOf(String enrollmentId, Map<String, String> grants,
      NskeyKeyRing Function(MockAtClient client) ringFor) {
    final c = MockAtClient(posture: PqPosture.pqActive);
    final ring = ringFor(c);
    final crypto = CryptoConfig.nskey(keyRing: ring);
    c.getPreferences()
      ..crypto = crypto
      ..namespace = 'todos';
    when(() => c.getCurrentAtSign()).thenReturn(_alice);
    when(() => c.enrollmentId).thenReturn(enrollmentId);
    when(() => c.put(any(), any(),
            putRequestOptions: any(named: 'putRequestOptions')))
        .thenAnswer((inv) async {
      final key = inv.positionalArguments[0] as AtKey;
      var value = inv.positionalArguments[1] as String;
      final options =
          inv.namedArguments[#putRequestOptions] as PutRequestOptions?;
      var sealed = options?.alreadyEncrypted == true;
      if (options?.shouldEncrypt ?? true) {
        key.metadata.appMetadata =
            AppMetadata(providerId: options!.cryptoProviderId!);
        value = await CryptoRuntime(c).encryptForPut(key, value);
        sealed = true;
      }
      final name = key.toString();
      server.records[name] = (key: key, value: value, sealed: sealed);
      server.written.add(name);
      return true;
    });
    Future<AtValue> get(Invocation inv) async {
      final asked = (inv.positionalArguments[0] as AtKey).toString();
      server.asked.add(asked);
      final held = server.records[asked];
      if (held == null) throw AtKeyNotFoundException(asked);
      if (!held.sealed) return AtValue()..value = held.value;
      final fetched = AtKey.fromString(asked)
        ..metadata = (Metadata()
          ..appMetadata = held.key.metadata.appMetadata
          ..isEncrypted = true);
      return AtValue()
        ..value = await CryptoRuntime(c).decryptForGet(fetched, held.value);
    }

    when(() => c.get(any(), getRequestOptions: any(named: 'getRequestOptions')))
        .thenAnswer(get);
    when(() => c.get(any())).thenAnswer(get);
    Future<bool> delete(Invocation inv) async {
      final name = (inv.positionalArguments[0] as AtKey).toString();
      server.deleted.add(name);
      server.records.remove(name);
      return true;
    }

    when(() => c.delete(any(),
            deleteRequestOptions: any(named: 'deleteRequestOptions')))
        .thenAnswer(delete);
    when(() => c.delete(any())).thenAnswer(delete);
    final data = crypto.lookup(symmetricAesGcmCryptoProviderId)
        as SymmetricAesGcmProvider;
    data.ckManager!.startUpSeeding = StartUpSeeding()
      ..seeding(grants.keys.toSet())
      ..finish();
    stubEnrollment(c, () async => enrollmentHolding(grants));
    return _Client(c, ring, data);
  }

  /// A ring seeing alice's key at todos, holding its private when [holds].
  NskeyKeyRing Function(MockAtClient) inMemory({required bool holds}) => (_) {
        final ring = InMemoryNskeyKeyRing();
        if (holds) {
          ring.seedKeypair(_alice, 'todos',
              publicKey: todos.publicKeyBytes,
              privateKey: todos.privateKeyBytes);
        } else {
          ring.seedPublicOnly(_alice, 'todos', publicKey: todos.publicKeyBytes);
        }
        return ring;
      };

  String todosKid() => InMemoryNskeyKeyRing()
      .seedPublicOnly(_alice, 'todos', publicKey: todos.publicKeyBytes);

  /// E1, started: granted todos rw, holding the private of alice's key there.
  _Client startE1() =>
      clientOf('e1-eid', {'todos': 'rw'}, inMemory(holds: true));

  /// E2, started: granted todos rw, not holding that private.
  _Client startE2() =>
      clientOf('e2-eid', {'todos': 'rw'}, inMemory(holds: false));

  /// [c] writes [name] to alice's own Atsign, sealed to her key at [sealTo]
  /// when given.
  Future<_Written> put(_Client c, String name,
      {String? sealTo, String plaintext = 'buy milk'}) async {
    final key = AtKey.fromString(name);
    await c.data.prepareForWrite(c.context, key, sealToNamespace: sealTo);
    return (
      key: key,
      ciphertext: await c.data.encrypt(c.context, key, plaintext)
    );
  }

  /// [c] notifies [name] as the notification service builds it.
  Future<_Written> notify(_Client c, String name) async {
    final key = AtKey.fromString(name)..metadata.isEncrypted = true;
    final builder = await NotificationRequestTransformer(c.client).transform(
        NotificationParams.forUpdate(key,
            value: 'buy milk',
            cryptoProviderId: symmetricAesGcmCryptoProviderId));
    return (key: key, ciphertext: builder.value as String);
  }

  /// [written] as another client reads it: the name split at its last dot,
  /// with the appMetadata it was written with.
  Future<String> read(_Client reader, _Written written) => reader.data.decrypt(
      reader.context,
      AtKey.fromString(written.key.toString())
        ..metadata =
            (Metadata()..appMetadata = written.key.metadata.appMetadata),
      written.ciphertext);

  Map<String, dynamic> stamped(_Written written) =>
      written.key.metadata.appMetadata!.additional!;

  /// The record conveying [written]'s content key, filed at [ckNs].
  _Held conveyanceOf(_Written written, String ckNs) =>
      server.records['${stamped(written)['ckKid']}.__ck.$ckNs$_alice'] ??
      fail('no content key record for ${stamped(written)['ckKid']} at '
          '$ckNs; the server holds ${server.records.keys}');

  Map<String, dynamic> about(_Held record) =>
      record.key.metadata.appMetadata!.additional!;

  test('A writer without the private notifies its own Atsign', () async {
    final e2 = startE2();

    final sent = await notify(e2, '$_alice:x.todos$_alice');

    final record = conveyanceOf(sent, 'todos');
    expect(about(record)['ns'], 'todos',
        reason: "A writer without the private notifies its own Atsign: the "
            "notification is sealed to alice's key at todos");
    expect(about(record)['nskeyKid'], todosKid(),
        reason: "A writer without the private notifies its own Atsign: the "
            "notification is sealed to alice's key at todos");
    expect(await read(startE1(), sent), 'buy milk',
        reason: 'A writer without the private notifies its own Atsign: E1 '
            'opens it');
  });

  test('A writer without the private puts a value on its own Atsign', () async {
    final e2 = startE2();

    final written = await put(e2, 'x.todos$_alice');

    expect(about(conveyanceOf(written, 'todos'))['nskeyKid'], todosKid(),
        reason: 'A writer without the private puts a value on its own '
            "Atsign: sealed to alice's key at todos");
    expect(await read(startE1(), written), 'buy milk',
        reason: 'A writer without the private puts a value on its own '
            'Atsign: E1 reads the value');
  });

  test('A narrow writer files the content key where its grants allow',
      () async {
    final e3 = clientOf('e3-eid', {'list.todos': 'rw'}, inMemory(holds: false));

    final written = await put(e3, 'x.list.todos$_alice', sealTo: 'todos');

    expect(stamped(written)['ckNs'], 'list.todos',
        reason: 'A narrow writer files the content key where its grants '
            'allow: the content key\'s record is filed at list.todos');
    final record = conveyanceOf(written, 'list.todos');
    expect(about(record)['ns'], 'todos',
        reason: "A narrow writer files the content key where its grants "
            "allow: sealed to alice's key at todos");
    expect(
        server.written.where((n) => n.contains('.__ck.todos$_alice')), isEmpty,
        reason: 'A narrow writer files the content key where its grants '
            'allow: nothing is written at todos, where it holds no grant');
    expect(await read(startE1(), written), 'buy milk',
        reason: 'A narrow writer files the content key where its grants '
            'allow: E1 reads the value');
  });

  test('A writer without the private cannot read back its own earlier value',
      () async {
    final before = await put(startE2(), 'x.todos$_alice');
    final first = stamped(before)['ckKid'];
    final restarted = startE2();
    expect(
        (await const CurrentCkPointer().read(restarted.client, _alice, 'todos'))
            ?.ckKid,
        first,
        reason: 'the premise: the pointer names the key E2 wrote under, so a '
            'resume has something to try');

    await expectLater(
        read(restarted, before),
        throwsA(isA<NskeyPrivateUnavailableException>()
            .having((e) => e.namespace, 'namespace', 'todos')),
        reason: 'A writer without the private cannot read back its own '
            'earlier value: the read fails as a value whose key it does not '
            'hold');

    server.asked.clear();
    final next = await put(restarted, 'y.todos$_alice');
    expect(stamped(next)['ckKid'], isNot(first),
        reason: "A writer without the private cannot read back its own "
            "earlier value: E2's next write at todos cuts a fresh content "
            'key');
    expect(server.asked.where((n) => n.contains('.__ck.')), isEmpty,
        reason: "A writer without the private cannot read back its own "
            "earlier value: E2's next write does not try to open the record "
            'of the key it last wrote under');
  });

  test('A write that names no key to seal to picks its level as before',
      () async {
    final e1 = startE1();
    final x = await XWingKeyPair.generate();
    (e1.ring as InMemoryNskeyKeyRing)
        .seedPublicOnly(_alice, 'x.todos', publicKey: x.publicKeyBytes);

    final written = await put(e1, 'x.todos$_alice');
    final deeper = await put(e1, 'a.x.todos$_alice');

    for (final (name, w) in [('x.todos', written), ('a.x.todos', deeper)]) {
      expect(stamped(w)['ckNs'], 'todos',
          reason: 'A write that names no key to seal to picks its level as '
              "before: $name is sealed to alice's key at todos");
      expect(about(conveyanceOf(w, 'todos'))['nskeyKid'], todosKid(),
          reason: 'A write that names no key to seal to picks its level as '
              "before: $name is sealed to alice's key at todos, the one E1 "
              'holds, not the one at x.todos');
    }
  });

  test('A writer that holds the private reads back its own writes as before',
      () async {
    final before = await put(startE1(), 'x.todos$_alice');
    final restarted = startE1();

    expect(await read(restarted, before), 'buy milk',
        reason: 'A writer that holds the private reads back its own writes '
            'as before: it gets the value');
    final next = await put(startE1(), 'y.todos$_alice');
    expect(stamped(next)['ckKid'], stamped(before)['ckKid'],
        reason: 'A writer that holds the private reads back its own writes '
            'as before: after a restart it resumes the key it wrote under');
  });

  test('A write sealed to an advertisement that does not verify is refused',
      () async {
    final signer = pkamKeyPairFor(_alice, 'e1-eid');
    String signed(String atSign) => jsonEncode(signEnvelope(
        NskeyAdvertisement.single(
                publicKey: todos.publicKeyBytes, alg: SecretSharingAlgos.xWing)
            .toPayload(),
        keys: [
          ApkamSigningKeys(
              algorithm: SigningAlgoType.rsa2048,
              publicKey: signer.atPublicKey.publicKey,
              privateKey: signer.atPrivateKey.privateKey)
        ],
        type: EnvelopeType.nskeyRing,
        atSign: atSign,
        enrollmentId: 'e1-eid'));
    server.records[nskeyAdvertisementKey(_alice, 'todos').toString()] = (
      key: nskeyAdvertisementKey(_alice, 'todos'),
      value: signed(_alice),
      sealed: false
    );
    final verifier = _Verifier(accepts: false);
    _Client published() {
      final c = clientOf('e2-eid', {'todos': 'rw'},
          (client) => PublishedNskeyKeyRing(client, verifier: verifier));
      final remote = MockRemoteSecondary();
      when(() => remote.executeCommand(any(), auth: any(named: 'auth')))
          .thenAnswer((_) async => 'data:${jsonEncode([
                    {
                      'id': 0,
                      'response': {
                        'data': jsonEncode({'data': signed(_bob)})
                      }
                    }
                  ])}');
      when(() => c.client.getRemoteSecondary()).thenReturn(remote);
      return c;
    }

    final e2 = published();
    await expectLater(notify(e2, '$_alice:x.todos$_alice'),
        throwsA(isA<AtSigningVerificationException>()),
        reason: 'A write sealed to an advertisement that does not verify is '
            'refused: the notify is refused');
    expect(server.written, isEmpty,
        reason: 'A write sealed to an advertisement that does not verify is '
            'refused: before anything is sent');
    expect(verifier.asked, [_alice],
        reason: "A write sealed to an advertisement that does not verify is "
            "refused: by the verifier a share's goes through");

    await expectLater(notify(e2, '$_bob:x.todos$_alice'),
        throwsA(isA<AtSigningVerificationException>()),
        reason: "A write sealed to an advertisement that does not verify is "
            "refused, as a share's is: the control, a share whose "
            "recipient's advertisement does not verify");
    expect(verifier.asked, [_alice, _bob]);
    expect(server.written, isEmpty);

    verifier.accepts = true;
    final sent = await notify(published(), '$_alice:x.todos$_alice');
    expect(about(conveyanceOf(sent, 'todos'))['nskeyKid'], todosKid(),
        reason: 'the control: the same advertisement, verifying, is sealed '
            'to, so the refusal above is the verification and nothing else');
  });

  group('Beyond the scenarios', () {
    /// Records each namespace [c]'s rotation hook is asked about, and, while
    /// [rotates], publishes a fresh generation there that [c] holds.
    List<String> rotationsAskedOf(_Client c, {bool rotates = false}) {
      final asked = <String>[];
      c.data.ckManager!.rotateOwnNamespaceKeyIfAsked = (namespace) async {
        asked.add(namespace);
        if (!rotates) return false;
        final pair = await XWingKeyPair.generate();
        (c.ring as InMemoryNskeyKeyRing).seedKeypair(_alice, namespace,
            publicKey: pair.publicKeyBytes, privateKey: pair.privateKeyBytes);
        return true;
      };
      return asked;
    }

    test(
        'a writer that does not hold the private of the key it seals to never '
        'asks for its rotation, pinned or not', () async {
      final e2 = startE2();
      final asked = rotationsAskedOf(e2, rotates: true);

      await put(e2, 'x.todos$_alice');
      await put(e2, 'y.todos$_alice', sealTo: 'todos');

      expect(asked, isEmpty,
          reason: 'a client that never held a key must not replace it, as a '
              'NoPorts client sealing to a device\'s key would');
      final e1 = startE1();
      final controlAsked = rotationsAskedOf(e1);
      await put(e1, 'x.todos$_alice');
      expect(controlAsked, ['todos'],
          reason: 'the control: a writer holding that private is asked');
    });

    test(
        'a rotation asked by a writer filing beneath the level it seals at '
        'replaces the key it seals to', () async {
      // NOTE: a grant on a key's last label wins at the atServer, so a writer
      // that may read the level it seals at and write only beneath it needs a
      // seal level of two labels.
      final e3 =
          clientOf('e3-eid', {'list.todos.app': 'rw', 'todos.app': 'r'}, (_) {
        final ring = InMemoryNskeyKeyRing();
        ring.seedKeypair(_alice, 'todos.app',
            publicKey: todos.publicKeyBytes, privateKey: todos.privateKeyBytes);
        return ring;
      });
      final asked = rotationsAskedOf(e3, rotates: true);

      final written =
          await put(e3, 'x.list.todos.app$_alice', sealTo: 'todos.app');

      expect(stamped(written)['ckNs'], 'list.todos.app',
          reason: 'the premise: todos.app is read-only to it, so it files at '
              'list.todos.app');
      expect(asked, ['todos.app'],
          reason: 'the key asked about is the one sealed to, not the filing '
              'level');
      final rotated =
          (await e3.ring.currentPublic(_alice, 'todos.app'))!.keys.single.kid;
      expect(rotated, isNot(todosKid()), reason: 'the premise: it rotated');
      final record = conveyanceOf(written, 'list.todos.app');
      expect(about(record)['ns'], 'todos.app');
      expect(about(record)['nskeyKid'], rotated,
          reason: 'sealed to the generation the rotation published');
      expect(
          e3.data.ckManager!.cache
              .currentNskeyKid(_alice, 'list.todos.app', sealedAt: 'todos.app'),
          rotated,
          reason: 'and recorded against it, so the next write reuses it');

      e3.data.ckManager!.rotateOwnNamespaceKeyIfAsked = null;
      final next =
          await put(e3, 'y.list.todos.app$_alice', sealTo: 'todos.app');
      expect(stamped(next)['ckKid'], stamped(written)['ckKid']);
    });

    for (final remote in [false, true]) {
      test(
          'writes in flight at one filing level, one pinned to a broader key, '
          'are each sealed at their own level (remote: $remote)', () async {
        final own = await XWingKeyPair.generate();
        NskeyKeyRing Function(MockAtClient) holding(
                Map<String, XWingKeyPair> keys) =>
            (_) {
              final ring = InMemoryNskeyKeyRing();
              for (final MapEntry(key: namespace, value: pair)
                  in keys.entries) {
                ring.seedKeypair(_alice, namespace,
                    publicKey: pair.publicKeyBytes,
                    privateKey: pair.privateKeyBytes);
              }
              return ring;
            };
        final w = clientOf('w-eid', {'list.todos.app': 'rw', 'todos.app': 'r'},
            holding({'todos.app': todos, 'list.todos.app': own}));
        final a = AtKey.fromString('a.list.todos.app$_alice');
        final b = AtKey.fromString('b.list.todos.app$_alice');

        await w.data.prepareForWrite(w.context, a,
            sealToNamespace: 'todos.app', useRemoteAtServer: remote);
        await w.data.prepareForWrite(w.context, b, useRemoteAtServer: remote);
        final pinned =
            (key: a, ciphertext: await w.data.encrypt(w.context, a, 'A'));
        final unpinned =
            (key: b, ciphertext: await w.data.encrypt(w.context, b, 'B'));

        expect(about(conveyanceOf(pinned, 'list.todos.app'))['ns'], 'todos.app',
            reason: 'the pinned write is sealed under a key sealed to '
                'todos.app, whatever the unpinned one made current');
        expect(about(conveyanceOf(unpinned, 'list.todos.app'))['ns'],
            'list.todos.app');
        final e1 = clientOf(
            'e1-eid', {'todos.app': 'rw'}, holding({'todos.app': todos}));
        expect(await read(e1, pinned), 'A',
            reason: 'E1, holding only the todos.app private, opens the '
                'pinned write');
        await expectLater(read(e1, unpinned),
            throwsA(isA<NskeyPrivateUnavailableException>()),
            reason: 'and not the unpinned one, sealed at list.todos.app');

        final again = AtKey.fromString('c.list.todos.app$_alice');
        await w.data.prepareForWrite(w.context, again,
            sealToNamespace: 'todos.app', useRemoteAtServer: remote);
        await w.data.encrypt(w.context, again, 'C');
        expect(again.metadata.appMetadata!.additional!['ckKid'],
            stamped(pinned)['ckKid'],
            reason: 'a later pinned write reuses the key current for '
                'todos.app rather than cutting a fresh one');
      });
    }

    test(
        'after a restart, rotating the content key at one seal level with '
        'deleteSuperseded leaves the key of another seal level the pointer '
        'names', () async {
      final own = await XWingKeyPair.generate();
      NskeyKeyRing ringFor(MockAtClient _) {
        final ring = InMemoryNskeyKeyRing();
        ring.seedKeypair(_alice, 'todos.app',
            publicKey: todos.publicKeyBytes, privateKey: todos.privateKeyBytes);
        ring.seedKeypair(_alice, 'list.todos.app',
            publicKey: own.publicKeyBytes, privateKey: own.privateKeyBytes);
        return ring;
      }

      const grants = {'list.todos.app': 'rw', 'todos.app': 'r'};
      _Client start() => clientOf('w-eid', grants, ringFor);
      Future<void> rotateAfterRestart() {
        final r = start();
        return r.data.ckManager!.rotateContentKey(
            r.context, AtKey.fromString('c.list.todos.app$_alice'),
            deleteSuperseded: true);
      }

      final w = start();
      await put(w, 'b.list.todos.app$_alice');
      final pinned =
          await put(w, 'a.list.todos.app$_alice', sealTo: 'todos.app');
      final restarted = start();
      expect(
          (await const CurrentCkPointer()
                  .read(restarted.client, _alice, 'list.todos.app'))
              ?.ckKid,
          stamped(pinned)['ckKid'],
          reason: 'the premise: the pointer names the key sealed to '
              'todos.app, cut last');

      await restarted.data.ckManager!.rotateContentKey(
          restarted.context, AtKey.fromString('c.list.todos.app$_alice'),
          deleteSuperseded: true);

      expect(server.deleted.where((n) => n.contains(stamped(pinned)['ckKid'])),
          isEmpty,
          reason: 'a rotation at list.todos.app does not delete the key '
              'sealed to todos.app');
      expect(about(conveyanceOf(pinned, 'list.todos.app'))['ns'], 'todos.app');

      server.deleted.clear();
      await put(start(), 'd.list.todos.app$_alice');
      await rotateAfterRestart();
      expect(server.deleted.where((n) => n.contains('.__ck.')), isNotEmpty,
          reason: 'the control: when the pointer names a key sealed at the '
              'level rotated, the rotation deletes it');
    });
  });
}
