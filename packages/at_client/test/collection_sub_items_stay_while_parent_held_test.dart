import 'dart:async';
import 'dart:convert';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/service/sync_service_impl.dart';
import 'package:at_client/src/sync/at_sync_queue.dart';
import 'package:at_client/src/util/encryption_util.dart';
import 'package:at_commons/at_builders.dart';
import 'package:test/test.dart';

import 'test_utils/fake_at_server.dart';
import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/no_op_services.dart';
import 'test_utils/test_keypairs.dart';
import 'test_utils/transport.dart';

final _ownKeys = RsaKeyPair.generate();
final _peerKeys = RsaKeyPair.generate();
final _selfKey = EncryptionUtil.generateAESKey();

/// The item ids of the lists a live query emits.
class _Watched {
  Set<String>? _last;
  final _next = StreamController<Set<String>>.broadcast();

  void add(List<CItem<String>> items) {
    final ids = {for (final i in items) i.id};
    _last = ids;
    _next.add(ids);
  }

  Future<void> until(bool Function(Set<String> ids) holds) async {
    final last = _last;
    if (last != null && holds(last)) return;
    await _next.stream.firstWhere(holds);
  }
}

/// Catalogue: features/at_client/collection_sub_items_stay_while_parent_held.feature
void main() {
  const namespace = 'todos.app';
  final alice = '@alice'.toAtsign();
  final bob = '@bob'.toAtsign();
  final carol = '@carol'.toAtsign();

  AtClient? client;
  late InMemoryAtClientStorage storage;
  late AtCollection<String> todos;
  late List<String> deletes;
  final subscriptions = <StreamSubscription<Object?>>[];

  /// A real client, local store and collection for [atSign] on the default
  /// event source. Only the socket to the atServer is faked, and sync does
  /// nothing, so the queue keeps what would be pushed.
  Future<void> openAs(Atsign atSign) async {
    final server =
        FakeAtServer(atSign: '$atSign', runsClientAuthenticator: true)
          ..answerVerb = (command) {
            if (command.contains('publickey@')) {
              return 'data:${_peerKeys.atPublicKey.publicKey}';
            }
            if (command.startsWith('llookup:')) {
              return 'error:AT0015-key not found : ${command.trim()}';
            }
            return null;
          };
    storage = InMemoryAtClientStorage(atSign: '$atSign', closedByClient: true);
    client = await buildAtClient(
        atSign: '$atSign',
        namespace: 'app',
        preference: AtClientPreference()
          ..namespace = 'app'
          ..monitorAutoStart = false,
        secondaryAddressFinder: defaultAtDirectory,
        atKeysIo: await keyfileHolding('$atSign',
            io: keysHoldingApkam(
                '$atSign', null, pkamKeyPairFor('$atSign', null)),
            encryptionKeyPair: _ownKeys,
            selfEncryptionKey: _selfKey),
        lookUps: server.lookUps,
        syncServiceBuilder: (_) => NoOpSyncService(),
        storage: storage);
    todos =
        await client!.collection<String>(namespace, const Duration(days: 7));
    deletes = [];
    subscriptions
        .add(todos.deletes.listen((e) => deletes.add('${e.owner}:${e.id}')));
  }

  tearDown(() async {
    for (final s in subscriptions) {
      await s.cancel();
    }
    subscriptions.clear();
    clearFactoriesForTest();
    await client?.stop();
    client = null;
  });

  Future<CItem<String>> aliceHasAnItem() async {
    await openAs(alice);
    return todos.create(obj: 'todo', id: 't1');
  }

  AtCollection<String> notesOf(CItem<String> todo) =>
      todos.subCollection<String>(
          parent: todo,
          subName: 'notes',
          defaultExpiration: const Duration(days: 365));

  /// Applies a change as sync applies one it pulled from the atServer.
  Future<void> pulled(VerbBuilder builder) =>
      client!.getLocalSecondary()!.executeVerb(builder, cameFromServer: true);

  Future<void> pulledDelete(String key) =>
      pulled(DeleteVerbBuilder()..atKey = AtKey.fromString(key));

  /// alice's `t1` arriving on bob's device.
  Future<void> pulledTodo({Duration? availableIn}) {
    final builder = UpdateVerbBuilder()
      ..atKey = AtKey.fromString('cached:$bob:t1.$namespace$alice')
      ..value = jsonEncode({'type': 'n/a', 'obj': 'todo'})
      ..operation = AtConstants.updateAll;
    SyncServiceImpl.setMetadataFromCommitEntry(builder.atKey.metadata, {
      'metadata': {
        'isEncrypted': 'false',
        if (availableIn != null) 'ttb': '${availableIn.inMilliseconds}',
      }
    });
    return pulled(builder);
  }

  Future<CItem<String>> bobHoldsAlicesItem() async {
    await openAs(bob);
    await pulledTodo();
    return todos.get('t1', alice);
  }

  /// Completes once the collection has handled every data event raised so
  /// far, and what those events set going has run.
  Future<void> handled() async {
    final marker = todos.deletes.firstWhere((e) => e.id == 'marker');
    await client!
        .delete(AtKey.fromString('$carol:marker.$namespace${client!.atSign}'));
    await marker;
    await pumpEventQueue();
  }

  Future<bool> held(String key) => storage.keyStore.exists(key);

  SyncQueueOp? queued(String key) => storage.syncQueue.readEntry(key)?.op;

  _Watched watchTodos() {
    final watched = _Watched();
    subscriptions.add(todos.query().watch().listen(watched.add));
    return watched;
  }

  final removals =
      <String, Future<void> Function(CItem<String> todo, Set<Atsign> keeping)>{
    'update': (todo, keeping) => todos
        .update(todos.draft(obj: todo.obj, id: todo.id, sharedWith: keeping)),
    'updateSharedWith': (todo, keeping) =>
        todos.updateSharedWith(todo, keeping),
  };

  for (final MapEntry(key: verb, value: removeAllBut) in removals.entries) {
    test("Removing a recipient keeps the owner's sub-items ($verb)", () async {
      final todo = await aliceHasAnItem();
      await todos.updateSharedWith(todo, {bob});
      final notes = notesOf(todo);
      await notes.create(obj: 'mine', id: 'n1');
      await notes.create(obj: 'ours', id: 'n2', sharedWith: {bob});
      final noteKeys = [
        'n1.notes.t1.$namespace$alice',
        'n2.notes.t1.$namespace$alice',
        '$bob:n2.notes.t1.$namespace$alice',
      ];
      await handled();

      await removeAllBut(todo, {});
      await handled();

      for (final key in noteKeys) {
        expect(await held(key), isTrue, reason: '$key is still stored');
        expect(queued(key), SyncQueueOp.updateAll,
            reason: 'no delete of $key is queued');
      }
    });
  }

  test(
      'A recipient removal made on another of the owner\'s devices keeps the '
      "owner's sub-items", () async {
    final todo = await aliceHasAnItem();
    await todos.updateSharedWith(todo, {bob});
    await notesOf(todo).create(obj: 'mine', id: 'n1');
    final note = 'n1.notes.t1.$namespace$alice';
    await handled();

    await pulledDelete('$bob:t1.$namespace$alice');
    await handled();

    expect(await held(note), isTrue, reason: 'the note is still stored');
    expect(queued(note), SyncQueueOp.updateAll,
        reason: 'no delete of the note is queued');
  });

  test("Scheduling an item for later keeps the owner's sub-items", () async {
    final todo = await aliceHasAnItem();
    await notesOf(todo).create(obj: 'mine', id: 'n1');
    final note = 'n1.notes.t1.$namespace$alice';
    final watched = watchTodos();
    await watched.until((ids) => ids.contains('t1'));

    await todos.update(todos.draft(
        obj: todo.obj,
        id: 't1',
        availableAt: DateTime.now().add(const Duration(hours: 1))));
    await watched.until((ids) => !ids.contains('t1'));
    await handled();

    expect(deletes, contains('$alice:t1'),
        reason: 'the sub-collection was told its parent left');
    expect(await held(note), isTrue, reason: 'the note is still stored');
    expect(queued(note), SyncQueueOp.updateAll,
        reason: 'no delete of the note is queued');
  });

  test(
      'Scheduling a shared item for later keeps the sub-items a recipient added',
      () async {
    final todo = await bobHoldsAlicesItem();
    await notesOf(todo).create(obj: "bob's", id: 'n1');
    final note = 'n1.notes.t1.$namespace$bob';
    await handled();

    await pulledTodo(availableIn: const Duration(hours: 1));
    await handled();

    expect(deletes, contains('$alice:t1'),
        reason: 'the sub-collection was told its parent left');
    expect(await held(note), isTrue, reason: "bob's note is still stored");
    expect(queued(note), SyncQueueOp.updateAll,
        reason: 'no delete of the note is queued');
  });

  test('Deleting an item still deletes the sub-items a recipient added',
      () async {
    final todo = await bobHoldsAlicesItem();
    await notesOf(todo).create(obj: "bob's", id: 'n1');
    final note = 'n1.notes.t1.$namespace$bob';
    await handled();

    await pulledDelete('cached:$bob:t1.$namespace$alice');
    await handled();

    expect(deletes, contains('$alice:t1'));
    expect(await held(note), isFalse, reason: "bob's note is deleted");
  });

  test(
      'Deleting an item still deletes the sub-items a recipient added (by '
      'notification)', () async {
    await openAs(bob);
    await pulledTodo();
    final arriving = StreamController<AtNotification>.broadcast();
    final forNotes = StreamController<AtNotification>.broadcast();
    addTearDown(arriving.close);
    addTearDown(forNotes.close);
    final notified = collectionWithInjectedNotifications<String>(
        client!, namespace, const Duration(days: 7),
        notifications: arriving.stream);
    final notes = subCollectionWithInjectedNotifications<String, String>(
        notified,
        parentItem: await notified.get('t1', alice),
        subName: 'notes',
        defaultExpiration: const Duration(days: 365),
        notifications: forNotes.stream);
    await notes.create(obj: "bob's", id: 'n1');
    final note = 'n1.notes.t1.$namespace$bob';
    final parent = 'cached:$bob:t1.$namespace$alice';
    expect(await held(parent), isTrue, reason: "alice's t1 is stored");
    expect(await held(note), isTrue, reason: "bob's note is stored");

    final removed = <String>[];
    subscriptions
        .add(notified.deletes.listen((e) => removed.add('${e.owner}:${e.id}')));
    final marker = notified.deletes.firstWhere((e) => e.id == 'marker');
    void deleteArrives(String id, Atsign from) => arriving.add(AtNotification(
        'nid',
        '$bob:$id.$namespace$from',
        '$from',
        '$bob',
        DateTime.now().millisecondsSinceEpoch,
        'key',
        false,
        operation: 'delete'));
    deleteArrives('t1', alice);
    deleteArrives('marker', carol);
    await marker;
    await pumpEventQueue();

    expect(removed, contains('$alice:t1'));
    expect(await held(parent), isFalse, reason: "alice's t1 is gone");
    expect(await held(note), isFalse, reason: "bob's note is deleted");
  });

  test("Deleting an item with cascade still deletes the owner's sub-items",
      () async {
    final todo = await aliceHasAnItem();
    await notesOf(todo).create(obj: 'mine', id: 'n1');
    final note = 'n1.notes.t1.$namespace$alice';
    await handled();

    await todos.delete(todo, cascade: true);
    await handled();

    expect(deletes, contains('$alice:t1'));
    expect(await held(note), isFalse, reason: 'the note is deleted');
  });
}
