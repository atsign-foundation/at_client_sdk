import 'package:at_client/at_client_io.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_client/src/manager/monitor.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    hide AtNotification;
import 'package:mocktail/mocktail.dart';

import '../test_utils/transport.dart';

class _KeyStore extends Mock
    implements AtKeyValueStore<String, AtData, AtMetaData?> {}

class _LocalSecondary extends Mock implements LocalSecondary {
  @override
  AtKeyValueStore<String, AtData, AtMetaData?>? keyStore = _KeyStore();
}

/// The client `@alice` a [NotificationServiceImpl] is built on, with no
/// network of its own; a test stubs its preferences and remote secondary.
class NotifyingClient extends Mock implements AtClientImpl {
  @override
  final AtLookUpFactory lookUps = loopbackLookUps();
  @override
  final AtConnection connection = AtConnection(
      atSign: '@alice',
      attempt: (_) async =>
          AtConnectionState.offline(AtConnectionCause.unattempted));
  @override
  SigningAlgoType get signingAlgoType => SigningAlgoType.rsa2048;
  @override
  String? getCurrentAtSign() => '@alice';
  @override
  Atsign get atSign => getCurrentAtSign()!.toAtsign();
  final LocalSecondary local = _LocalSecondary();
  @override
  LocalSecondary? getLocalSecondary() => local;
}

/// A monitor that never connects.
class IdleMonitor extends Fake implements Monitor {
  @override
  Future<void> close() async {}
  @override
  NotificationListenerState currentState =
      NotificationListenerState.notConnected;
  @override
  NotificationListenerState targetState =
      NotificationListenerState.notConnected;
  @override
  void start() {}
  @override
  Future<void> stop() async {}
}
