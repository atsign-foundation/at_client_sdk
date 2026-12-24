import 'dart:async';

import 'package:at_commons/at_builders.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:at_utils/at_utils.dart' show AtSignLogger, LoggingHandler;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'at_lookup_test_utils.dart';
import 'fake_at_server_transport.dart';
import 'virtual_time.dart';

class _RecordedLogs implements LoggingHandler {
  final List<({String level, String message})> records = [];

  @override
  void call(dynamic record) => records
      .add((level: '${record.level.name}', message: '${record.message}'));

  Iterable<String> at(String level) =>
      records.where((r) => r.level == level).map((r) => r.message);
}

/// `stop()` ends a lookup and `dropConnection()` does not, over a real
/// connection and listener on a [FakeAtServerTransport].
void main() {
  const host = '127.0.0.1';
  const port = 12345;
  final recorded = _RecordedLogs();

  setUpAll(() {
    AtSignLogger.defaultLoggingHandler = recorded;
    AtSignLogger.root_level = 'info';
  });

  late FakeAtServerTransportFactory transportFactory;
  late MockSecondaryAddressFinder addressFinder;

  List<FakeAtServerTransport> sockets() => transportFactory.created;

  setUp(() {
    recorded.records.clear();
    transportFactory = FakeAtServerTransportFactory();
    addressFinder = MockSecondaryAddressFinder();
    when(() => addressFinder.findSecondary('@alice'))
        .thenAnswer((_) async => SecondaryAddress(host, port));
  });

  AtLookupMuxable build() => AtLookUp.withSecureSocket(
        atSign: '@alice',
        rootDomain: const AtRootDomain(host, 64),
        authenticator: (_) async => true,
        secondaryAddressFinder: addressFinder,
        transport: AtLookupTransport(
          transportFactory: transportFactory,
        ),
      );

  /// Sends [command] and answers it the way the atServer would.
  Future<String?> answered(AtLookupMuxable atLookup, String command) async {
    final response = atLookup.executeCommand(command);
    await Future.delayed(const Duration(milliseconds: 50));
    await sockets().last.serverSends('data:ok\n@alice@');
    return response;
  }

  group('stop()', () {
    test('fails a request in flight as stopped, and logs nothing at severe',
        () async {
      final atLookup = build();
      Object? thrown;
      final pending = atLookup
          .executeCommand('noop:0\n')
          .then<void>((_) {}, onError: (Object e) => thrown = e);
      await Future.delayed(const Duration(milliseconds: 50));

      await atLookup.stop();
      await pending.timeout(const Duration(seconds: 5),
          onTimeout: () => fail('the request in flight was never failed'));

      expect(thrown, isA<StoppedException>(),
          reason: 'the request failed because its owner stopped the lookup, '
              'and a caller has to be able to tell that from a network fault');
      expect(recorded.at('SEVERE'), isEmpty,
          reason: 'a stop the owner asked for is not an error');
    });

    test('fails a pkamAuthenticate in flight with StoppedException', () async {
      final entered = Completer<void>();
      final release = Completer<bool>();
      final atLookup = build()
        ..authenticator = (_) {
          entered.complete();
          return release.future;
        };
      final pending = atLookup.pkamAuthenticate();
      await entered.future.timeout(const Duration(seconds: 2),
          onTimeout: () => fail('the authenticator was never run'));

      final stopping = atLookup.stop();

      await expectLater(
          pending.timeout(const Duration(seconds: 2),
              onTimeout: () => fail('the PKAM in flight was never failed')),
          throwsA(isA<StoppedException>()),
          reason: 'the caller stopped the lookup while it authenticated, and '
              'has to be able to tell that from a refused login');
      await stopping;
      release.complete(true);
    });

    test('refuses every later call, and opens no connection', () async {
      final atLookup = build();
      await answered(atLookup, 'noop:0\n');
      expect(sockets(), hasLength(1));
      await atLookup.stop();

      final calls = <String, Future<Object?> Function()>{
        'executeCommand': () => atLookup.executeCommand('noop:0\n'),
        'executeVerb': () => atLookup.executeVerb(StatsVerbBuilder()),
        'pkamAuthenticate': () => atLookup.pkamAuthenticate(),
        'sendSync': () => (atLookup as AtCommandExecutor).sendSync('noop:0\n'),
        'startNotifications': () => atLookup.startNotifications(),
      };
      for (final call in calls.entries) {
        await expectLater(call.value(), throwsA(isA<StoppedException>()),
            reason: '${call.key} after stop()');
      }
      expect(sockets(), hasLength(1),
          reason: 'a stopped lookup must not reconnect to report its refusal');
    });

    test('destroys a socket that arrives after it', () async {
      final atLookup = build();
      transportFactory.connectGate = Completer<void>();
      Object? thrown;
      final pending = atLookup
          .executeCommand('noop:0\n')
          .then<void>((_) {}, onError: (Object e) => thrown = e);
      await Future.delayed(const Duration(milliseconds: 50));
      expect(sockets(), hasLength(1), reason: 'the connect must be in flight');

      await atLookup.stop();
      transportFactory.connectGate!.complete();
      await pending.timeout(const Duration(seconds: 5),
          onTimeout: () => fail('the request on the late socket was never '
              'failed'));

      expect(thrown, isA<StoppedException>());
      expect(sockets().single.destroyed, isTrue,
          reason: 'nothing else holds this socket, so a late one left open '
              'keeps the process alive');
      expect(sockets().single.written, isEmpty);
    });

    test('fails a connect in flight at once, without waiting for it', () async {
      final atLookup = build();
      transportFactory.connectGate = Completer<void>();
      final pending = atLookup.executeCommand('noop:0\n');
      await Future.delayed(const Duration(milliseconds: 50));
      expect(sockets(), hasLength(1), reason: 'the connect must be in flight');

      final stopping = atLookup.stop();

      await expectLater(
          pending.timeout(const Duration(seconds: 2),
              onTimeout: () => fail('the request waited for its connect, '
                  'which a silent peer never completes')),
          throwsA(isA<StoppedException>()));
      await stopping;
      transportFactory.connectGate!.complete();
    });

    test(
        'called again, returns the future of the first stop and tears down '
        'once', () async {
      final atLookup = build()..heartbeatInterval = const Duration(hours: 1);
      await atLookup.startNotifications();
      final ups = atLookup.notificationConnectionUp.toList();

      final first = atLookup.stop();
      final second = atLookup.stop();
      await Future.wait([first, second]);

      expect(
          await ups.timeout(const Duration(seconds: 5),
              onTimeout: () => fail('stop() left notificationConnectionUp '
                  'open')),
          [false],
          reason: 'one teardown reports the connection down once');
      expect(identical(second, first), isTrue,
          reason: 'a second stop returns the future of the first, so it '
              'waits for that teardown');
      expect(atLookup.isNotifying, isFalse);
      expect(identical(atLookup.stop(), first), isTrue,
          reason: 'a stop after the first has finished is the same stop');
    });

    timed('ends a reconnect loop sleeping on its backoff', (time) async {
      final atLookup = build()..heartbeatInterval = const Duration(hours: 1);
      await atLookup.startNotifications();
      await sockets().single.serverCloses();
      await time.elapse(const Duration(milliseconds: 50));
      expect(atLookup.isReconnectingNotifications, isTrue);

      await atLookup.stop();
      await time.elapse(const Duration(milliseconds: 1400));

      expect(sockets(), hasLength(1),
          reason: 'a reconnect after stop() reopens what its owner stopped');
      expect(atLookup.isNotifying, isFalse);
    });

    test('ends notifications and their streams', () async {
      final atLookup = build()
        ..heartbeatInterval = const Duration(milliseconds: 40);
      await atLookup.startNotifications();
      final notificationsDone = Completer<void>();
      atLookup.notifications.listen(null, onDone: notificationsDone.complete);

      await atLookup.stop();
      await Future.delayed(const Duration(milliseconds: 150));

      expect(atLookup.isNotifying, isFalse);
      expect(notificationsDone.isCompleted, isTrue);
      expect(sockets().single.written, isNot(contains('noop:0\n')),
          reason: 'the heartbeat must not outlive the stop');
      await expectLater(atLookup.notifications, emitsDone,
          reason: 'a stream read after stop() can never produce anything');
      await expectLater(atLookup.notificationConnectionUp, emitsDone);
      expect(
          await atLookup.notificationRefusals.toList().timeout(
              const Duration(seconds: 5),
              onTimeout: () =>
                  fail('notificationRefusals read after stop() never ends')),
          isEmpty,
          reason: 'a refusals stream read after stop() can never produce '
              'anything');
    });
  });

  group('stopNotifications()', () {
    test('landing while notifications start, leaves them stopped', () async {
      final atLookup = build()
        ..heartbeatInterval = const Duration(milliseconds: 40);
      transportFactory.connectGate = Completer<void>();
      final starting = atLookup.startNotifications();
      await Future.delayed(const Duration(milliseconds: 50));

      await atLookup.stopNotifications();
      transportFactory.connectGate!.complete();
      await starting;
      await Future.delayed(const Duration(milliseconds: 150));

      expect(atLookup.isNotifying, isFalse,
          reason: 'the stop came after the start, so it wins');
      expect(sockets().single.written, isEmpty,
          reason: 'no monitor: on a connection nobody is listening to');
      expect(sockets().single.destroyed, isTrue,
          reason: 'the connection the start opened is closed, not left open');
      await atLookup.stop();
    });

    test('with a heartbeat in flight, the heartbeat ends quietly', () async {
      final atLookup = build()
        ..heartbeatInterval = const Duration(milliseconds: 40)
        ..heartbeatResponseTimeout = const Duration(seconds: 5);
      await atLookup.startNotifications();
      for (var i = 0;
          i < 50 && !sockets().single.written.contains('noop:0\n');
          i++) {
        await Future.delayed(const Duration(milliseconds: 10));
      }
      expect(sockets().single.written, contains('noop:0\n'),
          reason: 'the probe must be out before the stop');

      await atLookup.stopNotifications();
      await Future.delayed(const Duration(milliseconds: 150));

      expect(recorded.records.map((r) => r.message),
          isNot(contains(contains('heartbeat failed'))),
          reason: 'a probe the stop cut short is not a failed connection');
      expect(sockets(), hasLength(1));
      await atLookup.stop();
    });
  });

  group('dropConnection()', () {
    test('leaves the lookup usable', () async {
      final atLookup = build();
      await answered(atLookup, 'noop:0\n');

      await atLookup.dropConnection();

      expect(sockets().single.destroyed, isTrue);
      expect(await answered(atLookup, 'noop:0\n'), 'data:ok',
          reason: 'the next call opens a new connection');
      expect(sockets(), hasLength(2));
      await atLookup.stop();
    });

    timed('while notifying, reconnects', (time) async {
      final atLookup = build()..heartbeatInterval = const Duration(hours: 1);
      await atLookup.startNotifications();

      await atLookup.dropConnection();
      await time.elapse(const Duration(milliseconds: 1400));

      expect(sockets(), hasLength(2));
      expect(sockets().last.written.single, startsWith('monitor:'));
      expect(atLookup.isNotifying, isTrue);
      await atLookup.stop();
    });
  });
}
