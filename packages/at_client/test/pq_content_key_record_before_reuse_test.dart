import 'dart:async';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client_io.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_client/src/client/pq_startup_gates.dart' show PqStartupGates;
import 'package:at_client/src/crypto/encrypted_send_metadata.dart';
import 'package:at_client/src/crypto/nskey/nskey_records.dart'
    show currentCkPointerRecordName;
import 'package:at_client/src/crypto/nskey/start_up_seeding.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_client/src/service/sync_service_impl.dart';
import 'package:at_client/src/storage/memory/memory_at_key_value_store.dart';
import 'package:at_client/src/sync/at_sync_queue.dart';
import 'package:at_client/src/transformer/request_transformer/notify_request_transformer.dart';
import 'package:at_client/src/transformer/request_transformer/put_request_transformer.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show AtData, CommitOp;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'support/notify_rig.dart' show IdleMonitor;
import 'test_utils/memory_sync_queue.dart';
import 'test_utils/mocks.dart';
import 'test_utils/no_keys.dart';
import 'test_utils/transport.dart';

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

  /// While set, an update to a conveyance record completes [conveyanceHeld]
  /// and waits for it.
  Completer<void>? holdConveyance;
  final Completer<void> conveyanceHeld = Completer<void>();

  /// While set, the next update to a content key pointer completes
  /// [pointerHeld] and waits for it, then fails when [failHeldPointer] is set.
  Completer<void>? holdPointer;
  final Completer<void> pointerHeld = Completer<void>();
  bool failHeldPointer = false;

  /// Stores [builder]'s update as the atServer would, and answers it.
  Future<bool> update(UpdateVerbBuilder builder) async {
    if (offline) throw AtConnectException('offline');
    final name = builder.buildKey();
    final pointerHold = holdPointer;
    if (pointerHold != null && name.startsWith(currentCkPointerRecordName)) {
      holdPointer = null;
      pointerHeld.complete();
      await pointerHold.future;
      if (failHeldPointer) throw AtConnectException('pointer update failed');
    }
    if (name.contains('.__ck.')) {
      if (refusesConveyances) {
        throw AtClientException('AT0003', 'refused $name');
      }
      final hold = holdConveyance;
      if (hold != null) {
        holdConveyance = null;
        conveyanceHeld.complete();
        await hold.future;
      }
    }
    updates.add(builder.buildCommand().trim());
    records[name] =
        (metadata: builder.atKey.metadata, value: builder.value as String);
    return true;
  }
}

/// A local secondary whose next sync-queue read, once [hold] is set, waits
/// for it after completing [reached], and whose enrollment holds [grants].
class _HoldingLocalSecondary extends LocalSecondary {
  _HoldingLocalSecondary(String atSign,
      {required super.keyStore, required super.syncQueue, this.grants})
      : super(
            atSign: atSign.toAtsign(),
            atKeysIo: noKeysFor(atSign),
            enrollmentId: () => null,
            remoteSecondary: () => null,
            requestSync: () {},
            isStopped: () => false);

  final Map<String, String>? grants;
  Completer<void>? hold;
  final Completer<void> reached = Completer<void>();

  @override
  Future<Enrollment?> getEnrollmentDetails() async {
    final held = grants;
    return held == null ? null : enrollmentHolding(held);
  }

  @override
  Future<SyncQueueEntry?> readSyncQueueEntry(String atKey) async {
    final waiting = hold;
    if (waiting != null) {
      hold = null;
      reached.complete();
      await waiting.future;
    }
    return super.readSyncQueueEntry(atKey);
  }
}

/// Local storage whose next read of a conveyance record, once [hold] is set,
/// reads the record, completes [reached] and waits for [hold] before answering.
class _HoldingStore extends MemoryAtKeyValueStore {
  _HoldingStore(super.atSign);

  Completer<void>? hold;
  final Completer<void> reached = Completer<void>();

  @override
  Future<AtData?> get(String key) async {
    final held = await super.get(key);
    final waiting = hold;
    if (waiting != null && key.contains('.__ck.')) {
      hold = null;
      reached.complete();
      await waiting.future;
    }
    return held;
  }
}

/// A content key rotation policy that keeps every key, and that, once [hold]
/// is set, waits for it the next time it is asked after completing [reached].
class _HoldingPolicy {
  Completer<void>? hold;
  final Completer<void> reached = Completer<void>();

  Future<bool> call(CkRotationContext ck) async {
    final waiting = hold;
    if (waiting != null) {
      hold = null;
      reached.complete();
      await waiting.future;
    }
    return false;
  }
}

/// A client of one atSign: its own local storage and sync queue, content key
/// cache and providers, over the shared [_AtServer].
class _Client {
  final MockAtClient client;
  final CryptoContext context;
  final InMemoryNskeyKeyRing ring;
  final NskeyProvider nskey;
  final SymmetricAesGcmProvider data;
  final _HoldingStore store;
  final AtSyncQueue queue;
  final _HoldingLocalSecondary local;
  final _HoldingPolicy policy;

  _Client(this.client, this.context, this.ring, this.nskey, this.data,
      this.store, this.queue, this.local, this.policy);

  CkManager get manager => data.ckManager!;
}

/// A write as its reader receives it.
typedef _Written = ({AtKey key, String cipher});

/// A write that goes straight to the atServer does not cite a content key
/// while its record is still waiting in this client's sync queue.
///
/// Each enrollment keeps its own local storage and sync queue, as a
/// `LocalSecondary` over an in-memory keystore, and shares one atServer. A
/// put runs the production put transformer, then goes to that local
/// secondary, which files and enqueues it, or to the atServer as the update
/// command it built, and throws as a real client's put does. A local-first record is on the atServer only once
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
  /// client's local storage and sync queue, as a restart finds them. With
  /// [grants], start-up has finished seeding them and the enrollment holds
  /// them.
  _Client connect(String atSign,
      {String enrollmentId = 'e1',
      _Client? restartOf,
      Map<String, String>? grants}) {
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
    final policy = _HoldingPolicy();
    final manager =
        CkManager(cache: cache, keyRing: ring, ckRotationPolicy: policy.call);
    if (grants != null) {
      manager.startUpSeeding = StartUpSeeding()
        ..seeding(grants.keys.toSet())
        ..finish();
    }
    final data = SymmetricAesGcmProvider(cache: cache, ckManager: manager);
    final client = MockAtClient(posture: PqPosture.pqActive);
    when(() => client.getCurrentAtSign()).thenReturn(atSign);
    when(() => client.enrollmentId).thenReturn(enrollmentId);
    client.getPreferences().crypto =
        CryptoConfig(defaultProviderId: data.id, providers: [data, nskey]);
    final context = CryptoContext(atClient: client);
    // NOTE: a replacing cut starts a collection that waits for sync to catch
    // up, which it never does here.
    final sync = MockSyncService();
    when(() => client.syncService).thenReturn(sync);
    when(sync.isInSync).thenAnswer((_) async => false);
    when(sync.waitUntilCaughtUp).thenAnswer((_) => Completer<void>().future);

    // NOTE: the local secondary holds no enrollment id, so its grant check
    // passes every write; grants are not what is under test.
    final store = restartOf?.store ?? _HoldingStore(atSign);
    final queue = restartOf?.queue ?? memorySyncQueue(atSign);
    final local = _HoldingLocalSecondary(atSign,
        keyStore: store, syncQueue: queue, grants: grants);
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
      try {
        if (!options.useRemoteAtServer) {
          await local.executeVerb(builder);
          return true;
        }
        return await server.update(builder);
      } on AtException catch (e) {
        throw AtExceptionManager.createException(e);
      }
    });

    when(() => client.delete(any(),
            deleteRequestOptions: any(named: 'deleteRequestOptions')))
        .thenAnswer((inv) async {
      final key = inv.positionalArguments[0] as AtKey;
      final options =
          inv.namedArguments[#deleteRequestOptions] as DeleteRequestOptions?;
      if (options?.useRemoteAtServer ?? false) {
        server.records.remove(key.toString());
      } else {
        await local.executeVerb(DeleteVerbBuilder()..atKey = key);
      }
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
      return AtValue()
        ..value = held.value
        ..metadata = held.metadata;
    }

    when(() => client.get(any())).thenAnswer(serve);
    when(() => client.get(any(),
        getRequestOptions: any(named: 'getRequestOptions'))).thenAnswer(serve);

    return _Client(
        client, context, ring, nskey, data, store, queue, local, policy);
  }

  AtKey own(String name, {String namespace = todos}) => AtKey()
    ..key = name
    ..namespace = namespace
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

  final retired = isA<AtEncryptionException>().having(
      (e) => e.message, 'message', contains('was retired by a rotation'));

  String ckKidOf(_Written w) =>
      w.key.metadata.appMetadata!.additional!['ckKid'] as String;

  /// What [c]'s sync would push, on a connection of its own: every queued
  /// write, an update as local storage holds it, taken off the queue.
  Future<void> pushSync(_Client c) async {
    for (final name in await c.local.peekSyncQueue()) {
      if ((await c.local.readSyncQueueEntry(name))!.op == SyncQueueOp.delete) {
        server.records.remove(name);
      } else {
        final stored = (await c.store.get(name))!;
        server.records[name] = (
          metadata: stored.metaData!.toCommonsMetadata(),
          value: stored.data as String
        );
      }
      await c.local.removeFromSyncQueue(name);
    }
  }

  /// The conveyance updates the atServer has received.
  Iterable<String> conveyanceUpdates() =>
      server.updates.where((u) => u.contains('.__ck.'));

  /// A real client for alice over [c]'s providers, local storage in memory,
  /// and the shared atServer.
  Future<AtClientImpl> realClient(_Client c) async {
    final remote = MockRemoteSecondary();
    when(() => remote.executeVerb(any())).thenAnswer((inv) async {
      final builder = inv.positionalArguments.first;
      if (builder is UpdateVerbBuilder) {
        await server.update(builder);
        return 'data:1';
      }
      throw AtKeyNotFoundException('no answer for ${builder.runtimeType}');
    });
    final preference = AtClientPreference(
        posture: PqPosture.pqActive,
        pqStartupGates: const PqStartupGates.inert())
      ..namespace = todos
      ..crypto = CryptoConfig(
          defaultProviderId: c.data.id,
          providers: [c.data, c.nskey],
          keyRing: c.ring);
    final built = await AtClientImpl.create(alice, todos, preference,
            lookUps: loopbackLookUps(),
            secondaryAddressFinder: defaultAtDirectory,
            atKeysIo: noKeysFor(alice),
            remoteSecondary: remote,
            storage:
                InMemoryAtClientStorage(atSign: alice, closedByClient: true))
        as AtClientImpl;
    addTearDown(built.stop);
    built.syncService = MockSyncService();
    await built.pqBootstrap?.startupComplete;
    c.manager.rotateOwnNamespaceKeyIfAsked = null;
    return built;
  }

  PutRequestOptions straight() => PutRequestOptions()..useRemoteAtServer = true;

  /// The value the atServer holds at [name], as [c] opens it.
  Future<String> openHeld(_Client c, String name) {
    final held = server.records[name]!;
    return c.data.decrypt(
        c.context,
        AtKey.fromString(name)
          ..metadata.appMetadata = held.metadata.appMetadata,
        held.value);
  }

  /// The update command sync builds for the record [name] stored as [stored],
  /// without the times it states.
  String syncCommandOf(String name, AtData stored) => 'update'
      '${SyncServiceImpl.metadataToString(stored.metaData, statingTimes: false)}'
      ':$name ${stored.data}';

  /// The update command [c]'s sync would send for the record [name].
  Future<String> syncCommandFor(_Client c, String name) async =>
      syncCommandOf(name, (await c.store.get(name))!);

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
    final sent = await syncCommandFor(e1, record);

    final notified =
        await write(e1, own('y')..sharedWith = bob, 'y', remote: true);

    expect(ckKidOf(notified), ckKidOf(shared),
        reason: 'A notify to bob straight after a local-first share opens for '
            'bob: the notify reuses the key the share cut');
    expect(await open(bobsClient, notified), 'y',
        reason: 'A notify to bob straight after a local-first share opens for '
            'bob: bob opens it before E1\'s sync runs');
    expect(conveyanceUpdates().where((u) => u.contains(record)), [sent],
        reason: 'A notify to bob straight after a local-first share opens for '
            'bob: bob\'s record reached the atServer once, as sync would '
            'send it');
    expect(await e1.local.readSyncQueueEntry(record), isNull);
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

  group('a put to the atServer fails, its record left queued, when the record',
      () {
    for (final (why, cut, cause) in [
      ('is refused', () => server.refusesConveyances = true, 'refused'),
      ('cannot be sent', () => server.offline = true, 'offline'),
    ]) {
      test(why, () async {
        final client = await realClient(connect(alice));
        await client.put(own('x'), 'x');
        final local = client.getLocalSecondary()!;
        final record = (await local.peekSyncQueue())
            .singleWhere((name) => name.contains('.__ck.'));
        cut();

        await expectLater(
            client.put(own('y'), 'y', putRequestOptions: straight()),
            throwsA(isA<AtClientException>()
                .having(
                    (e) => e.message,
                    'message',
                    contains('could not be written to the atServer, so the '
                        'write was not sent'))
                .having((e) => e.message, 'message', contains(cause))),
            reason: 'a write that goes straight to the atServer must not go '
                'out citing a key whose record did not get there');
        expect(await local.readSyncQueueEntry(record), isNotNull,
            reason: 'the record is still queued for sync to push');
        expect(conveyanceUpdates(), isEmpty);
        expect(server.records.keys, isNot(contains('y.todos@alice')));
      });
    }
  });

  /// What the ask for a notification's status meets while the atServer
  /// cannot be reached.
  final statusFailure = AtConnectException('notify:status could not reach '
      'the atServer: offline');

  /// Every `notify:` command the atServer was sent.
  late List<String> notifies;

  /// Every `notify:status` the atServer was asked.
  late List<String> statusAsks;

  /// A real client for alice over [c], its local-first put of x.todos@alice
  /// done, with a notification service whose atServer, while
  /// [_AtServer.offline], fails every `notify:` and `notify:status`.
  Future<(AtClientImpl, NotificationServiceImpl)> afterLocalFirstPut(
      _Client c) async {
    notifies = [];
    statusAsks = [];
    final client = await realClient(c);
    final remote = client.getRemoteSecondary() as MockRemoteSecondary;
    when(() => remote.executeVerb(any())).thenAnswer((inv) async {
      final builder = inv.positionalArguments.first;
      if (builder is UpdateVerbBuilder) {
        await server.update(builder);
        return 'data:1';
      }
      if (builder is NotifyVerbBuilder) {
        notifies.add(builder.buildCommand());
        if (server.offline) throw AtConnectException('offline');
        return 'data:${builder.id}';
      }
      if (builder is NotifyStatusVerbBuilder) {
        statusAsks.add(builder.buildCommand());
        if (server.offline) throw statusFailure;
        return 'data:delivered';
      }
      throw AtKeyNotFoundException('no answer for ${builder.runtimeType}');
    });
    when(() => remote.executeCommand(any(), auth: any(named: 'auth')))
        .thenAnswer((inv) async {
      final command = inv.positionalArguments.first as String;
      if (!command.startsWith('notify:')) {
        throw StateError('no atServer answer for $command');
      }
      notifies.add(command);
      if (server.offline) throw AtConnectException('offline');
      return 'data:1';
    });
    final finder = MockSecondaryAddressFinder();
    when(() => finder.findSecondary(any()))
        .thenAnswer((_) async => SecondaryAddress('127.0.0.1', 1));
    final service = await NotificationServiceImpl.create(client,
        monitor: IdleMonitor(),
        secondaryAddressFinder: finder) as NotificationServiceImpl;
    addTearDown(service.stop);
    await client.put(own('x'), 'x');
    return (client, service);
  }

  /// The record of the content key x.todos@alice was written under, waiting
  /// in [client]'s sync queue.
  Future<String> queuedRecord(AtClientImpl client) async =>
      (await client.getLocalSecondary()!.peekSyncQueue())
          .singleWhere((name) => name.contains('.__ck.'));

  NotificationParams toAlice(String id) => NotificationParams.forUpdate(
      own(id)
        ..sharedWith = alice
        ..metadata.namespaceAware = false,
      value: id);

  test(
      'A notify whose content key record cannot be written throws what its '
      'status ask meets', () async {
    final (client, service) = await afterLocalFirstPut(connect(alice));
    final record = await queuedRecord(client);
    server.offline = true;

    await expectLater(
        service.notify(toAlice('y')),
        throwsA(allOf(
            same(statusFailure),
            isA<AtConnectException>().having((e) => e.message, 'message',
                'notify:status could not reach the atServer: offline'))),
        reason: 'A notify whose content key record cannot be written throws '
            "what its status ask meets: notify throws the error its ask for "
            "the notification's status meets");
    expect(notifies, isEmpty,
        reason: 'A notify whose content key record cannot be written throws '
            'what its status ask meets: the notification is not sent');
    expect(statusAsks, hasLength(1),
        reason: 'the premise: notify went on to ask for the status of a '
            'notification it never sent');
    expect(
        await client.getLocalSecondary()!.readSyncQueueEntry(record), isNotNull,
        reason: 'A notify whose content key record cannot be written throws '
            "what its status ask meets: the key's record is still waiting "
            "in E1's sync queue");
    expect(conveyanceUpdates(), isEmpty);

    server.offline = false;
    final sent = await service.notify(toAlice('v'));
    expect(sent.notificationStatusEnum, NotificationStatusEnum.delivered,
        reason: 'the control: once the atServer is reached the same notify '
            'goes out');
    expect(notifies, hasLength(1),
        reason: 'the control: the instrument sees a notify: that is sent');
  });

  test(
      "send throws that the content key's record could not be written, and "
      'sends nothing', () async {
    final (client, service) = await afterLocalFirstPut(connect(alice));
    final record = await queuedRecord(client);
    server.offline = true;

    await expectLater(
        service.send(
            to: alice.toAtsign(), idAndNamespace: 'y.todos', body: 'y'),
        throwsA(isA<AtClientException>().having(
            (e) => e.message,
            'message',
            allOf(
                startsWith('The record of the content key this write cites '
                    'could not be written to the atServer, so the write was '
                    'not sent'),
                contains('offline')))),
        reason: "send throws that the content key's record could not be "
            'written, and sends nothing: send throws an AtClientException '
            "saying the content key's record could not be written");
    expect(notifies, isEmpty,
        reason: "send throws that the content key's record could not be "
            'written, and sends nothing: the notification is not sent');
    expect(statusAsks, isEmpty, reason: 'send asks for no status');
    expect(
        await client.getLocalSecondary()!.readSyncQueueEntry(record), isNotNull,
        reason: "the key's record is still waiting in E1's sync queue");

    server.offline = false;
    await service.send(
        to: alice.toAtsign(), idAndNamespace: 'v.todos', body: 'v');
    expect(notifies, hasLength(1),
        reason: 'the control: the instrument sees a notify: that is sent');
  });

  test(
      'a remote write whose content key is replaced after its record was '
      'pushed is sealed under the key whose record it pushed', () async {
    final e1 = connect(alice);
    final e2 = connect(alice, enrollmentId: 'e2');
    final put = await write(e1, own('x'), 'x', remote: false);
    final key = own('y')..sharedWith = alice;
    await e1.data.prepareForWrite(e1.context, key, useRemoteAtServer: true);
    expect(conveyanceUpdates().single, contains(ckKidOf(put)),
        reason: 'control: the pre-pass pushed the record of the key it chose');

    final successor = await e1.manager.rotateContentKey(e1.context, own('z'));
    expect(await e1.local.peekSyncQueue(),
        contains('${successor.ckKid}.__ck.todos@alice'),
        reason: 'control: a local-first cut made a current key whose record '
            'is only queued');

    final notified =
        (key: key, cipher: await e1.data.encrypt(e1.context, key, 'y'));

    expect(ckKidOf(notified), ckKidOf(put),
        reason: 'not the current key, whose record is only queued');
    expect(await open(e2, notified), 'y');
  });

  test(
      'a remote write whose content key is replaced under a new generation '
      'while its record is pushed is sealed under the key it pushed', () async {
    final e1 = connect(alice);
    final e2 = connect(alice, enrollmentId: 'e2');
    final put = await write(e1, own('x'), 'x', remote: false);
    final release = server.holdConveyance = Completer<void>();

    final writing = write(e1, own('y')..sharedWith = alice, 'y', remote: true);
    await server.conveyanceHeld.future;
    final next = await XWingKeyPair.generate();
    for (final c in [e1, e2]) {
      c.ring.seedKeypair(alice, todos,
          publicKey: next.publicKeyBytes, privateKey: next.privateKeyBytes);
    }
    final other = await write(e1, own('w'), 'w', remote: false);
    expect(ckKidOf(other), isNot(ckKidOf(put)),
        reason: 'control: the new generation made a local-first write cut a '
            'fresh key');
    release.complete();
    final notified = await writing;

    expect(ckKidOf(notified), ckKidOf(put),
        reason: 'the outgoing key, whose record it pushed');
    expect(await open(e2, notified), 'y');
  });

  test(
      'a rotation that deletes the key while its record is being pushed '
      'leaves it deleted on the atServer, and the write is refused', () async {
    final e1 = connect(alice);
    final put = await write(e1, own('x'), 'x', remote: false);
    final record = '${ckKidOf(put)}.__ck.todos@alice';
    final release = server.holdConveyance = Completer<void>();

    final writing = write(e1, own('y')..sharedWith = alice, 'y', remote: true);
    await server.conveyanceHeld.future;
    final rotating = e1.manager
        .rotateContentKey(e1.context, own('z'), deleteSuperseded: true);
    await pumpEventQueue();
    await pushSync(e1);
    release.complete();

    await expectLater(writing, throwsA(retired));
    await rotating;
    await pushSync(e1);
    expect(server.records.keys, isNot(contains(record)),
        reason: 'the rotation\'s delete reaches the atServer after the '
            'write\'s push of the same record, whichever connection sync uses');
  });

  test(
      'a read of a value under the key between the rotation\'s eviction and '
      'the end of the push does not let the write seal under it', () async {
    final e1 = connect(alice);
    final put = await write(e1, own('x'), 'x', remote: false);
    final record = '${ckKidOf(put)}.__ck.todos@alice';
    final release = server.holdConveyance = Completer<void>();

    final writing = write(e1, own('y')..sharedWith = alice, 'y', remote: true);
    await server.conveyanceHeld.future;
    final rotating = e1.manager
        .rotateContentKey(e1.context, own('z'), deleteSuperseded: true);
    await pumpEventQueue();
    expect(await open(e1, put), 'x');
    expect(e1.data.cache.get(alice, todos, ckKidOf(put)), isNotNull,
        reason: 'control: the read put the evicted key back in the cache');
    release.complete();

    await expectLater(writing, throwsA(retired));
    await rotating;
    await pushSync(e1);
    expect(server.records.keys, isNot(contains(record)));
  });

  test(
      'a restarted writer does not resume a key a rotation deletes while it '
      'reads the key\'s record', () async {
    final before = connect(alice);
    final e2 = connect(alice, enrollmentId: 'e2');
    final put = await write(before, own('x'), 'x', remote: false);
    final record = '${ckKidOf(put)}.__ck.todos@alice';
    final e1 = connect(alice, restartOf: before);
    final release = e1.store.hold = Completer<void>();

    final writing = write(e1, own('y')..sharedWith = alice, 'y', remote: true);
    await e1.store.reached.future;
    final successor = await e1.manager
        .rotateContentKey(e1.context, own('z'), deleteSuperseded: true);
    release.complete();
    final notified = await writing;

    expect(ckKidOf(notified), successor.ckKid);
    expect(e1.data.cache.current(alice, todos)?.ckKid, successor.ckKid);
    expect(await open(e2, notified), 'y');
    expect(conveyanceUpdates().where((u) => u.contains(record)), isEmpty);
  });

  for (final remote in [false, true]) {
    test(
        'a ${remote ? 'remote' : 'local-first'} write that resumes a key while '
        'a rotation deleting it retires its pointer is sealed under a fresh '
        'key', () async {
      final before = connect(alice);
      final e2 = connect(alice, enrollmentId: 'e2');
      final put = await write(before, own('x'), 'x', remote: false);
      await pushSync(before);
      final e1 = connect(alice, restartOf: before);
      final retiring = server.holdPointer = Completer<void>();

      final rotating = e1.manager
          .rotateContentKey(e1.context, own('z'), deleteSuperseded: true);
      await server.pointerHeld.future;
      final written =
          await write(e1, own('w')..sharedWith = alice, 'w', remote: remote);
      retiring.complete();
      await rotating;
      await pushSync(e1);

      expect(ckKidOf(written), isNot(ckKidOf(put)),
          reason: 'the pointer still named the key the rotation is deleting');
      expect(await open(e2, written), 'w');
    });
  }

  test(
      'a rotation whose pointer retire fails leaves the key retired by another '
      'rotation deleting it', () async {
    final e1 = connect(alice);
    final put = await write(e1, own('x'), 'x', remote: false);
    final record = '${ckKidOf(put)}.__ck.todos@alice';
    final pushed = server.holdConveyance = Completer<void>();
    final key = own('y')..sharedWith = alice;
    final preparing =
        e1.data.prepareForWrite(e1.context, key, useRemoteAtServer: true);
    await server.conveyanceHeld.future;
    final retiring = server.holdPointer = Completer<void>();
    server.failHeldPointer = true;

    final failing = e1.manager
        .rotateContentKey(e1.context, own('z'), deleteSuperseded: true);
    await server.pointerHeld.future;
    final deleting = e1.manager
        .rotateContentKey(e1.context, own('z'), deleteSuperseded: true);
    await pumpEventQueue();
    retiring.complete();
    await expectLater(
        failing,
        throwsA(isA<AtClientException>().having(
            (e) => e.message, 'message', contains('pointer update failed'))));
    expect(await open(e1, put), 'x');
    expect(e1.data.cache.get(alice, todos, ckKidOf(put)), isNotNull,
        reason: 'control: the read put the evicted key back in the cache');
    pushed.complete();
    await preparing;
    await deleting;

    await expectLater(e1.data.encrypt(e1.context, key, 'y'), throwsA(retired));
    await pushSync(e1);
    expect(server.records.keys, isNot(contains(record)),
        reason: 'control: the other rotation deleted the key');
  });

  test(
      'a remote write whose fresh key a rotation deletes while the cut records '
      'it is refused when it is sealed', () async {
    final e1 = connect(alice);
    final recording = server.holdPointer = Completer<void>();

    final writing = write(e1, own('y')..sharedWith = alice, 'y', remote: true);
    await server.pointerHeld.future;
    final cut = e1.data.cache.current(alice, todos)!.ckKid;
    final rotating = e1.manager
        .rotateContentKey(e1.context, own('z'), deleteSuperseded: true);
    await pumpEventQueue();
    recording.complete();

    await expectLater(writing, throwsA(retired));
    await rotating;
    await pushSync(e1);
    expect(server.records.keys, isNot(contains('$cut.__ck.todos@alice')));
  });

  test(
      'a remote write whose key this client stops holding before it is sealed '
      'is refused, naming why', () async {
    final e1 = connect(alice);
    final put = await write(e1, own('x'), 'x', remote: false);
    final key = own('y')..sharedWith = alice;
    await e1.data.prepareForWrite(e1.context, key, useRemoteAtServer: true);
    expect(e1.data.cache.get(alice, todos, ckKidOf(put)), isNotNull,
        reason: 'control: the key was held when the write chose it');

    ContentKeyEviction(e1.data.cache).onSyncProgressEvent(SyncProgress()
      ..atSign = alice
      ..syncStatus = SyncStatus.success
      ..keyInfoList = [
        KeyInfo('${ckKidOf(put)}.__ck.todos@alice', SyncDirection.remoteToLocal,
            CommitOp.DELETE)
      ]);

    await expectLater(
        e1.data.encrypt(e1.context, key, 'y'),
        throwsA(isA<AtEncryptionException>().having((e) => e.message, 'message',
            contains('is no longer held by this client'))));
  });

  test('a remote write after one whose push failed pushes the record again',
      () async {
    final e1 = connect(alice);
    final e2 = connect(alice, enrollmentId: 'e2');
    final client = await realClient(e1);
    await client.put(own('x'), 'x');
    server.offline = true;
    await expectLater(
        client.put(own('y'), 'y', putRequestOptions: straight()),
        throwsA(isA<AtClientException>()
            .having((e) => e.message, 'message', contains('offline'))));
    server.offline = false;

    await client.put(own('v'), 'v', putRequestOptions: straight());

    expect(await openHeld(e2, 'v.todos@alice'), 'v');
    expect(conveyanceUpdates(), hasLength(1));
  });

  test(
      'a key deleted before a remote write pushes its record is not pushed, '
      'and the write is sealed under its successor', () async {
    final e1 = connect(alice);
    final e2 = connect(alice, enrollmentId: 'e2');
    final put = await write(e1, own('x'), 'x', remote: false);
    final record = '${ckKidOf(put)}.__ck.todos@alice';
    final release = e1.policy.hold = Completer<void>();

    final writing = write(e1, own('y')..sharedWith = alice, 'y', remote: true);
    await e1.policy.reached.future;
    final successor = await e1.manager
        .rotateContentKey(e1.context, own('z'), deleteSuperseded: true);
    release.complete();
    final notified = await writing;

    expect(conveyanceUpdates().where((u) => u.contains(record)), isEmpty,
        reason: 'a record deleted locally is not put back on the atServer');
    expect((await e1.local.readSyncQueueEntry(record))?.op, SyncQueueOp.delete);
    expect(ckKidOf(notified), successor.ckKid);
    expect(await open(e2, notified), 'y');
  });

  test(
      'a local-first put overlapping a rotation that deletes its key is '
      'sealed under the successor', () async {
    final e1 = connect(alice);
    await write(e1, own('x'), 'x', remote: false);
    final key = own('y');
    await e1.data.prepareForWrite(e1.context, key, useRemoteAtServer: false);

    final successor = await e1.manager
        .rotateContentKey(e1.context, own('z'), deleteSuperseded: true);
    final written =
        (key: key, cipher: await e1.data.encrypt(e1.context, key, 'y'));

    expect(ckKidOf(written), successor.ckKid);
    expect(await open(e1, written), 'y');
  });

  test('remote writes at once write a queued record to the atServer once',
      () async {
    final e1 = connect(alice);
    final e2 = connect(alice, enrollmentId: 'e2');
    await write(e1, own('x'), 'x', remote: false);
    final release = server.holdConveyance = Completer<void>();

    final first = write(e1, own('y')..sharedWith = alice, 'y', remote: true);
    await server.conveyanceHeld.future;
    final second = write(e1, own('v')..sharedWith = alice, 'v', remote: true);
    await pumpEventQueue();
    release.complete();

    expect(await open(e2, await first), 'y');
    expect(await open(e2, await second), 'v');
    expect(conveyanceUpdates(), hasLength(1));
  });

  test('ensureCurrent writes no record to the atServer', () async {
    final e1 = connect(alice);
    final put = await write(e1, own('x'), 'x', remote: false);

    final chosen = await e1.manager
        .ensureCurrent(e1.context, own('y'), useRemoteAtServer: true);

    expect(chosen, (namespace: todos, ckNs: todos));
    expect(conveyanceUpdates(), isEmpty);
    expect(await e1.local.peekSyncQueue(),
        contains('${ckKidOf(put)}.__ck.todos@alice'));
  });

  test(
      'a share\'s record filed beneath the level it is sealed at goes to the '
      'atServer as sync would send it', () async {
    final e1 = connect(alice, grants: {'item1.todos': 'rw'});
    final bobsClient = connect(bob, enrollmentId: 'bob');
    final shared = await write(
        e1, own('x', namespace: 'item1.todos')..sharedWith = bob, 'x',
        remote: false);
    final record = '$bob:${ckKidOf(shared)}.__ck.item1.todos@alice';
    expect(await e1.local.peekSyncQueue(), contains(record),
        reason: 'control: the record is filed at the grant\'s level');
    expect(
        (await e1.store.get(record))!.metaData!.appMetadata!.additional!['ns'],
        todos,
        reason: 'control: it is sealed to bob\'s key at the level above');
    final sent = await syncCommandFor(e1, record);

    final notified = await write(
        e1, own('y', namespace: 'item1.todos')..sharedWith = bob, 'y',
        remote: true);

    expect(conveyanceUpdates().where((u) => u.contains(record)), [sent]);
    expect(await open(bobsClient, notified), 'y');
  });

  test(
      'a notify beneath the level of its content key opens on another '
      'enrollment', () async {
    final e1 = connect(alice);
    final e2 = connect(alice, enrollmentId: 'e2');
    final put =
        await write(e1, own('x', namespace: 'item1.todos'), 'x', remote: false);

    final notified = await write(
        e1, own('y', namespace: 'item1.todos')..sharedWith = alice, 'y',
        remote: true);

    expect(ckKidOf(notified), ckKidOf(put));
    expect(notified.key.metadata.appMetadata!.additional!['ckNs'], todos,
        reason: 'control: the content key is filed above the value\'s own '
            'namespace');
    expect(await open(e2, notified), 'y');
  });

  test(
      'a notify built by the notification transformer opens on another '
      'enrollment', () async {
    final e1 = connect(alice);
    final e2 = connect(alice, enrollmentId: 'e2');
    await write(e1, own('x'), 'x', remote: false);
    final key = own('y')
      ..sharedWith = alice
      ..metadata.isEncrypted = true
      ..metadata.namespaceAware = false;

    final builder = await NotificationRequestTransformer(e1.client)
        .transform(NotificationParams.forUpdate(key, value: 'y'));

    expect(conveyanceUpdates(), hasLength(1),
        reason: 'the record went to the atServer ahead of the notification');

    expect(await open(e2, (key: builder.atKey, cipher: builder.value!)), 'y');
  });

  test(
      'a put a client sends straight to the atServer opens on another '
      'enrollment', () async {
    final e1 = connect(alice);
    final e2 = connect(alice, enrollmentId: 'e2');
    final client = await realClient(e1);
    await client.put(own('x'), 'x');
    expect(conveyanceUpdates(), isEmpty,
        reason: 'control: the local-first put left its record queued');
    final local = client.getLocalSecondary()!;
    final record = (await local.peekSyncQueue())
        .singleWhere((name) => name.contains('.__ck.'));
    final sent = syncCommandOf(record, (await local.keyStore!.get(record))!);

    await client.put(own('y'), 'y', putRequestOptions: straight());

    final updatedAt = RegExp(r':uAt:\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d+Z');
    expect(conveyanceUpdates().single, contains(updatedAt),
        reason: 'the record is put, and a put states updatedAt');
    expect(conveyanceUpdates().single.replaceFirst(updatedAt, ''), sent,
        reason: 'the record went to the atServer ahead of the value, as the '
            'update sync would send from local storage');
    expect(await local.readSyncQueueEntry(record), isNull);
    expect(await openHeld(e2, 'y.todos@alice'), 'y');
  });
}
