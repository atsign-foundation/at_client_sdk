import 'dart:async';
import 'dart:convert';

import 'package:at_auth/at_auth.dart' show CryptographicMaterialAlgorithm;
import 'package:at_chops/at_chops.dart' show MlDsa65KeyPair;
import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/pq_startup_gates.dart' show PqStartupGates;
import 'package:at_client/src/secret_sharing/envelope_addressing.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_client/src/service/sync_service_impl.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show AtData, AtMetaData, CommitOp;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/envelope_tamper.dart';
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

  /// Tells every listener that sync brought [name] down.
  void delivers(String name) {
    final progress = SyncProgress()
      ..keyInfoList = [
        KeyInfo(name, SyncDirection.remoteToLocal, CommitOp.UPDATE)
      ];
    for (final listener in List.of(listeners)) {
      listener.onSyncProgressEvent(progress);
    }
  }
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

  /// Answers scans, lookups and deletes from [records].
  String? serve(String command) {
    if (command.startsWith('delete:')) {
      records.remove(command.substring('delete:'.length).trim());
      return 'data:1';
    }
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
          AtClientPreference? using,
          AtKeysIo? atKeysIo,
          AtClientStorage? storage,
          Future<SyncService> Function(AtClient)? syncBuilder,
          Future<NotificationService> Function(AtClient)?
              notificationBuilder}) async =>
      await buildAtClient(
          atSign: _alice,
          namespace: _namespace,
          preference: using ?? preference(),
          storage: storage ??
              InMemoryAtClientStorage(atSign: _alice, closedByClient: true),
          atKeysIo: atKeysIo ?? await keys(enrollmentId),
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

  /// Sends [payload] from [sender] to [to] and returns the name it is stored
  /// under.
  Future<String> send(AtClientSecretSharing sender, KeyPackage to,
      Map<String, dynamic> payload) async {
    final before = records.keys.toSet();
    await sender.sendEnvelope(to, _namespace, payload);
    return records.keys.toSet().difference(before).single;
  }

  /// Moves the record [name] off the atServer into [storage], as sync would
  /// leave it.
  Future<void> holdLocally(AtClientStorage storage, String name) async {
    await storage.keyStore.put(
        name,
        AtData()
          ..data = records.remove(name)!
          ..metaData = (AtMetaData()..isEncrypted = false));
  }

  /// Keys for a client at a post-quantum posture, which authenticates with
  /// ML-DSA-65.
  Future<AtKeysIo> pqKeys() async {
    final pair = await MlDsa65KeyPair.generate();
    return keyfileHolding(_alice,
        io: InMemoryAtKeysIo.holding(
            _alice,
            AtKeys(atsign: _alice.toAtsign())
              ..fileApkamMaterial(
                  enrollmentId: 'enroll-a',
                  algorithm: CryptographicMaterialAlgorithm.mlDsa65,
                  publicKey: pair.atPublicKey.publicKey,
                  privateKey: pair.atPrivateKey.privateKey)),
        encryptionKeyPair: pkamKeyPairFor(_alice, 'encryption'),
        selfEncryptionKey: testSelfEncryptionKey);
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
      EnvelopeAddressing.envelopeKey(
        msgId: id,
        inReplyTo: EnvelopeAddressing.unsolicited,
        recipientKpid: sharing.kpid,
        appNamespace: _namespace,
        sharedBy: _alice,
        ttl: sharing.envelopeTtl,
      ).toString();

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
        'sweep timer is cancelled', () async {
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
      final before = loads;
      timers.single.fire();
      await pumpEventQueue();
      expect(loads, before + 1,
          reason: 'the premise: this timer runs the sweep that loads the keys');

      await client.stop();

      expect(timers.single.isActive, isFalse);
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
          .singleWhere((s) => s.regex!.contains(EnvelopeAddressing.marker))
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
      await asked.future.timeout(const Duration(seconds: 5),
          onTimeout: () => fail('the first envelope was never asked for'));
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
      await asked.future.timeout(const Duration(seconds: 5),
          onTimeout: () => fail("the member's _apsk was never asked for"));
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

  group('the sweep', () {
    test(
        'Given an envelope on the atServer from another enrollment of the same '
        'Atsign, when sweepOnce reads the atServer, then it returns 1 and a '
        'delete for that record reaches the atServer', () async {
      final client = await open();
      final sharing = await holding(sharingOf(client));
      final name =
          await send(await peer(), sharing.myKeyPackage, {'hello': 'alice'});

      expect(await sharing.sweepOnce(fromRemote: true), 1);

      expect(sent('delete:'), ['delete:$name\n']);
    });

    test(
        "Given an envelope in the client's local store only, when sweepOnce() "
        'runs, then it is consumed and the atServer is not asked to scan',
        () async {
      final storage =
          InMemoryAtClientStorage(atSign: _alice, closedByClient: true);
      final client = await open(storage: storage);
      final sharing = await holding(sharingOf(client));
      final name =
          await send(await peer(), sharing.myKeyPackage, {'hello': 'alice'});
      await holdLocally(storage, name);
      expect(await storage.keyStore.exists(name), isTrue,
          reason: 'the premise');

      expect(await sharing.sweepOnce(), 1);

      expect(await storage.keyStore.exists(name), isFalse);
      expect(sent('scan'), isEmpty);
    });

    test(
        "Given an envelope whose signature does not verify against its sender's "
        '_apsk, when swept, then nothing is handed on, no delete is sent and a '
        'warning names the envelope', () async {
      final client = await open();
      final sharing = await holding(sharingOf(client));
      final sender = await peer();
      final name = await send(sender, sharing.myKeyPackage, {'n': 1});
      final other = await send(sender, sharing.myKeyPackage, {'n': 2});
      SignedEnvelope parsed(String value) =>
          SignedEnvelope.fromJson(jsonDecode(value) as Map);
      final otherSignature = parsed(records.remove(other)!)
          .signature
          .toJson()['signature'] as String;
      records[name] = jsonEncode(parsed(records[name]!)
          .withEntryMember('signature', otherSignature)
          .toJson());
      final received = <ReceivedEnvelope>[];
      sharing.receivedEnvelopes.listen(received.add);

      expect(await sharing.sweepOnce(fromRemote: true), 0);
      await pumpEventQueue();

      expect(received, isEmpty);
      expect(sent('delete:'), isEmpty);
      expect(logs.at('WARNING').where((m) => m.contains(name)),
          [contains('failed signature verification')]);
    });

    test(
        'Given an envelope signed for wavi whose secret payload names the '
        'namespace other, when swept, then secretStore holds the secret under '
        'wavi and nothing under other', () async {
      final client = await open();
      final sharing = await holding(sharingOf(client));
      await send(await peer(), sharing.myKeyPackage, {
        'kind': PairwiseSecretSharing.secretPayloadKind,
        'namespace': 'other',
        'name': 'token',
        'value': 'v',
        'createdAt': DateTime.now().toUtc().toIso8601String(),
      });

      expect(await sharing.sweepOnce(fromRemote: true), 1);

      expect(sharing.secretStore.getSecret(_namespace, 'token')?.value, 'v');
      expect(sharing.secretStore.listSecrets(namespace: 'other'), isEmpty);
    });

    test(
        'Given a client whose start-up started the envelope listener and no '
        'call from the app, when a matching wake-up arrives, then the envelope '
        'is read from the atServer, verified and handed on', () async {
      const collectAndListen = PqStartupGates(
          hydrateHeldSecrets: false,
          mintInUseSigningKeys: false,
          refreshOwnLinks: false,
          reconcileKeyPackage: false,
          seedNamespaceKeys: false,
          requestRootPrivate: false,
          requestMissingPrivates: false,
          anchorOwnKeys: false,
          sweepUnanchoredEnrollments: false,
          reconcileEnrollmentSnapshot: false,
          askOnReadMiss: false);
      final client = await open(
          atKeysIo: await pqKeys(),
          using: AtClientPreference(
              posture: PqPosture.pqReady, pqStartupGates: collectAndListen)
            ..rootDomain = '127.0.0.1'
            ..rootPort = 1
            ..namespace = _namespace
            ..monitorAutoStart = false
            ..atClientParticulars.appName = 'secret_sharing_edge_test');
      await client.pqBootstrap!.startupComplete;
      final sharing = sharingOf(client);
      final received = sharing.receivedEnvelopes.first;
      final name =
          await send(await peer(), sharing.myKeyPackage, {'hello': 'alice'});
      expect(sent('llookup:all:$name'), isEmpty, reason: 'the premise');

      await (client.notificationService as NotificationServiceImpl)
          .handleNotificationReceipt(wakeUp(name));

      final envelope = await received.timeout(const Duration(seconds: 5),
          onTimeout: () => fail('the wake-up handed on no envelope'));
      expect(envelope.payload, {'hello': 'alice'});
      expect(envelope.fromEnrollmentId, 'enroll-b');
      expect(sent('llookup:all:$name'), hasLength(1));
      expect(sent('llookup:all:public:_apsk.enroll-b.'), isNotEmpty,
          reason: "the sender's signature is checked against its _apsk");
    });

    test(
        "Given a listening instance, when the app replaces the client's SDK "
        'sync service, then a matching wake-up starts one remote sweep and an '
        'envelope the new service reports starts a local one', () async {
      final storage =
          InMemoryAtClientStorage(atSign: _alice, closedByClient: true);
      final client = await open(storage: storage);
      final sharing = await holding(sharingOf(client));
      await sharing.startListening();
      expect(client.syncService, isA<SyncServiceImpl>(), reason: 'the premise');
      final sync = _AppSync();

      client.syncService = sync;

      final scanned = Completer<void>();
      server.answerVerb = (command) {
        if (command.startsWith('scan') && !scanned.isCompleted) {
          scanned.complete();
        }
        return serve(command);
      };
      await (client.notificationService as NotificationServiceImpl)
          .handleNotificationReceipt(wakeUp(envelopeFor(sharing, 'msg')));
      await scanned.future.timeout(const Duration(seconds: 5),
          onTimeout: () => fail('the wake-up started no sweep'));
      await pumpEventQueue();
      expect(sent('scan'), hasLength(1));

      final name =
          await send(await peer(), sharing.myKeyPackage, {'hello': 'alice'});
      await holdLocally(storage, name);
      final received = sharing.receivedEnvelopes.first;
      sync.delivers(name);
      await received.timeout(const Duration(seconds: 5),
          onTimeout: () => fail("sync's report started no sweep"));
      expect(sent('scan'), hasLength(1),
          reason: 'the sweep for a sync report reads the local store');
    });
  });

  group('what is sent', () {
    /// The commands the one `batch:` sent carries, the record's first.
    List<String> batched() => [
          for (final entry in jsonDecode(
              sent('batch:').single.substring('batch:'.length).trim()) as List)
            (entry as Map)['command'] as String
        ];

    test(
        'Given a registered instance on a real client, when it shares a secret '
        "with another enrollment's key package, then the stored value is the "
        'signed envelope, not encrypted again, and no command carries the '
        'secret in clear', () async {
      final client = await open();
      final sharing = await holding(sharingOf(client));
      await sharing.register();
      final recipient = await peer();
      const value = 'a-value-only-alice-holds';

      await sharing.shareSecretWith(recipient.myKeyPackage,
          Secret(namespace: _namespace, name: 'token', value: value),
          inReplyTo: EnvelopeAddressing.unsolicited);

      final update = batched().first;
      expect(update, startsWith('update:'));
      expect(update, contains(':isEncrypted:false:'));
      final name = update.substring(0, update.indexOf(' ')).split(':').last;
      final stored = update.substring(update.indexOf(' ') + 1).trim();
      final signed = SignedEnvelope.fromJson(jsonDecode(stored) as Map);
      final envelope = SecretEnvelope.fromJson(signed.payload);
      expect(envelope.toKpid, recipient.kpid);
      expect(written(), everyElement(isNot(contains(value))));
      expect(jsonEncode(signed.payload), isNot(contains(value)));
      expect(String.fromCharCodes(base64Decode(envelope.sealed)),
          isNot(contains(value)));
      records[name] = stored;
      records[sharing.publicSigningKeyUri] =
          await sharing.publicSigningKeyValue;
      expect(await recipient.sweepOnce(), 1,
          reason: 'the control: the sealed body carries the secret');
      expect(
          recipient.secretStore.getSecret(_namespace, 'token')?.value, value);
    });

    test(
        'Given wake-ups on, when an envelope is sent, then the record and its '
        'wake-up both last seven days, and the wake-up carries isEncrypted '
        'false and no value', () async {
      final client = await open();
      final sharing = await holding(sharingOf(client));
      expect(sharing.sendWakeUpNotification, isTrue, reason: 'the premise');

      const sevenDays = Duration(days: 7);
      final before = DateTime.now().toUtc();
      await sharing
          .sendEnvelope((await peer()).myKeyPackage, _namespace, {'a': 1});
      final after = DateTime.now().toUtc();

      final [update, notify] = batched();
      expect(update, contains(':ttl:${sevenDays.inMilliseconds}:'));
      final name = update.substring(0, update.indexOf(' ')).split(':').last;
      expect(notify, startsWith('notify:'));
      final sentExpiry = RegExp(r':eAtn:(.+?Z):').firstMatch(notify)?.group(1);
      expect(sentExpiry, isNotNull, reason: 'the wake-up states its expiry');
      final expiry = DateTime.parse(sentExpiry!);
      expect(expiry.isBefore(before.add(sevenDays)), isFalse);
      expect(expiry.isAfter(after.add(sevenDays)), isFalse);
      expect(notify, contains(':ttl:${sevenDays.inMilliseconds}:'));
      expect(notify, contains(':isEncrypted:false:'));
      expect(notify, endsWith(':$_alice:$name'),
          reason: 'the key name ends the command, so no value follows it');
    });

    test(
        'Given two other enrollments listed for a namespace, when a secret is '
        'pushed with one of them in excludeEnrollmentIds, then only the other '
        'gets an envelope', () async {
      final client = await open();
      final sharing = await holding(sharingOf(client));
      final kept = await peer();
      final excluded = await peer(enrollmentId: 'enroll-c', seed: 3);
      final members = [
        for (final (enrollmentId, member) in [
          ('enroll-b', kept),
          ('enroll-c', excluded)
        ])
          {
            'enrollmentId': enrollmentId,
            'access': 'rw',
            'metadata': {
              'keyPackage': (await member.signedKeyPackagePayload()).toJson()
            },
          }
      ];
      server.answerVerb = (command) => command == 'enroll:listns:$_namespace\n'
          ? 'data:${jsonEncode(members)}'
          : serve(command);

      final pushed = await sharing.pushSecretToNamespaceMembers(
          Secret(namespace: _namespace, name: 'token', value: 'v'),
          excludeEnrollmentIds: {'enroll-c'});

      expect(pushed, 1);
      expect(
          batched().first, contains(EnvelopeAddressing.fragmentFor(kept.kpid)));
      expect(written(), everyElement(isNot(contains(excluded.kpid))));
    });
  });
}
