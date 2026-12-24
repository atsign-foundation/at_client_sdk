import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/pq_startup_gates.dart' show PqStartupGates;
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_lookup/at_lookup.dart' show AtLookUp;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/fake_at_server.dart';
import 'test_utils/mocks.dart' show MockSecondaryAddressFinder;
import 'test_utils/ml_dsa_keyfile.dart' show keysHoldingApkam;
import 'test_utils/test_crypto_provider.dart';
import 'test_utils/test_keypairs.dart';

const _alice = '@alice';
const _namespace = 'wavi';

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
  late FakeAtServer server;

  setUp(() {
    server = FakeAtServer(atSign: _alice, runsClientAuthenticator: true);
  });

  tearDown(() async {
    for (final client
        in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
      await client.stop();
    }
  });

  AtClientPreference preference({CryptoConfig? crypto}) =>
      AtClientPreference(pqStartupGates: const PqStartupGates.inert())
        ..rootDomain = '127.0.0.1'
        ..rootPort = 1
        ..namespace = _namespace
        ..monitorAutoStart = false
        ..atClientParticulars.appName = 'edge_test'
        ..crypto = crypto ?? const CryptoConfig.eraDefault();

  /// A client on [server] and the notification service it was built with.
  Future<(AtClientImpl, NotificationServiceImpl)> open(
      AtClientPreference preference,
      {AtLookUpFactory? lookUps,
      SecondaryAddressFinder? finder,
      Future<NotificationService> Function(AtClient)? serviceBuilder}) async {
    final client = await buildAtClient(
        atSign: _alice,
        namespace: _namespace,
        preference: preference,
        storage: InMemoryAtClientStorage(atSign: _alice, closedByClient: true),
        atKeysIo: keysHoldingApkam(_alice, null, pkamKeyPairFor(_alice, null)),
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
      await listening;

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
}
