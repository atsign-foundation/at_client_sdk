// ignore_for_file: deprecated_member_use
@Tags(['pq'])
library;

import 'package:at_client/at_client_io.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_functional_test/src/config_util.dart';
import 'package:at_functional_test/src/enrolled_client.dart';
import 'package:test/test.dart';

import '../../../packages/at_client/test/test_utils/no_op_services.dart';
import 'test_utils.dart';

/// The scenarios of `features/at_client/own_namespace_key_followed.feature`
/// that need a real atServer: two enrollments of one Atsign, of which one
/// replaces the namespace key and the other does not sync.
void main() {
  TestUtils.isolateStorage('own_namespace_key_followed_live_test');
  final runId = DateTime.now().microsecondsSinceEpoch;
  final namespace = 'followed$runId';
  late String atSign;
  late AtClient approver, rotator;
  late ApprovedEnrollment writerEnrollment;

  Future<AtClient> open(ApprovedEnrollment enrollment,
      {required bool syncs}) async {
    final client = await Atsign(atSign).open(
        keys: enrollment.keysIo,
        preference: TestUtils.getPreference(atSign, posture: PqPosture.pqActive),
        lookUps: secureSocketLookUps(),
        secondaryAddressFinder: TestUtils.atDirectory,
        namespace: namespace,
        serviceFactory: syncs ? null : ServiceFactoryWithNoOpSyncService(),
        storage:
            TestUtils.storageForPrincipal(atSign, enrollment.deviceName));
    await (client as AtClientImpl).pqBootstrap!.startupComplete;
    return client;
  }

  setUpAll(() async {
    atSign = ConfigUtil.getYaml()['atSign']['rotationAtSign'];
    final keysIo = InMemoryAtKeysIo();
    await keysIo.write(atSign, AtKeys());
    approver = (await TestUtils.initAtClient(atSign, namespace,
            atKeysIo: keysIo, posture: PqPosture.pqActive))
        .atClient;
    await AtClientSecretSharing.forClient(approver).register();
    Future<ApprovedEnrollment> enrol(String device) => enrolAndApprove(
        approver: approver,
        atSign: atSign,
        namespace: namespace,
        rootDomain: 'vip.ve.atsign.zone',
        rootPort: TestUtils.rootServerPort,
        deviceName: '$device-$runId',
        storage: TestUtils.storage);
    writerEnrollment = await enrol('writer');
    rotator = await open(await enrol('rotator'), syncs: true);
  });

  tearDownAll(() => rotator.stop());

  PublishedNskeyKeyRing ringOf(AtClient client) =>
      CryptoConfig.forClient(client).keyRing! as PublishedNskeyKeyRing;

  /// The id of the key a write by [client] to the namespace is sealed to.
  Future<String?> writesUnder(AtClient client) async =>
      (await ringOf(client).currentPublic(atSign, namespace))?.nskeyKid;

  /// Replaces the namespace key, and returns the new one's id.
  Future<String> replaceKey() async => (await NskeyRotation(
              atClient: rotator,
              ring: ringOf(rotator),
              privateFiling: ringOf(rotator).privateFiling!,
              sharing: AtClientSecretSharing.forClient(rotator))
          .rotateNamespaceKey(namespace))
      .advertisement
      .nskeyKid;

  Future<void> movesWithinAMinute(AtClient client, String kid) async {
    final clock = Stopwatch()..start();
    while (await writesUnder(client) != kid) {
      if (clock.elapsed > const Duration(minutes: 1)) {
        fail('still writes under ${await writesUnder(client)} after a minute, '
            'not $kid');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  /// What the client uses from local storage's copy alone.
  Future<String?> writesUnderItsSavedCopy(AtClient client) async {
    ringOf(client).forgetRemote(atSign, namespace);
    return writesUnder(client);
  }

  test('A client that does not sync moves to a new key', () async {
    final writer = await open(writerEnrollment, syncs: false);
    addTearDown(writer.stop);
    final k1 = await writesUnder(writer);
    expect(k1, isNotNull);

    for (var round = 0; round < 3; round++) {
      final k2 = await replaceKey();
      expect(k2, isNot(k1), reason: 'the premise');
      await movesWithinAMinute(writer, k2);
      expect(await writesUnderItsSavedCopy(writer), k2,
          reason: 'it does not go back');
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('A client that does not sync stays on the current key after a restart',
      () async {
    final before = await open(writerEnrollment, syncs: false);
    final k1 = await writesUnder(before);
    await before.stop();

    final k2 = await replaceKey();
    expect(k2, isNot(k1), reason: 'the premise');

    final writer = await open(writerEnrollment, syncs: false);
    addTearDown(writer.stop);
    await movesWithinAMinute(writer, k2);
    expect(await writesUnderItsSavedCopy(writer), k2);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
