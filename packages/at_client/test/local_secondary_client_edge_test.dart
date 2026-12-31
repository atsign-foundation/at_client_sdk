import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_client/src/service/sync_service_impl.dart';
import 'package:at_client/src/storage/memory/memory_at_key_value_store.dart';
import 'package:at_client/src/storage/memory/memory_sync_queue_store.dart';
import 'package:at_client/src/sync/at_sync_queue.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/no_keys.dart';
import 'test_utils/no_op_services.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/transport.dart';

const _atSign = '@alice';

/// Where an operation waits until the test opens it, or ends.
class _Gate {
  _Gate() {
    addTearDown(open);
  }

  final _reached = Completer<void>();
  final _opened = Completer<void>();

  /// Completes once an operation is waiting here.
  Future<void> get reached => _reached.future;

  Future<void> pass() {
    if (!_reached.isCompleted) _reached.complete();
    return _opened.future;
  }

  void open() {
    if (!_opened.isCompleted) _opened.complete();
  }
}

/// A keystore that holds a put, or a remove, before it changes anything.
class _GatedKeyStore extends MemoryAtKeyValueStore {
  _GatedKeyStore() : super(_atSign);

  _Gate? putGate;
  _Gate? removeGate;

  @override
  Future<int?> put(String key, AtData value,
      {bool skipCommit = false,
      AtAssertedTimestamps? assertedTimestamps}) async {
    await putGate?.pass();
    return super.put(key, value,
        skipCommit: skipCommit, assertedTimestamps: assertedTimestamps);
  }

  @override
  Future<int?> remove(String key,
      {bool skipCommit = false, DateTime? deletedAt}) async {
    await removeGate?.pass();
    return super.remove(key, skipCommit: skipCommit, deletedAt: deletedAt);
  }
}

/// A sync queue's store that holds a put before it changes anything.
class _GatedQueueStore extends MemorySyncQueueStore {
  _Gate? putGate;

  @override
  Future<void> put(String atKey, String record) async {
    await putGate?.pass();
    await super.put(atKey, record);
  }
}

/// A storage a test can hold inside a keystore write, a queue write or the
/// client's detach.
class _GatedStorage extends InMemoryAtClientStorage {
  _GatedStorage() : super(atSign: _atSign);

  final queueStore = _GatedQueueStore();
  _Gate? detachGate;

  @override
  final _GatedKeyStore keyStore = _GatedKeyStore();

  @override
  final AtSyncQueue syncQueue = AtSyncQueue(atSign: _atSign);

  @override
  Future<void> openBackend() => syncQueue.open(store: queueStore);

  @override
  Future<void> closeBackend() async {
    await syncQueue.close();
    await keyStore.close();
  }

  @override
  Future<void> detach(AtClient owner) async {
    await detachGate?.pass();
    await super.detach(owner);
  }
}

class _CountingSyncService extends NoOpSyncService {
  int syncsAsked = 0;

  @override
  void sync() => syncsAsked++;
}

/// What a client's own [LocalSecondary] says of a write in progress, and what
/// it reads from that client as the client changes.
void main() {
  const key = 'public:email.wavi@alice';

  final logs = RecordedLogs();
  late _GatedStorage storage;

  /// Every connection the client built, with the commands each was sent.
  late List<({AtLookUp lookUp, List<String> sent})> connections;

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(StatsVerbBuilder());
  });

  setUp(() {
    storage = _GatedStorage();
    addTearDown(storage.close);
    connections = [];
    logs.records.clear();
  });

  AtLookupMuxable lookUps({
    required String atSign,
    required AtRootDomain rootDomain,
    required AtAuthenticator? authenticator,
    SecondaryAddressFinder? secondaryAddressFinder,
  }) {
    final lookUp = MockAtLookupImpl();
    final sent = <String>[];
    when(() => lookUp.executeCommand(any(), auth: any(named: 'auth')))
        .thenAnswer((invocation) async {
      final command = invocation.positionalArguments.first as String;
      sent.add(command);
      return command.startsWith('scan')
          ? 'data:["@alice:phone.wavi@bob"]'
          : null;
    });
    connections.add((lookUp: lookUp, sent: sent));
    return lookUp;
  }

  /// A client on [storage], with no services set, stopped when the test ends.
  Future<AtClientImpl> createClient() async {
    // NOTE: legacy, whose client runs no post-quantum start-up, so nothing
    // but the test writes or asks for a sync.
    final client = await AtClientImpl.create(
        _atSign,
        'wavi',
        AtClientPreference(posture: PqPosture.legacy)
          ..rootDomain = '127.0.0.1'
          ..rootPort = 1,
        atKeysIo: noKeysFor(_atSign),
        lookUps: lookUps,
        secondaryAddressFinder: defaultAtDirectory,
        storage: storage) as AtClientImpl;
    addTearDown(client.stop);
    return client;
  }

  UpdateVerbBuilder update(String key, String value) => UpdateVerbBuilder()
    ..atKey = AtKey.fromString(key)
    ..value = value;

  Future<String?> valueOf(LocalSecondary local, String key) =>
      local.executeVerb(LLookupVerbBuilder()..atKey = AtKey.fromString(key));

  group('isWriteInProgress', () {
    test(
        'Given a put of a key that is still writing to the store, when the '
        'class is asked whether a write to that key is in progress, then it '
        'says yes, and once the put has finished, no', () async {
      final local = (await createClient()).getLocalSecondary()!;
      final gate = storage.keyStore.putGate = _Gate();

      final put = local.executeVerb(update(key, 'local'));
      await gate.reached;

      expect(await storage.keyStore.exists(key), isFalse,
          reason: 'the premise: the put has not yet written its record');
      expect(local.isWriteInProgress(key), isTrue,
          reason: 'the put has started and not finished');

      gate.open();
      await put;

      expect(await storage.keyStore.exists(key), isTrue,
          reason: 'the premise: the put wrote its record');
      expect(local.isWriteInProgress(key), isFalse,
          reason: 'the put has finished');
    });

    test(
        'Given a delete of a key that is still removing from the store, when '
        'the class is asked whether a write to that key is in progress, then '
        'it says yes, and once the delete has finished, no', () async {
      final local = (await createClient()).getLocalSecondary()!;
      await local.executeVerb(update(key, 'local'));
      expect(local.isWriteInProgress(key), isFalse,
          reason: 'the premise: the put that made the record has finished, so '
              'a yes below is the delete\'s');
      final gate = storage.keyStore.removeGate = _Gate();

      final delete =
          local.executeVerb(DeleteVerbBuilder()..atKey = AtKey.fromString(key));
      await gate.reached;

      expect(await storage.keyStore.exists(key), isTrue,
          reason: 'the premise: the delete has not yet removed the record');
      expect(local.isWriteInProgress(key), isTrue,
          reason: 'the delete has started and not finished');

      gate.open();
      await delete;

      expect(await storage.keyStore.exists(key), isFalse,
          reason: 'the premise: the delete removed the record');
      expect(local.isWriteInProgress(key), isFalse,
          reason: 'the delete has finished');
    });

    test(
        'Given a local put of a public key held after its store write and '
        'before its sync queue entry, when a sync pull brings a change to the '
        'same key, then the pull returns while the put is still held, the '
        'local record keeps the local value, and the pull reports a conflict '
        'for that key', () async {
      final client = await createClient();
      final local = client.getLocalSecondary()!;
      final notifications = MockNotificationService();
      when(() => notifications.subscribe(
              regex: any(named: 'regex'),
              shouldDecrypt: any(named: 'shouldDecrypt')))
          .thenAnswer((_) => const Stream.empty());
      client.notificationService = notifications;
      final remote = MockRemoteSecondary();
      when(() => remote.executeVerb(any(that: isA<SyncVerbBuilder>())))
          .thenAnswer((_) async => 'data:${jsonEncode([
                    {
                      'atKey': key,
                      'value': 'from the atServer',
                      'metadata': null,
                      'commitId': 1,
                      'operation': '+',
                    }
                  ])}');
      final sync = await SyncServiceImpl.create(client,
          remoteSecondary: remote, warmStartSync: false) as SyncServiceImpl;
      addTearDown(sync.close);
      final gate = storage.queueStore.putGate = _Gate();
      var putFinished = false;
      final put = local
          .executeVerb(update(key, 'local'))
          .whenComplete(() => putFinished = true);
      await gate.reached;
      expect(local.isWriteInProgress(key), isTrue,
          reason: 'the premise: the put is in progress as the pull starts');

      final result = await sync
          .syncInternal(1, SyncRequest()..result = SyncResult())
          .timeout(const Duration(seconds: 5),
              onTimeout: () => fail('the pull did not return within 5 '
                  'seconds while the put was held'));

      expect(putFinished, isFalse,
          reason: 'the pull returned while the put was still held');
      expect(await local.peekSyncQueue(), isEmpty,
          reason: 'the put has not reached the sync queue, so the queue is '
              'not what told the pull of a conflict');
      expect(await valueOf(local, key), 'data:local',
          reason: 'a pull does not write over a put still in progress');
      final pulled = result.keyInfoList.single;
      expect(pulled.key, key,
          reason: 'the pull reports the one change it was sent');
      expect(pulled.conflictInfo?.localValue, 'local',
          reason: 'a put still in progress is a conflict, and the pull '
              'reports the value it kept');
      expect(pulled.conflictInfo?.remoteValue, 'from the atServer',
          reason: 'and the value it did not apply');

      gate.open();
      await put;
      expect(await local.peekSyncQueue(), [key],
          reason: 'the premise: the put was held before its queue entry, '
              'which it makes once released');
    });
  });

  group('The sync service a put asks', () {
    test(
        'Given a client whose local secondary was built before it had a sync '
        'service, when it is given one and a key that syncs is put, then that '
        'sync service is asked to sync, and when it is given another and a '
        'key is put again, then the second is asked', () async {
      final client = await createClient();
      final local = client.getLocalSecondary()!;
      expect(() => client.syncService, throwsStateError,
          reason: 'the premise: the client has a local secondary and no sync '
              'service');
      final first = _CountingSyncService();
      final second = _CountingSyncService();

      // NOTE: a client asks a service for a sync as it is given it, so only
      // what a put adds to the count is the put's.
      client.syncService = first;
      expect(first.syncsAsked, 1,
          reason: 'the premise: the client has made its own request already, '
              'so none is left to be taken for the put\'s');
      first.syncsAsked = 0;
      await local.executeVerb(update(key, 'one'));
      expect(first.syncsAsked, 1,
          reason: 'the put asks the service the client has now');

      client.syncService = second;
      expect(first.syncsAsked, 1,
          reason: 'the premise: replacing a service asks nothing more of it');
      expect(second.syncsAsked, 1,
          reason: 'the premise: the client has made its own request of this '
              'service too');
      first.syncsAsked = 0;
      second.syncsAsked = 0;
      await local.executeVerb(update(key, 'two'));
      expect(second.syncsAsked, 1,
          reason: 'the put asks the service that replaced the first');
      expect(first.syncsAsked, 0,
          reason: 'a service the client no longer has is not asked');
    });

    test(
        'Given a client that has not been given a sync service yet, when a '
        'key that syncs is put, then the put succeeds, the write is in the '
        'sync queue, and one WARNING line names the key', () async {
      final client = await createClient();
      final local = client.getLocalSecondary()!;
      expect(() => client.syncService, throwsStateError,
          reason: 'the premise: the client has no sync service');

      await local.executeVerb(update(key, 'local'));

      expect(await valueOf(local, key), 'data:local',
          reason: 'the put succeeds with nobody to ask for a sync');
      expect(await local.peekSyncQueue(), [key],
          reason: 'the write waits in the queue for a later sync');
      expect(
          logs.records
              .where((r) => r.message.contains(key))
              .map((r) => r.level),
          ['WARNING'],
          reason: 'a sync that could not be asked for is said once, and is a '
              'condition rather than a defect');
    });

    test(
        'Given a client part-way through its stop, its sync service gone and '
        'its storage not yet released, when a key that syncs is put, then the '
        'put succeeds, the write is in the sync queue, and no line about '
        'asking sync names the key', () async {
      const earlierKey = 'public:phone.wavi@alice';
      final client = await createClient();
      final local = client.getLocalSecondary()!;
      final sync = _CountingSyncService();
      client.syncService = sync;
      expect(sync.syncsAsked, 1,
          reason: 'the premise: the client has made its own request already');
      await local.executeVerb(update(earlierKey, 'local'));
      expect(sync.syncsAsked, 2,
          reason: 'the premise: until the stop, a put asks this service');
      final gate = storage.detachGate = _Gate();
      var stopped = false;
      final stopping = client.stop().whenComplete(() => stopped = true);
      await gate.reached;
      expect(() => client.syncService, throwsA(isA<StoppedException>()),
          reason: 'the premise: the stop has taken the sync service away');

      await local.executeVerb(update(key, 'local'));

      expect(await valueOf(local, key), 'data:local',
          reason: 'the storage is not released yet, so the put succeeds');
      expect(await local.peekSyncQueue(), [earlierKey, key],
          reason: 'the write waits in the queue for the next client');
      expect(sync.syncsAsked, 2,
          reason: 'a stopping client\'s put asks no sync service');
      expect(stopped, isFalse,
          reason: 'the premise: the put ran while the stop was part-way '
              'through');
      expect(logs.at('INFO'), contains(contains('stop() called')),
          reason: 'the control: what the client logs is being recorded');
      expect(logs.records.where((r) => r.message.contains(key)), isEmpty,
          reason: 'a client that is stopping has no sync to ask, which is not '
              'worth a line');

      gate.open();
      await stopping;
    });
  });

  test(
      'Given a client that built its own connection after its local secondary '
      'was built, when the keys another Atsign shared are listed, then the '
      'scan goes to that connection', () async {
    final client = await createClient();
    expect(
        client.getRemoteSecondary()!.atLookUp, same(connections.single.lookUp),
        reason: 'the premise: the client was handed no connection and built '
            'this one');

    final keys = await client.getKeys(sharedBy: '@bob');

    expect(connections.single.sent, ['scan:@bob\n'],
        reason: 'the local secondary holds none of the keys @bob shared, so '
            'it asks over the client\'s connection');
    expect(keys, ['@alice:phone.wavi@bob'],
        reason: 'and the answer that connection gave is what is listed');
  });

  test(
      'Given a released local secondary, when its sync queue is peeked, then '
      'the refusal is a StoppedException that names the client\'s Atsign',
      () async {
    final client = await createClient();
    final local = client.getLocalSecondary()!;
    expect(await local.peekSyncQueue(), isEmpty,
        reason: 'the premise: the queue answers until the client stops');

    await client.stop();

    expect(storage.syncQueue.isOpen, isTrue,
        reason: 'the premise: the queue itself is still open, so the refusal '
            'is the local secondary\'s');
    await expectLater(
        local.peekSyncQueue(),
        throwsA(isA<StoppedException>()
            .having((e) => e.message, 'message', contains(_atSign))),
        reason: 'a caller holding several clients is told which one stopped');
  });
}
