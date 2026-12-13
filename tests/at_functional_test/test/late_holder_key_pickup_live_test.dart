@Tags(['pq'])
library;

import 'dart:async';

import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_io.dart'
    show CacheableSecondaryAddressFinder, secureSocketLookUps;
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/src/service/notification_service_impl.dart'
    show NotificationServiceImpl;
import 'package:at_functional_test/src/config_util.dart';
import 'package:at_functional_test/src/enrolled_client.dart';
import 'package:test/test.dart';

import 'test_utils.dart';

/// A sync service that never syncs, so nothing but a wake-up tells its client
/// that an envelope has arrived.
class _NoSync implements SyncService {
  @override
  void addProgressListener(SyncProgressListener listener) {}

  @override
  Future<bool> isInSync() async => false;

  @override
  bool get isSyncInProgress => false;

  @override
  void removeAllProgressListeners() {}

  @override
  void removeProgressListener(SyncProgressListener listener) {}

  @override
  void sync() {}
}

class _NoSyncServices extends DefaultAtServiceFactory {
  @override
  Future<SyncService> syncService(AtClient atClient) async => _NoSync();
}

/// A running program files the nskey private a holder started after its ask
/// sends, with no new message and no restart.
///
/// The generation is minted into a keyfile no running client opens, and only
/// the holder's keyfile is given its privates, so the holder is the one
/// enrollment that can answer and it is not running when the asker asks. What
/// is asserted is the asker's keyfile, never an envelope's absence.
///
/// Catalogue: features/at_client/late_holder_key_pickup.feature
void main() {
  TestUtils.isolateStorage('late_holder_key_pickup_live_test');
  late AtClient approver;
  late String atSign;

  // NOTE: unique per run. The atServer refuses a repeated (appName,
  // deviceName), and a namespace another run minted would be adopted.
  final runId = DateTime.now().microsecondsSinceEpoch;

  setUpAll(() async {
    atSign = ConfigUtil.getYaml()['atSign']['firstAtSign'];
    final approverIo = InMemoryAtKeysIo();
    await approverIo.write(atSign, AtKeys());
    final manager = await TestUtils.initAtClient(atSign, 'latehold$runId',
        atKeysIo: approverIo, posture: legacyPlusPqProviders);
    approver = manager.atClient;
    await AtClientSecretSharing.forClient(approver).register();
  });

  AtClientPreference preferenceFor(String namespace) =>
      TestUtils.getPreference(atSign, posture: legacyPlusPqProviders)
        ..namespace = namespace;

  Future<ApprovedEnrollment> approve(String device, String namespace) async {
    final keysIo = InMemoryAtKeysIo();
    await keysIo.write(atSign, AtKeys());
    return enrolAndApprove(
      approver: approver,
      atSign: atSign,
      namespace: namespace,
      rootDomain: 'vip.ve.atsign.zone',
      rootPort: TestUtils.rootServerPort,
      storage: TestUtils.storage,
      deviceName: '$device-$runId',
      namespaces: {namespace: 'rw'},
      atKeysIo: keysIo,
    );
  }

  /// Mints [namespace] into a keyfile no client opens, and files its privates
  /// in [holder]'s keyfile only. Returns the advertised kid and its seed.
  Future<({String kid, List<int> seed})> mintForHolderOnly(
      String namespace, ApprovedEnrollment holder) async {
    final mintIo = InMemoryAtKeysIo();
    await mintIo.write(atSign, AtKeys());
    final mintFiling = NskeyPrivateFiling(keysIo: mintIo, atSign: atSign);
    final advertisement =
        await PublishedNskeyKeyRing(approver, privateFiling: mintFiling)
            .mintAndPublish(namespace);
    final minted = await mintFiling.filedFor(namespace);
    final holderFiling =
        NskeyPrivateFiling(keysIo: holder.keysIo, atSign: atSign);
    for (final filed in minted) {
      expect(
          await holderFiling.store(
              namespace: namespace,
              nskeyKid: filed.nskeyKid,
              seed: filed.seed,
              keyAlgo: filed.keyAlgo),
          isTrue,
          reason: 'the holder\'s keyfile must hold what it will be asked for');
    }
    final seed = minted
        .singleWhere((f) => f.nskeyKid == advertisement.nskeyKid)
        .seed
        .bytes;
    return (kid: advertisement.nskeyKid, seed: seed);
  }

  /// Opens [asker] running no sync, leaving clientRunsSync at its default,
  /// and waits until it has asked and is listening.
  Future<AtClient> startAsker(
      ApprovedEnrollment asker, String namespace, String kid) async {
    final client = await Atsign(atSign).open(
        keys: asker.keysIo,
        preference: preferenceFor(namespace)
          ..rootDomain = asker.rootDomain
          ..rootPort = asker.rootPort,
        namespace: namespace,
        storage: asker.storage.forPrincipal(atSign, asker.deviceName),
        lookUps: secureSocketLookUps(),
        secondaryAddressFinder:
            CacheableSecondaryAddressFinder(asker.rootDomain, asker.rootPort),
        serviceFactory: _NoSyncServices());
    addTearDown(client.stop);
    await (client as AtClientImpl).pqBootstrap!.startupComplete;

    expect(
        await NskeyPrivateFiling(keysIo: asker.keysIo, atSign: atSign)
            .read(namespace, kid),
        isNull,
        reason: 'the asker must start without the private');
    final sharing = AtClientSecretSharing.forClient(client);
    expect(sharing.clientRunsSync, isTrue,
        reason: 'the asker leaves clientRunsSync at its default, so its '
            'periodic sweep reads the local store, which no sync fills');
    await awaitMonitorListening(
        client.notificationService as NotificationServiceImpl);
    return client;
  }

  /// Polls [asker]'s keyfile until it holds [kid] of [namespace].
  Future<List<int>> filedIn(
      ApprovedEnrollment asker, String namespace, String kid) async {
    final filing = NskeyPrivateFiling(keysIo: asker.keysIo, atSign: atSign);
    for (var i = 0; i < 240; i++) {
      final filed = (await filing.filedFor(namespace))
          .where((f) => f.nskeyKid == kid)
          .firstOrNull;
      if (filed != null) return filed.seed.bytes;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    throw StateError('the asker\'s keyfile never held $namespace:$kid. The '
        'chain to watch: the holder\'s start-up reads the atServer and finds '
        'the ask, answers with an envelope and a wake-up, and the asker\'s '
        'wake-up subscription reads the atServer and files the private');
  }

  test(
      'a program that runs no sync files the private a holder started after '
      'its ask answers, with no new message',
      timeout: Timeout(Duration(minutes: 4)), () async {
    final levelToRestore = AtSignLogger.root_level;
    addTearDown(() => AtSignLogger.root_level = levelToRestore);
    AtSignLogger.root_level = 'info';
    final namespace = 'lateholda$runId';
    final holder = await approve('late-holder-a', namespace);
    final asker = await approve('late-asker-a', namespace);
    final minted = await mintForHolderOnly(namespace, holder);

    final askerClient = await startAsker(asker, namespace, minted.kid);
    final asked = await askerClient.getAtKeys(
        regex: '.*\\.${holder.kpidOrNull}\\.__ssenv\\..*',
        useRemoteAtServer: true);
    expect(asked, isNotEmpty,
        reason: 'the asker\'s start-up stored an ask addressed to the holder');

    final askerKpid = AtClientSecretSharing.forClient(askerClient).kpid;
    final notifications =
        askerClient.notificationService as NotificationServiceImpl;
    final wakeUps = <String>[];
    final others = <String>[];
    final wakeUpSubscription = notifications
        .subscribe(regex: '__ssenv', shouldDecrypt: false)
        .listen((n) => wakeUps.add(n.key));
    final otherSubscription =
        notifications.subscribe(regex: '.*', shouldDecrypt: false).listen((n) {
      if (!n.key.startsWith('statsNotification')) others.add(n.key);
    });
    addTearDown(wakeUpSubscription.cancel);
    addTearDown(otherSubscription.cancel);

    final holderClient = (await holder.open(preferenceFor(namespace))).client;
    addTearDown(holderClient.stop);

    expect(await filedIn(asker, namespace, minted.kid), minted.seed,
        reason: 'the asker\'s keyfile holds the private the holder held, '
            'byte for byte');
    expect(others, isEmpty,
        reason: 'nothing a subscription to every key can receive reached the '
            'asker between the holder\'s start and the filing; such a '
            'subscription is never given a wake-up or a content-key '
            'conveyance');
    expect(wakeUps.where((k) => k.contains('.$askerKpid.')), isNotEmpty,
        reason: 'and the holder\'s wake-up for its answer did');
  });

  test(
      'a notification parked before the holder started is delivered once '
      'after the private is filed',
      timeout: Timeout(Duration(minutes: 5)), () async {
    final levelToRestore = AtSignLogger.root_level;
    addTearDown(() => AtSignLogger.root_level = levelToRestore);
    AtSignLogger.root_level = 'info';
    final namespace = 'lateholdb$runId';
    final holder = await approve('late-holder-b', namespace);
    final asker = await approve('late-asker-b', namespace);
    final minted = await mintForHolderOnly(namespace, holder);

    final askerClient = await startAsker(asker, namespace, minted.kid);
    final askerFiling =
        NskeyPrivateFiling(keysIo: asker.keysIo, atSign: atSign);

    // NOTE: enrolled after the mint, so its start reads the advertisement
    // and it seals to the generation the asker lacks.
    final sender = await (await approve('late-sender-b', namespace))
        .open(preferenceFor(namespace));
    addTearDown(sender.client.stop);
    await (sender.client as AtClientImpl).pqBootstrap!.startupComplete;

    final notifications =
        askerClient.notificationService as NotificationServiceImpl;
    final key = AtKey()
      ..key = 'parked$runId'
      ..sharedBy = atSign
      ..sharedWith = atSign
      ..namespace = namespace
      ..metadata = (Metadata()..ttr = 60000);
    const value = 'a value sealed to a generation the asker lacks';
    final delivered = <AtNotification>[];
    final filedWhenDelivered = <Future<Object?>>[];
    final laterDelivered = Completer<void>();
    final subscription =
        notifications.subscribe(shouldDecrypt: true).listen((n) {
      if (n.key.contains('later$runId')) {
        if (!laterDelivered.isCompleted) laterDelivered.complete();
        return;
      }
      if (!n.key.contains('parked$runId')) return;
      delivered.add(n);
      filedWhenDelivered.add(askerFiling.read(namespace, minted.kid));
    });
    addTearDown(subscription.cancel);
    final parked = Completer<int>();
    final parkedSubscription = notifications.parkedEvents.listen((total) {
      if (!parked.isCompleted) parked.complete(total);
    });
    addTearDown(parkedSubscription.cancel);

    // NOTE: `cryptoProviderId` is required: without it the send goes out
    // with the legacy provider and the asker opens it with no nskey private.
    await sender.client.notificationService.notify(
        NotificationParams.forUpdate(key,
            value: value, cryptoProviderId: symmetricAesGcmCryptoProviderId),
        waitForFinalDeliveryStatus: false);
    final parkedSoFar = await parked.future.timeout(const Duration(seconds: 60),
        onTimeout: () => throw StateError(
            'nothing was parked within 60s, so the notification was either '
            'delivered without the private or dropped'));
    expect(delivered, isEmpty,
        reason: 'parked, not delivered, while no holder runs');

    final holderClient = (await holder.open(preferenceFor(namespace))).client;
    addTearDown(holderClient.stop);

    expect(await filedIn(asker, namespace, minted.kid), minted.seed);
    for (var i = 0; i < 120 && delivered.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    expect(delivered, isNotEmpty,
        reason: 'the parked notification is released once the private is '
            'filed');

    // Judged once a notification sent after the release is delivered, not at
    // the first delivery.
    final later = AtKey()
      ..key = 'later$runId'
      ..sharedBy = atSign
      ..sharedWith = atSign
      ..namespace = namespace
      ..metadata = (Metadata()..ttr = 60000);
    await sender.client.notificationService.notify(
        NotificationParams.forUpdate(later,
            value: 'sent after the release',
            cryptoProviderId: symmetricAesGcmCryptoProviderId),
        waitForFinalDeliveryStatus: false);
    await laterDelivered.future.timeout(const Duration(seconds: 60),
        onTimeout: () => throw StateError(
            'a notification sent after the release was not delivered within '
            '60s'));

    expect(delivered.map((n) => n.value), [value],
        reason: 'the parked notification is delivered once, decrypted');
    expect(notifications.parkedTotal, parkedSoFar,
        reason: 'and it was parked once');
    expect(await filedWhenDelivered.single, isNotNull,
        reason: 'and only after the private was filed');
  });
}
