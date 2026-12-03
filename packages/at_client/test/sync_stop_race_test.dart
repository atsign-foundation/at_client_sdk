import 'dart:async';

import 'package:at_client/at_client.dart';
import 'package:at_client/src/response/at_notification.dart' as at_notification;
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_client/src/service/sync_service_impl.dart';
import 'package:at_commons/at_builders.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';
import 'test_utils/mocks.dart';

/// An AtClient double whose atSign and preferences are concrete overrides, so
/// they answer the same way in every test and cannot be stubbed with `when`.
class MockAtClient extends Mock implements AtClient {
  @override
  String? getCurrentAtSign() => '@alice';

  @override
  AtClientPreference getPreferences() => AtClientPreference();
}

/// A NotificationServiceImpl double whose `subscribe` is a concrete override
/// returning a stream that never emits, so no test can stub it into emitting.
class _Progress implements SyncProgressListener {
  final List<SyncProgress> events = [];

  @override
  void onSyncProgressEvent(SyncProgress syncProgress) =>
      events.add(syncProgress);
}

class MockNotificationServiceImpl extends Mock
    implements NotificationServiceImpl {
  @override
  Stream<at_notification.AtNotification> subscribe(
      {String? regex, bool shouldDecrypt = false}) {
    return StreamController<at_notification.AtNotification>().stream;
  }
}

/// Pins that `close()` actually stops: a sync run parked on its opening network
/// read (the stats fetch inside `_isInSync`) when `close()` is called does no
/// further sync work when it resumes, and a progress listener hears that the
/// service stopped rather than being left waiting.
void main() {
  late MockAtClient atClient;
  late MockRemoteSecondary remote;
  late MockLocalSecondary local;
  late SyncServiceImpl service;

  setUpAll(() {
    registerFallbackValue(AtKey());
    registerFallbackValue(StatsVerbBuilder());
    registerFallbackValue(PutRequestOptions());
  });

  setUp(() async {
    atClient = MockAtClient();
    remote = MockRemoteSecondary();
    local = MockLocalSecondary();
    final notificationService = MockNotificationServiceImpl();

    when(() => atClient.notificationService).thenReturn(notificationService);
    when(() => atClient.getLocalSecondary()).thenReturn(local);
    when(() => atClient.get(any()))
        .thenAnswer((_) async => AtValue()..value = '7');
    when(() => local.syncQueueSize).thenAnswer((_) async => 5);
    when(() => local.peekSyncQueue(limit: any(named: 'limit')))
        .thenAnswer((_) async => <String>[]);

    service = await SyncServiceImpl.create(atClient,
        remoteSecondary: remote, warmStartSync: false) as SyncServiceImpl;
  });

  tearDown(() async {
    if (!service.isStopped) {
      await service.close();
    }
  });

  test(
      'Given a round parked on the network, when close() lands, then the '
      'round does no work when it resumes', () async {
    final park = Completer<String>();
    when(() => remote.executeVerb(any())).thenAnswer((_) => park.future);

    final progress = _Progress();
    service.addProgressListener(progress);
    service.sync();
    await Future.delayed(Duration.zero);
    verify(() => remote.executeVerb(any())).called(1);

    final stopFuture = service.close();
    park.complete('data:[{"value":"7"}]');
    await stopFuture;
    await Future.delayed(Duration(milliseconds: 20));
    verifyNever(() => local.peekSyncQueue(limit: any(named: 'limit')));
    verifyNever(() => atClient.get(any()));
    expect(progress.events, isNotEmpty,
        reason: 'the stranded run\'s listener is told, not left waiting');
    expect(progress.events.last.stopped, isTrue);
    expect(progress.events.last.atClientException?.message,
        contains('has been stopped'),
        reason: 'the run is reported as stopped, not as any other error');
  });

  test(
      'a run parked on its pull fetch when close() lands does not write the '
      'pull cursor on resume', () async {
    final park = Completer<String>();
    when(() => remote.executeVerb(any())).thenAnswer((invocation) {
      if (invocation.positionalArguments.first is StatsVerbBuilder) {
        return Future.value('data:[{"value":"9"}]');
      }
      return park.future;
    });

    final progress = _Progress();
    service.addProgressListener(progress);
    service.sync();
    await Future.delayed(Duration(milliseconds: 20));
    verify(() => remote.executeVerb(any())).called(2);

    final stopFuture = service.close();
    park.complete('data:[]');
    await stopFuture;
    await Future.delayed(Duration(milliseconds: 20));
    verifyNever(() => atClient.put(any(), any(),
        putRequestOptions: any(named: 'putRequestOptions')));
    expect(progress.events.last.atClientException?.message,
        contains('has been stopped'),
        reason: 'the stranded run is reported as stopped');
  });

  test(
      'Given a round parked on local storage, when close() lands, then the '
      'round does no work when it resumes', () async {
    when(() => remote.executeVerb(any()))
        .thenAnswer((_) async => 'data:[{"value":"9"}]');
    final park = Completer<int>();
    var parked = false;
    when(() => local.syncQueueSize).thenAnswer((_) {
      parked = true;
      return park.future;
    });

    service.sync();
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!parked && DateTime.now().isBefore(deadline)) {
      await Future.delayed(const Duration(milliseconds: 1));
    }
    expect(parked, isTrue, reason: 'the premise: the run is reading it');
    final stopping = service.close();
    clearInteractions(atClient);
    park.complete(5);
    await stopping;
    await Future.delayed(const Duration(milliseconds: 20));

    verifyNever(() => atClient.get(any()));
    verifyNever(() => local.peekSyncQueue(limit: any(named: 'limit')));
  });

  test(
      'a run parked on the network when its service is stopped and replaced '
      'does no work on resume, and the replacement reads the atServer afresh',
      () async {
    final park = Completer<String>();
    when(() => remote.executeVerb(any())).thenAnswer((_) => park.future);
    service.sync();
    await Future.delayed(Duration.zero);
    verify(() => remote.executeVerb(any())).called(1);
    await service.close();

    final order = <String>[];
    final freshRemote = MockRemoteSecondary();
    when(() => freshRemote.executeVerb(any())).thenAnswer((invocation) async {
      order.add(invocation.positionalArguments.first is StatsVerbBuilder
          ? 'fresh read'
          : 'fresh verb');
      return 'data:[{"value":"7"}]';
    });
    when(() => local.peekSyncQueue(limit: any(named: 'limit')))
        .thenAnswer((_) async {
      order.add('push queue read');
      return <String>[];
    });
    final fresh = await SyncServiceImpl.create(atClient,
        remoteSecondary: freshRemote, warmStartSync: false) as SyncServiceImpl;
    addTearDown(fresh.close);
    clearInteractions(atClient);
    clearInteractions(local);

    park.complete('data:[{"value":"7"}]');
    await Future.delayed(const Duration(milliseconds: 20));
    expect(order, isEmpty,
        reason: 'the stopped service\'s run touches nothing once it resumes');
    verifyNever(() => atClient.get(any()));
    verifyNever(() => local.syncQueueSize);
    verifyNoMoreInteractions(remote);

    fresh.sync();
    await Future.delayed(const Duration(milliseconds: 50));
    expect(order, isNotEmpty, reason: 'the replacement runs a round');
    expect(order.first, 'fresh read',
        reason: 'the replacement reads the atServer before the push queue');
  });

  test('control: without close(), the same parked run resumes and does work',
      () async {
    final park = Completer<String>();
    when(() => remote.executeVerb(any())).thenAnswer((_) => park.future);

    service.sync();
    await Future.delayed(Duration.zero);
    park.complete('data:[{"value":"7"}]');
    await Future.delayed(Duration(milliseconds: 50));

    // NOTE: without this control arm the first test's verifyNever could pass
    // because the path was never reachable at all.
    verify(() => local.peekSyncQueue(limit: any(named: 'limit')))
        .called(greaterThanOrEqualTo(1));
  });

  test('close() returns without waiting for the in-flight run', () async {
    final park = Completer<String>();
    when(() => remote.executeVerb(any())).thenAnswer((_) => park.future);

    service.sync();
    await Future.delayed(Duration.zero);

    var stopped = false;
    final stopFuture = service.close().then((_) => stopped = true);
    await Future.delayed(Duration(milliseconds: 20));
    expect(stopped, true,
        reason: 'close() does not drain or wait; the parked run is abandoned '
            'and ends at its next step once the network answers');
    park.complete('data:[{"value":"7"}]');
    await stopFuture;
    await Future.delayed(Duration(milliseconds: 20));
  });
}
