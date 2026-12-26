import 'dart:async';

import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_client/src/sync/at_sync_queue.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show AtData, AtKeyValueStore, AtMetaData, DataStoreException, KeyRemoved;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/no_keys.dart';
import 'test_utils/no_op_services.dart';
import 'test_utils/transport.dart';
import 'test_utils/virtual_timers.dart';

typedef _Store = AtKeyValueStore<String, AtData, AtMetaData?>;

/// An in-memory storage that [seed] has written to by the time its client
/// first reads it.
class _SeededStorage extends InMemoryAtClientStorage {
  _SeededStorage({required super.atSign, required this.seed});

  final Future<void> Function(_Store store) seed;

  @override
  Future<void> openBackend() async {
    await super.openBackend();
    await seed(keyStore);
  }
}

/// A store with nothing expired, whose next-expiry answer waits for [answer].
class _HeldNextExpiry extends Fake implements _Store {
  final Completer<void> asked = Completer<void>();
  final Completer<void> answer = Completer<void>();

  @override
  Future<Stream<String>> getExpiredKeys() async => const Stream.empty();

  @override
  Future<DateTime?> nextExpiresAt() async {
    asked.complete();
    await answer.future;
    return DateTime.timestamp().add(const Duration(minutes: 5));
  }
}

/// A store that fails to list its expired records, and whose next expiry is
/// already past.
class _UnlistableExpired extends Fake implements _Store {
  int asked = 0;

  @override
  Future<Stream<String>> getExpiredKeys() async {
    asked++;
    throw DataStoreException('the listing is refused');
  }

  @override
  Future<DateTime?> nextExpiresAt() async => _anHourAgo();
}

/// A mock connection for each one a client asks for.
AtLookupMuxable _quietLookUps({
  required String atSign,
  required AtRootDomain rootDomain,
  required AtAuthenticator? authenticator,
  SecondaryAddressFinder? secondaryAddressFinder,
}) {
  final lookUp = MockAtLookupImpl();
  when(() => lookUp.isConnectionAvailable()).thenReturn(false);
  when(() => lookUp.close()).thenAnswer((_) async {});
  when(() => lookUp.stopNotifications()).thenAnswer((_) async {});
  return lookUp;
}

/// A client on [storage] whose PQ start-up has finished, stopped when the test
/// ends.
Future<AtClientImpl> _clientOn(InMemoryAtClientStorage storage) async {
  addTearDown(storage.close);
  final client = await buildAtClient(
      atSign: storage.atSign,
      namespace: 'wavi',
      preference: loopbackPreference()
        ..namespace = 'wavi'
        ..atClientParticulars.appName = 'keystore_timers_test'
        ..monitorAutoStart = false,
      secondaryAddressFinder: defaultAtDirectory,
      atKeysIo: noKeysFor(storage.atSign),
      lookUps: _quietLookUps,
      syncServiceBuilder: (_) => NoOpSyncService(),
      storage: storage) as AtClientImpl;
  addTearDown(client.stop);
  await client.pqBootstrap!.startupComplete;
  return client;
}

/// A key that stays on this device, for [atSign].
AtKey _localKey(String name, String atSign) =>
    AtKey.local(name, atSign, namespace: 'wavi').build();

/// Writes a record straight into [store], with the expiry and availability
/// given, so the client that holds the store hears nothing of it.
Future<void> _plant(_Store store, AtKey key,
        {DateTime? expiresAt, DateTime? availableAt}) =>
    store.restore(
        key.toString(),
        AtData()
          ..data = 'value'
          ..metaData = (AtMetaData()
            ..createdAt = _anHourAgo()
            ..updatedAt = _anHourAgo()
            ..expiresAt = expiresAt
            ..availableAt = availableAt));

/// A time already past.
DateTime _anHourAgo() =>
    DateTime.timestamp().subtract(const Duration(hours: 1));

const _untilAvailable = Duration(minutes: 41);

/// A time [_untilAvailable] from now.
DateTime _stillToCome() => DateTime.timestamp().add(_untilAvailable);

/// The keys of the [DataUpdated] events [client] emits from here on.
List<String> _announcedBy(AtClient client) {
  final announced = <String>[];
  final subscription = client.dataEvents
      .where((event) => event is DataUpdated)
      .listen((event) => announced.add(event.key.toString()));
  addTearDown(subscription.cancel);
  return announced;
}

/// The timers a client arms for the records in its own store.
///
/// Catalogue: features/at_client/keystore_timers.feature
void main() {
  test(
      'Given a running client, when a record with a ttl is written, then a '
      'timer is armed for its expiry and stopping the client cancels it',
      () async {
    const ttl = Duration(minutes: 41);
    final clock = VirtualTimers();
    final storage = InMemoryAtClientStorage(atSign: '@timerwrite');
    final client = await clock.run(() => _clientOn(storage));
    expect(clock.held, isEmpty);

    final key = _localKey('session', '@timerwrite')
      ..metadata.ttl = ttl.inMilliseconds;
    await client.put(key, 'value');
    await pumpEventQueue();

    final armed = clock.held.where((timer) => timer.isActive).toList();
    expect(armed, hasLength(1),
        reason: 'the write arms one timer, lasting until the record expires');
    expect(armed.single.duration, greaterThan(const Duration(minutes: 40)));
    expect(armed.single.duration, lessThanOrEqualTo(ttl));

    await client.stop();

    expect(armed.single.isActive, isFalse);
  });

  test(
      "Given a record already expired, when the client's own expiry timer "
      'fires, then the record is deleted as expired and nothing is queued for '
      'sync', () async {
    final storage = InMemoryAtClientStorage(atSign: '@timerfires');
    final client = await _clientOn(storage);
    final events = <DataEvent>[];
    final subscription = client.dataEvents.listen(events.add);
    addTearDown(subscription.cancel);
    final key =
        AtKey.self('stale', namespace: 'wavi', sharedBy: '@timerfires').build();
    expect(
        LocalSecondary.shouldEnqueueForSync(key.toString(), SyncQueueOp.delete),
        isTrue,
        reason: 'a delete of this key is one that syncs');
    await _plant(storage.keyStore, key, expiresAt: _anHourAgo());
    final clock = VirtualTimers(holds: (_) => true);

    await clock.run(client.armExpiryTimerForTest);

    expect(clock.held.map((timer) => timer.duration), [Duration.zero]);
    expect(await storage.keyStore.exists(key.toString()), isTrue);
    expect(storage.syncQueue.size, 0);

    clock.held.single.fire();
    await pumpEventQueue();

    expect(await storage.keyStore.exists(key.toString()), isFalse);
    expect(events, [
      isA<DataDeleted>()
          .having((e) => e.key.toString(), 'key', key.toString())
          .having((e) => e.wasExpired, 'wasExpired', isTrue)
    ]);
    expect(storage.syncQueue.size, 0);
  });

  test(
      'Given an expired record its store refuses to remove, when a sweep '
      'removes nothing, then it arms a timer lasting 30 seconds', () async {
    final storage = InMemoryAtClientStorage(atSign: '@timerrefused');
    final client = await _clientOn(storage);
    var refusals = 0;
    storage.keyStore.preRemoveHooks.add((_, {required skipCommit}) async {
      refusals++;
      throw DataStoreException('the remove is refused');
    });
    final key = _localKey('stuck', '@timerrefused');
    await _plant(storage.keyStore, key, expiresAt: _anHourAgo());
    final clock = VirtualTimers(holds: (_) => true);

    await clock.run(client.expirySweepForTest);

    expect(refusals, 1);
    expect(await storage.keyStore.exists(key.toString()), isTrue);
    expect(clock.held.map((timer) => timer.duration),
        [const Duration(seconds: 30)]);
    expect(clock.held.single.isActive, isTrue);
  });

  test(
      'Given two expired records and a store that refuses to remove one, when '
      'a sweep removes the other, then it arms a timer lasting no time at all',
      () async {
    final storage = InMemoryAtClientStorage(atSign: '@timerpartly');
    final client = await _clientOn(storage);
    final stuck = _localKey('stuck', '@timerpartly');
    final gone = _localKey('gone', '@timerpartly');
    storage.keyStore.preRemoveHooks.add((key, {required skipCommit}) async {
      if (key == stuck.toString()) {
        throw DataStoreException('the remove is refused');
      }
    });
    await _plant(storage.keyStore, stuck, expiresAt: _anHourAgo());
    await _plant(storage.keyStore, gone, expiresAt: _anHourAgo());
    final clock = VirtualTimers(holds: (_) => true);

    await clock.run(client.expirySweepForTest);

    expect(await storage.keyStore.exists(gone.toString()), isFalse);
    expect(await storage.keyStore.exists(stuck.toString()), isTrue);
    expect(clock.held.map((timer) => timer.duration), [Duration.zero],
        reason: 'a sweep that removed something is followed at once by one '
            'for the record that remains; the 30 seconds is for a sweep that '
            'removed nothing');
  });

  test(
      'Given a store that fails to list its expired records and holds an '
      'expiry already past, when the client sweeps, then it arms a timer '
      'lasting 30 seconds', () async {
    final storage = InMemoryAtClientStorage(atSign: '@timerthrows');
    final client = await _clientOn(storage);
    final store = _UnlistableExpired();
    client.localSecondary!.keyStore = store;
    final clock = VirtualTimers(holds: (_) => true);

    await clock.run(client.expirySweepForTest);

    expect(store.asked, 1);
    expect(clock.held.map((timer) => timer.duration),
        [const Duration(seconds: 30)]);
  });

  test(
      'Given a record whose availableAt has passed, when the client sweeps '
      'twice, then the record is announced once', () async {
    final storage = InMemoryAtClientStorage(atSign: '@timerborn');
    final client = await _clientOn(storage);
    final announced = _announcedBy(client);
    final key = _localKey('due', '@timerborn');
    await _plant(storage.keyStore, key, availableAt: _anHourAgo());

    await client.availabilitySweepForTest();
    await pumpEventQueue();

    expect(announced, [key.toString()]);

    await client.availabilitySweepForTest();
    await pumpEventQueue();

    expect(announced, [key.toString()]);
  });

  test(
      'Given a client started over a store holding a record whose availableAt '
      'has passed, when it sweeps, then that record is not announced',
      () async {
    final held = _localKey('before', '@timerrestart');
    final storage = _SeededStorage(
        atSign: '@timerrestart',
        seed: (store) => _plant(store, held, availableAt: _anHourAgo()));
    final client = await _clientOn(storage);
    final announced = _announcedBy(client);
    final later = _localKey('after', '@timerrestart');
    await _plant(storage.keyStore, later, availableAt: _anHourAgo());

    await client.availabilitySweepForTest();
    await pumpEventQueue();

    expect(await storage.keyStore.exists(held.toString()), isTrue);
    expect(announced, [later.toString()],
        reason: 'the sweep announces what the client had not seen at start');
  });

  test(
      'Given a record whose availableAt is still to come, when the client arms '
      'its availability timer, then the timer lasts until then and stopping '
      'the client cancels it', () async {
    final storage = InMemoryAtClientStorage(atSign: '@timerahead');
    final client = await _clientOn(storage);
    await _plant(storage.keyStore, _localKey('due', '@timerahead'),
        availableAt: _stillToCome());
    final clock = VirtualTimers(holds: (_) => true);

    await clock.run(client.armAvailableTimerForTest);

    final armed = clock.held.single;
    expect(armed.duration, greaterThan(const Duration(minutes: 40)));
    expect(armed.duration, lessThanOrEqualTo(_untilAvailable));
    expect(armed.isActive, isTrue);

    await client.stop();

    expect(armed.isActive, isFalse);
  });

  test(
      'Given an availability timer armed for a record, when its availableAt has '
      'passed and the timer fires, then the record is announced', () async {
    final storage = InMemoryAtClientStorage(atSign: '@timeronset');
    final client = await _clientOn(storage);
    final announced = _announcedBy(client);
    final key = _localKey('due', '@timeronset');
    await _plant(storage.keyStore, key, availableAt: _stillToCome());
    final clock = VirtualTimers(holds: (_) => true);
    await clock.run(client.armAvailableTimerForTest);

    // NOTE: the sweep reads the wall clock, which firing a held timer does not
    // move, so the record's availableAt is moved into the past instead.
    await _plant(storage.keyStore, key, availableAt: _anHourAgo());
    clock.held.single.fire();
    await pumpEventQueue();

    expect(announced, [key.toString()]);
  });

  test(
      'Given a client with an expiry sweep in flight, when the client stops '
      'before the sweep finishes, then no timer is armed', () async {
    final storage = InMemoryAtClientStorage(atSign: '@timerstop');
    final client = await _clientOn(storage);
    final store = _HeldNextExpiry();
    client.localSecondary!.keyStore = store;
    final clock = VirtualTimers(holds: (_) => true);
    final sweeping = clock.run(client.expirySweepForTest);
    await store.asked.future;

    await client.stop();
    store.answer.complete();
    await sweeping;

    expect(clock.held, isEmpty);
  });

  test(
      'Given a store holding a record already expired, when a client starts '
      'over it, then the record is deleted', () async {
    final key = _localKey('stale', '@timerstart');
    final removed = <String>[];
    final storage = _SeededStorage(
        atSign: '@timerstart',
        seed: (store) async {
          final subscription = store.changes.listen((change) {
            if (change is KeyRemoved) removed.add(change.key);
          });
          addTearDown(subscription.cancel);
          await _plant(store, key, expiresAt: _anHourAgo());
        });

    await _clientOn(storage);
    await pumpEventQueue();

    expect(removed, [key.toString()]);
    expect(await storage.keyStore.exists(key.toString()), isFalse);
  });

  test(
      'Given a store holding a record whose availableAt is still to come, when a '
      'client starts over it, then its availability timer is armed for that '
      'time', () async {
    final clock = VirtualTimers();
    final storage = _SeededStorage(
        atSign: '@timerlater',
        seed: (store) => _plant(store, _localKey('due', '@timerlater'),
            availableAt: _stillToCome()));

    await clock.run(() => _clientOn(storage));

    final armed = clock.held.where((timer) => timer.isActive).toList();
    expect(armed, hasLength(1),
        reason: 'the start arms one timer, lasting until the record becomes '
            'available');
    expect(armed.single.duration, greaterThan(const Duration(minutes: 40)));
    expect(armed.single.duration, lessThanOrEqualTo(_untilAvailable));
  });
}
