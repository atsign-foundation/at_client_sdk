import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:test/test.dart';

import 'test_utils/fake_at_server.dart';
import 'test_utils/no_keys.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/transport.dart';

const _alice = '@alice';
const _namespace = 'foo.my_app';

/// What a [NotificationService.subscribeFiltered] stream delivers, and when it
/// ends.
///
/// Catalogue: features/at_client/filtered_subscription.feature
void main() {
  final recorded = RecordedLogs();
  late AtClient client;
  late NotificationServiceImpl notifications;
  var sent = 0;

  setUpAll(() => recorded.installOn());

  setUp(() async {
    recorded.records.clear();
    client = await buildAtClient(
        atSign: _alice,
        namespace: 'my_app',
        preference: loopbackPreference()
          ..namespace = 'my_app'
          ..monitorAutoStart = false,
        secondaryAddressFinder: defaultAtDirectory,
        atKeysIo: noKeysFor(_alice),
        lookUps: FakeAtServer(atSign: _alice).lookUps,
        storage: InMemoryAtClientStorage(atSign: _alice, closedByClient: true));
    notifications = client.notificationService as NotificationServiceImpl;
  });

  tearDown(() => client.stop());

  /// Delivers an unencrypted notification from [from] for [name], and returns
  /// its key.
  Future<String> receive(String from, String name) async {
    final key = '$_alice:$name$from';
    await notifications.handleNotificationReceipt('notification: ${jsonEncode({
          'id': 'n${sent++}',
          'from': from,
          'to': _alice,
          'key': key,
          'value': 'plain',
          'operation': 'update',
          'epochMillis': DateTime.now().millisecondsSinceEpoch,
          'messageType': MessageTypeEnum.key.toString(),
          AtConstants.isEncrypted: false,
        })}\n');
    await pumpEventQueue();
    return key;
  }

  /// Listens to a filtered subscription, collecting the keys it delivers.
  List<String> listen({Set<Atsign>? acceptedSenders}) {
    final delivered = <String>[];
    notifications
        .subscribeFiltered(
            namespace: _namespace, acceptedSenders: acceptedSenders)
        .listen((n) => delivered.add(n.key));
    return delivered;
  }

  test(
      'Given a listened filtered subscription, when the client stops, then the '
      'stream ends', () async {
    final stream = notifications.subscribeFiltered(namespace: _namespace);
    final reading = Completer<void>();
    final release = Completer<void>();
    Future<void> readToTheEnd() async {
      await for (final _ in stream) {
        reading.complete();
        await release.future;
      }
    }

    final loop = readToTheEnd();
    await pumpEventQueue();
    await receive('@bob', _namespace);
    expect(reading.isCompleted, isTrue,
        reason: 'the premise: the loop is in its body, so its listener is '
            'paused');

    await client.stop();
    release.complete();

    await loop.timeout(const Duration(seconds: 5),
        onTimeout: () => fail('the await for loop over the stream did not '
            'finish when the client stopped'));
  });

  test(
      'Given a listened filtered subscription, when stopAllSubscriptions is '
      'called, then the stream ends', () async {
    var ended = false;
    notifications
        .subscribeFiltered(namespace: _namespace)
        .listen((_) {}, onDone: () => ended = true);

    notifications.stopAllSubscriptions();
    await pumpEventQueue();

    expect(ended, isTrue, reason: 'the stream ends with the subscriptions');
  });

  test(
      'Given a filtered subscription that accepts only @bob, when @bob and '
      '@carol each send a matching notification, then only @bob\'s is '
      'delivered and a warning names the one ignored', () async {
    final delivered = listen(acceptedSenders: {'@bob'.toAtsign()});

    final fromCarol = await receive('@carol', _namespace);
    final fromBob = await receive('@bob', _namespace);

    expect(delivered, [fromBob]);
    expect(recorded.at('WARNING'), contains('Ignored notification $fromCarol'));
    expect(recorded.at('WARNING'),
        isNot(contains('Ignored notification $fromBob')));
  });

  test(
      'Given a filtered subscription obtained before the client stopped, when '
      'it is first listened to after the stop, then the listener gets a '
      'StoppedException and the stream ends', () async {
    final stream = notifications.subscribeFiltered(namespace: _namespace);
    await client.stop();

    final errors = <Object>[];
    var ended = false;
    stream.listen((_) {}, onError: errors.add, onDone: () => ended = true);
    await pumpEventQueue();

    expect(errors, [isA<StoppedException>()]);
    expect(ended, isTrue);
  });

  test(
      'Given a listened filtered subscription, when its listener cancels, then '
      'the service\'s own subscription behind it is cancelled', () async {
    final before = notifications.getStreamListenersCount();
    final subscription =
        notifications.subscribeFiltered(namespace: _namespace).listen((_) {});
    expect(notifications.getStreamListenersCount(), before + 1,
        reason: 'the premise: listening holds one subscription of the service');

    await subscription.cancel();

    expect(notifications.getStreamListenersCount(), before);
  });

  test(
      'Given a filtered subscription for foo.my_app, when notifications arrive '
      'for a key in foo.my_app, for one with one segment before it and for one '
      'with two, then the first two are delivered and the third is not',
      () async {
    final delivered = listen();

    final inNamespace = await receive('@bob', _namespace);
    final oneBefore = await receive('@bob', '12345.$_namespace');
    await receive('@bob', 'a.b.$_namespace');

    expect(delivered, [inNamespace, oneBefore]);
  });

  test(
      'Given a filtered subscription for foo.my_app, when notifications arrive '
      'for a key in fooxmy_app and for one in foo.my_app2, then neither is '
      'delivered', () async {
    final delivered = listen();

    await receive('@bob', 'fooxmy_app');
    await receive('@bob', 'foo.my_app2');
    final inNamespace = await receive('@bob', _namespace);

    expect(delivered, [inNamespace]);
  });
}
