import 'dart:async' show Completer;
import 'dart:convert';
import 'dart:typed_data' show Uint8List;

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/src/crypto/nskey/current_ck_pointer.dart';
import 'package:at_client/src/crypto/nskey/start_up_seeding.dart';
import 'package:at_client/src/signing/envelope_signature.dart'
    show ApkamSigningKeys, EnvelopeType, SignedEnvelope, signEnvelope;
import 'package:at_client/src/transformer/request_transformer/notify_request_transformer.dart';
import 'package:at_commons/at_builders.dart' show VerbBuilder;
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show AtData, AtKeyValueStore, AtMetaData;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';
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

  /// Names whose reads fail as an atServer out of reach does.
  final Set<String> unreachable = {};

  /// Whether every current-CK pointer's read fails so.
  bool pointersUnreachable = false;

  /// Names whose writes the atServer refuses.
  final Set<String> refused = {};

  /// Names whose writes the atServer accepts this many more of, then refuses.
  final Map<String, int> refusedAfter = {};

  /// Runs once, at the first metadata a scan of local storage reads.
  void Function()? duringScan;

  /// Whether a scan lists a share's sibling copy before the recipient's
  /// record, as a store sorting its keys does for a key id starting with a
  /// digit.
  bool siblingCopiesFirst = false;

  /// The next content key record written waits here, once it has been
  /// [reached], until this completes.
  Completer<void>? _release;
  Completer<void>? _reached;

  /// Parks the next write of a content key record; [reached] completes when
  /// it arrives, and completing [release] lets it land.
  ({Future<void> reached, Completer<void> release}) parkNextConveyance() {
    _reached = Completer<void>();
    _release = Completer<void>();
    return (reached: _reached!.future, release: _release!);
  }
}

/// [_Server]'s records as a client's local storage holds them, once sync has
/// caught up.
class _ServerStore extends Mock
    implements AtKeyValueStore<String, AtData, AtMetaData?> {
  final _Server server;

  _ServerStore(this.server);

  @override
  Future<Stream<String>> getKeys({String? regex}) async {
    final keys = server.records.keys.toList();
    if (server.siblingCopiesFirst) {
      keys.sort(
          (a, b) => (a.startsWith('@') ? 1 : 0) - (b.startsWith('@') ? 1 : 0));
    }
    return Stream.fromIterable(keys);
  }

  @override
  Future<AtData?> get(String key) async {
    final held = server.records[key];
    return held == null ? null : (AtData()..data = held.value);
  }

  @override
  Future<AtMetaData?> getMeta(String key) async {
    final during = server.duringScan;
    server.duringScan = null;
    during?.call();
    final held = server.records[key];
    return held == null
        ? null
        : AtMetaData.fromCommonsMetadata(held.key.metadata, _alice);
  }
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
  final logs = RecordedLogs();

  setUpAll(() async {
    logs.installOn();
    todos = await XWingKeyPair.generate();
    registerFallbackValue(AtKey());
    registerFallbackValue(PutRequestOptions());
    registerFallbackValue(GetRequestOptions());
    registerFallbackValue(DeleteRequestOptions());
    registerFallbackValue(<VerbBuilder>[]);
  });

  setUp(() => server = _Server());

  /// A client of @alice on [enrollmentId] granted [grants], whose start-up
  /// seeds those grants and has finished, over the ring [ringFor] builds,
  /// writing to and reading from [server].
  ///
  /// With [collects], its local storage holds what [server] does and sync
  /// has caught up, so it collects unused content keys, keeping a superseded
  /// one for [grace].
  _Client clientOf(String enrollmentId, Map<String, String> grants,
      NskeyKeyRing Function(MockAtClient client) ringFor,
      {bool collects = false,
      Duration grace = defaultSupersededCkGrace,
      CkRotationPolicy ckRotationPolicy = rotateCkAfterOneWeek}) {
    final c = MockAtClient(posture: PqPosture.pqActive);
    final ring = ringFor(c);
    final crypto = CryptoConfig.nskey(
        keyRing: ring,
        supersededCkGrace: grace,
        ckRotationPolicy: ckRotationPolicy);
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
      final allowed = server.refusedAfter[name];
      if (allowed != null) server.refusedAfter[name] = allowed - 1;
      if (server.refused.contains(name) || (allowed != null && allowed <= 0)) {
        throw AtClientException.message('the atServer refused $name');
      }
      final release = server._release;
      if (release != null && name.contains('.__ck.')) {
        server._release = null;
        server._reached!.complete();
        await release.future;
      }
      server.records[name] = (key: key, value: value, sealed: sealed);
      server.written.add(name);
      return true;
    });
    Future<AtValue> get(Invocation inv) async {
      final asked = (inv.positionalArguments[0] as AtKey).toString();
      server.asked.add(asked);
      if (server.unreachable.contains(asked) ||
          (server.pointersUnreachable && asked.startsWith('__ckcur.'))) {
        throw AtClientException.message('the atServer is unreachable');
      }
      final held = server.records[asked];
      if (held == null) throw AtKeyNotFoundException(asked);
      if (!held.sealed) return AtValue()..value = held.value;
      final fetched = AtKey.fromString(asked)
        ..metadata = (Metadata()
          ..appMetadata = held.key.metadata.appMetadata
          ..isEncrypted = true);
      return AtValue()
        ..value = await CryptoRuntime(c).decryptForGet(fetched, held.value)
        ..metadata = fetched.metadata;
    }

    when(() => c.get(any(), getRequestOptions: any(named: 'getRequestOptions')))
        .thenAnswer(get);
    when(() => c.get(any())).thenAnswer(get);
    when(() => c.getMeta(any(),
            getRequestOptions: any(named: 'getRequestOptions')))
        .thenAnswer((inv) async {
      final held = server.records[inv.positionalArguments[0].toString()];
      return held == null
          ? null
          : (Metadata()..appMetadata = held.key.metadata.appMetadata);
    });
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
    final local = stubEnrollment(c, () async => enrollmentHolding(grants));
    if (collects) {
      when(() => local.keyStore).thenReturn(_ServerStore(server));
      final sync = MockSyncService();
      when(() => c.syncService).thenReturn(sync);
      when(() => sync.isInSync()).thenAnswer((_) async => true);
      when(() => sync.waitUntilCaughtUp()).thenAnswer((_) async {});
    }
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

  /// [c] writes [name], or [key] when given, to alice's own Atsign, sealed to
  /// her key at [sealTo] when given.
  Future<_Written> put(_Client c, String name,
      {String? sealTo, String plaintext = 'buy milk', AtKey? key}) async {
    key ??= AtKey.fromString(name);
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
        (await const CurrentCkPointer()
                .read(restarted.client, _alice, 'todos', sealNs: 'todos'))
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

    expect(server.asked.where((n) => n.contains('.__ck.')), isNotEmpty,
        reason: 'the control: the read above tried to open the record, and '
            'the instrument saw it');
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
    final x = await XWingKeyPair.generate();
    NskeyKeyRing Function(MockAtClient) withDecoy({required bool holds}) =>
        (client) {
          final ring = inMemory(holds: holds)(client) as InMemoryNskeyKeyRing;
          ring.seedPublicOnly(_alice, 'x.todos', publicKey: x.publicKeyBytes);
          return ring;
        };
    // NOTE: built with its namespace in full, so the walk from x.todos
    // reaches the key advertised there before alice's key at todos.
    AtKey inXTodos(String id) => AtKey()
      ..key = id
      ..namespace = 'x.todos'
      ..sharedBy = _alice;

    final e1 = clientOf('e1-eid', {'todos': 'rw'}, withDecoy(holds: true));
    final named = await put(e1, 'x.todos$_alice');
    expect(stamped(named)['ckNs'], 'todos',
        reason: 'A write that names no key to seal to picks its level as '
            "before: x.todos@alice is sealed to alice's key at todos");
    expect(about(conveyanceOf(named, 'todos'))['nskeyKid'], todosKid(),
        reason: 'A write that names no key to seal to picks its level as '
            "before: x.todos@alice is sealed to alice's key at todos");

    // NOTE: x.todos@alice has no level beneath todos, so the same write one
    // level deeper is what puts the key at x.todos on the walk.
    final deeper = await put(e1, '', key: inXTodos('y'));
    expect(stamped(deeper)['ckNs'], 'x.todos',
        reason: 'A write that names no key to seal to picks its level as '
            'before: y.x.todos is sealed to the first key advertised from its '
            'start level, the one at x.todos, though E1 holds only the key at '
            'todos');

    final e2 = clientOf('e2-eid', {'todos': 'rw'}, withDecoy(holds: false));
    final control = await put(e2, '', key: inXTodos('z'));
    expect(stamped(control)['ckNs'], 'x.todos',
        reason: 'the control: a client holding nothing takes the same key');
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
      when(() => remote.executeBatch(any()))
          .thenAnswer((inv) async => BatchResponse.listFromReply(
              'data:${jsonEncode([
                    {
                      'id': 1,
                      'response': {
                        'data': jsonEncode({'data': signed(_bob)})
                      }
                    }
                  ])}',
              sent: (inv.positionalArguments.first as List).length));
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

  test('An own write whose content key the enrollment may not file is refused',
      () async {
    final reader = clientOf('r-eid', {'todos': 'r'}, inMemory(holds: true));

    await expectLater(
        put(reader, 'x.todos$_alice'),
        throwsA(isA<ContentKeyFilingRefusedException>()
            .having((e) => e.recipient, 'recipient', _alice)
            .having((e) => e.namespace, 'namespace', 'todos')),
        reason: 'An own write whose content key the enrollment may not file '
            'is refused: the put throws ContentKeyFilingRefusedException');
    expect(server.written, isEmpty,
        reason: 'An own write whose content key the enrollment may not file '
            'is refused: nothing is written to the atServer');

    await put(startE1(), 'y.todos$_alice');
    expect(server.written, isNotEmpty,
        reason: 'the control: the same write by an enrollment granted todos '
            'rw reaches the atServer, and the instrument sees it');
  });

  test(
      'A narrow writer without the private cuts a new key after a restart, '
      'and a deleting rotation removes only the current one', () async {
    const grants = {'list.todos': 'rw'};
    final writer = clientOf('e3-eid', grants, inMemory(holds: false));
    final first = await put(writer, 'x.list.todos$_alice', sealTo: 'todos');
    final firstCk = stamped(first)['ckKid'] as String;
    expect(about(conveyanceOf(first, 'list.todos'))['ns'], 'todos',
        reason: "the premise: x is sealed to alice's key at todos, and its "
            'content key filed at list.todos');

    final again = await put(writer, 'w.list.todos$_alice', sealTo: 'todos');
    expect(stamped(again)['ckKid'], firstCk,
        reason: 'the control: the same client, without a restart, puts the '
            'same way and reuses its content key');

    final restarted = clientOf('e3-eid', grants, inMemory(holds: false));
    final second =
        await put(restarted, 'y.list.todos$_alice', sealTo: 'todos');
    final secondCk = stamped(second)['ckKid'] as String;

    expect(secondCk, isNot(firstCk),
        reason: 'A narrow writer without the private cuts a new key after a '
            'restart: the second put is sealed under a new content key');
    for (final ck in [firstCk, secondCk]) {
      expect(server.records.keys, contains('$ck.__ck.list.todos$_alice'),
          reason: 'the premise: the record of each content key is on the '
              'atServer before the rotation');
    }

    await restarted.data.ckManager!.rotateContentKey(
        restarted.context, AtKey.fromString('z.list.todos$_alice'),
        deleteSuperseded: true);

    final afterRestart = '$secondCk.__ck.list.todos$_alice';
    expect(server.deleted, contains(afterRestart),
        reason: 'A narrow writer without the private cuts a new key after a '
            'restart, and a deleting rotation removes only the current one: '
            'the record of the content key E3 used after its restart is '
            'deleted');
    expect(server.records.keys, isNot(contains(afterRestart)),
        reason: 'and the atServer no longer holds it');
    expect(server.records.keys, contains('$firstCk.__ck.list.todos$_alice'),
        reason: 'A narrow writer without the private cuts a new key after a '
            'restart, and a deleting rotation removes only the current one: '
            'the record of the content key it used before its restart stays '
            'on the atServer');
  });

  group('Beyond the scenarios', () {
    /// A ring holding alice's [keys], each seeded at its namespace.
    NskeyKeyRing Function(MockAtClient) holding(Map<String, XWingKeyPair> keys,
            {Map<String, XWingKeyPair> advertised = const {}}) =>
        (_) {
          final ring = InMemoryNskeyKeyRing();
          for (final MapEntry(key: namespace, value: pair) in keys.entries) {
            ring.seedKeypair(_alice, namespace,
                publicKey: pair.publicKeyBytes,
                privateKey: pair.privateKeyBytes);
          }
          for (final MapEntry(key: namespace, value: pair)
              in advertised.entries) {
            ring.seedPublicOnly(_alice, namespace,
                publicKey: pair.publicKeyBytes);
          }
          return ring;
        };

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
        'a writer filing beneath the level it seals at never asks for that '
        "key's rotation", () async {
      // NOTE: a grant on a key's last label wins at the atServer, so a writer
      // that may read the level it seals at and write only beneath it needs a
      // seal level of two labels.
      final own = await XWingKeyPair.generate();
      final e3 = clientOf('e3-eid', {'list.todos.app': 'rw', 'todos.app': 'r'},
          holding({'todos.app': todos, 'list.todos.app': own}));
      final asked = rotationsAskedOf(e3, rotates: true);

      final written =
          await put(e3, 'x.list.todos.app$_alice', sealTo: 'todos.app');

      expect(stamped(written)['ckNs'], 'list.todos.app',
          reason: 'the premise: todos.app is read-only to it, so it files at '
              'list.todos.app');
      expect(asked, isEmpty,
          reason: 'it may not publish a key at todos.app, so a rotation there '
              'could only fail after minting and conveying a successor');
      await put(e3, 'y.list.todos.app$_alice');
      expect(asked, ['list.todos.app'],
          reason: 'the control: its write sealed at the level it files at, '
              'where it may write, is asked about that key');
    });

    for (final remote in [false, true]) {
      test(
          'writes in flight at one filing level, one pinned to a broader key, '
          'are each sealed at their own level (remote: $remote)', () async {
        final own = await XWingKeyPair.generate();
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

    const narrow = {'list.todos.app': 'rw', 'todos.app': 'r'};

    String ckOf(_Written written) => stamped(written)['ckKid'] as String;

    Iterable<String> deletedOf(String ckKid) =>
        server.deleted.where((name) => name.contains(ckKid));

    Future<ContentKey> rotate(_Client c, String name,
            {bool deleteSuperseded = true}) =>
        c.data.ckManager!.rotateContentKey(c.context, AtKey.fromString(name),
            deleteSuperseded: deleteSuperseded);

    Future<String?> pointerFor(_Client c, String ckNs, String sealNs) async =>
        (await const CurrentCkPointer()
                .read(c.client, _alice, ckNs, sealNs: sealNs))
            ?.ckKid;

    /// Backdates every record conveying [ckKid], filed at [ckNs], to say it
    /// was cut [ago].
    void cutAgo(String ckKid, String ckNs, Duration ago) {
      final names = server.records.keys
          .where((name) => name.contains('$ckKid.__ck.$ckNs$_alice'))
          .toList();
      expect(names, isNotEmpty);
      for (final name in names) {
        server.records[name]!.key.metadata.appMetadata!.additional!['cutAt'] =
            DateTime.now().toUtc().subtract(ago).toIso8601String();
      }
    }

    test(
        'after its namespace key rotates and a restart, a deleting rotation '
        'deletes the content key sealed to the older generation', () async {
      final next = await XWingKeyPair.generate();
      final before = await put(startE1(), 'x.todos$_alice');
      final restarted = clientOf('e1-eid', {'todos': 'rw'}, (client) {
        final ring = inMemory(holds: true)(client) as InMemoryNskeyKeyRing;
        ring.seedKeypair(_alice, 'todos',
            publicKey: next.publicKeyBytes, privateKey: next.privateKeyBytes);
        return ring;
      });
      expect(
          (await restarted.ring.currentPublic(_alice, 'todos'))!
              .keys
              .single
              .kid,
          isNot(todosKid()),
          reason: 'the premise: the namespace key has rotated since the '
              'content key was cut');

      await rotate(restarted, 'y.todos$_alice');

      expect(server.deleted, contains('${ckOf(before)}.__ck.todos$_alice'),
          reason: 'the pointer for todos is the one for the level rotated, '
              'whatever generation its key is sealed to');
    });

    test(
        'two seal levels at one filing level both resume after a restart, and '
        "collection keeps both levels' keys", () async {
      final own = await XWingKeyPair.generate();
      final keys = holding({'todos.app': todos, 'list.todos.app': own});
      final w = clientOf('w-eid', narrow, keys);
      final first = await put(w, 'a.list.todos.app$_alice');
      final unpinned =
          await rotate(w, 'b.list.todos.app$_alice', deleteSuperseded: false);
      final pinned =
          await put(w, 'c.list.todos.app$_alice', sealTo: 'todos.app');

      final restarted =
          clientOf('w-eid', narrow, keys, collects: true, grace: Duration.zero);
      await restarted.data.ckManager!.collectUnused(restarted.context);

      expect(deletedOf(ckOf(first)), isNotEmpty,
          reason: 'the control: the key the rotation superseded, which no '
              'pointer names, is collected');
      expect(deletedOf(unpinned.ckKid), isEmpty,
          reason: 'the key current at list.todos.app is kept');
      expect(deletedOf(ckOf(pinned)), isEmpty,
          reason: 'and so is the one current at todos.app');

      final unpinnedAgain = await put(restarted, 'd.list.todos.app$_alice');
      final pinnedAgain =
          await put(restarted, 'e.list.todos.app$_alice', sealTo: 'todos.app');
      expect(ckOf(unpinnedAgain), unpinned.ckKid,
          reason: 'a local-first write at list.todos.app resumes its key');
      expect(ckOf(pinnedAgain), ckOf(pinned),
          reason: 'and one pinned to todos.app resumes its own');
    });

    /// Moves [c]'s pointer for list.todos.app sealed at todos.app to the
    /// filing level's own name, the one pointer at_client 4.1.0-rc.2 to 4.2.0
    /// kept for a narrow sender's key sealed above its filing level.
    void as42(_Client c) {
      final sealLevels = const CurrentCkPointer()
          .keyFor(c.client, _alice, 'list.todos.app', sealNs: 'todos.app')
          .toString();
      final filingLevels = const CurrentCkPointer()
          .keyFor(c.client, _alice, 'list.todos.app', sealNs: 'list.todos.app')
          .toString();
      server.records[filingLevels] = server.records.remove(sealLevels)!;
    }

    String conveyanceName(String ckKid) => '$ckKid.__ck.list.todos.app$_alice';

    test(
        'a deleting rotation deletes the key current at every seal level under '
        'its filing level, in one process and after a restart', () async {
      final own = await XWingKeyPair.generate();
      final keys = holding({'todos.app': todos, 'list.todos.app': own});
      final w = clientOf('w-eid', narrow, keys);
      final unpinned = await put(w, 'a.list.todos.app$_alice');
      final pinned =
          await put(w, 'b.list.todos.app$_alice', sealTo: 'todos.app');

      final rotated = await rotate(w, 'c.list.todos.app$_alice');

      expect(
          server.deleted,
          containsAll(
              [conveyanceName(ckOf(unpinned)), conveyanceName(ckOf(pinned))]),
          reason: 'both keys a write at list.todos.app could be under go, as '
              'the one key a filing level had did');
      expect(await pointerFor(w, 'list.todos.app', 'todos.app'), isNull,
          reason: 'and the pointer for the key sealed to todos.app is '
              'retired, so a restart does not resume it');
      final next = await put(w, 'd.list.todos.app$_alice', sealTo: 'todos.app');
      expect(ckOf(next), isNot(ckOf(pinned)),
          reason: 'the next write pinned to todos.app cuts a fresh key');

      server.deleted.clear();
      final restarted = clientOf('w-eid', narrow, keys);
      await rotate(restarted, 'e.list.todos.app$_alice');
      expect(
          server.deleted,
          containsAll(
              [conveyanceName(rotated.ckKid), conveyanceName(ckOf(next))]),
          reason: 'after a restart the pointers name both');
    });

    test(
        "a deleting rotation of a narrow writer's content key files the "
        'successor where it may write, and deletes the key of every seal level '
        'there', () async {
      final list = await XWingKeyPair.generate();
      final e3 = clientOf('e3-eid', narrow,
          holding({'todos.app': todos}, advertised: {'list.todos.app': list}));
      final unpinned = await put(e3, 'a.list.todos.app$_alice');
      final pinned =
          await put(e3, 'b.list.todos.app$_alice', sealTo: 'list.todos.app');
      expect(about(conveyanceOf(unpinned, 'list.todos.app'))['ns'], 'todos.app',
          reason: 'the premise: its unpinned key is sealed to todos.app and '
              'filed at list.todos.app, beside the pinned one');

      final rotated = await rotate(e3, 'c.list.todos.app$_alice');

      expect(server.records, contains(conveyanceName(rotated.ckKid)),
          reason: 'todos.app is read-only to it, so the successor is filed at '
              'list.todos.app');
      expect(
          server.deleted,
          containsAll(
              [conveyanceName(ckOf(unpinned)), conveyanceName(ckOf(pinned))]));
      expect(
          await pointerFor(e3, 'list.todos.app', 'todos.app'), rotated.ckKid);
      expect(await pointerFor(e3, 'list.todos.app', 'list.todos.app'), isNull,
          reason: 'the pointer for the deleted key sealed at list.todos.app '
              'is retired');
    });

    test(
        'a writer without the private says once, at info, that it cannot read '
        'back what it seals to that key', () async {
      // NOTE: a policy replacing every content key, so each write cuts one.
      final e2 = clientOf('e2-eid', {'todos': 'rw'}, inMemory(holds: false),
          ckRotationPolicy: (_) async => true);
      logs.records.clear();
      final first = await put(e2, 'x.todos$_alice');
      final second = await put(e2, 'y.todos$_alice');
      expect(ckOf(second), isNot(ckOf(first)),
          reason: 'the premise: the second write cut a second key');
      await put(startE1(), 'z.todos$_alice');

      expect(
          logs.at('INFO').where((m) => m.contains('cannot read back')),
          [
            'Enrollment e2-eid of $_alice holds no private for its own '
                'namespace key ${todosKid()} at todos, so after a restart it '
                'cannot read back what it wrote there sealed to that key '
                'unless that private reaches it'
          ],
          reason: 'once for E2, which does not hold it, and not for E1, '
              'which does');
    });

    group('Given a writer with keys at two seal levels under one filing level',
        () {
      late NskeyKeyRing Function(MockAtClient) keys;
      late _Client w;
      late _Written unpinned;
      late _Written pinned;

      setUp(() async {
        final own = await XWingKeyPair.generate();
        keys = holding({'todos.app': todos, 'list.todos.app': own});
        w = clientOf('w-eid', narrow, keys);
        unpinned = await put(w, 'a.list.todos.app$_alice');
        pinned = await put(w, 'b.list.todos.app$_alice', sealTo: 'todos.app');
      });

      String pointerName(String sealNs) => const CurrentCkPointer()
          .keyFor(w.client, _alice, 'list.todos.app', sealNs: sealNs)
          .toString();

      test(
          'a deleting rotation after a restart that cannot read one level\'s '
          'pointer throws, having retired and deleted nothing', () async {
        server.unreachable.add(pointerName('todos.app'));

        await expectLater(
            rotate(clientOf('w-eid', narrow, keys), 'c.list.todos.app$_alice'),
            throwsA(isA<AtClientException>()),
            reason: 'it cannot know the key current at todos.app, so it '
                'cannot deliver the forward secrecy it was asked for');
        expect(server.deleted, isEmpty,
            reason: 'not even the key it could find, at list.todos.app');
        server.unreachable.clear();
        expect(await pointerFor(w, 'list.todos.app', 'list.todos.app'),
            ckOf(unpinned));
        expect(await pointerFor(w, 'list.todos.app', 'todos.app'), ckOf(pinned),
            reason: 'and no pointer was retired');
      });

      test(
          'a deleting rotation after a restart that can read no pointer '
          'throws, having deleted nothing', () async {
        server.pointersUnreachable = true;

        await expectLater(
            rotate(clientOf('w-eid', narrow, keys), 'c.list.todos.app$_alice'),
            throwsA(isA<AtClientException>()));
        expect(server.deleted, isEmpty);
      });

      test(
          'a deleting rotation whose retire of one pointer is refused deletes '
          'and keeps retired only the key whose pointer it retired, a write '
          'straight to the atServer there cuts a fresh key, and a retry '
          'deletes the rest', () async {
        final manager = w.data.ckManager!;
        server.refused.add(pointerName('todos.app'));

        await expectLater(rotate(w, 'c.list.todos.app$_alice'),
            throwsA(isA<AtClientException>()));

        expect(deletedOf(ckOf(unpinned)), isNotEmpty,
            reason: 'nothing names it once its pointer is retired, so a '
                'retry could not find it to delete');
        expect(deletedOf(ckOf(pinned)), isEmpty,
            reason: 'its pointer still names it');
        expect(
            manager.cache
                .current(_alice, 'list.todos.app', sealedAt: 'list.todos.app'),
            isNull,
            reason: 'its pointer is retired, so nothing names it any more');
        expect(
            manager.cache
                .current(_alice, 'list.todos.app', sealedAt: 'todos.app')
                ?.ckKid,
            ckOf(pinned));
        expect(
            manager.isRetired(unpinned.key, 'list.todos.app', ckOf(unpinned)),
            isTrue,
            reason: 'its pointer was retired, so a write straight to the '
                'atServer under it is still refused');
        expect(manager.isRetired(pinned.key, 'list.todos.app', ckOf(pinned)),
            isFalse,
            reason: 'its pointer was not, so it stays usable');

        final next = AtKey.fromString('d.list.todos.app$_alice');
        await w.data.prepareForWrite(w.context, next, useRemoteAtServer: true);
        await w.data.encrypt(w.context, next, 'd');
        final cut = next.metadata.appMetadata!.additional!['ckKid'];
        expect(cut, allOf(isNotNull, isNot(ckOf(unpinned))),
            reason: 'a write straight to the atServer at list.todos.app '
                'cuts a fresh key rather than being refused under the '
                'retired one');

        server.refused.clear();
        await rotate(w, 'e.list.todos.app$_alice');
        expect(deletedOf(ckOf(pinned)), isNotEmpty,
            reason: 'the retry finds the key the failed rotation left');
      });

      test(
          'a local-first write prepared at another seal level before a '
          'deleting rotation is refused, saying the rotation retired its key',
          () async {
        final inFlight = AtKey.fromString('d.list.todos.app$_alice');
        await w.data
            .prepareForWrite(w.context, inFlight, sealToNamespace: 'todos.app');

        await rotate(w, 'c.list.todos.app$_alice');

        await expectLater(
            w.data.encrypt(w.context, inFlight, 'x'),
            throwsA(isA<AtEncryptionException>().having(
                (e) => e.message,
                'message',
                contains('a deleting rotation retired the one this write was '
                    'prepared under'))));
      });

      test(
          'collection keeps a key whose pointer for its seal level another '
          'process writes while the scan runs', () async {
        final sealLevels = pointerName('todos.app');
        final pointer = server.records.remove(sealLevels)!;
        server.duringScan = () => server.records[sealLevels] = pointer;

        final restarted = clientOf('w-eid', narrow, keys,
            collects: true, grace: Duration.zero);
        await restarted.data.ckManager!.collectUnused(restarted.context);

        expect(deletedOf(ckOf(pinned)), isEmpty,
            reason: 'the check made before deleting reads the pointer for the '
                "key's own seal level, todos.app");
      });
    });

    group(
        'Given the pointer at_client 4.1.0-rc.2 to 4.2.0 kept for a key '
        'sealed above its filing level', () {
      test(
          'a write after a restart does not take that key when the pointer '
          'for its seal level cannot be read', () async {
        final own = await XWingKeyPair.generate();
        final keys = holding({'todos.app': todos, 'list.todos.app': own});
        final w = clientOf('w-eid', narrow, keys);
        final pinned =
            await put(w, 'a.list.todos.app$_alice', sealTo: 'todos.app');
        final sealLevels = const CurrentCkPointer()
            .keyFor(w.client, _alice, 'list.todos.app', sealNs: 'todos.app')
            .toString();
        final filingLevels = const CurrentCkPointer()
            .keyFor(w.client, _alice, 'list.todos.app',
                sealNs: 'list.todos.app')
            .toString();
        server.records[filingLevels] = server.records[sealLevels]!;
        server.unreachable.add(sealLevels);

        final next = await put(
            clientOf('w-eid', narrow, keys), 'b.list.todos.app$_alice',
            sealTo: 'todos.app');

        expect(ckOf(next), isNot(ckOf(pinned)),
            reason: 'a pointer that could not be read may have been retired '
                'by a rotation that deleted its key, so nothing stands in for '
                'it');
        server.unreachable.clear();
        server.records.remove(sealLevels);
        final control = await put(
            clientOf('w-eid', narrow, keys), 'c.list.todos.app$_alice',
            sealTo: 'todos.app');
        expect(ckOf(control), ckOf(pinned),
            reason: 'the control: once the atServer answers that it holds no '
                'pointer for todos.app, the older pointer resumes its key');
      });

      test(
          'a deleting rotation leaves a key that pointer names for another '
          'seal level, once that level has moved on', () async {
        final own = await XWingKeyPair.generate();
        final keys = holding({'todos.app': todos, 'list.todos.app': own});
        final w = clientOf('w-eid', narrow, keys);
        final older =
            await put(w, 'a.list.todos.app$_alice', sealTo: 'todos.app');
        final sealLevels = const CurrentCkPointer()
            .keyFor(w.client, _alice, 'list.todos.app', sealNs: 'todos.app')
            .toString();
        final filingLevels = const CurrentCkPointer()
            .keyFor(w.client, _alice, 'list.todos.app',
                sealNs: 'list.todos.app')
            .toString();
        server.records[filingLevels] = server.records[sealLevels]!;
        final next = await XWingKeyPair.generate();
        (w.ring as InMemoryNskeyKeyRing).seedKeypair(_alice, 'todos.app',
            publicKey: next.publicKeyBytes, privateKey: next.privateKeyBytes);
        final current =
            await put(w, 'b.list.todos.app$_alice', sealTo: 'todos.app');
        expect(ckOf(current), isNot(ckOf(older)),
            reason: 'the premise: todos.app has a newer key');

        await rotate(clientOf('w-eid', narrow, (_) => w.ring),
            'c.list.todos.app$_alice');

        expect(server.deleted, contains(conveyanceName(ckOf(current))));
        expect(deletedOf(ckOf(older)), isEmpty,
            reason: 'the pointer at list.todos.app names a key whose record '
                'says todos.app, so it is not list.todos.app\'s current key; '
                'superseded, it goes with collection once its grace is over');
      });

      test(
          'a deleting rotation at the seal level of the key it names deletes '
          'it and retires that pointer too', () async {
        final list = await XWingKeyPair.generate();
        final keys =
            holding({'todos.app': todos}, advertised: {'list.todos.app': list});
        final e3 = clientOf('e3-eid', narrow, keys);
        final sealedAbove = await put(e3, 'a.list.todos.app$_alice');
        as42(e3);

        await rotate(
            clientOf('e3-eid', narrow, keys), 'b.list.todos.app$_alice');

        expect(server.deleted, contains(conveyanceName(ckOf(sealedAbove))),
            reason: 'the rotation at todos.app finds its key through the older '
                'pointer, whose record says todos.app');
        expect(await pointerFor(e3, 'list.todos.app', 'list.todos.app'), isNull,
            reason: 'and that pointer no longer names the deleted key');
      });

      test(
          'a deleting rotation retires the older pointer naming a key it '
          'resumed through it in the same process', () async {
        final list = await XWingKeyPair.generate();
        final keys =
            holding({'todos.app': todos}, advertised: {'list.todos.app': list});
        final e3 = clientOf('e3-eid', narrow, keys);
        final sealedAbove = await put(e3, 'a.list.todos.app$_alice');
        as42(e3);
        final again = clientOf('e3-eid', narrow, keys);
        final resumed = await put(again, 'b.list.todos.app$_alice');
        expect(ckOf(resumed), ckOf(sealedAbove),
            reason: 'the premise: it resumed the key through the older '
                'pointer, so the key is in memory when it rotates');

        await rotate(again, 'c.list.todos.app$_alice');

        expect(server.deleted, contains(conveyanceName(ckOf(sealedAbove))));
        expect(await pointerFor(e3, 'list.todos.app', 'list.todos.app'), isNull,
            reason: 'the older pointer names the deleted key, so it is '
                'retired even though the key was not read through it');
        server.deleted.clear();
        await rotate(
            clientOf('e3-eid', narrow, keys), 'd.list.todos.app$_alice');
        expect(deletedOf(ckOf(sealedAbove)), isEmpty,
            reason: 'a later rotation finds nothing naming it to delete again');
      });

      test(
          'a deleting rotation takes nothing from it for a level whose own '
          'pointer was retired', () async {
        final list = await XWingKeyPair.generate();
        final keys =
            holding({'todos.app': todos}, advertised: {'list.todos.app': list});
        final e3 = clientOf('e3-eid', narrow, keys);
        final older = await put(e3, 'a.list.todos.app$_alice');
        final sealLevels = const CurrentCkPointer()
            .keyFor(e3.client, _alice, 'list.todos.app', sealNs: 'todos.app')
            .toString();
        final filingLevels = const CurrentCkPointer()
            .keyFor(e3.client, _alice, 'list.todos.app',
                sealNs: 'list.todos.app')
            .toString();
        server.records[filingLevels] = server.records[sealLevels]!;
        final next = await XWingKeyPair.generate();
        (e3.ring as InMemoryNskeyKeyRing).seedKeypair(_alice, 'todos.app',
            publicKey: next.publicKeyBytes, privateKey: next.privateKeyBytes);
        await put(e3, 'b.list.todos.app$_alice');
        // NOTE: the retire lands and the successor's pointer does not, so the
        // pointer for todos.app is left retired.
        server.refusedAfter[sealLevels] = 1;
        await rotate(clientOf('e3-eid', narrow, (_) => e3.ring),
            'c.list.todos.app$_alice');
        expect(server.records[sealLevels]?.value, '{}',
            reason: 'the premise: the pointer for todos.app is retired');
        server.deleted.clear();

        await rotate(clientOf('e3-eid', narrow, (_) => e3.ring),
            'd.list.todos.app$_alice');

        expect(deletedOf(ckOf(older)), isEmpty,
            reason: 'a retired pointer names no key, so the older pointer does '
                'not stand in for it');
      });

      test('collection after a restart keeps the key it names', () async {
        final list = await XWingKeyPair.generate();
        final keys =
            holding({'todos.app': todos}, advertised: {'list.todos.app': list});
        final e3 = clientOf('e3-eid', narrow, keys);
        final first = await put(e3, 'a.list.todos.app$_alice');
        final named = await rotate(e3, 'b.list.todos.app$_alice',
            deleteSuperseded: false);
        as42(e3);

        final restarted = clientOf('e3-eid', narrow, keys,
            collects: true, grace: Duration.zero);
        await restarted.data.ckManager!.collectUnused(restarted.context);

        expect(deletedOf(ckOf(first)), isNotEmpty,
            reason: 'the control: the superseded key no pointer names goes');
        expect(deletedOf(named.ckKid), isEmpty,
            reason: 'the key only the older pointer names is kept');
      });
    });

    test(
        "collection reads a share key's seal level from the recipient's record, "
        'not its sibling copy', () async {
      final bobTodos = await XWingKeyPair.generate();
      final bobList = await XWingKeyPair.generate();
      final own = await XWingKeyPair.generate();
      final w = clientOf('w-eid', narrow, (_) {
        final ring = InMemoryNskeyKeyRing()
          ..seedKeypair(_alice, 'list.todos.app',
              publicKey: own.publicKeyBytes, privateKey: own.privateKeyBytes)
          ..seedPublicOnly(_bob, 'todos.app',
              publicKey: bobTodos.publicKeyBytes)
          ..seedPublicOnly(_bob, 'list.todos.app',
              publicKey: bobList.publicKeyBytes);
        return ring;
      }, collects: true);
      server.siblingCopiesFirst = true;
      const share = '$_bob:x.list.todos.app$_alice';
      final pinned = await put(w, share, sealTo: 'todos.app');
      final oldest = await put(w, share);
      final unpinned = await rotate(w, share, deleteSuperseded: false);
      await w.data.ckManager!.idle;
      expect(
          server.records['$_bob:${ckOf(pinned)}.__ck.list.todos.app$_alice']!
              .key.metadata.appMetadata!.additional!['ns'],
          'todos.app',
          reason: "the premise: the recipient's record says todos.app");
      expect(
          server.records['${ckOf(pinned)}.__ck.list.todos.app$_alice']!.key
              .metadata.appMetadata!.additional!['ns'],
          'list.todos.app',
          reason: "and its sibling copy says alice's own level");
      cutAgo(ckOf(oldest), 'list.todos.app', const Duration(days: 150));
      cutAgo(ckOf(pinned), 'list.todos.app', const Duration(days: 100));
      cutAgo(unpinned.ckKid, 'list.todos.app', const Duration(days: 99));
      final next = await XWingKeyPair.generate();
      (w.ring as InMemoryNskeyKeyRing)
          .seedPublicOnly(_bob, 'todos.app', publicKey: next.publicKeyBytes);

      final replacing = await put(w, share, sealTo: 'todos.app');
      await w.data.ckManager!.idle;
      await w.data.ckManager!.collectUnused(w.context);

      expect(ckOf(replacing), isNot(ckOf(pinned)),
          reason: "the premise: bob's new key replaced the share's key");
      expect(deletedOf(ckOf(oldest)), isNotEmpty,
          reason: 'the control: a key superseded at its own level 99 days ago '
              'is collected');
      expect(deletedOf(ckOf(pinned)), isEmpty,
          reason: 'the key replaced at todos.app just now is kept for its '
              'grace');
    });

    test(
        'a write straight to the atServer queued behind a replacement at one '
        "seal level, with a cut at another between them, takes the "
        "replacement's key", () async {
      final own = await XWingKeyPair.generate();
      String? stale;
      final w = clientOf(
          'w-eid', narrow, holding({'todos.app': todos, 'list.todos.app': own}),
          ckRotationPolicy: (context) async => context.ckKid == stale);
      stale = ckOf(await put(w, 'a.list.todos.app$_alice'));
      final first = AtKey.fromString('b.list.todos.app$_alice');
      final between = AtKey.fromString('c.list.todos.app$_alice');
      final queued = AtKey.fromString('d.list.todos.app$_alice');

      // NOTE: the replacing cut is held before it makes its key current, so
      // the cut at todos.app queues behind it and the write at
      // list.todos.app, still finding the replaced key, queues behind both.
      final park = server.parkNextConveyance();
      final replacing =
          w.data.prepareForWrite(w.context, first, useRemoteAtServer: true);
      await park.reached;
      final cutBetween = w.data.prepareForWrite(w.context, between,
          sealToNamespace: 'todos.app', useRemoteAtServer: true);
      // NOTE: enough turns of the event queue for a write's preparation to
      // reach the cut queue, which has no signal of its own.
      await pumpEventQueue(times: 500);
      final cutQueued =
          w.data.prepareForWrite(w.context, queued, useRemoteAtServer: true);
      await pumpEventQueue(times: 500);
      park.release.complete();
      await Future.wait([replacing, cutBetween, cutQueued]);
      final written = [
        for (final key in [first, between, queued])
          (key: key, ciphertext: await w.data.encrypt(w.context, key, 'x'))
      ];

      expect(ckOf(written[0]), isNot(stale),
          reason: 'the premise: the policy replaced the key');
      expect(
          about(conveyanceOf(written[1], 'list.todos.app'))['ns'], 'todos.app');
      expect(ckOf(written[2]), ckOf(written[0]),
          reason: 'the queued write at list.todos.app takes the key that '
              'replaced the one it found, not the one cut at todos.app, and '
              'cuts no third');
    });

    test(
        "replacing one seal level's key does not make it count as superseded "
        "from the cut of another level's key", () async {
      final own = await XWingKeyPair.generate();
      final w = clientOf(
          'w-eid', narrow, holding({'todos.app': todos, 'list.todos.app': own}),
          collects: true);
      final pinned =
          await put(w, 'a.list.todos.app$_alice', sealTo: 'todos.app');
      final oldest = await put(w, 'b.list.todos.app$_alice');
      final unpinned =
          await rotate(w, 'c.list.todos.app$_alice', deleteSuperseded: false);
      await w.data.ckManager!.idle;
      cutAgo(ckOf(oldest), 'list.todos.app', const Duration(days: 150));
      cutAgo(ckOf(pinned), 'list.todos.app', const Duration(days: 100));
      cutAgo(unpinned.ckKid, 'list.todos.app', const Duration(days: 99));
      final next = await XWingKeyPair.generate();
      (w.ring as InMemoryNskeyKeyRing).seedKeypair(_alice, 'todos.app',
          publicKey: next.publicKeyBytes, privateKey: next.privateKeyBytes);

      final replacing =
          await put(w, 'd.list.todos.app$_alice', sealTo: 'todos.app');
      await w.data.ckManager!.idle;
      await w.data.ckManager!.collectUnused(w.context);

      expect(ckOf(replacing), isNot(ckOf(pinned)),
          reason: 'the premise: the new generation replaced the key');
      expect(deletedOf(ckOf(oldest)), isNotEmpty,
          reason: 'the control: a key superseded at its own level 99 days '
              'ago is collected');
      expect(deletedOf(ckOf(pinned)), isEmpty,
          reason: 'the key replaced at todos.app just now, which a '
              'notification may still cite, is kept for its grace');
    });

    test(
        'the own generations current in a filing level are those of its keys '
        'at every seal level, and only those', () {
      final cache = ContentKeyCache();
      cache.putAsCurrent(
          _bob, 'list.todos.app', ContentKey(Uint8List(32)), 'nskey-1',
          ownNskeyKid: 'own-1', sealedAt: 'todos.app');

      expect(cache.currentOwnNskeyKidsIn('list.todos.app'), contains('own-1'));
      expect(cache.currentOwnNskeyKidsIn('todos.app'), isEmpty,
          reason: 'a key filed at list.todos.app rests on nothing filed at '
              'todos.app');
    });
  });
}
