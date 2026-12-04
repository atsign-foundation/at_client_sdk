import 'dart:async';

import 'package:at_commons/at_builders.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:at_utils/at_utils.dart' show AtSignLogger, LoggingHandler;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'at_lookup_test_utils.dart';
import 'fake_at_server_transport.dart';

class _RecordedLogs implements LoggingHandler {
  final List<dynamic> records = [];

  @override
  void call(dynamic record) => records.add(record);
}

void main() {
  const host = '127.0.0.1';
  const port = 12345;

  late List<_Transport> sockets;
  late _Writes writes;
  late List<String> opened;
  late MockSecondaryAddressFinder addressFinder;

  setUp(() {
    sockets = [];
    writes = _Writes();
    opened = [];
    addressFinder = MockSecondaryAddressFinder();
    when(() => addressFinder.findSecondary('@alice'))
        .thenAnswer((_) async => SecondaryAddress(host, port));
  });

  AtLookupMuxable build() => AtLookUp.withSecureSocket(
        atSign: '@alice',
        rootDomain: const AtRootDomain(host, 64),
        authenticator: (executor) async => true,
        secondaryAddressFinder: addressFinder,
        transport: AtLookupTransport(
          transportFactory: _TransportFactory((h, p) async {
            opened.add('$h:$p');
            final s = _Transport(writes);
            sockets.add(s);
            return s;
          }),
        ),
      );

  /// Sends [command] and answers it with [replies], the way the atServer
  /// would, one `@alice@` prompt after each.
  Future<String?> answered(AtLookupMuxable atLookup, String command,
      {List<String> replies = const ['data:ok']}) async {
    final sent = writes.count + 1;
    final response = atLookup.executeCommand(command);
    await writes.reached(sent);
    for (final reply in replies) {
      await sockets.last.serverSends('$reply\n@alice@');
    }
    return response;
  }

  test('Commands and replies in step are unaffected', () async {
    final atLookup = build();

    expect(
        await answered(atLookup, 'scan\n', replies: ['data:one']), 'data:one');
    expect(
        await answered(atLookup, 'scan\n', replies: ['data:two']), 'data:two');

    expect(sockets, hasLength(1), reason: 'one connection served both');
    expect(opened, ['127.0.0.1:12345'],
        reason: 'the connection is opened at the address the finder returned');
    expect(sockets.single.destroyed, isFalse);
    await atLookup.stop();
  });

  test('A command sent with an unread reply queued closes the connection',
      () async {
    final recorded = _RecordedLogs();
    final level = AtSignLogger.root_level;
    final handler = AtSignLogger.defaultLoggingHandler;
    AtSignLogger.root_level = 'finest';
    AtSignLogger.defaultLoggingHandler = recorded;
    addTearDown(() {
      AtSignLogger.root_level = level;
      AtSignLogger.defaultLoggingHandler = handler;
    });
    final atLookup = build();
    // One command, two replies: the second is left queued.
    expect(
        await answered(atLookup, 'scan\n', replies: ['data:one', 'data:two']),
        'data:one');

    final next = atLookup.executeCommand('scan\n');

    await expectLater(next, throwsA(isA<ConnectionInvalidException>()));
    expect(sockets.single.destroyed, isTrue);
    expect(sockets.single.written, ['scan\n'],
        reason: 'the second command never reached the closed connection');
    final warnings = recorded.records
        .where((r) => '${r.message}'
            .contains('a reply arrived that no command was waiting for'))
        .toList();
    expect(warnings, hasLength(1));
    expect('${warnings.single.message}', contains('@alice'));
    expect('${warnings.single.level}', 'WARNING');
    await atLookup.stop();
  });

  test(
      'A verb sent with an unread reply queued fails with an AtLookUpException '
      'caused by the closed connection', () async {
    final atLookup = build();
    await answered(atLookup, 'scan\n', replies: ['data:one', 'data:two']);

    await expectLater(
        atLookup.executeVerb(ScanVerbBuilder()),
        throwsA(isA<AtLookUpException>().having(
            (e) => e.cause, 'cause', isA<ConnectionInvalidException>())));

    expect(sockets.single.destroyed, isTrue);
    expect(sockets.single.written, ['scan\n'],
        reason: 'the verb never reached the closed connection');
    await atLookup.stop();
  });

  group(
      'Every way of sending a command closes a connection with an unread '
      'reply', () {
    /// Primes [atLookup]'s connection with one command and two replies, so a
    /// reply is left queued.
    Future<void> leaveReplyQueued(AtLookupMuxable atLookup) async {
      expect(
          await answered(atLookup, 'scan\n', replies: ['data:one', 'data:two']),
          'data:one');
    }

    test('sendSync', () async {
      final atLookup = build();
      await leaveReplyQueued(atLookup);

      await expectLater((atLookup as AtCommandExecutor).sendSync('scan\n'),
          throwsA(isA<ConnectionInvalidException>()));

      expect(sockets.single.destroyed, isTrue);
      expect(sockets.single.written, ['scan\n']);
      await atLookup.stop();
    });

    _timed('the heartbeat', (time) async {
      final atLookup = build()
        ..heartbeatInterval = const Duration(milliseconds: 100);
      await atLookup.startNotifications();
      await sockets.first.serverSends('data:unasked\n@alice@');

      await time.elapse(const Duration(milliseconds: 100));
      await sockets.first.closed;

      expect(sockets.first.destroyed, isTrue);
      expect(sockets.first.written.where((w) => w.startsWith('noop')), isEmpty,
          reason: 'the probe never reached the closed connection');
      await atLookup.stop();
    });

    test('starting notifications', () async {
      final atLookup = build()..heartbeatInterval = const Duration(hours: 1);
      await leaveReplyQueued(atLookup);

      await expectLater(atLookup.startNotifications(),
          throwsA(isA<ConnectionInvalidException>()));

      expect(sockets.first.destroyed, isTrue);
      expect(sockets.first.written, ['scan\n']);
      await atLookup.stop();
    });

    test('authentication', () async {
      Object? failure;
      final failed = Completer<void>();
      late AtLookupMuxable atLookup;
      atLookup = AtLookUp.withSecureSocket(
        atSign: '@alice',
        rootDomain: const AtRootDomain(host, 64),
        authenticator: (executor) async {
          await executor.sendSync('from:@alice\n');
          try {
            await executor.sendSync('pkam:x\n');
          } catch (e) {
            failure = e;
            failed.complete();
            rethrow;
          }
          return true;
        },
        secondaryAddressFinder: addressFinder,
        transport: AtLookupTransport(
          transportFactory: _TransportFactory((h, p) async {
            final s = _Transport(writes);
            sockets.add(s);
            return s;
          }),
        ),
      );
      final request = atLookup
          .executeCommand('scan\n', auth: true)
          .then<void>((_) {}, onError: (Object _) {});
      await writes.reached(1);
      await sockets.first.serverSends('data:one\n@alice@data:two\n@alice@');
      await failed.future;

      expect(failure, isA<ConnectionInvalidException>());
      expect(sockets.first.destroyed, isTrue);
      expect(sockets.first.written, ['from:@alice\n']);
      // The caller reconnects and authenticates again; stop it there.
      await atLookup.stop();
      await request;
    });

    test('a command sent when the connection opens', () async {
      Object? failure;
      final failed = Completer<void>();
      final atLookup = AtLookUp.withSecureSocket(
        atSign: '@alice',
        rootDomain: const AtRootDomain(host, 64),
        authenticator: (executor) async => true,
        onConnect: (executor) async {
          await executor.sendSync('from:@alice\n');
          try {
            await executor.sendSync('cram:x\n');
          } catch (e) {
            failure = e;
            failed.complete();
            rethrow;
          }
        },
        secondaryAddressFinder: addressFinder,
        transport: AtLookupTransport(
          transportFactory: _TransportFactory((h, p) async {
            final s = _Transport(writes);
            sockets.add(s);
            return s;
          }),
        ),
      );
      final request = atLookup
          .executeCommand('scan\n')
          .then<void>((_) {}, onError: (Object _) {});
      await writes.reached(1);
      await sockets.first.serverSends('data:one\n@alice@data:two\n@alice@');
      await failed.future;

      expect(failure, isA<ConnectionInvalidException>());
      expect(sockets.first.destroyed, isTrue);
      expect(sockets.first.written, ['from:@alice\n']);
      // The caller reconnects and authenticates again; stop it there.
      await atLookup.stop();
      await request;
    });
  });

  test(
      'A read on the closed connection is told this client '
      'closed it', () async {
    final atLookup = build();
    await answered(atLookup, 'scan\n', replies: ['data:one', 'data:two']);
    final listener = (atLookup as AtLookupImpl).messageListener;
    await expectLater(atLookup.executeCommand('scan\n'),
        throwsA(isA<ConnectionInvalidException>()));

    expect(await listener.read(), 'data:two',
        reason: 'a reply that arrived before the close is still owed');
    await expectLater(
        listener.read(maxWaitMilliSeconds: 5000),
        throwsA(isA<ConnectionInvalidException>().having(
            (e) => e.message, 'message', contains('closed by this client'))),
        reason: 'it fails at once, not after waiting out its budget');
    await atLookup.stop();
  });

  test(
      'A reply that arrives after its command timed out is never taken for '
      'the next command\'s reply', () async {
    final atLookup = build();
    final timedOut = (atLookup as AtCommandExecutor)
        .sendSync('scan\n', maxWaitMilliSeconds: 50);
    await expectLater(timedOut, throwsA(isA<AtTimeoutException>()));
    expect(sockets.single.destroyed, isTrue,
        reason: 'the timeout closed the connection the late reply is for');

    // The late reply has nowhere to go: the closed connection takes no more.
    await expectLater(sockets.single.serverSends('data:late\n@alice@'),
        throwsA(isA<StateError>()));
    final next = await answered(atLookup, 'scan\n', replies: ['data:two']);

    expect(next, 'data:two', reason: 'the late reply is not this one');
    expect(sockets, hasLength(2), reason: 'the next command reconnected');
    expect(sockets.last.written, ['scan\n']);
    await atLookup.stop();
  });

  test('The command after such a close is sent on a new connection', () async {
    final atLookup = build();
    await answered(atLookup, 'scan\n', replies: ['data:one', 'data:two']);
    await expectLater(atLookup.executeCommand('scan\n'),
        throwsA(isA<ConnectionInvalidException>()));

    expect(await answered(atLookup, 'scan\n', replies: ['data:three']),
        'data:three');

    expect(sockets, hasLength(2));
    expect(sockets.last.written, ['scan\n']);
    await atLookup.stop();
  });
}

class _TransportFactory implements AtTransportFactory {
  final Future<AtTransport> Function(String host, String port) onConnect;

  _TransportFactory(this.onConnect);

  @override
  Future<AtTransport> connect(String host, String port, {Duration? timeout}) =>
      onConnect(host, port);
}

/// Counts every command written to any transport, so a test waits for the
/// write itself instead of sleeping until it ought to have happened.
class _Writes {
  int count = 0;
  final _waiting = <(int, Completer<void>)>[];

  void wrote() {
    count++;
    for (final (target, done) in _waiting.toList()) {
      if (count >= target) {
        _waiting.remove((target, done));
        done.complete();
      }
    }
  }

  /// Completes once [target] writes have been made in all.
  Future<void> reached(int target) {
    if (count >= target) return Future.value();
    final done = Completer<void>();
    _waiting.add((target, done));
    return done.future;
  }
}

/// A fake atServer transport that reports its writes and its close as events.
class _Transport extends FakeAtServerTransport {
  final _Writes _writes;
  final _closed = Completer<void>();

  _Transport(this._writes);

  /// Completes when this connection is destroyed.
  Future<void> get closed => _closed.future;

  @override
  void add(List<int> bytes) {
    super.add(bytes);
    _writes.wrote();
  }

  @override
  void destroy() {
    super.destroy();
    if (!_closed.isCompleted) _closed.complete();
  }

  /// The event loop turns that let the lookup's handlers run, on the real
  /// event loop even in a test whose timers are virtual.
  @override
  Future<void> settle() => Zone.root.run(() async {
        for (var i = 0; i < 3; i++) {
          await Future<void>.delayed(Duration.zero);
        }
      });
}

/// A clock that moves only when a test moves it.
///
/// Every [Timer] made in the zone of [_timed] waits on this clock instead of
/// the wall clock, so the heartbeat interval takes no real time and the
/// moment it fires is exact on a loaded host.
class _VirtualTime {
  Duration now = Duration.zero;
  final _timers = <_FakeTimer>[];
  var _created = 0;

  /// The zone that makes every timer a virtual one.
  late final spec =
      ZoneSpecification(createTimer: (self, parent, zone, duration, callback) {
    final timer = _FakeTimer(now + duration, _created++,
        zone.bindCallbackGuarded(callback), _timers.remove);
    _timers.add(timer);
    return timer;
  });

  /// Lets every microtask run, which needs a real turn of the event loop and
  /// no real time.
  Future<void> settle() =>
      Zone.root.run(() => Future<void>.delayed(Duration.zero));

  Future<void> _fireNext(Duration? limit) async {
    final due = _timers
        .where((t) => limit == null || t.due <= limit)
        .fold<_FakeTimer?>(
            null,
            (first, t) => first == null ||
                    t.due < first.due ||
                    (t.due == first.due && t.order < first.order)
                ? t
                : first);
    if (due == null) return;
    _timers.remove(due);
    if (due.due > now) now = due.due;
    due.fire();
    await settle();
  }

  /// Moves the clock on by [by], firing each timer that falls due, in order.
  Future<void> elapse(Duration by) async {
    final target = now + by;
    await settle();
    while (_timers.any((t) => t.due <= target)) {
      await _fireNext(target);
    }
    now = target;
  }
}

class _FakeTimer implements Timer {
  _FakeTimer(this.due, this.order, this._callback, this._forget);

  final Duration due;
  final int order;
  final void Function() _callback;
  final void Function(_FakeTimer) _forget;
  var _active = true;

  void fire() {
    _active = false;
    _callback();
  }

  @override
  void cancel() {
    _active = false;
    _forget(this);
  }

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

/// A test whose timers run on a [_VirtualTime].
void _timed(String name, Future<void> Function(_VirtualTime time) body) {
  test(name, () {
    final time = _VirtualTime();
    return runZoned(() => body(time), zoneSpecification: time.spec);
  });
}
