import 'dart:async';
import 'dart:io';

import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/manager/monitor.dart';
import 'package:at_client/src/secret_sharing/at_client_secret_sharing.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_client/src/service/sync_service_impl.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show AtData, AtKeyValueStore, AtMetaData;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'storage/storage_contract.dart' show FakeClient;
import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/hive_store.dart';
import 'test_utils/no_keys.dart';
import 'test_utils/transport.dart';

class _FakeVerbBuilder extends Fake implements VerbBuilder {}

/// A muxable whose start waits until it is released or closed, so a stop can
/// land while the monitor is starting.
class _GatedMuxable extends Fake implements AtLookupMuxable {
  final Completer<void> startGate = Completer<void>();
  final List<String> calls = [];

  /// What ended the start, once something has.
  Object? startEndedBy;

  _GatedMuxable() {
    // NOTE: a muxable never started has nobody awaiting the gate its stop
    // fails.
    startGate.future.ignore();
  }

  @override
  Stream<String> get notifications => const Stream.empty();

  @override
  Stream<bool> get notificationConnectionUp => const Stream.empty();

  @override
  Stream<UnAuthenticatedException> get notificationRefusals =>
      const Stream.empty();

  @override
  Future<void> startNotifications({
    String? regex,
    Future<int?> Function()? getLastNotificationTime,
    bool selfNotificationsEnabled = true,
  }) async {
    calls.add('start');
    try {
      await startGate.future;
    } catch (e) {
      startEndedBy = e;
      rethrow;
    }
  }

  /// Takes real time, as closing a socket does, so a close that did not wait
  /// for the teardown returns before this is recorded.
  @override
  Future<void> stopNotifications() async {
    await Future.delayed(const Duration(milliseconds: 50));
    calls.add('stopNotifications');
  }

  @override
  Future<void> stop() async {
    calls.add('stop');
    if (!startGate.isCompleted) {
      startGate.completeError(StoppedException('the lookup is stopped'));
    }
  }
}

/// A keystore whose next-expiry answer waits for [_gate] and then fails the
/// way a store closed underneath it does.
class _GatedExpiryStore extends Fake
    implements AtKeyValueStore<String, AtData, AtMetaData?> {
  final Future<void> _gate;

  _GatedExpiryStore(this._gate);

  @override
  Future<DateTime?> nextExpiresAt() async {
    await _gate;
    throw StateError('Box has already been closed.');
  }

  @override
  Future<DateTime?> nextAvailableAt({DateTime? asOf}) async {
    await _gate;
    throw StateError('Box has already been closed.');
  }
}

class _TestSyncProgressListener extends SyncProgressListener {
  final void Function(SyncProgress) onEvent;
  _TestSyncProgressListener(this.onEvent);

  @override
  void onSyncProgressEvent(SyncProgress syncProgress) {
    onEvent(syncProgress);
  }
}

/// What `stop()` ends, and what a caller still holding a stopped client's
/// parts is told.
void main() {
  final recorded = RecordedLogs();

  setUpAll(() {
    recorded.installOn(level: 'finer');
    registerFallbackValue(_FakeVerbBuilder());
    registerFallbackValue(AtKey());
  });

  group('AtConnection', () {
    test('after close, an attempt answers stopped without trying', () async {
      var tries = 0;
      final connection = AtConnection(
          atSign: '@stopped',
          attempt: (_) async {
            tries++;
            return AtConnectionState.online();
          });
      await connection.close();

      final state = await connection.attempt();

      expect(state.cause, AtConnectionCause.stopped);
      expect(tries, 0, reason: 'a stopped client has no connection to try');
    });

    test('a paused listener on changes does not hold up the close', () async {
      final connection = AtConnection(
          atSign: '@paused', attempt: (_) async => AtConnectionState.online());
      var ended = false;
      final subscription =
          connection.changes.listen((_) {}, onDone: () => ended = true);
      subscription.pause();

      await connection.close().timeout(const Duration(seconds: 2),
          onTimeout: () => fail('close waited for a subscriber that is '
              'paused, which is a stop that never returns'));

      expect(ended, isFalse, reason: 'a paused subscriber has taken nothing');
      subscription.resume();
      await Future.delayed(Duration.zero);
      expect(ended, isTrue,
          reason: 'and it still gets the done event when it resumes: the '
              'stream is closed, not abandoned');
    });

    test('a close during awaitOnline ends the wait at once', () async {
      final connection = AtConnection(
          atSign: '@waiting',
          attempt: (_) async =>
              AtConnectionState.offline(AtConnectionCause.unreachable));
      final waited = Stopwatch()..start();
      final waiting = connection.awaitOnline(
          budget: const Duration(seconds: 30),
          retryInterval: const Duration(seconds: 10));
      await Future.delayed(const Duration(milliseconds: 100));

      await connection.close();
      final state = await waiting.timeout(const Duration(seconds: 5),
          onTimeout: () => fail('the wait sat out its retry interval'));

      expect(state.cause, AtConnectionCause.stopped);
      expect(waited.elapsed, lessThan(const Duration(seconds: 2)));
    });
  });

  group('Monitor.close', () {
    Monitor monitorOn(AtLookupMuxable lookUp) => Monitor(
          atSign: '@monitor',
          atClientPreference: AtClientPreference(),
          lookUp: lookUp,
          handleNotification: (_) async {},
          getLastNotificationTime: () async => null,
        );

    test('ends a start in flight and returns once the teardown has run',
        () async {
      final lookUp = _GatedMuxable();
      final monitor = monitorOn(lookUp);
      monitor.start();
      await Future.delayed(const Duration(milliseconds: 20));
      expect(lookUp.calls, ['start']);

      await monitor.close().timeout(const Duration(seconds: 5),
          onTimeout: () => fail('close waited on the start it should end'));

      expect(lookUp.calls, ['start', 'stop', 'stopNotifications'],
          reason: 'the lookup is stopped first, so the start fails at once, '
              'and the teardown has run by the time close returns');
      expect(() => monitor.start(), throwsA(isA<StoppedException>()));
    });

    test('a paused listener on its state stream does not hold it up', () async {
      final monitor = monitorOn(_GatedMuxable());
      var ended = false;
      final subscription =
          monitor.currentStateStream.listen((_) {}, onDone: () => ended = true);
      subscription.pause();

      await monitor.close().timeout(const Duration(seconds: 2),
          onTimeout: () => fail('close waited for a paused subscriber'));

      subscription.resume();
      await Future.delayed(Duration.zero);
      expect(ended, isTrue,
          reason: 'the paused listener still gets its done event, once it '
              'is reading again');
    });
  });

  group('NotificationServiceImpl', () {
    late MockAtClientImpl atClient;

    setUp(() {
      atClient = MockAtClientImpl();
      when(() => atClient.getCurrentAtSign()).thenReturn('@alice');
      when(() => atClient.atSign).thenReturn(Atsign('@alice'));
      when(() => atClient.enrollmentId).thenReturn(null);
      when(() => atClient.getPreferences()).thenReturn(AtClientPreference()
        ..namespace = 'wavi'
        ..monitorAutoStart = false);
    });

    Future<NotificationServiceImpl> service(AtLookupMuxable lookUp) async {
      final finder = MockSecondaryAddressFinder();
      when(() => finder.findSecondary(any()))
          .thenAnswer((_) async => SecondaryAddress('bob.example', 1));
      return await NotificationServiceImpl.create(atClient,
          monitor: Monitor(
            atSign: '@alice',
            atClientPreference: AtClientPreference(),
            lookUp: lookUp,
            handleNotification: (_) async {},
            getLastNotificationTime: () async => null,
          ),
          secondaryAddressFinder: finder) as NotificationServiceImpl;
    }

    /// Catalogue: features/at_lookup/close_and_stop.feature
    test('A stopped monitor ends its lookup at once', () async {
      final lookUp = _GatedMuxable();
      final notifications = await service(lookUp);
      notifications.startListening();
      await Future.delayed(const Duration(milliseconds: 20));
      expect(lookUp.calls, ['start'], reason: 'the start must be in flight');

      await notifications.stop().timeout(const Duration(seconds: 5),
          onTimeout: () => fail('the stop waited for the start to finish'));

      expect(lookUp.startEndedBy, isA<StoppedException>(),
          reason: 'the stop ended the lookup under the start, rather than '
              'waiting for an atServer that may never answer');
      expect(lookUp.calls, containsAllInOrder(['stop', 'stopNotifications']));
    });

    test('refuses a subscription or a start after stop', () async {
      final notifications = await service(_GatedMuxable());
      await notifications.stop();

      expect(() => notifications.subscribe(regex: '.*'),
          throwsA(isA<StoppedException>()));
      expect(() => notifications.subscribeFiltered(namespace: 'wavi'),
          throwsA(isA<StoppedException>()));
      expect(() => notifications.startListening(),
          throwsA(isA<StoppedException>()));
    });

    test('a status poll between checks ends as soon as the service stops',
        () async {
      final remote = MockRemoteSecondary();
      when(() => atClient.getRemoteSecondary()).thenReturn(remote);
      when(() => remote.executeVerb(any())).thenAnswer((_) async => 'data:n1');
      when(() => atClient.notifyStatus(any()))
          .thenAnswer((_) async => 'data:queued');
      final notifications = await service(_GatedMuxable());
      final pending = notifications.notify(NotificationParams.forUpdate(
          (AtKey.shared('phone', namespace: 'wavi', sharedBy: '@alice')
                ..sharedWith('@bob'))
              .build()));
      // Past the first check, into a two-second pause.
      await Future.delayed(const Duration(milliseconds: 700));
      final stopped = Stopwatch()..start();

      await notifications.stop();
      await pending;

      expect(stopped.elapsed, lessThan(const Duration(seconds: 1)),
          reason: 'the pause is cut short by the stop, so nothing is left '
              'waiting to ask a closed connection');
    });
  });

  group('SyncServiceImpl.close', () {
    Future<(SyncServiceImpl, MockRemoteSecondary)> createMockSync() async {
      final atClient = MockAtClientImpl();
      final remote = MockRemoteSecondary();
      final notifications = MockNotificationService();
      when(() => atClient.getCurrentAtSign()).thenReturn('@alice');
      when(() => atClient.enrollmentId).thenReturn(null);
      when(() => atClient.getPreferences()).thenReturn(AtClientPreference());
      when(() => atClient.notificationService).thenReturn(notifications);
      when(() => notifications.subscribe(
              regex: any(named: 'regex'),
              shouldDecrypt: any(named: 'shouldDecrypt')))
          .thenAnswer((_) => const Stream.empty());
      final sync = await SyncServiceImpl.create(atClient,
          remoteSecondary: remote, warmStartSync: false) as SyncServiceImpl;
      return (sync, remote);
    }

    test(
        'Given a sync service that was handed its connection, when it is '
        'closed, then sync stops and that connection is left open', () async {
      final (sync, remote) = await createMockSync();
      final caughtUp = expectLater(
          sync.waitUntilCaughtUp(), throwsA(isA<StoppedException>()),
          reason: 'a caller waiting to catch up is told the service stopped, '
              'rather than waiting for ever on events that will not come');

      await sync.close();

      verifyNever(() => remote.closeConnection());
      await caughtUp;
      sync.sync();
      await Future.delayed(Duration.zero);
      verifyNever(() => remote.executeVerb(any()));
    });

    group('Given a closed sync service', () {
      test(
          'when a caller begins waitUntilCaughtUp, then the wait fails at '
          'once with StoppedException', () async {
        final (sync, _) = await createMockSync();
        await sync.close();
        Object? outcome;
        final firstTimer = Completer<Object?>();
        Timer.run(() => firstTimer.complete(outcome));
        unawaited(sync.waitUntilCaughtUp().then((_) => outcome = 'caught up',
            onError: (Object e) => outcome = e));

        expect(await firstTimer.future, isA<StoppedException>(),
            reason: 'a stopped service sends no further event, so a wait not '
                'told before the next timer is never told');
      });

      test(
          'when a progress listener is added, then that listener hears '
          'exactly one event, and the event is marked stopped', () async {
        final (sync, _) = await createMockSync();
        await sync.close();
        final heard = <SyncProgress>[];

        sync.addProgressListener(_TestSyncProgressListener(heard.add));
        expect(heard, isEmpty,
            reason: 'a late listener is told after addProgressListener '
                'returns, never while its caller is still inside the call');
        await Future.delayed(Duration.zero);

        expect(heard, hasLength(1));
        expect(heard.single.stopped, isTrue);
        expect(sync.syncProgressListenerSize(), 0,
            reason: 'a stopped service sends nothing more, so a listener it '
                'kept could only hear what a round left running sends late');
      });

      test(
          'when a listener that throws on the stopped event is added, then '
          'the error is logged at warning and not raised', () async {
        final (sync, _) = await createMockSync();
        await sync.close();
        recorded.records.clear();

        sync.addProgressListener(_TestSyncProgressListener(
            (_) => throw StateError('late listener failed')));
        await Future.delayed(Duration.zero);

        expect(
            recorded.at('WARNING'), contains(contains('late listener failed')));
      });
    });

    group('Given a running sync service with a progress listener', () {
      test(
          'when the listener throws on the stopped event, then close() logs '
          'the error at warning and completes', () async {
        final (sync, _) = await createMockSync();
        sync.addProgressListener(_TestSyncProgressListener(
            (_) => throw StateError('listener failed during stop')));
        recorded.records.clear();

        await sync.close();

        expect(recorded.at('WARNING'),
            contains(contains('listener failed during stop')));
      });

      test(
          'when the listener removes itself on the stopped event, then '
          'close() completes and tells every listener', () async {
        final (sync, _) = await createMockSync();
        late final SyncProgressListener leaving;
        leaving = _TestSyncProgressListener(
            (_) => sync.removeProgressListener(leaving));
        final heard = <SyncProgress>[];
        sync.addProgressListener(leaving);
        sync.addProgressListener(_TestSyncProgressListener(heard.add));

        await sync.close();

        expect(heard.map((p) => p.stopped), [true],
            reason: 'one listener leaving the list must not stop the others '
                'from being told');
      });
    });

    test(
        'Given a progress listener that closes the service when it hears the '
        'stopped event, when the service is closed, then that listener hears '
        'exactly one event', () async {
      final (sync, _) = await createMockSync();
      var heard = 0;
      sync.addProgressListener(_TestSyncProgressListener((_) {
        heard++;
        if (heard < 50) unawaited(sync.close());
      }));

      await sync.close();

      expect(heard, 1,
          reason: 'a close() begun on a service already stopped tells no '
              'listener again');
    });

    group(
        'Given a sync service whose close() has told its listeners and not '
        'yet returned', () {
      test(
          'when a caller begins waitUntilCaughtUp, then the wait fails with '
          'StoppedException', () async {
        final (sync, _) = await createMockSync();
        final stopping = sync.close();
        Object? outcome;
        unawaited(sync.waitUntilCaughtUp().then((_) => outcome = 'caught up',
            onError: (Object e) => outcome = e));
        await stopping;

        await Future.delayed(Duration.zero);

        expect(outcome, isA<StoppedException>(),
            reason: 'the wait began after close had told its listeners, so '
                'only the late-listener path can tell it');
      });
    });
  });

  group('AtCollection', () {
    test('ends when every source it reads has ended, and its scheduler with it',
        () async {
      final notifications = StreamController<AtNotification>.broadcast();
      final dataEvents = StreamController<DataEvent>.broadcast();
      final atClient = MockAtClientImpl();
      when(() => atClient.atSign).thenReturn(Atsign('@alice'));
      final collection = collectionWithInjectedBoth<Map<String, dynamic>>(
          atClient, 'things.wavi', const Duration(days: 1),
          notifications: notifications.stream, dataEvents: dataEvents.stream);
      collection.availableEvents;
      final watched = expectLater(collection.watch(), emitsDone);

      await notifications.close();
      await Future.delayed(Duration.zero);
      expect(collection.hasEnded, isFalse,
          reason: 'its data events can still reach it');
      await dataEvents.close();
      await watched;

      expect(collection.hasEnded, isTrue);
      expect(collection.availableSchedulerStopped, isTrue,
          reason: 'its timer would otherwise outlive the client');
    });
  });

  group('AtClientImpl.stop', () {
    late Directory dir;
    late List<MockAtLookupImpl> built;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('client_stop_');
      built = [];
      AtClientManager.getInstance().reset();
    });

    tearDown(() async {
      for (final c
          in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
        await c.stop();
      }
      AtClientManager.getInstance().reset();
      dir.deleteSync(recursive: true);
    });

    AtLookupMuxable recording({
      required String atSign,
      required AtRootDomain rootDomain,
      required AtAuthenticator? authenticator,
      SecondaryAddressFinder? secondaryAddressFinder,
    }) {
      final lookUp = MockAtLookupImpl();
      when(() => lookUp.isConnectionAvailable()).thenReturn(false);
      when(() => lookUp.close()).thenAnswer((_) async {});
      when(() => lookUp.stopNotifications()).thenAnswer((_) async {});
      when(() => lookUp.executeCommand(any(), auth: any(named: 'auth')))
          .thenAnswer((_) async => 'data:null');
      built.add(lookUp);
      return lookUp;
    }

    Future<AtClientImpl> client(String atSign,
            {AtClientStorage? storage}) async =>
        await buildAtClient(
        atSign: atSign,
        namespace: 'wavi',
        preference: AtClientPreference()
          ..hiveStoragePath = dir.path
          ..namespace = 'wavi'
          ..monitorAutoStart = false,
        secondaryAddressFinder: defaultAtDirectory,
        atKeysIo: noKeysFor(atSign),
        lookUps: recording,
        storage: storage ?? hiveStoreAt(atSign, dir.path)) as AtClientImpl;

    test('a second stop waits for the teardown the first one started',
        () async {
      final stopping = await client('@twostops');
      // The first connection to be closed parks, so the teardown is provably
      // still running when the second caller arrives.
      final closing = Completer<void>();
      when(() => built.first.stop()).thenAnswer((_) => closing.future);

      final first = stopping.stop();
      await Future.delayed(const Duration(milliseconds: 20));
      var secondReturned = false;
      final second = stopping.stop().then((_) => secondReturned = true);
      await Future.delayed(const Duration(milliseconds: 50));

      expect(secondReturned, isFalse,
          reason: 'a caller that awaits stop() is told the client is torn '
              'down. Returning while the first teardown is still running '
              'hands it a client whose connections and timers are still '
              'live, which is the whole property this is for');

      closing.complete();
      await Future.wait([first, second]);
      expect(secondReturned, isTrue);
      for (final lookUp in built) {
        verify(() => lookUp.stop()).called(1);
      }
    });

    test('closes every connection it opened: its own, sync\'s, the monitor\'s',
        () async {
      final stopping = await client('@closesall');
      expect(built, hasLength(3));

      await stopping.stop();

      for (final lookUp in built) {
        verify(() => lookUp.stop()).called(1);
      }
    });

    test('closes services a setter replaced, and waits for them', () async {
      final running = await client('@replaced');
      running.syncService =
          await SyncServiceImpl.create(running, warmStartSync: false);
      running.notificationService = await NotificationServiceImpl.create(
          running,
          lookUps: running.lookUps,
          secondaryAddressFinder: running.secondaryAddressFinder);
      expect(built, hasLength(5));

      await running.stop();

      for (final lookUp in built) {
        verify(() => lookUp.stop()).called(1);
      }
    });

    test(
        'Given a sync service that built its own connection, when it is '
        'closed, then sync stops and that connection is closed', () async {
      final running = await client('@ownsone');
      final sync = await SyncServiceImpl.create(running, warmStartSync: false)
          as SyncServiceImpl;
      expect(built, hasLength(4));
      final own = built.last;
      bool? haltedFirst;
      when(() => own.stop()).thenAnswer((_) async {
        haltedFirst = sync.isStopped;
      });

      await sync.close();

      expect(sync.isStopped, isTrue);
      verify(() => own.stop()).called(1);
      expect(haltedFirst, isTrue,
          reason: 'sync halts before its connection closes, so no round '
              'reaches for a closed connection');
      for (final other in built.take(3)) {
        verifyNever(() => other.stop());
      }
    });

    test('a paused listener on dataEvents does not hold up the stop', () async {
      final running = await client('@pauseddata');
      var ended = false;
      final subscription =
          running.dataEvents.listen((_) {}, onDone: () => ended = true);
      subscription.pause();

      await running.stop().timeout(const Duration(seconds: 5),
          onTimeout: () => fail('stop waited for a subscriber that is '
              'paused, and an application is free to pause one'));

      subscription.resume();
      await Future.delayed(Duration.zero);
      expect(ended, isTrue);
    });

    test(
        'closing an in-memory store returns while a listener on its changes '
        'is paused', () async {
      final storage = InMemoryAtClientStorage(atSign: '@pausedstore');
      await storage.attach(FakeClient('@pausedstore', 'e1'));
      var ended = false;
      final subscription =
          storage.keyStore.changes.listen((_) {}, onDone: () => ended = true);
      subscription.pause();
      expect(subscription.isPaused, isTrue,
          reason: 'the listener must be paused when the close starts');

      await storage.close().timeout(const Duration(seconds: 5),
          onTimeout: () => fail('close waited for a listener that is '
              'paused, and an application is free to pause one'));

      expect(ended, isFalse, reason: 'a paused listener has taken nothing');
      subscription.resume();
      await Future.delayed(Duration.zero);
      expect(ended, isTrue,
          reason: 'it is told the stream has ended once it resumes');
    });

    test(
        'stopping a client returns while a listener on its in-memory '
        'store\'s changes is paused', () async {
      final storage =
          InMemoryAtClientStorage(atSign: '@pausedclient', closedByClient: true);
      final running = await client('@pausedclient', storage: storage);
      final subscription =
          storage.keyStore.changes.listen((_) {}, onDone: () {});
      addTearDown(subscription.resume);
      subscription.pause();
      expect(subscription.isPaused, isTrue,
          reason: 'the listener must be paused when the stop starts');

      await running.stop().timeout(const Duration(seconds: 5),
          onTimeout: () => fail('stop waited for a listener on its store '
              'that is paused, and an application is free to pause one'));

      subscription.resume();
    });

    test('ends a collection it built, and the collection\'s scheduler',
        () async {
      final running = await client('@collects');
      final collection = await running.collection<Map<String, dynamic>>(
          'things.wavi', const Duration(days: 1));
      collection.availableEvents;
      expect(collection.availableSchedulerStopped, isFalse);

      await running.stop();
      await Future.delayed(Duration.zero);

      expect(collection.hasEnded, isTrue);
      expect(collection.availableSchedulerStopped, isTrue);
    });

    test('ends a secret wait still in flight', () async {
      final running = await client('@waits');
      final wait = expectLater(
          AtClientSecretSharing.forClient(running).waitForSecret(
              'wavi', 'never',
              timeout: const Duration(minutes: 5)),
          throwsA(isA<StoppedException>()));

      await running.stop();

      await wait.timeout(const Duration(seconds: 5),
          onTimeout: () => fail('the wait outlived the client'));
    });

    test('a sweep that runs on past the stop ends quietly', () async {
      final stopping = await client('@sweeps');
      await stopping.stop();
      recorded.records.clear();

      await stopping.expirySweepForTest();
      await stopping.availabilitySweepForTest();

      expect(
          recorded.at('WARNING'),
          containsAll([
            'Abandoned the expiry sweep: the client stopped',
            'Abandoned the availability sweep: the client stopped',
          ]),
          reason: 'each abandoned sweep says so, once');
      expect(recorded.at('WARNING'), isNot(contains(contains('failed'))),
          reason: 'the store is gone because the client stopped; that is not '
              'a failed sweep');
      expect(recorded.records.map((r) => r.message),
          isNot(contains(contains('#0'))),
          reason: 'a stop is logged without a stack trace');
    });

    test('a stop landing while a keystore timer is re-armed ends the arm',
        () async {
      final stopping = await client('@rearms');
      final gate = Completer<void>();
      stopping.localSecondary!.keyStore = _GatedExpiryStore(gate.future);
      final arming = Future.wait([
        stopping.armExpiryTimerForTest(),
        stopping.armAvailableTimerForTest(),
      ]);

      await stopping.stop();
      gate.complete();

      await expectLater(arming, completes,
          reason: 'the store closed under the await because the client '
              'stopped, and a timer callback has nobody to hand that to');
    });

    test('a local operation after stop is refused as stopped', () async {
      final stopping = await client('@localafter');
      final key =
          AtKey.local('phone', '@localafter', namespace: 'wavi').build();
      await stopping.put(key, '123');

      await stopping.stop();

      await expectLater(stopping.get(key), throwsA(isA<StoppedException>()),
          reason: 'the store is released, so what the caller learns is that '
              'the client stopped, not that a storage box is missing');
      await expectLater(
          stopping.put(key, '456'), throwsA(isA<StoppedException>()));
    });
  });
}
