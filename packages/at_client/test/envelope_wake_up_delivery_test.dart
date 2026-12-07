import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/src/manager/monitor.dart';
import 'package:at_client/src/secret_sharing/envelope_addressing.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/transport.dart';

const _alice = '@alice';
const _bob = '@bob';
const _kpid = 'f6cbb76a6cf23ba7';
const _msgId = 'a1af37b1-235b-4555-aff3-4a0fd430fef0';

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

/// A value-less notification, in the shape a wake-up arrives in.
String _frame(String key, {String from = _alice}) =>
    'notification: ${jsonEncode({
          'id': 'n-${key.hashCode}',
          'key': key,
          'from': from,
          'to': _alice,
          'epochMillis': DateTime.now().millisecondsSinceEpoch,
          'value': null,
          'operation': 'update',
          'messageType': MessageTypeEnum.key.toString(),
          AtConstants.isEncrypted: false,
          'metadata': {'ttl': 604800000}
        })}\n';

String _wakeUp(String namespaces, {String owner = _alice}) =>
    '$_alice:$_msgId.${EnvelopeAddressing.unsolicited}.$_kpid.'
    '${EnvelopeAddressing.marker}.$namespaces$owner';

/// A wake-up reaches only a subscription whose regex names the envelope
/// marker, as at_client's envelope listener's does.
///
/// Catalogue: features/at_client/envelope_wake_up_delivery.feature
void main() {
  late NotificationServiceImpl service;

  setUpAll(() => registerFallbackValue(FakeAtKey()));

  setUp(() async {
    final atClient = MockAtClientImpl();
    when(() => atClient.getCurrentAtSign()).thenReturn(_alice);
    when(() => atClient.atSign).thenReturn(_alice.toAtsign());
    when(() => atClient.getPreferences())
        .thenReturn(AtClientPreference()..namespace = 'sshnp');
    when(() => atClient.put(any(), any(),
            putRequestOptions: any(named: 'putRequestOptions')))
        .thenAnswer((_) async => true);
    service = await NotificationServiceImpl.create(atClient,
        monitor: _FakeMonitor(),
        secondaryAddressFinder: defaultAtDirectory) as NotificationServiceImpl;
  });

  tearDown(() => service.stopAllSubscriptions());

  List<String> heardBy(Stream<AtNotification> subscription) {
    final keys = <String>[];
    subscription.listen((n) => keys.add(n.key));
    return keys;
  }

  Future<void> arrive(List<String> frames) async {
    for (final frame in frames) {
      await service.handleNotificationReceipt(frame);
    }
    await Future<void>.delayed(Duration.zero);
  }

  test('A subscription over a whole namespace receives no wake-up', () async {
    final app = heardBy(service.subscribe(regex: r'\.sshnp@'));
    final listener = heardBy(service.subscribe(
        regex: EnvelopeAddressing.regexForAny([_kpid]), shouldDecrypt: false));
    const control = '$_alice:session.sshnp$_alice';

    await arrive([_frame(_wakeUp('sshnp')), _frame(control)]);

    expect(app, [control],
        reason: 'the application subscription hears the ordinary key beside '
            'it, and not the wake-up');
    expect(listener, [_wakeUp('sshnp')],
        reason: 'the envelope listener subscribes with regexForAny, and a '
            'wake-up it receives starts its remote sweep');
  });

  test('A wake-up whose key carries a further namespace is withheld too',
      () async {
    final app = heardBy(service.subscribe(regex: r'\.sshrvd@'));
    const control = '$_alice:session.sshrvd$_alice';

    await arrive([_frame(_wakeUp('sshnp.sshrvd')), _frame(control)]);

    expect(app, [control]);
  });

  test('A subscription with no regex receives no wake-up', () async {
    final app = heardBy(service.subscribe());
    const control = '$_alice:session.sshnp$_alice';

    await arrive([_frame(_wakeUp('sshnp')), _frame(control)]);

    expect(app, [control]);
  });

  test(
      'A notification with a key of that shape from another Atsign is '
      'withheld too', () async {
    final app = heardBy(service.subscribe(regex: r'\.sshnp@'));
    const control = '$_alice:session.sshnp$_bob';

    await arrive([
      _frame(_wakeUp('sshnp', owner: _bob), from: _bob),
      _frame(control, from: _bob)
    ]);

    expect(app, [control]);
  });

  test('Any other notification with no value still reaches the application',
      () async {
    final app = heardBy(service.subscribe(regex: r'\.sshnp@'));
    const ordinary = '$_alice:heartbeat.sshnp$_alice';

    await arrive([_frame(ordinary)]);

    expect(app, [ordinary]);
  });

  test('A subscription whose regex names the wake-up marker receives wake-ups',
      () async {
    final listener = heardBy(service.subscribe(
        regex: EnvelopeAddressing.regexForAny([_kpid]), shouldDecrypt: false));

    await arrive([_frame(_wakeUp('sshnp')), _frame(_wakeUp('sshnp.sshrvd'))]);

    expect(listener, [_wakeUp('sshnp'), _wakeUp('sshnp.sshrvd')]);
  });
}
