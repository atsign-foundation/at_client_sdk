import 'dart:async';

import 'package:at_client/at_client.dart';
import 'package:at_client_web/at_client_web.dart';
import 'package:at_lookup/at_lookup.dart' show AtLookupMuxable;
import 'package:at_client_web/src/session/session_open.dart';
import 'package:test/test.dart';

import '../test_utils.dart';
import 'wire_fakes.dart';

const _atSign = '@alice';
const _app = 'wavi';

/// The key store a client is built on, counting the reads it served.
class _KeysIo extends SessionKeysIo {
  _KeysIo(super.atSign, super.keys);

  var reads = 0;

  @override
  FutureOr<AtKeys> read(String atsign) {
    reads++;
    return super.read(atsign);
  }
}

/// A clock the timers of one open run on, so a budget is measured without
/// waiting for it: [run] lets the open do all it can, then moves [now] to the
/// next timer and fires it, until the open completes.
class _VirtualClock {
  var now = Duration.zero;
  final _timers = <_VirtualTimer>[];

  Future<T> run<T>(Future<T> Function() body) async {
    final zone = Zone.current.fork(
        specification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) =>
          _schedule(duration, zone.bindCallbackGuarded(callback)),
    ));
    final result = zone.run(body);
    var done = false;
    unawaited(result.then<void>((_) => done = true,
        onError: (Object _) => done = true));
    while (!done) {
      // Let every step that needs no timer run before time moves.
      for (var turn = 0; turn < 200 && !done; turn++) {
        await Future<void>(() {});
      }
      if (done) break;
      final next = _timers.where((t) => t.live).toList()
        ..sort((a, b) => a.due.compareTo(b.due));
      if (next.isEmpty) {
        fail('the open waits on nothing: no timer is pending at $now');
      }
      now = next.first.due;
      next.first.fire();
    }
    return result;
  }

  Timer _schedule(Duration duration, void Function() callback) {
    final timer = _VirtualTimer(now + duration, callback);
    _timers.add(timer);
    return timer;
  }
}

class _VirtualTimer implements Timer {
  _VirtualTimer(this.due, this._callback);

  final Duration due;
  final void Function() _callback;
  bool live = true;

  void fire() {
    live = false;
    _callback();
  }

  @override
  void cancel() => live = false;

  @override
  bool get isActive => live;

  @override
  int get tick => 0;
}

void main() {
  final finder = FixedSecondaryAddressFinder('atserver.test', 1);
  late Wire wire;

  /// The process-wide network default as the suite found it, put back after
  /// each test so a test that shortens it changes no other.
  late Duration networkDefault;

  SessionTransport transport() =>
      (lookUps: wire.lookUps, finder: finder, root: AtRootDomain.atsignDomain);

  AtLookupMuxable lookUp() => wire.lookUps(
      atSign: _atSign,
      rootDomain: AtRootDomain.atsignDomain,
      authenticator: null,
      secondaryAddressFinder: finder);

  _KeysIo keysIoFor(String enrollmentId) =>
      _KeysIo(_atSign, classicalAtKeys(enrollmentId: enrollmentId));

  Future<AtClient> open({String enrollmentId = 'eid1', _KeysIo? keysIo}) =>
      openSession(
          lookUp: lookUp(),
          atSign: _atSign,
          enrollmentId: enrollmentId,
          keysIo: keysIo ?? keysIoFor(enrollmentId),
          app: _app,
          transport: transport());

  setUp(() {
    wire = Wire();
    networkDefault = AtNetworkTimeouts.defaultTimeout;
  });

  tearDown(() async {
    AtNetworkTimeouts.defaultTimeout = networkDefault;
    for (final c
        in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
      await c.stop();
    }
    AtClientImpl.atClientInstanceMap.clear();
    AtClientManager.getInstance().reset();
  });

  group('a client that does not come online', () {
    test('a stop failure never replaces the error of an open that failed',
        () async {
      wire.pkamAccepted = false;
      wire.stopThrows = true;
      addTearDown(() => wire.stopThrows = false);

      await expectLater(open(), throwsA(isA<PortalSessionOfflineException>()));
    });
  });

  test('stopping the client closes the in-memory storage it built', () async {
    final client = await open();
    final storage = (client as AtClientImpl).storage!;
    expect(storage.closedByClient, isTrue);

    await client.stop();

    await expectLater(
        storage.attach(client),
        throwsA(isA<StateError>().having((e) => e.message, 'message',
            contains('closed and cannot be reopened'))),
        reason: 'the client closed the storage it built');
  });

  test('the client a session opens starts no monitor of its own', () async {
    final client = await open();
    await pumpEventQueue();

    expect(client.getPreferences()!.monitorAutoStart, isFalse);
    expect(wire.lookUpsBuilt.map((l) => l.notificationStarts), everyElement(0));
  });

  test('the client reads its keys from the key store it was given', () async {
    final store = keysIoFor('eid1');

    final client = await open(keysIo: store);

    expect(store.reads, greaterThan(0));
    expect(client.enrollmentId, 'eid1');
  });

  group('an open for an enrollment that is already open', () {
    Future<AtClient> portal(String enrollmentId) => portalSession(
        atSign: _atSign,
        app: _app,
        keys: classicalAtKeys(enrollmentId: enrollmentId),
        transport: transport());

    test('openSession throws AlreadyOpenSessionError and keeps the first',
        () async {
      final first = await open();

      await expectLater(open(), throwsA(isA<AlreadyOpenSessionError>()));

      expect(AtClientImpl.liveClientsFor(_atSign), [same(first)]);
    });

    test('portalSession throws AlreadyOpenSessionError, a StateError',
        () async {
      await open();

      await expectLater(
          portal('eid1'),
          throwsA(isA<AlreadyOpenSessionError>()
              .having((e) => e, 'is a StateError', isA<StateError>())));
    });

    test('an open that follows a close is not refused', () async {
      await (await open()).stop();

      expect(await open(), isA<AtClient>());
    });

    test('another enrollment of the atSign is not refused', () async {
      await open();

      expect(await open(enrollmentId: 'eid2'), isA<AtClient>());
      expect(await portal('eid3'), isA<AtClient>());
      expect(AtClientImpl.liveClientsFor(_atSign), hasLength(3));
    });

    test('keys that name the primary enrollment are recognised too', () async {
      await open(enrollmentId: 'primary');

      await expectLater(open(enrollmentId: 'primary'),
          throwsA(isA<AlreadyOpenSessionError>()));
    });
  });

  group('the network default is the open budget', () {
    test(
        'an open waits for an authentication that answers late within its '
        'budget and comes online', () async {
      final clock = _VirtualClock();
      final held = Completer<bool>();
      wire.pkamScript.add(held);

      final client = await clock.run(() {
        Timer(const Duration(milliseconds: 5200), () => held.complete(true));
        return open();
      });

      expect(client.connection.current.isOnline, isTrue,
          reason: 'the open waited for its PKAM, which answered 5.2 s in');
      expect(clock.now, const Duration(milliseconds: 5200),
          reason: 'the open came online when its PKAM answered');
    });

    test("an open's budget is the network default on both openers", () async {
      AtNetworkTimeouts.defaultTimeout = const Duration(seconds: 7);
      final openers = <(String, Future<AtClient> Function())>[
        ('openSession', open),
        (
          'keys (portalSession)',
          () => portalSession(
              atSign: _atSign,
              app: _app,
              keys: classicalAtKeys(enrollmentId: 'eid1'),
              transport: transport())
        ),
      ];

      for (final (name, start) in openers) {
        final clock = _VirtualClock();
        wire.pkamScript.add(Completer<bool>());

        await expectLater(
            clock.run(start), throwsA(isA<PortalSessionOfflineException>()),
            reason: 'the $name open waits the network default for its PKAM');

        expect(clock.now, const Duration(seconds: 7),
            reason: 'the $name open ended when the seven second network '
                'default did');
      }
    });

    test(
        "a preference's network timeout replaces the network default as the "
        "budget, capped at sixty seconds", () async {
      final cases = <(String, Duration?, Duration)>[
        ('45 s', const Duration(seconds: 45), const Duration(seconds: 45)),
        ('8 s', const Duration(seconds: 8), const Duration(seconds: 8)),
        ('90 s', const Duration(seconds: 90), AtNetworkTimeouts.maxAllowed),
        ('none', null, const Duration(seconds: 30)),
      ];

      for (final (name, timeout, budget) in cases) {
        // Each open starts from the built-in default, so a timeout an earlier
        // open applied to the process cannot stand in for this one's.
        AtNetworkTimeouts.defaultTimeout = const Duration(seconds: 30);
        AtClientImpl.atClientInstanceMap.clear();
        final root = transport().root;
        final prefs = AtClientPreference()
          ..namespace = _app
          ..rootDomain = root.rootDomain
          ..rootPort = root.rootPort
          ..remoteLocalPref = RemoteLocalPref.remoteOnly
          ..monitorAutoStart = false
          ..networkTimeout = timeout;
        final clock = _VirtualClock();
        wire.pkamScript.add(Completer<bool>());

        await expectLater(
            clock.run(() => portalSession(
                atSign: _atSign,
                app: _app,
                keys: classicalAtKeys(enrollmentId: 'eid1'),
                transport: transport(),
                prefs: prefs)),
            throwsA(isA<PortalSessionOfflineException>()),
            reason: 'the $name open waits its budget for its PKAM');

        expect(clock.now, budget,
            reason: 'the $name open ended when its budget did');
      }
    });

    test(
        'a zero or negative network timeout in a preference ends the open '
        'offline at once', () async {
      expect(AtNetworkTimeouts.cap(const Duration(seconds: -5)), Duration.zero,
          reason: 'cap clamps a negative timeout to zero');

      for (final (name, timeout) in <(String, Duration)>[
        ('zero', Duration.zero),
        ('negative', const Duration(seconds: -5)),
      ]) {
        AtNetworkTimeouts.defaultTimeout = const Duration(seconds: 30);
        AtClientImpl.atClientInstanceMap.clear();
        final root = transport().root;
        final prefs = AtClientPreference()
          ..namespace = _app
          ..rootDomain = root.rootDomain
          ..rootPort = root.rootPort
          ..remoteLocalPref = RemoteLocalPref.remoteOnly
          ..monitorAutoStart = false
          ..networkTimeout = timeout;
        final clock = _VirtualClock();
        wire.pkamScript.add(Completer<bool>());

        await expectLater(
            clock.run(() => portalSession(
                atSign: _atSign,
                app: _app,
                keys: classicalAtKeys(enrollmentId: 'eid1'),
                transport: transport(),
                prefs: prefs)),
            throwsA(isA<PortalSessionOfflineException>().having(
                (e) => e.state.outcome,
                'outcome',
                AtConnectionOutcome.offline)),
            reason: 'the $name timeout leaves the open no time for its PKAM');

        expect(clock.now, Duration.zero,
            reason: 'the $name open ended without waiting');
      }
    });

    test(
        'an open that never authenticates rejects offline when its budget is '
        'spent', () async {
      final clock = _VirtualClock();
      AtNetworkTimeouts.defaultTimeout = const Duration(seconds: 6);
      wire.pkamScript.add(Completer<bool>());

      await expectLater(
          clock.run(open),
          throwsA(isA<PortalSessionOfflineException>()
              .having((e) => e.state.outcome, 'outcome',
                  AtConnectionOutcome.offline)
              .having((e) => e.state.cause, 'cause',
                  AtConnectionCause.unreachable)));

      expect(clock.now, const Duration(seconds: 6),
          reason: 'the open ended when the six second network default did');
    });
  });

  group('concurrent opens', () {
    test('two opens for one atSign and enrollment give one client', () async {
      final outcomes = await Future.wait([
        for (var i = 0; i < 2; i++)
          open().then<Object>((c) => c, onError: (Object e) => e),
      ]);

      final clients = outcomes.whereType<AtClient>().toList();
      expect(clients, hasLength(1), reason: '$outcomes');
      expect(outcomes.whereType<AlreadyOpenSessionError>(), hasLength(1),
          reason: 'the second open fails as it would after the first');
      expect(AtClientImpl.liveClientsFor(_atSign), [same(clients.single)]);
    });

    test('an open for another enrollment is not held up by one in flight',
        () async {
      final held = Completer<bool>();
      wire.pkamScript.add(held);
      final first = open();
      await pumpEventQueue();
      expect(wire.pkams, 1, reason: 'the first open waits on its PKAM');

      final second =
          await open(enrollmentId: 'eid2').timeout(Duration(seconds: 2));

      expect(second.connection.current.isOnline, isTrue);
      held.complete(true);
      await first;
      expect(AtClientImpl.liveClientsFor(_atSign), hasLength(2));
    });

    test('an open and a portal session for one enrollment run one at a time',
        () async {
      final outcomes = await Future.wait([
        open(enrollmentId: 'eid1')
            .then<Object>((c) => c, onError: (Object e) => e),
        portalSession(
                atSign: _atSign,
                app: _app,
                keys: classicalAtKeys(enrollmentId: 'eid1'),
                transport: transport())
            .then<Object>((c) => c, onError: (Object e) => e),
      ]);

      expect(outcomes.whereType<AtClient>(), hasLength(1), reason: '$outcomes');
      expect(outcomes.whereType<StateError>(), hasLength(1),
          reason: 'the later open fails as it would after the first');
      expect(AtClientImpl.liveClientsFor(_atSign), hasLength(1));
    });
  });
}
