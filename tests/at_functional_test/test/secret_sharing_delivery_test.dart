@Tags(['pq'])
library;

import 'dart:async' show Completer;
import 'dart:convert' show base64Decode, jsonDecode;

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

/// A sync service that never syncs, so nothing but a wake-up can tell its
/// client an envelope has arrived.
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

/// The secret-sharing substrate against a live atServer, same-atSign.
///
/// A unit fixture backing local storage and the atServer with a single map
/// cannot tell a local-first write from a remote-first one, and that ordering
/// is what these tests are for: an envelope written local-first while its
/// wake-up notification goes straight out remote leaves the nudge racing the
/// value it points at.
///
/// Every party here but the last test's is built with the wake-up **off**,
/// which isolates what is worth proving on a real wire: that the envelope is on
/// the atServer by the time `sendEnvelope` returns, that the negotiated
/// construction is the one stored, and that a client which has never synced can
/// fetch and decrypt it. The last test turns it on, with a recipient that can
/// learn of the envelope no other way.
void main() {
  TestUtils.isolateStorage('secret_sharing_delivery_test');
  late AtClient atClient;
  late String atSign;
  const namespace = 'wavi';

  setUpAll(() async {
    atSign = ConfigUtil.getYaml()['atSign']['firstAtSign'];
    final manager = await TestUtils.initAtClient(atSign, namespace,
        posture: PqPosture.legacy);
    atClient = manager.atClient;
  });

  /// A further secret-sharing identity over one client: same atSign and same
  /// APKAM signing key, but its own X-Wing keypair and so its own kpid, which
  /// is all that envelope addressing turns on. `forClient` caches one instance
  /// per AtClient, so the plain constructor is the way to get another.
  Future<AtClientSecretSharing> newParty() async {
    final party = AtClientSecretSharing(atClient)
      ..sendWakeUpNotification = false;
    await party.register();
    return party;
  }

  test('the envelope is on the atServer by the time sendEnvelope returns',
      () async {
    final sender = await newParty();
    final recipient = await newParty();

    await sender.sendEnvelope(recipient.myKeyPackage, namespace, {'n': 1});

    // No sync in between, deliberately: a local-first write would still be
    // sitting on this device at this point, and a recipient woken by the
    // notification would read an atServer that does not hold it yet.
    final remote = await atClient.getAtKeys(
        regex: '.*\\.${recipient.kpid}\\.__ssenv\\..*',
        useRemoteAtServer: true);

    expect(remote, hasLength(1),
        reason: 'sendEnvelope writes remote-first precisely so that anything '
            'the wake-up reaches can find the envelope already there');
  });

  test('the negotiated construction is what actually reaches the atServer',
      () async {
    // A fixture backing local and remote with a single map cannot show that
    // the negotiated version is the one on the wire, so read the envelope back
    // off the atServer and look at the byte.
    final sender = await newParty();
    final recipient = await newParty();

    await sender.sendEnvelope(recipient.myKeyPackage, namespace, {'n': 1});

    final remote = await atClient.getAtKeys(
        regex: '.*\\.${recipient.kpid}\\.__ssenv\\..*',
        useRemoteAtServer: true);
    final value = await atClient.get(remote.single,
        getRequestOptions: GetRequestOptions()..useRemoteAtServer = true);
    final payload =
        (SignedEnvelope.fromJson(jsonDecode(value.value as String) as Map)
                .payload as Map)
            .cast<String, dynamic>();

    expect(payload['suite'], SecretSharingAlgos.xWingRfc9180,
        reason: 'both parties are this build, so both advertise the RFC 9180 '
            'suite and the negotiation must settle on it');
    expect(base64Decode(payload['sealed'] as String).first, 0x02,
        reason: 'and the declared suite must agree with the version byte the '
            'recipient will dispatch on — a mismatch opens as an AEAD '
            'failure that names neither side');
  });

  test(
      'a client that has never synced fetches and decrypts it from the '
      'atServer', () async {
    final sender = await newParty();
    final recipient = await newParty();

    final received = <ReceivedEnvelope>[];
    // Listener before trigger: receivedEnvelopes is a broadcast stream and
    // does not replay what it emitted before subscription.
    final sub = recipient.receivedEnvelopes.listen(received.add);
    addTearDown(sub.cancel);

    await sender.sendEnvelope(recipient.myKeyPackage, namespace, {'hi': 'bob'});

    // The lazy-fetch path: no wake-up fired and nothing synced this envelope
    // into local storage, so a local sweep could not see it. This is what a
    // sync-less client does — automatically, once clientRunsSync is false.
    final consumed = await recipient.sweepOnce(fromRemote: true);

    expect(consumed, 1);
    expect(received, hasLength(1));
    expect(received.single.payload, {'hi': 'bob'});
    expect(received.single.fromKpid, sender.kpid,
        reason: 'the envelope carries its sender, verified against the '
            'publishing enrollment signing key before it is decrypted');

    // A consumed envelope is deleted where it was read from, so the same
    // payload cannot be delivered twice.
    final remaining = await atClient.getAtKeys(
        regex: '.*\\.${recipient.kpid}\\.__ssenv\\..*',
        useRemoteAtServer: true);
    expect(remaining, isEmpty);
  });

  test(
      'a recipient that runs no sync and is not granted the sender\'s client '
      'namespace consumes the envelope on its wake-up alone',
      timeout: Timeout(Duration(minutes: 3)), () async {
    final runId = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    // NOTE: unique per run, because the atServer refuses a second enrollment
    // carrying an already-approved (appName, deviceName).
    final delivered = 'wake$runId';

    // The sender's client namespace is `namespace`, which this enrollment is
    // not granted: the atServer withholds a notification whose key names a
    // namespace the enrollment may not read.
    final approved = await enrolAndApprove(
      approver: atClient,
      atSign: atSign,
      namespace: delivered,
      rootDomain: 'vip.ve.atsign.zone',
      rootPort: TestUtils.rootServerPort,
      storage: TestUtils.storage,
      deviceName: 'wake-$runId',
      namespaces: {delivered: 'rw', '__manage': 'rw'},
      keyExchangeMode: EnrollmentKeyExchangeMode.legacy,
    );
    final preference =
        TestUtils.getPreference(atSign, posture: PqPosture.legacy)
              ..namespace = delivered
          ..rootDomain = approved.rootDomain
          ..rootPort = approved.rootPort;
    final client = await Atsign(atSign).open(
        keys: approved.keysIo,
        preference: preference,
        namespace: delivered,
        storage: approved.storage.forPrincipal(atSign, approved.deviceName),
        lookUps: secureSocketLookUps(),
        secondaryAddressFinder: CacheableSecondaryAddressFinder(
            approved.rootDomain, approved.rootPort),
        serviceFactory: _NoSyncServices());
    addTearDown(client.stop);

    final record = (await atClient.enrollmentService!.fetchEnrollmentRequests())
        .where((e) => e.enrollmentId == approved.enrollmentId)
        .firstOrNull;
    final grants = record?.namespace;
    expect(grants?.keys, contains(delivered),
        reason: 'the control: the recipient\'s enrollment record is found and '
            'its grants are read');
    expect(grants!.keys, isNot(contains(namespace)),
        reason: 'the recipient must really lack the sender\'s client '
            'namespace, or the wake-up would reach it however it were named');

    final recipient = AtClientSecretSharing(client)
      ..clientRunsSync = false
      ..sweepInterval = Duration(hours: 1);
    await recipient.register();
    final received = Completer<ReceivedEnvelope>();
    final sub = recipient.receivedEnvelopes.listen((e) {
      if (!received.isCompleted) received.complete(e);
    });
    addTearDown(sub.cancel);
    await recipient.startListening();
    addTearDown(recipient.stopListening);
    await awaitMonitorListening(
        client.notificationService as NotificationServiceImpl);

    final sender = AtClientSecretSharing.forClient(atClient);
    await sender.register();
    await sender.sendEnvelope(recipient.myKeyPackage, delivered, {'wake': 1});

    final envelope = await received.future.timeout(Duration(seconds: 60),
        onTimeout: () => throw StateError(
            'the envelope was stored but this recipient never consumed it: '
            'it runs no sync and its periodic sweep is an hour away, so only '
            'a wake-up that reaches it, in a namespace it is granted, '
            'could have'));
    expect(envelope.payload, {'wake': 1});
    expect(envelope.fromKpid, sender.kpid);

    // NOTE: an envelope is emitted before it is deleted; a sweep waits for one
    // another sweep is still handling.
    expect(await recipient.sweepOnce(fromRemote: true), 0,
        reason: 'the wake-up\'s sweep consumed it, so none is left to consume');
    final remaining = await atClient.getAtKeys(
        regex: '.*\\.${recipient.kpid}\\.__ssenv\\..*',
        useRemoteAtServer: true);
    expect(remaining, isEmpty);
  });
}
