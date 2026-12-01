import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/src/manager/monitor.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/transport.dart';

const _owner = '@alice';
const _namespace = 'wavi';
const _kid = 'gen-1';

class _FakeMonitor extends Fake implements Monitor {
  @override
  NotificationListenerState currentState =
      NotificationListenerState.notConnected;
  @override
  NotificationListenerState targetState =
      NotificationListenerState.notConnected;
  @override
  Future<void> start({int? lastNotificationTime}) async {}
  @override
  void stop() {}
  @override
  Stream<NotificationListenerState> get currentStateStream =>
      const Stream.empty();
}

/// Refuses to decrypt until [filed] is set, the way a private conveyed at
/// approval lands a fraction of a second after the value sealed to it.
class _WaitingProvider extends CryptoProvider {
  @override
  final String id = 'waiting-provider';
  bool filed = false;

  /// The namespace of the generation a value waits for.
  String namespace = _namespace;

  /// What a value opens to once [filed] is set.
  String Function(String value) opens = (value) => 'opened:$value';

  @override
  Future<String> decrypt(
      CryptoContext context, AtKey atKey, String value) async {
    if (!filed) {
      throw NskeyPrivateUnavailableException(
          _owner, namespace, _kid, 'not yet received that generation');
    }
    return opens(value);
  }

  @override
  Future<String> encrypt(
          CryptoContext context, AtKey atKey, String value) async =>
      value;
}

/// Fails for a reason no filing can fix, so it must be dropped rather than
/// parked — the control that separates "wait" from "give up".
class _HopelessProvider extends CryptoProvider {
  @override
  final String id = 'hopeless-provider';

  @override
  Future<String> decrypt(CryptoContext context, AtKey atKey, String value) =>
      throw AtDecryptionException('the ciphertext is corrupt');

  @override
  Future<String> encrypt(
          CryptoContext context, AtKey atKey, String value) async =>
      value;
}

/// A ring that emits the filing signal on demand.
class _SignallingRing extends InMemoryNskeyKeyRing
    implements SignalsPrivateFiling {
  final _controller = StreamController<FiledNskeyPrivate>.broadcast();

  @override
  Stream<FiledNskeyPrivate> get privatesFiled => _controller.stream;

  void announce(
          {String owner = _owner,
          String namespace = _namespace,
          String nskeyKid = _kid}) =>
      _controller.add((owner: owner, namespace: namespace, nskeyKid: nskeyKid));

  Future<void> dispose() => _controller.close();
}

String _frame(String key, String providerId, {String value = 'sealed'}) =>
    'notification: ${jsonEncode({
          'id': 'n-${key.hashCode}',
          'key': key,
          'from': _owner,
          'to': _owner,
          'epochMillis': DateTime.now().millisecondsSinceEpoch,
          'value': value,
          'operation': 'update',
          'messageType': MessageTypeEnum.key.toString(),
          AtConstants.isEncrypted: true,
          'metadata': {
            AtConstants.appMetadata:
                Metadata.encodeAppMetadata(AppMetadata(providerId: providerId)),
          },
        })}\n';

/// An answering half that records the requests its handler takes and sends
/// nothing back.
class _RecordingAnswerer extends AtRpc {
  _RecordingAnswerer(AtClient atClient, AtRpcCallbacks callbacks)
      : super(
            atClient: atClient,
            baseNameSpace: 'dev.x.atsc',
            domainNameSpace: 'auth_check',
            callbacks: callbacks,
            allowList: {_owner},
            isClient: false,
            isServer: true,
            serveAskersBeneath: true);

  @override
  Future<void> sendResponse(AtNotification notification, AtRpcReq request,
      AtRpcResp response) async {}
}

/// The request handler of an answering half, recording what it is told.
class _Told implements AtRpcCallbacks {
  final List<({int id, String from, String? arrivedUnder})> told = [];

  @override
  Future<AtRpcResp> handleRequest(AtRpcReq request, String fromAtSign) async {
    told.add((
      id: request.reqId,
      from: fromAtSign,
      arrivedUnder: request.arrivedUnder
    ));
    return AtRpcResp(
        reqId: request.reqId, respType: AtRpcRespType.success, payload: {});
  }

  @override
  Future<void> handleResponse(AtRpcResp response) async {}
}

void main() {
  late MockAtClientImpl atClient;
  late _SignallingRing ring;
  late _WaitingProvider waiting;
  late NotificationServiceImpl service;

  setUpAll(() => registerFallbackValue(FakeAtKey()));

  Future<NotificationServiceImpl> build() async {
    ring = _SignallingRing();
    waiting = _WaitingProvider();
    when(() => atClient.getCurrentAtSign()).thenReturn(_owner);
    when(() => atClient.atSign).thenReturn(_owner.toAtsign());
    when(() => atClient.getPreferences()).thenReturn(AtClientPreference()
      ..namespace = _namespace
      ..crypto = CryptoConfig(
        defaultProviderId: waiting.id,
        providers: [waiting, _HopelessProvider()],
        keyRing: ring,
      ));
    // NOTE: the service writes the last-received notification id after every
    // notification it accepts. Unstubbed that answers null into a
    // non-nullable Future<bool>, and the watermark write is reported as
    // failed on every delivery this file drives.
    when(() => atClient.put(any(), any(),
            putRequestOptions: any(named: 'putRequestOptions')))
        .thenAnswer((_) async => true);
    return await NotificationServiceImpl.create(atClient,
        monitor: _FakeMonitor(),
        secondaryAddressFinder: defaultAtDirectory) as NotificationServiceImpl;
  }

  setUp(() async {
    atClient = MockAtClientImpl();
    service = await build();
  });

  tearDown(() async {
    service.stopAllSubscriptions();
    await ring.dispose();
  });

  test('a notification whose key has not arrived is parked, not dropped',
      () async {
    final seen = <AtNotification>[];
    service.subscribe(shouldDecrypt: true).listen(seen.add);

    await service.handleNotificationReceipt(
        _frame('@alice:treaty.$_namespace@alice', waiting.id));
    await Future<void>.delayed(Duration.zero);

    expect(seen, isEmpty,
        reason: 'the value cannot be opened yet — delivering it undecrypted '
            'would hand the subscriber ciphertext');
    expect(service.parkedCount, 1,
        reason: 'and it is HELD: dropping it loses a message whose key lands '
            'milliseconds later, with the record still on the atServer');
  });

  test('filing the generation it waits for delivers it', () async {
    final seen = <AtNotification>[];
    service.subscribe(shouldDecrypt: true).listen(seen.add);

    await service.handleNotificationReceipt(
        _frame('@alice:treaty.$_namespace@alice', waiting.id));
    await Future<void>.delayed(Duration.zero);
    expect(seen, isEmpty, reason: 'precondition: it parked');

    waiting.filed = true;
    ring.announce();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(seen.map((n) => n.value), ['opened:sealed'],
        reason: 'the whole point: the message survives the race instead of '
            'being lost to it');
    expect(service.parkedCount, 0);
  });

  test('a filing for a different generation releases nothing', () async {
    final seen = <AtNotification>[];
    service.subscribe(shouldDecrypt: true).listen(seen.add);

    await service.handleNotificationReceipt(
        _frame('@alice:treaty.$_namespace@alice', waiting.id));
    await Future<void>.delayed(Duration.zero);

    waiting.filed = true;
    ring.announce(nskeyKid: 'some-other-generation');
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(seen, isEmpty,
        reason: 'holding A private for the namespace is not holding THE one '
            'this record was sealed to — releasing on any filing would deliver '
            'a value that still cannot be opened');
    expect(service.parkedCount, 1);
  });

  test('a failure no filing can fix is dropped, not parked', () async {
    final seen = <AtNotification>[];
    final dropped = <DroppedNotification>[];
    service.droppedEvents.listen(dropped.add);
    service.subscribe(shouldDecrypt: true).listen(seen.add);

    await service.handleNotificationReceipt(
        _frame('@alice:corrupt.$_namespace@alice', 'hopeless-provider'));
    await Future<void>.delayed(Duration.zero);

    expect(seen, isEmpty);
    expect(service.parkedCount, 0,
        reason: 'the park is for a key that is coming; a corrupt ciphertext '
            'would sit there until its ttl and be dropped anyway, having '
            'delayed nothing but the report');
    expect(dropped.map((d) => d.key), ['@alice:corrupt.$_namespace@alice']);
    expect(dropped.single.reason, contains('the ciphertext is corrupt'),
        reason: 'the drop names why, so a caller can tell a notification that '
            'arrived and could not be opened from one that never arrived');
  });

  test('the park outlasts the conveyance it is waiting for', () {
    // NOTE: the ordering is the contract, not either number, and the two
    // values are literals in different files that never name each other.
    expect(NotificationServiceImpl.parkTtl,
        greaterThan(NskeyPrivateFiling.conveyanceWait),
        reason: 'a park that expires before the pull it is waiting on gives '
            'up drops a notification whose key is still legitimately in '
            'flight');
  });

  test('the park is bounded, and says what it drops', () async {
    NotificationServiceImpl.maxParked = 2;
    addTearDown(() => NotificationServiceImpl.maxParked = 64);
    final dropped = <DroppedNotification>[];
    service.droppedEvents.listen(dropped.add);

    service.subscribe(shouldDecrypt: true).listen((_) {});
    for (var i = 0; i < 4; i++) {
      await service.handleNotificationReceipt(
          _frame('@alice:treaty$i.$_namespace@alice', waiting.id));
    }
    await Future<void>.delayed(Duration.zero);

    expect(service.parkedCount, 2,
        reason: 'a park that grows without limit is a leak, and a held '
            'notification nothing re-drives is the same data loss with a '
            'longer fuse');
    expect(
        dropped.map((d) => d.key),
        [
          '@alice:treaty0.$_namespace@alice',
          '@alice:treaty1.$_namespace@alice'
        ],
        reason: 'the oldest go, and each is reported');
  });

  test('notifications still parked at shutdown are reported as dropped',
      () async {
    final dropped = <DroppedNotification>[];
    service.droppedEvents.listen(dropped.add);
    service.subscribe(shouldDecrypt: true).listen((_) {});

    await service.handleNotificationReceipt(
        _frame('@alice:treaty.$_namespace@alice', waiting.id));
    await Future<void>.delayed(Duration.zero);
    expect(service.parkedCount, 1, reason: 'precondition: it parked');

    service.stopAllSubscriptions();
    await Future<void>.delayed(Duration.zero);

    expect(dropped.map((d) => d.key), ['@alice:treaty.$_namespace@alice']);
  });

  test('a frame that cannot be parsed is reported as dropped', () async {
    final dropped = <DroppedNotification>[];
    service.droppedEvents.listen(dropped.add);

    await service.handleNotificationReceipt('notification: {not json\n');
    await Future<void>.delayed(Duration.zero);

    expect(dropped, hasLength(1));
    expect(dropped.single.key, isEmpty,
        reason: 'nothing names a key in a frame that could not be parsed');
  });

  test(
      "A request on one Atsign arrives before the answerer holds the asker's "
      'private: policy handles request 17 once, once the private reaches it',
      () async {
    when(() => atClient.notificationService).thenReturn(service);
    when(() => atClient.isStopped).thenReturn(false);
    waiting.opens = (value) => value;
    waiting.namespace = 'pump.dev.x.atsc';
    final handler = _Told();
    _RecordingAnswerer(atClient, handler).start();
    const request = '@alice:request.17.auth_check.__rpcs.pump.dev.x.atsc@alice';

    await service.handleNotificationReceipt(_frame(request, waiting.id,
        value: '{"reqId":17,"payload":{"device":"pump"}}'));
    await Future<void>.delayed(Duration.zero);
    expect(handler.told, isEmpty, reason: 'precondition: it parked');
    expect(service.parkedCount, 1);

    waiting.filed = true;
    ring.announce();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(handler.told, isEmpty,
        reason: "the control: a filing at another namespace is not pump's");

    ring.announce(namespace: 'pump.dev.x.atsc');
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(handler.told,
        [(id: 17, from: _owner, arrivedUnder: 'pump.dev.x.atsc')]);
    expect(service.parkedCount, 0);
  });
}
