import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:at_auth/at_auth.dart' show CryptographicMaterialAlgorithm;
import 'package:at_chops/at_chops.dart' show MlDsa65KeyPair, XWingKeyPair;
import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/pq_startup_gates.dart' show PqStartupGates;
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_lookup/at_lookup.dart' show AtLookUp;
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show AtData, AtMetaData;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/fake_at_server.dart';
import 'test_utils/mocks.dart'
    show MockAtLookupImpl, MockSecondaryAddressFinder;
import 'test_utils/ml_dsa_keyfile.dart' show keysHoldingApkam;
import 'test_utils/recorded_logs.dart';
import 'test_utils/test_crypto_provider.dart';
import 'test_utils/test_keypairs.dart';

const _alice = '@alice';
const _namespace = 'wavi';
const _watermark = 'local:lastreceivednotification.$_namespace$_alice';

/// What a client asked its lookup factory for, and the lookup it was given.
typedef _Asked = ({
  String atSign,
  AtRootDomain root,
  SecondaryAddressFinder? finder,
  AtLookUp built
});

/// A provider whose ciphertext names it.
class _NamedProvider extends CipherProvider {
  _NamedProvider(super.id);

  @override
  Future<String> encrypt(
      CryptoContext context, AtKey atKey, String value) async {
    await super.encrypt(context, atKey, value);
    return 'sealed-by-$id';
  }
}

/// A provider that cannot open a value until [filed] is set.
class _WaitingProvider extends CipherProvider {
  _WaitingProvider() : super('waiting');

  bool filed = false;

  @override
  Future<String> decrypt(
      CryptoContext context, AtKey atKey, String value) async {
    if (!filed) {
      throw NskeyPrivateUnavailableException(
          _alice, _namespace, 'gen-1', 'not yet filed');
    }
    return 'opened:$value';
  }
}

/// A ring that signals a filing on demand.
class _SignallingRing extends InMemoryNskeyKeyRing
    implements SignalsPrivateFiling {
  final _filed = StreamController<FiledNskeyPrivate>.broadcast();

  @override
  Stream<FiledNskeyPrivate> get privatesFiled => _filed.stream;

  bool get hasListener => _filed.hasListener;

  void announce() =>
      _filed.add((owner: _alice, namespace: _namespace, nskeyKid: 'gen-1'));
}

/// What the notification service does with its client, seen from outside: on a
/// client `buildAtClient` built, whose atServer is a [FakeAtServer].
void main() {
  final logs = RecordedLogs();
  late FakeAtServer server;

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(NotifyStatusVerbBuilder());
  });

  setUp(() {
    server = FakeAtServer(atSign: _alice, runsClientAuthenticator: true);
    logs.records.clear();
  });

  tearDown(() async {
    for (final client
        in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
      await client.stop();
    }
  });

  AtClientPreference preference(
          {CryptoConfig? crypto, PqPosture posture = PqPosture.legacy}) =>
      AtClientPreference(
          posture: posture, pqStartupGates: const PqStartupGates.inert())
        ..rootDomain = '127.0.0.1'
        ..rootPort = 1
        ..namespace = _namespace
        ..monitorAutoStart = false
        ..atClientParticulars.appName = 'edge_test'
        ..crypto = crypto ?? const CryptoConfig.eraDefault();

  /// Alice's keys, holding a real ML-DSA-65 authentication keypair, which a
  /// client at a post-quantum posture signs with.
  Future<AtKeysIo> mlDsaKeys() async {
    final pair = await MlDsa65KeyPair.generate();
    return InMemoryAtKeysIo.holding(
        _alice,
        AtKeys(atsign: _alice.toAtsign())
          ..fileApkamMaterial(
              enrollmentId: 'enroll-a',
              algorithm: CryptographicMaterialAlgorithm.mlDsa65,
              publicKey: pair.atPublicKey.publicKey,
              privateKey: pair.atPrivateKey.privateKey));
  }

  /// A client on [server] and the notification service it was built with.
  Future<(AtClientImpl, NotificationServiceImpl)> open(
      AtClientPreference preference,
      {AtLookUpFactory? lookUps,
      AtLookUp? atLookUp,
      SecondaryAddressFinder? finder,
      AtClientStorage? storage,
      String namespace = _namespace,
      Future<NotificationService> Function(AtClient)? serviceBuilder}) async {
    final client = await buildAtClient(
        atSign: _alice,
        namespace: namespace,
        preference: preference,
        storage: storage ??
            InMemoryAtClientStorage(atSign: _alice, closedByClient: true),
        atKeysIo: preference.posture == PqPosture.legacy
            ? keysHoldingApkam(_alice, null, pkamKeyPairFor(_alice, null))
            : await mlDsaKeys(),
        atLookUp: atLookUp,
        lookUps: lookUps ?? server.lookUps,
        secondaryAddressFinder: finder ?? server.addressFinder,
        notificationServiceBuilder: serviceBuilder) as AtClientImpl;
    return (client, client.notificationService as NotificationServiceImpl);
  }

  /// [server]'s lookup factory, recording in [asked] what it is asked for.
  AtLookUpFactory recording(List<_Asked> asked) => (
          {required atSign,
          required rootDomain,
          required authenticator,
          secondaryAddressFinder}) {
        final built = server.lookUps(
            atSign: atSign,
            rootDomain: rootDomain,
            authenticator: authenticator,
            secondaryAddressFinder: secondaryAddressFinder);
        asked.add((
          atSign: atSign,
          root: rootDomain,
          finder: secondaryAddressFinder,
          built: built
        ));
        return built;
      };

  /// The commands starting [prefix] that reached the atServer.
  List<String> sent(String prefix) => [
        for (final socket in server.sockets)
          ...socket.written.where((command) => command.startsWith(prefix))
      ];

  AtKey phoneForBob() => AtKey()
    ..key = 'phone'
    ..namespace = _namespace
    ..sharedWith = '@bob';

  /// A notification as the monitor hands it on, sealed as [sealedAs] says.
  String frame(String id, {String? value, AppMetadata? sealedAs}) =>
      'notification: ${jsonEncode({
            'id': id,
            'key': '@alice:treaty.$_namespace@alice',
            'from': _alice,
            'to': _alice,
            'epochMillis': 1000,
            'value': value,
            'operation': 'update',
            'messageType': MessageTypeEnum.key.toString(),
            AtConstants.isEncrypted: sealedAs != null,
            if (sealedAs != null)
              'metadata': {
                AtConstants.appMetadata: Metadata.encodeAppMetadata(sealedAs)
              },
          })}\n';

  group("the monitor's lookup", () {
    for (final (site, serviceBuilder)
        in <(String, Future<NotificationService> Function(AtClient)?)>[
      ('buildAtClient', null),
      (
        'DefaultAtServiceFactory',
        (client) => DefaultAtServiceFactory().notificationService(client)
      ),
    ]) {
      test(
          'Given a preference that names a root domain and port, when '
          '$site builds the notification service, then the lookup factory is '
          "asked for the monitor's lookup with that root, the client's Atsign "
          'and the address finder the client was given', () async {
        final asked = <_Asked>[];
        final finder = MockSecondaryAddressFinder();
        when(() => finder.findSecondary(any(), timeout: any(named: 'timeout')))
            .thenAnswer((_) async => SecondaryAddress('127.0.0.1', 1));
        final (_, service) = await open(
            preference()
              ..rootDomain = 'localhost'
              ..rootPort = 6401,
            finder: finder,
            serviceBuilder: serviceBuilder,
            lookUps: recording(asked));

        final forMonitor = asked
            .singleWhere((a) => identical(a.built, service.monitor.lookUp));

        expect((forMonitor.root.rootDomain, forMonitor.root.rootPort),
            ('localhost', 6401));
        expect(forMonitor.atSign, _alice);
        await forMonitor.finder!.findSecondary('@bob');
        verify(() =>
                finder.findSecondary('@bob', timeout: any(named: 'timeout')))
            .called(1);
      });
    }
  });

  group('a preference replaced while the client runs', () {
    test(
        'Given monitorAutoStart false, when subscribe is called, then the '
        'monitor is not started; and when the preference is replaced with one '
        'whose monitorAutoStart is true and subscribe is called again, then '
        'it is', () async {
      final (client, service) = await open(preference());

      service.subscribe(regex: _namespace);
      await pumpEventQueue();

      expect(
          service.targetListenerState, NotificationListenerState.notConnected);
      expect(server.monitorCount, 0);

      client.setPreferences(preference()..monitorAutoStart = true);
      expect(
          service.targetListenerState, NotificationListenerState.notConnected,
          reason: 'the control: replacing the preference starts nothing');
      final listening = service.currentListenerStateStream
          .firstWhere((state) => state == NotificationListenerState.listening);
      service.subscribe(regex: _namespace);
      expect(service.targetListenerState, NotificationListenerState.listening);
      await listening.timeout(const Duration(seconds: 5),
          onTimeout: () => fail('the monitor did not reach listening after the '
              'second subscribe'));

      expect(server.monitorCount, 1);
    });

    test(
        'Given a client whose crypto names one default provider, when the '
        'preference is replaced with one that names another and send encrypts '
        'a body, then the provider the new preference names encrypts it',
        () async {
      final before = _NamedProvider('before');
      final after = _NamedProvider('after');
      CryptoConfig defaultingTo(_NamedProvider provider) => CryptoConfig(
          defaultProviderId: provider.id, providers: [before, after]);
      final (client, service) =
          await open(preference(crypto: defaultingTo(before)));
      Future<void> send() => service.send(
          to: '@bob'.toAtsign(),
          idAndNamespace: 'phone.$_namespace',
          body: 'hello');

      await send();
      client.setPreferences(preference(crypto: defaultingTo(after)));
      await send();

      expect(sent('notify:'), [
        endsWith(':@bob:phone.$_namespace@alice:sealed-by-before\n'),
        endsWith(':@bob:phone.$_namespace@alice:sealed-by-after\n'),
      ]);
    });

    test(
        'Given a service built for a client whose key ring signals no '
        'filings, when the preference is replaced with one whose ring does '
        'and a notification is parked for a missing key, then the service is '
        'subscribed to that ring and a filing delivers the notification',
        () async {
      final waiting = _WaitingProvider();
      CryptoConfig over(NskeyKeyRing ring) => CryptoConfig(
          defaultProviderId: waiting.id, providers: [waiting], keyRing: ring);
      final (client, service) =
          await open(preference(crypto: over(InMemoryNskeyKeyRing())));
      final ring = _SignallingRing();
      final received = <String?>[];
      service
          .subscribe(shouldDecrypt: true)
          .listen((n) => received.add(n.value));

      client.setPreferences(preference(crypto: over(ring)));
      expect(ring.hasListener, isFalse,
          reason: 'the premise: nothing has subscribed to the new ring yet');
      await service.handleNotificationReceipt(frame('n1',
          value: 'sealed', sealedAs: AppMetadata(providerId: waiting.id)));
      await pumpEventQueue();

      expect(service.parkedCount, 1);
      expect(received, isEmpty);
      expect(ring.hasListener, isTrue,
          reason: 'with nothing listening for the filing, the notification is '
              'held until it is dropped');

      waiting.filed = true;
      ring.announce();
      await pumpEventQueue();

      expect(received, ['opened:sealed']);
      expect(service.parkedCount, 0);
    });
  });

  group('sending', () {
    test(
        'Given a notification whose key has no sharedBy, when it is notified, '
        "then the command names the client's Atsign as the sender", () async {
      final (_, service) = await open(preference());
      final key = phoneForBob();
      expect(key.sharedBy, isNull, reason: 'the premise');

      await service.notify(NotificationParams.forUpdate(key, value: 'hello'),
          encryptValue: false, checkForFinalDeliveryStatus: false);

      expect(
          sent('notify:'), [endsWith(':@bob:phone.$_namespace@alice:hello\n')]);
    });

    Future<NotificationServiceImpl> openWithNoKeyForBob(
        {required bool allowLegacyCryptoFallback}) async {
      final pq = CryptoConfig.nskey(keyRing: InMemoryNskeyKeyRing());
      final (_, service) = await open(preference(
          posture: PqPosture.pqReady,
          crypto: CryptoConfig(
              defaultProviderId: pq.defaultProviderId,
              providers: [
                ...pq.providers,
                _NamedProvider(legacyCryptoProviderId)
              ],
              keyRing: pq.keyRing))
        ..allowLegacyCryptoFallback = allowLegacyCryptoFallback);
      return service;
    }

    test(
        'Given no namespace key for the recipient and a preference that '
        'refuses the legacy fallback, when send is called with a body to '
        'encrypt, then it throws and nothing is sent', () async {
      final service =
          await openWithNoKeyForBob(allowLegacyCryptoFallback: false);

      await expectLater(
          service.send(
              to: '@bob'.toAtsign(),
              idAndNamespace: 'phone.$_namespace',
              body: 'hello'),
          throwsA(isA<NamespaceKeyUnavailableException>()));

      expect(sent('notify:'), isEmpty);
    });

    test(
        'Given no namespace key for the recipient and a preference that '
        'allows the legacy fallback, when send is called with a body to '
        'encrypt, then the legacy provider encrypts it and it is sent',
        () async {
      final service =
          await openWithNoKeyForBob(allowLegacyCryptoFallback: true);

      await service.send(
          to: '@bob'.toAtsign(),
          idAndNamespace: 'phone.$_namespace',
          body: 'hello');

      expect(sent('notify:'), [
        endsWith(':@bob:phone.$_namespace@alice:'
            'sealed-by-$legacyCryptoProviderId\n')
      ]);
    });

    test(
        'Given an atServer connection that throws on the command, when send '
        'is called, then the caller gets that exception', () async {
      final failure = SecondaryConnectException('unreachable');
      final lookUp = MockAtLookupImpl();
      when(() => lookUp.executeCommand(any(that: startsWith('notify:')),
          auth: any(named: 'auth'))).thenAnswer((_) async => throw failure);
      final (_, service) = await open(preference(), atLookUp: lookUp);

      await expectLater(
          service.send(
              to: '@bob'.toAtsign(),
              idAndNamespace: 'phone.$_namespace',
              body: 'hello',
              shouldEncrypt: false),
          throwsA(same(failure)));
    });

    test(
        'Given an atServer connection that throws when the status is asked '
        'for, when getStatus is called, then the caller gets that exception',
        () async {
      final failure = SecondaryConnectException('unreachable');
      final lookUp = MockAtLookupImpl();
      when(() => lookUp.executeVerb(any(that: isA<NotifyStatusVerbBuilder>())))
          .thenAnswer((_) async => throw failure);
      final (_, service) = await open(preference(), atLookUp: lookUp);

      await expectLater(service.getStatus('n1'), throwsA(same(failure)));
    });

    test(
        'Given a service obtained before its client stopped, when notify is '
        'called after the stop, then it throws StoppedException', () async {
      final (client, service) = await open(preference());
      await client.stop();

      await expectLater(
          service.notify(
              NotificationParams.forUpdate(phoneForBob(), value: 'hello'),
              encryptValue: false,
              checkForFinalDeliveryStatus: false),
          throwsA(isA<StoppedException>()));

      expect(sent('notify:'), isEmpty);
    });

    test(
        'Given an atServer that lists notify.eph and notify.eAtn, when an '
        'ephemeral send and then a notify go out, then both carry the '
        'explicit expiry and info is asked once', () async {
      server.answerVerb = (command) => command.startsWith('info')
          ? 'data:{"version":"3.17.0","features":['
              '{"name":"notify.eAtn","status":"GA","description":"x"},'
              '{"name":"notify.eph","status":"GA","description":"x"}]}'
          : null;
      final (_, service) = await open(preference());

      await service.send(
          to: '@bob'.toAtsign(),
          idAndNamespace: 'phone.$_namespace',
          body: 'hello',
          shouldEncrypt: false,
          ephemeral: true);
      await service.notify(
          NotificationParams.forUpdate(phoneForBob(), value: 'hello'),
          encryptValue: false,
          checkForFinalDeliveryStatus: false);

      final notifies = sent('notify:');
      expect(notifies, hasLength(2));
      expect(notifies, everyElement(contains(':eAtn:')));
      expect(notifies, everyElement(isNot(contains(':ttln:'))));
      expect(notifies.first, contains(':eph:'));
      expect(sent('info'), hasLength(1),
          reason: "the client's answer about its atServer serves both");
    });
  });

  /// Catalogue: features/at_client/last_received_record.feature
  group('the last-received-notification record', () {
    test(
        'Given a client that has stopped, when the replay start is resolved '
        'under resume, then StoppedException reaches the caller', () async {
      final (client, service) = await open(
          preference()..notificationReplay = const NotificationReplay.resume());
      await client.stop();

      await expectLater(
          service.getLastNotificationTime(), throwsA(isA<StoppedException>()));
    });

    /// A service over [storage] that resumes, and the span its creation time
    /// falls in. Returns once that span is in the past, so that the creation
    /// time and the time of asking are different numbers.
    Future<(AtClientImpl, NotificationServiceImpl, Matcher)> resuming(
        AtClientStorage storage) async {
      final before = DateTime.now().millisecondsSinceEpoch;
      final (client, service) = await open(
          preference()..notificationReplay = const NotificationReplay.resume(),
          storage: storage);
      final after = DateTime.now().millisecondsSinceEpoch;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      return (
        client,
        service,
        allOf(greaterThanOrEqualTo(before), lessThanOrEqualTo(after))
      );
    }

    /// A record stored as given, unencrypted.
    AtData plain(String value) => AtData()
      ..data = value
      ..metaData = (AtMetaData()..isEncrypted = false);

    /// The epochMillis the current record holds, as the client reads it.
    Future<Object?> recordedMillis(
        AtClient client, NotificationServiceImpl service) async {
      final record = await client.get(service.lastReceivedNotificationAtKey);
      return (jsonDecode(record.value) as Map)['epochMillis'];
    }

    test(
        'Given a store with no current record and a record under an older '
        'name, when the service resolves where to resume from, then it resumes '
        'from its creation time, writes the creation time as the current '
        'record, and leaves the older record as it was', () async {
      const olderRecords = {
        'lastreceivednotification.$_namespace$_alice':
            '{"epochMillis":1234567890123}',
        '_latestnotificationidv2.$_namespace$_alice':
            '{"epochMillis":1234567890000}',
      };
      final storage =
          InMemoryAtClientStorage(atSign: _alice, closedByClient: true);
      final (client, service, atCreation) = await resuming(storage);
      for (final MapEntry(:key, :value) in olderRecords.entries) {
        await storage.keyStore.put(key, plain(value));
      }
      expect(await storage.keyStore.exists(_watermark), isFalse,
          reason: 'the premise: there is no current record');

      final from = await service.getLastNotificationTime();

      expect(from, atCreation);
      expect(await recordedMillis(client, service), from);
      expect(logs.at('WARNING'),
          isNot(contains(startsWith('Could not read $_watermark'))));
      for (final MapEntry(:key, :value) in olderRecords.entries) {
        expect((await storage.keyStore.get(key))?.data, value, reason: key);
      }
    });

    test(
        'Given a store whose current record is readable, when the replay start '
        'is resolved, then it resumes from the record, does not warn that it '
        'could not be read and leaves the record as it was', () async {
      const stored = '{"epochMillis":1234567890123}';
      final storage =
          InMemoryAtClientStorage(atSign: _alice, closedByClient: true);
      final (_, service, _) = await resuming(storage);
      await storage.keyStore.put(_watermark, plain(stored));

      final from = await service.getLastNotificationTime();

      expect(from, 1234567890123);
      expect(logs.at('WARNING'),
          isNot(contains(startsWith('Could not read $_watermark'))));
      expect((await storage.keyStore.get(_watermark))?.data, stored);
    });

    test(
        'Given a store that holds a record under the older name, when a '
        "collection in the client's namespace lists its items, then the older "
        'record is not among them and the listing does not fail', () async {
      const namespace = 'notes.$_namespace';
      const older = '_latestnotificationidv2.$namespace$_alice';
      final storage =
          InMemoryAtClientStorage(atSign: _alice, closedByClient: true);
      final (client, _) = await open(preference()..namespace = namespace,
          namespace: namespace, storage: storage);
      final collection =
          AtCollection<String>(client, namespace, const Duration(days: 1));
      await storage.keyStore
          .put('mine.$namespace$_alice', plain('{"type":"n/a","obj":"kept"}'));
      await storage.keyStore.put(older, plain('{"epochMillis":1234567890123}'));
      expect(
          (await client.getAtKeys(regex: namespace, showHiddenKeys: true))
              .map((key) => '$key'),
          contains(older),
          reason: 'the premise: the store holds the older record');

      final items = await collection.getItems();

      expect(items.map((item) => item.id), ['mine']);
    });

    /// Resolves the replay start over a store whose current record is
    /// [record], and expects it to be warned about and replaced.
    Future<void> expectReplaced(AtData record,
        {required Future<void> Function(AtClient, NotificationServiceImpl)
            premise}) async {
      final storage =
          InMemoryAtClientStorage(atSign: _alice, closedByClient: true);
      final (client, service, atCreation) = await resuming(storage);
      await storage.keyStore.put(_watermark, record);
      await premise(client, service);
      logs.records.clear();

      final from = await service.getLastNotificationTime();

      expect(logs.at('WARNING'),
          contains(startsWith('Could not read $_watermark')),
          reason: record.data);
      expect(from, atCreation, reason: record.data);
      expect(await recordedMillis(client, service), from, reason: record.data);
      await client.stop();
    }

    /// The premise that the current record reads back as [value].
    Future<void> Function(AtClient, NotificationServiceImpl) readsAs(
            String value) =>
        (client, service) async => expect(
            (await client.get(service.lastReceivedNotificationAtKey)).value,
            value,
            reason: 'the premise: the current record is read');

    test(
        'Given a store whose current record cannot be read, when the service '
        'resolves where to resume from, then it warns, resumes from its '
        'creation time, and the record holds the creation time', () async {
      await expectReplaced(
          AtData()
            ..data = 'sealed'
            ..metaData = (AtMetaData()
              ..isEncrypted = true
              ..appMetadata = AppMetadata(providerId: 'unregistered')),
          premise: (client, service) => expectLater(
              client.get(service.lastReceivedNotificationAtKey),
              throwsA(isA<Exception>()),
              reason: 'the premise: the current record cannot be read'));
    });

    test(
        'Given a store whose current record is not JSON, when the service '
        'resolves where to resume from, then it warns, resumes from its '
        'creation time, and the record holds the creation time', () async {
      await expectReplaced(plain('not json'), premise: readsAs('not json'));
    });

    test(
        'Given a store whose current record is JSON but not a notification '
        'record, when the service resolves where to resume from, then it '
        'warns, resumes from its creation time, and the record holds the '
        'creation time', () async {
      for (final value in [
        '[1]',
        '{}',
        '{"epochMillis":"soon"}',
        '{"epochMillis":1,"key":2}',
      ]) {
        await expectReplaced(plain(value), premise: readsAs(value));
      }
    });

    test(
        'Given a notification with id -1, when it is received, then no '
        'watermark is written', () async {
      final storage =
          InMemoryAtClientStorage(atSign: _alice, closedByClient: true);
      final (_, service) = await open(preference(), storage: storage);

      await service.handleNotificationReceipt(frame('-1'));
      expect(await storage.keyStore.exists(_watermark), isFalse);

      await service.handleNotificationReceipt(frame('n1'));
      expect(await storage.keyStore.exists(_watermark), isTrue,
          reason: 'the control: any other id writes it');
    });
  });

  test(
      'Given a client whose app named no crypto, when a notification is '
      'parked for a missing key and that key is then filed, then the '
      'notification is delivered', () async {
    final (client, service) =
        await open(preference(posture: PqPosture.pqReady));
    final pair = await XWingKeyPair.generate();
    final senders = InMemoryNskeyKeyRing();
    final kid = senders.seedPublicOnly(_alice, _namespace,
        publicKey: pair.publicKeyBytes);
    final random = Random.secure();
    final payload =
        Uint8List.fromList(List.generate(32, (_) => random.nextInt(256)));
    final secret = ContentKey(payload).toBase64();
    final key = AtKey.fromString('@alice:treaty.$_namespace@alice');
    final sealed =
        await NskeyProvider(keyRing: senders, cache: ContentKeyCache())
            .encrypt(CryptoContext(atClient: client), key, secret);
    final delivered = Completer<String?>();
    service
        .subscribe(shouldDecrypt: true)
        .listen((n) => delivered.complete(n.value));

    await service.handleNotificationReceipt(
        frame('n1', value: sealed, sealedAs: key.metadata.appMetadata));
    await pumpEventQueue();
    expect(service.parkedCount, 1);
    expect(delivered.isCompleted, isFalse);

    final filed = await client.pqBootstrap!.filing!.store(
        namespace: _namespace,
        nskeyKid: kid,
        seed: NskeySeed(pair.privateKeyBytes));
    expect(filed, isTrue, reason: 'the premise: the key was filed');

    expect(
        await delivered.future.timeout(const Duration(seconds: 5),
            onTimeout: () =>
                fail('the filing did not deliver the parked notification')),
        secret);
    expect(service.parkedCount, 0);
  });

  group('a stop', () {
    test(
        'Given listeners on a subscribe stream, on droppedEvents and on '
        'parkedEvents, when the client stops, then each stream ends and the '
        "key ring's filing stream has no listener", () async {
      final waiting = _WaitingProvider();
      final ring = _SignallingRing();
      final (client, service) = await open(preference(
          crypto: CryptoConfig(
              defaultProviderId: waiting.id,
              providers: [waiting],
              keyRing: ring)));
      final ended = <String>{};
      service
          .subscribe(regex: _namespace)
          .listen((_) {}, onDone: () => ended.add('subscribe'));
      service.droppedEvents
          .listen((_) {}, onDone: () => ended.add('droppedEvents'));
      service.parkedEvents
          .listen((_) {}, onDone: () => ended.add('parkedEvents'));
      await pumpEventQueue();
      expect(ended, isEmpty);
      expect(ring.hasListener, isTrue, reason: 'the premise');

      await client.stop();
      await pumpEventQueue();

      expect(ended, {'subscribe', 'droppedEvents', 'parkedEvents'});
      expect(ring.hasListener, isFalse);
    });

    test(
        'Given stopAllSubscriptions has been called on the service, when the '
        'client stops, then the monitor is closed', () async {
      final (client, service) = await open(preference());
      addTearDown(service.monitor.close);
      var ended = false;
      service.currentListenerStateStream
          .listen((_) {}, onDone: () => ended = true);

      service.stopAllSubscriptions();
      await pumpEventQueue();
      expect(ended, isFalse,
          reason: 'the control: stopping the subscriptions leaves the monitor '
              'open');

      await client.stop();
      await pumpEventQueue();

      expect(ended, isTrue);
      expect(service.monitor.start, throwsA(isA<StoppedException>()));
    });
  });
}
