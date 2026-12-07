@Tags(['pq'])
library;

import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/src/crypto/nskey/nskey_records.dart'
    show nskeyMintLockKey;
import 'package:at_commons/at_builders.dart' show LLookupVerbBuilder;
import 'package:at_functional_test/src/config_util.dart';
import 'package:at_functional_test/src/enrolled_client.dart';
import 'package:test/test.dart';

import 'test_utils.dart';

/// An enrollment granted read-write on one namespace only releases the mint
/// lock its own mint took, as the atSign's primary client does.
///
/// Catalogue: features/at_client/pq_mint_lock_release.feature
void main() {
  TestUtils.isolateStorage('nskey_scoped_mint_lock_release_live_test');
  final atSign = ConfigUtil.getYaml()['atSign']['firstAtSign'] as String;

  // NOTE: unique per run. An enrollment's `(appName, deviceName)` is one-shot,
  // and a namespace key already published makes a second run's mint adopt it.
  final runId = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
  final granted = 'mintlock$runId';

  late AtClient owner;

  setUpAll(() async {
    final keysIo = InMemoryAtKeysIo();
    await keysIo.write(atSign, AtKeys());
    final manager = await TestUtils.initAtClient(atSign, granted,
        atKeysIo: keysIo, posture: legacyPlusPqProviders);
    owner = manager.atClient;
    await AtClientSecretSharing.forClient(owner).register();
  });

  /// The mint lock on [granted] as the atServer holds it, read by [owner],
  /// whose grants cover every namespace; null when it holds none.
  Future<String?> lock() async {
    try {
      final held = await owner.getRemoteSecondary()!.executeVerb(
          LLookupVerbBuilder()..atKey = nskeyMintLockKey(atSign, granted));
      return held == 'data:null' ? null : held;
    } on KeyNotFoundException {
      return null;
    }
  }

  test(
      'An enrollment granted one namespace releases its mint lock when its '
      'mint finishes',
      timeout: const Timeout(Duration(minutes: 3)), () async {
    final enrolleeKeysIo = InMemoryAtKeysIo();
    await enrolleeKeysIo.write(atSign, AtKeys());
    final scoped = await enrolAndAuthenticate(
      approver: owner,
      atSign: atSign,
      namespace: granted,
      preference: TestUtils.getPreference(atSign,
          posture: legacyPlusPqProviders,
          authenticationKeyAlgorithm: SigningAlgoType.mldsa65,
          dataSigningKeyAlgorithms: const {SigningAlgoType.rsa2048}),
      rootDomain: 'vip.ve.atsign.zone',
      rootPort: TestUtils.rootServerPort,
      deviceName: 'mintlock-$runId',
      namespaces: {granted: 'rw'},
      atKeysIo: enrolleeKeysIo,
      signingAlgo: SigningAlgoType.mldsa65,
      storage: TestUtils.storage,
    );
    await (scoped.client as AtClientImpl).pqBootstrap!.startupComplete;
    expect(scoped.client.enrollmentId, scoped.enrollmentId,
        reason: 'the premise: the client runs as the enrollment approved '
            'for one namespace, not a replacement a retrofit made');
    final record = (await owner.enrollmentService!.fetchEnrollmentRequests())
        .where((e) => e.enrollmentId == scoped.enrollmentId)
        .single;
    expect(record.namespace, {granted: 'rw'},
        reason: 'the premise: the atServer holds the enrollment as granted '
            'read-write on that namespace only');

    // NOTE: a lease longer than the 60 seconds a holder needs left to delete
    // its lock, so this ring releases where `liveMintLockTtl` would not.
    final ring = PublishedNskeyKeyRing(scoped.client,
        lockTtl: const Duration(minutes: 2),
        lockBudgetPerMember: Duration.zero);
    String? lockDuringMint;
    ring.privateFiling!.holdBeforeStore =
        () async => lockDuringMint ??= await lock();

    final first = await ring.mintAndPublish(granted);

    expect(lockDuringMint, startsWith('data:'),
        reason: 'the control: the lookup below sees a held lock, since it saw '
            'this mint\'s while the mint held it');
    expect(await lock(), isNull,
        reason: 'An enrollment granted one namespace releases its mint lock '
            'when its mint finishes: the lock record is gone from the '
            'atServer when the mint returns');

    final second = (await ring.rotate(granted)).rotated;

    expect(second.nskeyKid, isNot(first.nskeyKid),
        reason: 'An enrollment granted one namespace releases its mint lock '
            "when its mint finishes: a rotation of that namespace's key by "
            'the same enrollment follows at once');
    expect(await lock(), isNull, reason: 'and it released the lock too');
  });
}
