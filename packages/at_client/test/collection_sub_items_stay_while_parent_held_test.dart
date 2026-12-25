import 'dart:async';
import 'dart:convert';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_client/src/service/sync_service_impl.dart';
import 'package:at_client/src/sync/at_sync_queue.dart';
import 'package:at_client/src/util/encryption_util.dart';
import 'package:at_commons/at_builders.dart';
import 'package:test/test.dart';

import 'test_utils/fake_at_server.dart';
import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/no_op_services.dart';
import 'test_utils/recorded_logs.dart';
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

/// An atServer that keeps what is written to it, for a client that reads from
/// it. Sync pulls only what [syncBringsDelete] names.
class _KeepingAtServer {
  _KeepingAtServer(Atsign atSign)
      : fake = FakeAtServer(atSign: '$atSign', runsClientAuthenticator: true) {
    fake.answerVerb = _answer;
  }

  final FakeAtServer fake;
  final values = <String, String>{};
  final _metas = <String, Map<String, Object?>>{};

  /// The keys whose lookup gets no answer: the connection drops instead.
  final unanswered = <String>{};

  var _commitId = 0;
  var _pull = <Map<String, Object?>>[];

  /// Every command the client has sent past authentication and stats, in the
  /// order sent.
  final commands = <String>[];

  /// The commands sent that delete [key].
  Iterable<String> deletesOf(String key) =>
      commands.where((c) => c.startsWith('delete:') && c.endsWith(key));

  void keep(String key, String value, Map<String, Object?> metadata) {
    final now = '${DateTime.now().toUtc()}';
    values[key] = value;
    _metas[key] = {'createdAt': now, 'updatedAt': now, ...metadata};
  }

  void remove(String key) {
    values.remove(key);
    _metas.remove(key);
  }

  /// Sets off a sync round, as the atServer does, that brings the delete of
  /// [key] and nothing else.
  Future<void> syncBringsDelete(AtClient client, String key) async {
    _pull = [
      {'atKey': key, 'commitId': ++_commitId, 'operation': '-'}
    ];
    final own = '${client.atSign}';
    await (client.notificationService as NotificationServiceImpl)
        .handleNotificationReceipt('notification: ${jsonEncode({
          'id': '-1',
          'from': own,
          'to': own,
          'key': 'statsNotification.$own',
          'value': '$_commitId',
          'operation': 'update',
          'epochMillis': DateTime.now().millisecondsSinceEpoch,
          'messageType': 'MessageType.key',
          'isEncrypted': false,
        })}');
  }

  /// Completes once no further command arrives.
  Future<void> quiet() async {
    int seen;
    do {
      seen = commands.length;
      await pumpEventQueue();
    } while (commands.length > seen);
  }

  String? _answer(String raw) {
    final command = raw.trim();
    commands.add(command);
    if (command.startsWith('sync:from:')) {
      final entries = _pull;
      _pull = [];
      return 'data:${jsonEncode(entries)}';
    }
    if (command.startsWith('scan')) {
      final space = command.indexOf(' ');
      final regex = space < 0 ? null : RegExp(command.substring(space + 1));
      return 'data:${jsonEncode([
            for (final k in values.keys)
              if (regex?.hasMatch(k) ?? true) k
          ])}';
    }
    if (command.startsWith('update:')) return _update(command);
    if (command.startsWith('delete:')) {
      remove(command.substring('delete:'.length));
      return 'data:${++_commitId}';
    }
    final lookup =
        RegExp(r'^llookup:(?:(all|meta):)?(.*)$').firstMatch(command);
    if (lookup != null) {
      final key = lookup.group(2)!;
      if (unanswered.contains(key)) {
        unawaited(fake.drop());
        return FakeAtServer.silence;
      }
      final value = values[key];
      if (value == null) return 'error:AT0015-key not found : $key';
      return switch (lookup.group(1)) {
        'all' => 'data:${jsonEncode({
                'key': key,
                'data': value,
                'metaData': _metas[key],
              })}',
        'meta' => 'data:${jsonEncode(_metas[key])}',
        _ => 'data:$value',
      };
    }
    if (command.contains('publickey@')) {
      return 'data:${_peerKeys.atPublicKey.publicKey}';
    }
    return null;
  }

  String _update(String command) {
    final params = VerbUtil.getVerbParam(VerbSyntax.update, command)!;
    final key =
        '${params['forAtSign'] != null ? '@${params['forAtSign']}:' : ''}'
        '${params['atKey']}@${params['atSign']}';
    keep(key, params['value']!, {
      for (final MapEntry(key: name, :value) in params.entries)
        if (value != null &&
            !const {'forAtSign', 'atKey', 'atSign', 'value'}.contains(name))
          name: switch (value) {
            'true' => true,
            'false' => false,
            _ => const {'ttl', 'ttb', 'ttr'}.contains(name)
                ? int.parse(value)
                : value,
          },
    });
    return 'data:${++_commitId}';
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
  final logs = RecordedLogs();

  setUpAll(() => logs.installOn(level: 'warning'));

  /// A real client, local store and collection for [atSign] on the default
  /// event source. Only the socket to the atServer is faked, and sync does
  /// nothing, so the queue keeps what would be pushed.
  ///
  /// Given [readingFrom], the client reads from that atServer only, and its
  /// sync is real.
  Future<void> openAs(Atsign atSign, {_KeepingAtServer? readingFrom}) async {
    final server = readingFrom?.fake ??
        (FakeAtServer(atSign: '$atSign', runsClientAuthenticator: true)
          ..answerVerb = (command) {
            if (command.contains('publickey@')) {
              return 'data:${_peerKeys.atPublicKey.publicKey}';
            }
            if (command.startsWith('llookup:')) {
              return 'error:AT0015-key not found : ${command.trim()}';
            }
            return null;
          });
    storage = InMemoryAtClientStorage(atSign: '$atSign', closedByClient: true);
    client = await buildAtClient(
        atSign: '$atSign',
        namespace: 'app',
        preference: AtClientPreference()
          ..namespace = 'app'
          ..remoteLocalPref = readingFrom == null
              ? RemoteLocalPref.localOnly
              : RemoteLocalPref.remoteOnly
          ..monitorAutoStart = false,
        secondaryAddressFinder: defaultAtDirectory,
        atKeysIo: await keyfileHolding('$atSign',
            io: keysHoldingApkam(
                '$atSign', null, pkamKeyPairFor('$atSign', null)),
            encryptionKeyPair: _ownKeys,
            selfEncryptionKey: _selfKey),
        lookUps: server.lookUps,
        syncServiceBuilder:
            readingFrom == null ? (_) => NoOpSyncService() : null,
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

  /// Another atSign's record arriving on this device.
  Future<void> pulledRecord(String key, Map<String, Object?> envelope,
      {Duration? availableIn}) {
    final builder = UpdateVerbBuilder()
      ..atKey = AtKey.fromString(key)
      ..value = jsonEncode(envelope)
      ..operation = AtConstants.updateAll;
    SyncServiceImpl.setMetadataFromCommitEntry(builder.atKey.metadata, {
      'metadata': {
        'isEncrypted': 'false',
        if (availableIn != null) 'ttb': '${availableIn.inMilliseconds}',
      }
    });
    return pulled(builder);
  }

  /// [owner]'s `t1` arriving on [holder]'s device: alice's on bob's unless
  /// named otherwise.
  Future<void> pulledTodo(
          {Atsign? owner, Atsign? holder, Duration? availableIn}) =>
      pulledRecord('cached:${holder ?? bob}:t1.$namespace${owner ?? alice}',
          {'type': 'n/a', 'obj': 'todo'},
          availableIn: availableIn);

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

  test(
      "Given a note under alice's t1 from an atSign whose name starts with "
      "alice's, When alice deletes t1 with cascade, Then that note is kept",
      () async {
    final todo = await aliceHasAnItem();
    await notesOf(todo).create(obj: 'mine', id: 'n1');
    final note = 'n1.notes.t1.$namespace$alice';
    final theirs = 'cached:$alice:n9.notes.t1.$namespace@alice2';
    await pulledRecord(theirs, {
      'type': 'n/a',
      'obj': 'theirs',
      'parents': [
        {'owner': '$alice'}
      ],
    });
    await handled();
    expect(await held(theirs), isTrue, reason: "@alice2's note is stored");

    await todos.delete(todo, cascade: true);
    await handled();

    expect(await held(note), isFalse, reason: "alice's note is deleted");
    expect(await held(theirs), isTrue,
        reason: "@alice2's note is still stored");
  });

  /// alice holds her own `t1` and bob's `t1`, with a note of her own under
  /// each.
  Future<({CItem<String> todo, String underHers, String underBobs})>
      aliceHasNotesUnderBothT1s() async {
    final todo = await aliceHasAnItem();
    await pulledTodo(owner: bob, holder: alice);
    await notesOf(todo).create(obj: "under alice's", id: 'n1');
    await notesOf(await todos.get('t1', bob))
        .create(obj: "under bob's", id: 'n2');
    await handled();
    return (
      todo: todo,
      underHers: 'n1.notes.t1.$namespace$alice',
      underBobs: 'n2.notes.t1.$namespace$alice',
    );
  }

  test(
      "Given alice's notes under her t1 and under bob's t1, When alice deletes "
      "her t1 with cascade, Then the note under bob's t1 is kept", () async {
    final (:todo, :underHers, :underBobs) = await aliceHasNotesUnderBothT1s();

    await todos.delete(todo, cascade: true);
    await handled();

    expect(await held(underHers), isFalse,
        reason: 'the note under her t1 is deleted');
    expect(await held(underBobs), isTrue,
        reason: "the note under bob's t1 is still stored");
    expect(queued(underBobs), SyncQueueOp.updateAll,
        reason: 'no delete of it is queued');
  });

  test(
      "Given alice's notes under her t1 and under bob's t1, When bob's delete "
      "of t1 reaches alice's device, Then the note under her t1 is kept",
      () async {
    final (todo: _, :underHers, :underBobs) = await aliceHasNotesUnderBothT1s();

    await pulledDelete('cached:$alice:t1.$namespace$bob');
    await handled();

    expect(deletes, contains('$bob:t1'));
    expect(await held(underBobs), isFalse,
        reason: "the note under bob's t1 is deleted");
    expect(await held(underHers), isTrue,
        reason: 'the note under her t1 is still stored');
    expect(queued(underHers), SyncQueueOp.updateAll,
        reason: 'no delete of it is queued');
  });

  Future<_KeepingAtServer> openReadingFromAtServer(Atsign atSign) async {
    final server = _KeepingAtServer(atSign);
    await openAs(atSign, readingFrom: server);
    return server;
  }

  test(
      "Removing a recipient keeps the owner's sub-items when the parent has "
      "not reached this device's store", () async {
    final server = await openReadingFromAtServer(alice);
    final todo = await todos.create(obj: 'todo', id: 't2', sharedWith: {bob});
    await notesOf(todo).create(obj: 'mine', id: 'n1');
    final parent = 't2.$namespace$alice';
    final note = 'n1.notes.t2.$namespace$alice';
    await todos.updateSharedWith(todo, {});
    expect(server.values.keys, containsAll([parent, note]));
    expect(await held(parent), isFalse, reason: 'sync has not pulled t2');
    final mark = server.commands.length;
    await server.syncBringsDelete(client!, '$bob:t2.$namespace$alice');
    await server.fake.waitUntil(
        () =>
            server.commands.skip(mark).contains('llookup:meta:$parent') ||
            !server.values.containsKey(note),
        what: 'the cascade deciding');
    await server.quiet();

    expect(deletes, contains('$alice:t2'),
        reason: 'the sub-collection was told its parent left');
    expect(await held(parent), isFalse, reason: 'sync has still not pulled t2');
    expect(server.values.keys, contains(note),
        reason: 'the note is still on the atServer');
    expect(server.deletesOf(note), isEmpty,
        reason: 'no delete of the note is sent');
  });

  test(
      'Deleting an item still deletes the sub-items a recipient added on a '
      'client that reads from the atServer only', () async {
    final server = await openReadingFromAtServer(bob);
    final parent = 'cached:$bob:t1.$namespace$alice';
    server.keep(parent, jsonEncode({'type': 'n/a', 'obj': 'todo'}),
        {'isEncrypted': false});
    await notesOf(await todos.get('t1', alice)).create(obj: "bob's", id: 'n1');
    final note = 'n1.notes.t1.$namespace$bob';
    expect(server.values.keys, contains(note));

    server.remove(parent);
    await pulledDelete(parent);
    await server.fake.waitUntil(() => !server.values.containsKey(note),
        what: "bob's note being deleted");

    expect(deletes, contains('$alice:t1'));
  });

  test('A parent that could not be checked keeps its sub-items', () async {
    final server = await openReadingFromAtServer(alice);
    final todo = await todos.create(obj: 'todo', id: 't1');
    await notesOf(todo).create(obj: 'mine', id: 'n1');
    final parent = 't1.$namespace$alice';
    final note = 'n1.notes.t1.$namespace$alice';
    expect(server.values.keys, containsAll([parent, note]));
    server.unanswered.add(parent);
    final mark = server.commands.length;
    logs.records.clear();
    Iterable<String> kept() => logs
        .at('WARNING')
        .where((m) => m.startsWith('Kept the sub-items of "t1"'));

    await pulledDelete(parent);
    await server.fake.waitUntil(
        () => kept().isNotEmpty || !server.values.containsKey(note),
        what: 'the cascade deciding');
    await server.quiet();

    expect(deletes, contains('$alice:t1'));
    expect(server.deletesOf(note), isEmpty,
        reason: 'no delete of the note is sent');
    expect(server.values.keys, contains(note));
    expect(server.commands.skip(mark), contains('llookup:meta:$parent'),
        reason: 'the atServer was asked for t1');
    expect(kept(), hasLength(1));
    expect(kept().single, isNot(contains('\n')));
  });
}
