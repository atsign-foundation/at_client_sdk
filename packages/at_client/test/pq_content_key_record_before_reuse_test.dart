import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_client/src/crypto/encrypted_send_metadata.dart';
import 'package:at_client/src/service/sync_service_impl.dart';
import 'package:at_client/src/storage/memory/memory_at_key_value_store.dart';
import 'package:at_client/src/sync/at_sync_queue.dart';
import 'package:at_client/src/transformer/request_transformer/put_request_transformer.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/memory_sync_queue.dart';
import 'test_utils/mocks.dart';

/// @alice's atServer, which every enrollment of alice writes to and bob reads
/// from: each record as the update command left it.
class _AtServer {
  final Map<String, ({Metadata metadata, String value})> records = {};

  /// Every update command an enrollment sent, in order.
  final List<String> updates = [];

  /// Whether a connection to it fails.
  bool offline = false;

  /// Whether it refuses every update to a conveyance record.
  bool refusesConveyances = false;
}

/// A client of one atSign: its own local storage and sync queue, content key
/// cache and providers, over the shared [_AtServer].
class _Client {
  final MockAtClient client;
  final CryptoContext context;
  final NskeyProvider nskey;
  final SymmetricAesGcmProvider data;
  final MemoryAtKeyValueStore store;
  final AtSyncQueue queue;
  final LocalSecondary local;

  _Client(this.client, this.context, this.nskey, this.data, this.store,
      this.queue, this.local);
}

/// A write as its reader receives it.
typedef _Written = ({AtKey key, String cipher});

/// A write that goes straight to the atServer never cites a content key the
/// atServer does not yet hold.
///
/// Each enrollment keeps its own local storage and sync queue, as a
/// `LocalSecondary` over an in-memory keystore, and shares one atServer. A
/// put runs the production put transformer, then goes to that local
/// secondary, which files and enqueues it, or to the atServer as the update
/// command it built. A local-first record is on the atServer only once
/// [pushSync] has run. A notify, and a put sent straight to the atServer, are
/// modelled as the write they prepare: `prepareForWrite` with the remote route
/// and then `encrypt`.
///
/// Catalogue: features/at_client/pq_content_key_record_before_reuse.feature
void main() {
  const alice = '@alice';
  const bob = '@bob';
  const todos = 'todos';

  late XWingKeyPair aliceTodos;
  late XWingKeyPair bobTodos;
  late _AtServer server;

  setUpAll(() async {
    aliceTodos = await XWingKeyPair.generate();
    bobTodos = await XWingKeyPair.generate();
    registerFallbackValue(AtKey());
  });

  setUp(() => server = _AtServer());

  /// A client of [atSign] enrolled as [enrollmentId]; [restartOf] reuses that
  /// client's local storage and sync queue, as a restart finds them.
  _Client connect(String atSign,
      {String enrollmentId = 'e1', _Client? restartOf}) {
    final cache = ContentKeyCache();
    final ring = InMemoryNskeyKeyRing()
      ..seedPublicOnly(bob, todos, publicKey: bobTodos.publicKeyBytes);
    if (atSign == alice) {
      ring.seedKeypair(alice, todos,
          publicKey: aliceTodos.publicKeyBytes,
          privateKey: aliceTodos.privateKeyBytes);
    } else {
      ring
        ..seedKeypair(bob, todos,
            publicKey: bobTodos.publicKeyBytes,
            privateKey: bobTodos.privateKeyBytes)
        ..seedPublicOnly(alice, todos, publicKey: aliceTodos.publicKeyBytes);
    }
    final nskey = NskeyProvider(keyRing: ring, cache: cache);
    final manager = CkManager(cache: cache, keyRing: ring);
    final client = MockAtClient(posture: PqPosture.pqActive);
    when(() => client.getCurrentAtSign()).thenReturn(atSign);
    when(() => client.enrollmentId).thenReturn(enrollmentId);
    client.getPreferences().crypto = CryptoConfig(
        defaultProviderId: symmetricAesGcmCryptoProviderId, providers: [nskey]);
    final context = CryptoContext(atClient: client);

    // NOTE: the local secondary's own client holds no enrollment id, so its
    // grant check passes every write; grants are not what is under test.
    final owner = MockAtClient();
    when(() => owner.getCurrentAtSign()).thenReturn(atSign);
    when(() => owner.enrollmentId).thenReturn(null);
    when(() => owner.syncService).thenReturn(MockSyncService());
    final store = restartOf?.store ?? MemoryAtKeyValueStore(atSign);
    final queue = restartOf?.queue ?? memorySyncQueue(atSign);
    final local = LocalSecondary(owner, keyStore: store, syncQueue: queue);
    when(() => client.getLocalSecondary()).thenReturn(local);

    when(() => client.put(any(), any(),
            putRequestOptions: any(named: 'putRequestOptions')))
        .thenAnswer((inv) async {
      final key = inv.positionalArguments[0] as AtKey;
      final options =
          inv.namedArguments[#putRequestOptions] as PutRequestOptions;
      if (options.shouldEncrypt || !options.alreadyEncrypted) {
        key.metadata = metadataForEncryptedSend(key.metadata);
      }
      final builder =
          await (PutRequestTransformer()..atClient = client).transform(
              Tuple<AtKey, dynamic>()
                ..one = key
                ..two = inv.positionalArguments[1],
              requestOptions: options);
      if (!options.useRemoteAtServer) {
        await local.executeVerb(builder);
        return true;
      }
      if (server.offline) throw AtConnectException('offline');
      final name = builder.buildKey();
      if (server.refusesConveyances && name.contains('.__ck.')) {
        throw AtClientException('AT0003', 'refused $name');
      }
      server.updates.add(builder.buildCommand().trim());
      server.records[name] =
          (metadata: builder.atKey.metadata, value: builder.value as String);
      return true;
    });

    Future<AtValue> serve(Invocation inv) async {
      final name = (inv.positionalArguments[0] as AtKey).toString();
      final options =
          inv.namedArguments[#getRequestOptions] as GetRequestOptions?;
      final ({Metadata metadata, String value})? held;
      if (options?.useRemoteAtServer ?? false) {
        if (server.offline) throw AtConnectException('offline');
        held = server.records[name];
      } else {
        final stored = await store.get(name).catchError((_) => null);
        held = stored == null
            ? null
            : (
                metadata: stored.metaData!.toCommonsMetadata(),
                value: stored.data as String
              );
      }
      if (held == null) throw AtKeyNotFoundException(name);
      if (name.contains('.__ck.')) {
        await nskey.decrypt(
            context,
            AtKey.fromString(name)
              ..metadata.appMetadata = held.metadata.appMetadata,
            held.value);
      }
      return AtValue()..value = held.value;
    }

    when(() => client.get(any())).thenAnswer(serve);
    when(() => client.get(any(),
        getRequestOptions: any(named: 'getRequestOptions'))).thenAnswer(serve);

    return _Client(
        client,
        context,
        nskey,
        SymmetricAesGcmProvider(cache: cache, ckManager: manager),
        store,
        queue,
        local);
  }

  AtKey own(String name) => AtKey()
    ..key = name
    ..namespace = todos
    ..sharedBy = alice
    ..metadata = Metadata();

  Future<_Written> write(_Client c, AtKey key, String text,
      {required bool remote}) async {
    await c.data.prepareForWrite(c.context, key, useRemoteAtServer: remote);
    return (key: key, cipher: await c.data.encrypt(c.context, key, text));
  }

  Future<String> open(_Client c, _Written w) => c.data.decrypt(
      c.context,
      AtKey.fromString(w.key.toString())
        ..metadata.appMetadata = w.key.metadata.appMetadata,
      w.cipher);

  String ckKidOf(_Written w) =>
      w.key.metadata.appMetadata!.additional!['ckKid'] as String;

  /// What [c]'s sync would push: every queued record, as local storage holds
  /// it, taken off the queue.
  Future<void> pushSync(_Client c) async {
    for (final name in await c.local.peekSyncQueue()) {
      final stored = (await c.store.get(name))!;
      server.records[name] = (
        metadata: stored.metaData!.toCommonsMetadata(),
        value: stored.data as String
      );
      await c.local.removeFromSyncQueue(name);
    }
  }

  /// The update command [c]'s sync would send for the record [name], built
  /// as sync builds it from local storage.
  Future<String> syncCommandFor(_Client c, String name) async {
    final stored = (await c.store.get(name))!;
    return 'update${SyncServiceImpl.metadataToString(stored.metaData)}:$name '
        '${stored.data}';
  }

  test('A notify straight after a local-first put opens on another enrollment',
      () async {
    final e1 = connect(alice);
    final e2 = connect(alice, enrollmentId: 'e2');
    final put = await write(e1, own('x'), 'x', remote: false);
    final record = '${ckKidOf(put)}.__ck.todos@alice';
    expect(await e1.local.peekSyncQueue(), contains(record),
        reason: 'positive control: the put filed its content key\'s record '
            'local-first, and the sync queue holds it under this name');
    expect(server.records.keys, isNot(contains(record)),
        reason: 'the record is not on the atServer before E1\'s sync runs');
    final sent = await syncCommandFor(e1, record);

    final notified =
        await write(e1, own('y')..sharedWith = alice, 'y', remote: true);

    expect(ckKidOf(notified), ckKidOf(put),
        reason: 'A notify straight after a local-first put opens on another '
            'enrollment: the notify reuses the key the put cut');
    expect(await open(e2, notified), 'y',
        reason: 'A notify straight after a local-first put opens on another '
            'enrollment: E2 opens it before E1\'s sync runs');
    expect(server.updates.where((u) => u.contains('.__ck.')), [sent],
        reason: 'A notify straight after a local-first put opens on another '
            'enrollment: the record reached the atServer once, as the update '
            'sync would send from local storage');
    expect(await e1.local.readSyncQueueEntry(record), isNull,
        reason: 'A notify straight after a local-first put opens on another '
            'enrollment: the record that went is off the sync queue');
  });

  test(
      'A put to the atServer straight after a local-first put opens on '
      'another enrollment', () async {
    final e1 = connect(alice);
    final e2 = connect(alice, enrollmentId: 'e2');
    final first = await write(e1, own('x'), 'x', remote: false);

    final second = await write(e1, own('y'), 'y', remote: true);

    expect(ckKidOf(second), ckKidOf(first),
        reason: 'A put to the atServer straight after a local-first put opens '
            'on another enrollment: the put reuses the key');
    expect(await open(e2, second), 'y',
        reason: 'A put to the atServer straight after a local-first put opens '
            'on another enrollment: E2 reads y.todos@alice before E1\'s sync '
            'runs');
  });

  test('A notify to bob straight after a local-first share opens for bob',
      () async {
    final e1 = connect(alice);
    final bobsClient = connect(bob, enrollmentId: 'bob');
    final shared =
        await write(e1, own('x')..sharedWith = bob, 'x', remote: false);
    final record = '$bob:${ckKidOf(shared)}.__ck.todos@alice';
    expect(await e1.local.peekSyncQueue(), contains(record),
        reason: 'positive control: the share filed bob\'s record local-first');

    final notified =
        await write(e1, own('y')..sharedWith = bob, 'y', remote: true);

    expect(ckKidOf(notified), ckKidOf(shared),
        reason: 'A notify to bob straight after a local-first share opens for '
            'bob: the notify reuses the key the share cut');
    expect(await open(bobsClient, notified), 'y',
        reason: 'A notify to bob straight after a local-first share opens for '
            'bob: bob opens it before E1\'s sync runs');
  });

  test('The same holds after the writer restarts before its sync runs',
      () async {
    final before = connect(alice);
    final e2 = connect(alice, enrollmentId: 'e2');
    final put = await write(before, own('x'), 'x', remote: false);
    final e1 = connect(alice, restartOf: before);

    final notified =
        await write(e1, own('y')..sharedWith = alice, 'y', remote: true);

    expect(ckKidOf(notified), ckKidOf(put),
        reason: 'The same holds after the writer restarts before its sync '
            'runs: the restarted E1 resumes the key the put cut');
    expect(await open(e2, notified), 'y',
        reason: 'The same holds after the writer restarts before its sync '
            'runs: E2 opens the notification before E1\'s sync runs');
  });

  test(
      'Once the key\'s record has reached the atServer, a notify reuses the '
      'key as before', () async {
    final e1 = connect(alice);
    final put = await write(e1, own('x'), 'x', remote: false);
    final record = '${ckKidOf(put)}.__ck.todos@alice';
    expect(await e1.local.peekSyncQueue(), contains(record),
        reason: 'positive control: the record was queued under this name '
            'before the push');
    await pushSync(e1);
    expect(server.records.keys, contains(record));
    final writtenBefore = server.updates.length;

    final notified =
        await write(e1, own('y')..sharedWith = alice, 'y', remote: true);

    expect(ckKidOf(notified), ckKidOf(put),
        reason: 'Once the key\'s record has reached the atServer, a notify '
            'reuses the key as before: it cites the same content key');
    expect(server.updates.skip(writtenBefore), isEmpty,
        reason: 'Once the key\'s record has reached the atServer, a notify '
            'reuses the key as before: nothing more is written');
  });

  test('Local-first writes still work offline', () async {
    server.offline = true;
    final e1 = connect(alice);

    final x = await write(e1, own('x'), 'x', remote: false);
    final y = await write(e1, own('y'), 'y', remote: false);

    expect(await open(e1, x), 'x',
        reason: 'Local-first writes still work offline: x.todos@alice opens '
            'on E1');
    expect(await open(e1, y), 'y',
        reason: 'Local-first writes still work offline: y.todos@alice opens '
            'on E1');
    expect(server.updates, isEmpty);
  });

  test(
      'a put to the atServer fails when the record of the key it would cite '
      'cannot reach the atServer', () async {
    final e1 = connect(alice);
    await write(e1, own('x'), 'x', remote: false);
    server.refusesConveyances = true;

    await expectLater(write(e1, own('y'), 'y', remote: true),
        throwsA(isA<AtClientException>()),
        reason: 'a write that goes straight to the atServer must not go out '
            'citing a key whose record the atServer refused');
  });
}
