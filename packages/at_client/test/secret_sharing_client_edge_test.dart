import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/pq_startup_gates.dart' show PqStartupGates;
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/fake_at_server.dart';
import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/remote_backed_client.dart';
import 'test_utils/test_keypairs.dart';

const _alice = '@alice';
const _namespace = 'wavi';

/// A periodic timer that is never scheduled: the test fires its callback.
class _HeldTimer implements Timer {
  _HeldTimer(this.period, this._zone, this._callback);

  final Duration period;
  final Zone _zone;
  final void Function(Timer) _callback;
  bool _active = true;

  /// Runs the callback, as a timer that has not been cancelled would.
  void fire() {
    if (_active) _zone.runUnary(_callback, this);
  }

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

/// Runs [body] with each periodic timer it makes added to [held] rather than
/// scheduled.
Future<T> _holdingTimers<T>(List<_HeldTimer> held, Future<T> Function() body) =>
    runZoned(body, zoneSpecification: ZoneSpecification(
        createPeriodicTimer: (self, parent, zone, period, callback) {
      final timer = _HeldTimer(period, zone, callback);
      held.add(timer);
      return timer;
    }));

/// A persistence an app supplies.
class _AppPersistence extends Fake implements SecretStorePersistence {}

/// A sync service an app supplies, recording who listens to it.
class _AppSync extends Fake implements SyncService {
  final listeners = <SyncProgressListener>[];

  @override
  void sync() {}

  @override
  void addProgressListener(SyncProgressListener listener) =>
      listeners.add(listener);

  @override
  void removeProgressListener(SyncProgressListener listener) =>
      listeners.remove(listener);
}

/// A notification service an app supplies, recording each subscription.
class _AppNotifications extends Fake implements NotificationService {
  final subscriptions =
      <({String? regex, StreamController<AtNotification> controller})>[];

  @override
  Stream<AtNotification> subscribe(
      {String? regex, bool shouldDecrypt = false}) {
    final controller = StreamController<AtNotification>();
    subscriptions.add((regex: regex, controller: controller));
    return controller.stream;
  }
}

/// What secret sharing does on a client `buildAtClient` built, whose atServer
/// is a [FakeAtServer].
///
/// Catalogue: features/at_client/secret_sharing_edge.feature
void main() {
  final logs = RecordedLogs();
  late FakeAtServer server;

  /// What the atServer holds, by key name.
  late Map<String, String> records;

  /// Answers scans and lookups from [records].
  String? serve(String command) {
    if (command.startsWith('scan')) {
      final space = command.indexOf(' ');
      final regex =
          RegExp(space < 0 ? '' : command.substring(space + 1).trim());
      return 'data:${jsonEncode(records.keys.where(regex.hasMatch).toList())}';
    }
    if (command.startsWith('llookup:all:')) {
      final name = command.substring('llookup:all:'.length).trim();
      final value = records[name];
      if (value == null) return 'error:AT0015-key not found';
      return 'data:${jsonEncode({
            'key': name,
            'data': value,
            'metaData': {'isEncrypted': false},
          })}';
    }
    if (command.startsWith('batch:')) {
      final entries =
          (jsonDecode(command.substring('batch:'.length).trim()) as List)
              .cast<Map<String, dynamic>>();
      return 'data:${jsonEncode([
            for (final entry in entries)
              {
                'id': entry['id'],
                'response': {'data': '1'}
              }
          ])}';
    }
    if (command.startsWith('info')) {
      return 'data:{"version":"3.17.0","features":[]}';
    }
    return null;
  }

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(AtKey());
  });

  setUp(() {
    server = FakeAtServer(atSign: _alice, runsClientAuthenticator: true);
    records = {};
    server.answerVerb = serve;
    logs.records.clear();
  });

  tearDown(() async {
    for (final client
        in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
      await client.stop();
    }
  });

  /// Alice's keys under [enrollmentId], or as the primary enrollment: an
  /// authentication keypair and the Atsign's own encryption keys.
  Future<AtKeysIo> keys(String? enrollmentId) async => keyfileHolding(_alice,
      io: keysHoldingApkam(
          _alice, enrollmentId, pkamKeyPairFor(_alice, enrollmentId)),
      encryptionKeyPair: pkamKeyPairFor(_alice, 'encryption'),
      selfEncryptionKey: testSelfEncryptionKey);

  AtClientPreference preference() => AtClientPreference(
      posture: PqPosture.legacy, pqStartupGates: const PqStartupGates.inert())
    ..rootDomain = '127.0.0.1'
    ..rootPort = 1
    ..namespace = _namespace
    ..monitorAutoStart = false
    ..atClientParticulars.appName = 'secret_sharing_edge_test';

  /// A client on [server].
  Future<AtClientImpl> open(
          {String? enrollmentId,
          AtClientStorage? storage,
          Future<SyncService> Function(AtClient)? syncBuilder,
          Future<NotificationService> Function(AtClient)?
              notificationBuilder}) async =>
      await buildAtClient(
          atSign: _alice,
          namespace: _namespace,
          preference: preference(),
          storage: storage ??
              InMemoryAtClientStorage(atSign: _alice, closedByClient: true),
          atKeysIo: await keys(enrollmentId),
          lookUps: server.lookUps,
          secondaryAddressFinder: server.addressFinder,
          syncServiceBuilder: syncBuilder,
          notificationServiceBuilder: notificationBuilder) as AtClientImpl;

  /// The secret-sharing instance for [client].
  AtClientSecretSharing sharingOf(AtClient client,
          {SecretStorePersistence? persistence,
          ({
            Duration cacheExpiry
          })? cache = const (cacheExpiry: Duration(minutes: 5))}) =>
      AtClientSecretSharing.forClient(client,
          persistence: persistence, publicKeyCacheSettings: cache);

  /// Loads keys into [sharing] whose encapsulation seed is [seed] repeated.
  Future<AtClientSecretSharing> holding(AtClientSecretSharing sharing,
      {int seed = 1}) async {
    sharing.loadApkamKeys = () async =>
        PersistedApkamKeys.single(encSeed: base64Encode(List.filled(32, seed)));
    await sharing.reloadApkamKeys();
    return sharing;
  }

  /// Another enrollment of alice's Atsign, registered, whose writes land in
  /// [records].
  Future<AtClientSecretSharing> peer(
      {String enrollmentId = 'enroll-b', int seed = 2}) async {
    final sharing = await holding(
        sharingOf(buildRemoteBackedMockClient(
            atSign: _alice, enrollmentId: enrollmentId, remoteData: records)),
        seed: seed);
    await sharing.register();
    return sharing;
  }

  /// Every command that reached the atServer.
  List<String> written() =>
      [for (final socket in server.sockets) ...socket.written];

  /// The commands starting [prefix] that reached the atServer.
  List<String> sent(String prefix) =>
      written().where((command) => command.startsWith(prefix)).toList();

  /// The commands that store or notify.
  List<String> writes() => [
        ...sent('update:'),
        ...sent('batch:'),
        ...sent('notify:'),
      ];

  /// A wake-up naming [envelope], as the monitor hands it on.
  String wakeUp(String envelope) => 'notification: ${jsonEncode({
            'id': 'wake-up',
            'key': '$_alice:$envelope',
            'from': _alice,
            'to': _alice,
            'epochMillis': 1000,
            'value': null,
            'operation': 'update',
            'messageType': MessageTypeEnum.key.toString(),
            AtConstants.isEncrypted: false,
          })}\n';

  /// An envelope name at [sharing]'s address.
  String envelopeFor(AtClientSecretSharing sharing, String id) =>
      '$id.0.${sharing.kpid}.__ssenv.$_namespace$_alice';

  group('lifecycle and stop', () {
    test(
        'Given a client the SDK built, when an app calls '
        'AtClientSecretSharing.forClient with its own persistence and null '
        'publicKeyCacheSettings, then it gets the instance the client already '
        'uses, with the five-minute cache and no persistence', () async {
      final client = await open();

      final sharing =
          sharingOf(client, persistence: _AppPersistence(), cache: null);

      expect(sharing, same(client.pqBootstrap!.sharing));
      expect(sharing.publicKeyCacheSettings,
          (cacheExpiry: const Duration(minutes: 5)));
      expect(sharing.secretStore.persistence, isNull);
    });

    test(
        'Given a client that was stopped and a new one built for the same '
        'Atsign, when forClient is called on the new one, then it gets a new '
        'instance that startListening accepts', () async {
      final first = await open();
      final before = sharingOf(first);
      await first.stop();
      final second = await open();

      final after = sharingOf(second);

      expect(after, isNot(same(before)));
      await holding(after);
      after.clientRunsSync = false;
      expect(sent('scan'), isEmpty, reason: 'the premise');
      await after.startListening();
      expect(sent('scan'), hasLength(1),
          reason: 'listening starts with a sweep, so it did listen');
    });

    test(
        'Given a listening instance, when client.stop() completes, then its '
        'sweep timer is cancelled and the keys are not loaded again', () async {
      final client = await open();
      var loads = 0;
      final sharing = sharingOf(client)
        ..sweepInterval = const Duration(seconds: 1)
        ..loadApkamKeys = () async {
          loads++;
          return PersistedApkamKeys.single(
              encSeed: base64Encode(List.filled(32, 1)));
        };
      await sharing.reloadApkamKeys();
      final timers = <_HeldTimer>[];
      await _holdingTimers(timers, sharing.startListening);
      expect(timers.map((t) => t.period), [sharing.sweepInterval]);
      var before = loads;
      timers.single.fire();
      await pumpEventQueue();
      expect(loads, before + 1,
          reason: 'the control: each periodic sweep loads the keys');

      await client.stop();

      expect(timers.single.isActive, isFalse);
      before = loads;
      timers.single.fire();
      await pumpEventQueue();
      expect(loads, before);
    });

    test(
        'Given a listening instance on a client with app-supplied sync and '
        'notification services, when client.stop() completes, then the wake-up '
        'stream has no listener and the sync listener is removed', () async {
      final sync = _AppSync();
      final notifications = _AppNotifications();
      final client = await open(
          syncBuilder: (_) async => sync,
          notificationBuilder: (_) async => notifications);
      final sharing = await holding(sharingOf(client));
      final others = List.of(sync.listeners);
      await sharing.startListening();
      final added = sync.listeners.where((l) => !others.contains(l)).toList();
      final wakeUps = notifications.subscriptions
          .singleWhere((s) => s.regex!.contains('__ssenv'))
          .controller;
      expect(added, hasLength(1), reason: 'the premise');
      expect(wakeUps.hasListener, isTrue, reason: 'the premise');

      await client.stop();

      expect(wakeUps.hasListener, isFalse);
      expect(sync.listeners, isNot(contains(added.single)));
    });

    test(
        'Given a sweep of the atServer whose read of the first of two '
        'envelopes is unanswered, when client.stop() is called, then sweepOnce '
        'throws StoppedException and the second envelope is never asked for',
        () async {
      final client = await open();
      final sharing = await holding(sharingOf(client));
      final first = envelopeFor(sharing, 'first');
      final second = envelopeFor(sharing, 'second');
      final asked = Completer<void>();
      server.answerVerb = (command) {
        if (command.startsWith('scan')) {
          return 'data:${jsonEncode([first, second])}';
        }
        if (command == 'llookup:all:$first\n') {
          asked.complete();
          return FakeAtServer.silence;
        }
        return serve(command);
      };

      final outcome = expectLater(
          sharing.sweepOnce(fromRemote: true), throwsA(isA<StoppedException>()),
          reason: 'this pins the outcome: the sweep has two checks for a stop '
              'after a failed read, and either gives it');
      await asked.future;
      await client.stop();
      await outcome;

      expect(sent('llookup:all:'), ['llookup:all:$first\n']);
    });

    test(
        'Given a stopped client whose instance holds a key, when '
        'startListening is called, then it throws StoppedException and sets up '
        'no periodic sweep', () async {
      final client = await open();
      final sharing = await holding(sharingOf(client));
      await client.stop();
      final timers = <_HeldTimer>[];

      await expectLater(_holdingTimers(timers, sharing.startListening),
          throwsA(isA<StoppedException>()));

      expect(timers, isEmpty);
    });

    test(
        'Given a stopped client whose instance holds no key, when sweepOnce is '
        'called, then it throws StoppedException', () async {
      final client = await open();
      final sharing = sharingOf(client);
      expect(sharing.heldKpids, isEmpty, reason: 'the premise');
      await client.stop();

      await expectLater(sharing.sweepOnce(), throwsA(isA<StoppedException>()));
    });

    test(
        'Given a registered instance on a stopped client, when sendEnvelope is '
        'called, then it throws StoppedException and nothing more is stored or '
        'notified', () async {
      final client = await open();
      final sharing = await holding(sharingOf(client));
      await sharing.register();
      final recipient = (await peer()).myKeyPackage;
      await sharing.sendEnvelope(recipient, _namespace, {'a': 1});
      expect(sent('batch:'), hasLength(1),
          reason: 'the control: the running client sends it');
      final before = writes();
      await client.stop();

      await expectLater(sharing.sendEnvelope(recipient, _namespace, {'a': 2}),
          throwsA(isA<StoppedException>()));

      expect(writes(), before);
    });

    test(
        "Given a request waiting for a member's _apsk to check their key "
        'package, when client.stop() is called, then '
        'requestSecretsFromNamespace throws StoppedException and sends no '
        'envelope', () async {
      final client = await open();
      final sharing = await holding(sharingOf(client));
      final member = await peer();
      final package = (await member.signedKeyPackagePayload()).toJson();
      final asked = Completer<void>();
      server.answerVerb = (command) {
        if (command == 'enroll:listns:$_namespace\n') {
          return 'data:${jsonEncode([
                {
                  'enrollmentId': 'enroll-b',
                  'access': 'rw',
                  'metadata': {'keyPackage': package},
                }
              ])}';
        }
        if (command.startsWith('llookup:all:public:_apsk.enroll-b.')) {
          asked.complete();
          return FakeAtServer.silence;
        }
        return serve(command);
      };

      final outcome = expectLater(
          sharing.requestSecretsFromNamespace(_namespace),
          throwsA(isA<StoppedException>()));
      await asked.future;
      await client.stop();
      await outcome;

      expect(writes(), isEmpty);
    });

    test(
        'Given a registered instance, when register is called again, then it '
        'holds the same key and saveApkamKeys is not called again', () async {
      final client = await open();
      var saves = 0;
      final sharing = sharingOf(client)
        ..saveApkamKeys = (_) async {
          saves++;
        };
      await sharing.register();
      final kpid = sharing.kpid;
      expect(saves, 1, reason: 'the premise: the first call mints a key');

      await sharing.register();

      expect(sharing.kpid, kpid);
      expect(sharing.heldKpids, {kpid});
      expect(saves, 1);
    });

    test(
        'Given two live clients of one Atsign under two enrollments, when '
        'forClient is called on each and one client is stopped, then each has '
        'its own instance and secret store, and the other goes on listening',
        () async {
      final first = await open(enrollmentId: 'enroll-a');
      final second = await open(enrollmentId: 'enroll-b');

      final ofFirst = sharingOf(first);
      final ofSecond = sharingOf(second);

      expect(ofSecond, isNot(same(ofFirst)));
      expect(ofSecond.secretStore, isNot(same(ofFirst.secretStore)));
      await holding(ofFirst, seed: 1);
      await holding(ofSecond, seed: 2);
      await ofFirst.startListening();
      await ofSecond.startListening();

      await first.stop();

      final scanned = Completer<String>();
      server.answerVerb = (command) {
        if (command.startsWith('scan')) {
          scanned.complete(command);
          return 'data:[]';
        }
        return serve(command);
      };
      await (second.notificationService as NotificationServiceImpl)
          .handleNotificationReceipt(wakeUp(envelopeFor(ofSecond, 'msg')));
      expect(
          await scanned.future.timeout(const Duration(seconds: 5),
              onTimeout: () => fail('the wake-up started no sweep')),
          contains(ofSecond.kpid));
    });
  });
}
