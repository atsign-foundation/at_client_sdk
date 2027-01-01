@Timeout(Duration(minutes: 15))
@Tags(['pq'])
library;

import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client_io.dart';
import 'package:at_client/at_client_mixins.dart' show AtClientSecretSharing;
// ignore: implementation_imports
import 'package:at_client/src/service/notification_service_impl.dart'
    show NotificationServiceImpl;
import 'package:at_commons/at_builders.dart' show NotifyVerbBuilder;
import 'package:at_functional_test/src/at_keys_initializer.dart'
    show AtEncryptionKeysLoader;
import 'package:at_functional_test/src/config_util.dart';
import 'package:at_functional_test/src/enrolled_client.dart'
    show ApprovedEnrollment, enrolAndApprove;
import 'package:at_functional_test/src/sync_service.dart';
import 'package:test/test.dart';

import 'test_utils.dart';

/// Every notification a client's monitor hands it, decrypted, from the moment
/// its monitor listens.
class _Inbox {
  final List<AtNotification> seen = [];
  final StreamController<AtNotification> _arrivals =
      StreamController.broadcast();

  /// The first notification whose key contains [part], already seen or yet to
  /// arrive within [timeout].
  Future<AtNotification> first(String part,
          {Duration timeout = const Duration(seconds: 60)}) =>
      nth(part, 1, timeout: timeout);

  /// The [n]th notification whose key contains [part], counting from one,
  /// already seen or yet to arrive within [timeout].
  Future<AtNotification> nth(String part, int n,
      {Duration timeout = const Duration(seconds: 60)}) {
    List<AtNotification> matching() =>
        seen.where((x) => x.key.contains(part)).toList();
    if (matching().length >= n) return Future.value(matching()[n - 1]);
    return _arrivals.stream
        .firstWhere((_) => matching().length >= n)
        .then((_) => matching()[n - 1])
        .timeout(timeout,
            onTimeout: () => throw StateError('no notification number $n of '
                '$part within $timeout; seen: '
                '${seen.map((x) => x.key).toList()}'));
  }

  /// Whether any notification whose key contains [part] has arrived.
  bool holds(String part) => seen.any((n) => n.key.contains(part));

  static Future<_Inbox> of(AtClient client) async {
    final inbox = _Inbox();
    final notifications = client.notificationService as NotificationServiceImpl;
    final subscription =
        notifications.subscribe(shouldDecrypt: true).listen((n) {
      inbox.seen.add(n);
      inbox._arrivals.add(n);
    });
    addTearDown(subscription.cancel);
    await awaitMonitorListening(notifications);
    return inbox;
  }
}

/// A device enrollment that may write only beneath the level of its
/// recipient's key shares at its own level: what its atServer stores and
/// refuses, and what reaches the recipient.
///
/// `@bob🛠` is the scenarios' `@plant` and `@alice🛠` their `@alice`.
///
/// Catalogue: features/at_client/pq_narrow_sender.feature
void main() {
  TestUtils.isolateStorage('pq_narrow_sender_live_test');
  // NOTE: unique per run. An enrollment's `(appName, deviceName)` is one-shot
  // and a namespace key already published makes a second run's mint a no-op.
  final runId = DateTime.now().microsecondsSinceEpoch;
  final dev = 'dev.r$runId.atsc';
  final pump = 'pump.$dev';
  final valve = 'valve.$dev';
  late String plant;
  late String alice;
  late AtClient plantOwner;
  late ApprovedEnrollment pumpEnrollment;
  late AtClient pumpClient;
  late AtClient pump2Client;
  late AtClient valveClient;
  late AtClient seedlessClient;
  late AtClient policyClient;
  late _Inbox policyInbox;
  late _Inbox valveInbox;

  Future<AtClient> ownerOf(String atSign) async {
    final loader = AtEncryptionKeysLoader.getInstance();
    final owner = await Atsign(atSign).open(
        keys: InMemoryAtKeysIo.holding(
            atSign, loader.createAtKeysFromDemoKeys(atSign)),
        preference:
            TestUtils.getPreference(atSign, posture: legacyPlusPqProviders),
        namespace: 'narrow$runId',
        storage: TestUtils.storageFor(atSign),
        lookUps: secureSocketLookUps(),
        secondaryAddressFinder: TestUtils.atDirectory);
    await loader.setEncryptionKeys(owner, atSign);
    await AtClientSecretSharing.forClient(owner).register();
    return owner;
  }

  Future<ApprovedEnrollment> approve(
      AtClient owner, String role, Map<String, String> grants) async {
    final atSign = owner.getCurrentAtSign()!;
    final keysIo = InMemoryAtKeysIo();
    await keysIo.write(atSign, AtKeys());
    return enrolAndApprove(
      approver: owner,
      atSign: atSign,
      namespace: grants.keys.first,
      rootDomain: 'vip.ve.atsign.zone',
      rootPort: TestUtils.rootServerPort,
      namespaces: grants,
      deviceName: '$role-$runId',
      atKeysIo: keysIo,
      storage: TestUtils.storage,
    );
  }

  /// A client of [enrollment] at pqActive, with its start-up run, in the
  /// store [label] names when given and the enrollment's own otherwise.
  Future<AtClient> start(ApprovedEnrollment enrollment,
      {PqPosture posture = PqPosture.pqActive, String? label}) async {
    final preference =
        TestUtils.getPreference(enrollment.atSign, posture: posture);
    final client = label == null
        ? (await enrollment.open(preference)).client
        : await Atsign(enrollment.atSign).open(
            keys: enrollment.keysIo,
            preference: preference,
            storage: TestUtils.storageForPrincipal(
                enrollment.atSign, '${enrollment.deviceName}-$label'),
            lookUps: secureSocketLookUps(),
            secondaryAddressFinder: TestUtils.atDirectory);
    await (client as AtClientImpl).pqBootstrap!.startupComplete;
    return client;
  }

  AtKey toAlice(String id) => AtKey()
    ..key = '$id$runId'
    ..namespace = pump
    ..sharedBy = plant
    ..sharedWith = alice
    ..metadata = Metadata();

  Future<NotificationResult> notifyAlice(AtClient from, AtKey key,
          {String? sealTo, String value = 'pressure 4 bar'}) =>
      from.notificationService.notify(
          NotificationParams.forUpdate(key,
              value: value, sealToNamespace: sealTo),
          checkForFinalDeliveryStatus: false);

  /// The `appMetadata` fields @plant's atServer holds for [name], read by
  /// the atSign's own client, or null when it holds no such record.
  Future<Map<String, dynamic>?> heldOnPlant(String name) async {
    try {
      final response = await plantOwner
          .getRemoteSecondary()!
          .executeCommand('llookup:all:$name\n', auth: true);
      final record = jsonDecode(response!.substring('data:'.length)) as Map;
      final app = Metadata.decodeAppMetadata(
          (record['metaData'] as Map)[AtConstants.appMetadata]);
      return {'providerId': app?.providerId, ...?app?.additional};
    } on KeyNotFoundException {
      return null;
    }
  }

  /// The names of every content-key record @plant's atServer holds at
  /// [level].
  Future<List<String>> filedOnPlantAt(String level) async {
    final regex = RegExp.escape('.__ck.$level$plant');
    final response = await plantOwner
        .getRemoteSecondary()!
        .executeCommand('scan:showHidden:true $regex\n', auth: true);
    return (jsonDecode(response!.substring('data:'.length)) as List)
        .cast<String>()
        .where((name) => name.endsWith('.__ck.$level$plant'))
        .toList();
  }

  Future<void>? deviceInfo;

  /// pump's stored share of `device_info` with alice, put remote-first once,
  /// by whichever test needs it first.
  Future<void> deviceInfoStored() => deviceInfo ??= pumpClient
      .put(toAlice('device_info'), 'serial 7',
          putRequestOptions: PutRequestOptions()..useRemoteAtServer = true)
      .then((_) {});

  /// The stored `device_info` share as @plant's atServer gives it to
  /// [reader], whose local storage may not have synced it yet.
  Future<AtValue> storedDeviceInfo(AtClient reader) =>
      reader.get(toAlice('device_info'),
          getRequestOptions: GetRequestOptions()..useRemoteAtServer = true);

  Future<AtNotification>? report;

  /// pump's first notification of `report` to alice, sealed at dev, as
  /// policy received it; sent once, by whichever test needs it first.
  Future<AtNotification> reportReceived() => report ??= () async {
        final result =
            await notifyAlice(pumpClient, toAlice('report'), sealTo: dev);
        if (result.atClientException != null) throw result.atClientException!;
        return policyInbox.first('report$runId');
      }();

  String ckKidOf(AtNotification received) =>
      received.metadata!.appMetadata!.additional!['ckKid'] as String;

  setUpAll(() async {
    plant = ConfigUtil.getYaml()['atSign']['secondAtSign'];
    alice = ConfigUtil.getYaml()['atSign']['firstAtSign'];
    plantOwner = await ownerOf(plant);
    final aliceOwner = await ownerOf(alice);
    // NOTE: every enrollment is approved before any client opens, so pump's
    // mint finds pump2 on the roster and conveys its private to it.
    pumpEnrollment = await approve(plantOwner, 'pump', {pump: 'rw'});
    final pump2 = await approve(plantOwner, 'pump2', {pump: 'rw'});
    final valveEnrollment = await approve(plantOwner, 'valve', {valve: 'rw'});
    final seedless = await approve(plantOwner, 'seedless', {pump: 'rw'});
    final policy = await approve(aliceOwner, 'policy', {dev: 'rw'});
    policyClient = await start(policy);
    valveClient = await start(valveEnrollment);
    pumpClient = await start(pumpEnrollment);
    pump2Client = await start(pump2);
    seedlessClient = await start(seedless,
        posture: PqPosture.pqActive.copyWith(seedNamespaceKeys: false));
    policyInbox = await _Inbox.of(policyClient);
    valveInbox = await _Inbox.of(valveClient);
  });

  test(
      'The same for a stored share, read by its recipient: policy opens it, '
      'reading the recipient\'s record from the filing level the value names',
      () async {
    await deviceInfoStored();

    final read = await policyClient.get(toAlice('device_info'));

    expect(read.value, 'serial 7');
    final stamped = read.metadata!.appMetadata!.additional!;
    expect(stamped['ckNs'], pump);
    expect(await heldOnPlant('$alice:${stamped['ckKid']}.__ck.$pump$plant'),
        containsPair('ns', dev));
  });

  test(
      'A sender that may not write at the recipient\'s key level shares a '
      'notification: @plant\'s atServer accepts it and stores the recipient\'s '
      'record at pump\'s level, sealed at dev, and policy opens it', () async {
    final received = await reportReceived();

    expect(received.value, 'pressure 4 bar');
    final stamped = received.metadata!.appMetadata!.additional!;
    expect(stamped['ckNs'], pump);
    final ckKid = ckKidOf(received);
    expect(
        await heldOnPlant('$alice:$ckKid.__ck.$pump$plant'),
        allOf(containsPair('ns', dev),
            containsPair('providerId', startsWith('at/nskey'))));
    expect(
        await filedOnPlantAt(pump), contains('$alice:$ckKid.__ck.$pump$plant'),
        reason: 'the control: the scan lists the record just stored');
    expect(await filedOnPlantAt(dev), isEmpty,
        reason: 'nothing is filed at the level of alice\'s key');
  });

  test(
      'The narrow sender keeps its own copy, at its own level: @plant\'s '
      'atServer holds it, a client of pump with empty storage opens the '
      'stored share, and after a restart the same content key is cited with '
      'no new record', () async {
    await deviceInfoStored();
    final ckKid = ckKidOf(await reportReceived());
    expect(
        await heldOnPlant('$ckKid.__ck.$pump$plant'),
        allOf(containsPair('destination', alice), containsPair('ckNs', pump),
            containsPair('ns', pump)));
    final filed = await filedOnPlantAt(pump);
    expect(
        filed,
        containsAll(
            ['$alice:$ckKid.__ck.$pump$plant', '$ckKid.__ck.$pump$plant']),
        reason: 'the control: the scan lists both records of the key');

    await pumpClient.stop();
    pumpClient = await start(pumpEnrollment, label: 'restarted');
    expect((await storedDeviceInfo(pumpClient)).value, 'serial 7');
    final result =
        await notifyAlice(pumpClient, toAlice('report'), sealTo: dev);

    expect(result.atClientException, isNull);
    final resent = await policyInbox.nth('report$runId', 2);
    expect(resent.value, 'pressure 4 bar');
    expect(resent.metadata!.appMetadata!.additional!['ckKid'], ckKid);
    expect(await filedOnPlantAt(pump), unorderedEquals(filed));
  });

  test(
      'Two daemons serving one device read each other\'s shares: the second '
      'opens the first\'s share from the writer\'s copy', () async {
    await deviceInfoStored();

    expect((await storedDeviceInfo(pump2Client)).value, 'serial 7');
  });

  test(
      'The direction towards the narrow party is unchanged: pump opens it, '
      'and valve is not handed it', () async {
    final pumpInbox = await _Inbox.of(pumpClient);
    final key = AtKey()
      ..key = 'success.r1$runId'
      ..namespace = pump
      ..sharedBy = alice
      ..sharedWith = plant
      ..metadata = Metadata();

    final result = await policyClient.notificationService.notify(
        NotificationParams.forUpdate(key,
            value: 'accepted', sealToNamespace: pump),
        checkForFinalDeliveryStatus: false);

    expect(result.atClientException, isNull);
    final received = await pumpInbox.first('success.r1$runId');
    expect(received.value, 'accepted');
    expect(received.metadata!.appMetadata!.additional!['ckNs'], pump);
    await Future<void>.delayed(const Duration(seconds: 5));
    expect(valveInbox.holds('success.r1$runId'), isFalse);
  });

  test(
      'A sibling on the writer\'s Atsign gains nothing: @plant\'s atServer '
      'refuses valve\'s notification under pump\'s name, and its look-ups and '
      'deletes of pump\'s records, and policy is handed nothing', () async {
    final own = AtKey()
      ..key = 'reading$runId'
      ..namespace = valve
      ..sharedBy = plant
      ..sharedWith = alice
      ..metadata = Metadata();
    expect((await notifyAlice(valveClient, own, sealTo: dev)).atClientException,
        isNull,
        reason: 'the control: valve shares under its own name, and holds a '
            'current content key towards alice');

    final refused =
        await notifyAlice(valveClient, toAlice('valve_report'), sealTo: dev);
    expect(refused.atClientException?.message, contains('holds no grant'),
        reason: "valve's own client refuses it before a content key is cut");

    final notAuthorised = isA<AtException>()
        .having((e) => e.message, 'message', contains('not authorized'));
    final remote = valveClient.getRemoteSecondary()!;
    await expectLater(
        remote.executeVerb(NotifyVerbBuilder()
          ..atKey = toAlice('valve_raw')
          ..value = 'from valve'
          ..operation = OperationEnum.update),
        throwsA(notAuthorised),
        reason: "@plant's atServer refuses the notification itself");
    final ckKid = ckKidOf(await reportReceived());
    for (final name in [
      '$alice:$ckKid.__ck.$pump$plant',
      '$ckKid.__ck.$pump$plant'
    ]) {
      await expectLater(remote.executeCommand('llookup:$name\n', auth: true),
          throwsA(notAuthorised),
          reason: 'valve may not read $name');
      await expectLater(remote.executeCommand('delete:$name\n', auth: true),
          throwsA(notAuthorised),
          reason: 'valve may not delete $name');
      expect(await heldOnPlant(name), isNotNull,
          reason: '$name is still held, as the atSign\'s own client reads');
    }
    await policyInbox.first('reading$runId');
    await Future<void>.delayed(const Duration(seconds: 5));
    expect(policyInbox.holds('valve_report$runId'), isFalse);
    expect(policyInbox.holds('valve_raw$runId'), isFalse);
  });

  test(
      'A narrow sender can share before its own key is published: a client '
      'whose start-up seeds nothing has its narrow share refused by its '
      'atServer', () async {
    final control = ckKidOf(await reportReceived());
    final result =
        await notifyAlice(seedlessClient, toAlice('seedless'), sealTo: dev);

    expect(result.atClientException?.message,
        allOf(contains('not authorized'), contains('.__ck.$dev')),
        reason: 'its atServer refuses the record at the level of the '
            "recipient's key");
    expect(await filedOnPlantAt(pump),
        contains('$alice:$control.__ck.$pump$plant'),
        reason: 'the control: the scan lists a record pump stored');
    expect(await filedOnPlantAt(dev), isEmpty);
    await Future<void>.delayed(const Duration(seconds: 5));
    expect(policyInbox.holds('seedless$runId'), isFalse);
  });

  test(
      'Replacing a content key works for a narrow sender, and cleans up where '
      'it was filed: both records of the superseded key go from pump\'s '
      'level, and its successor is filed there', () async {
    final superseded = ckKidOf(await reportReceived());
    final manager = (CryptoConfig.forClient(pumpClient)
            .lookup(symmetricAesGcmCryptoProviderId) as SymmetricAesGcmProvider)
        .ckManager!;

    final successor = await manager.rotateContentKey(
        CryptoContext(atClient: pumpClient), toAlice('report'),
        deleteSuperseded: true, useRemoteAtServer: true);
    await FunctionalTestSyncService.getInstance()
        .syncData(syncSvc: pumpClient.syncService, label: 'narrow-rotation');

    expect(await heldOnPlant('$alice:$superseded.__ck.$pump$plant'), isNull);
    expect(await heldOnPlant('$superseded.__ck.$pump$plant'), isNull);
    expect(await heldOnPlant('$alice:${successor.ckKid}.__ck.$pump$plant'),
        containsPair('ns', dev));
    expect(await filedOnPlantAt(pump),
        contains('$alice:${successor.ckKid}.__ck.$pump$plant'),
        reason: 'the control: the scan lists the successor\'s record');
    expect(await filedOnPlantAt(dev), isEmpty);
  });
}
