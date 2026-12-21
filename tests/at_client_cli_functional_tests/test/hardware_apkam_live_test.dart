// SPIKE. Moves a live enrollment's APKAM key into a (software) TPM and
// authenticates with it against an ephemeral environment's atServer.
//
// Needs an ephemeral environment (at_server's
// tools/build_ephemeral_environment) with its atDirectory on 2500, and the
// swtpm container that
// packages/at_client_cli/test/tpm2_apkam_hardware_test.dart describes:
//
//   TMPDIR=$DIR AT_TPM2_TEST_CONTAINER=tpmspike AT_EE_CONTAINER=ee \
//     dart test test/hardware_apkam_live_test.dart
@TestOn('vm')
library;

import 'dart:io';

import 'package:at_auth/at_auth_io.dart';
import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client_io.dart';
import 'package:at_client/at_client_mixins.dart' show moveApkamKeyToHardware;
import 'package:at_client_cli/at_client_cli.dart' show Tpm2ApkamHardware;
import 'package:at_client_cli/src/commands/auth_cli.dart' as auth_cli;
import 'package:at_utils/at_utils.dart';
import 'package:test/test.dart';

import 'utils/lifecycle.dart';
import 'utils/test_keys_dir.dart';

final _container = Platform.environment['AT_TPM2_TEST_CONTAINER'];
final _ee = Platform.environment['AT_EE_CONTAINER'];
final _eeRootPort =
    int.parse(Platform.environment['AT_EE_ROOT_PORT'] ?? '2500');

/// The CRAM secret the ephemeral environment generated for [atSign].
String _cramSecret(String atSign) {
  final keys =
      Process.runSync('docker', ['exec', _ee!, 'cat', '/tmp/CRAM_Keys']);
  for (final line in '${keys.stdout}'.split('\n')) {
    final fields = line.trim().split(RegExp(r'\s+'));
    if (fields.length == 2 && '@${fields[0]}' == atSign) return fields[1];
  }
  throw StateError('the ephemeral environment has no $atSign');
}

Tpm2ApkamHardware _hardware() => Tpm2ApkamHardware(
    flushTransient: true,
    run: (tool, arguments, dir) => Process.run('docker', [
          'exec',
          '-w',
          dir,
          '-e',
          'TPM2TOOLS_TCTI=swtpm:host=127.0.0.1,port=2321',
          _container!,
          tool,
          ...arguments,
        ]));

void main() {
  AtSignLogger.root_level = 'WARNING';
  final skip = _container == null || _ee == null
      ? 'set AT_TPM2_TEST_CONTAINER to a container running swtpm and '
          'AT_EE_CONTAINER to an ephemeral environment'
      : null;

  for (final (atSign, algorithm) in [
    (AtUtils.fixAtSign('@alpha'), SigningAlgoType.rsa2048),
    (AtUtils.fixAtSign('@bravo'), SigningAlgoType.ecc_secp256r1),
  ]) {
    test(
        'An enrollment moved onto a ${algorithm.name} key in a TPM '
        'authenticates with it, and not without it',
        skip: skip, () async {
      final keysFilePath = testKeysFile(atSign, suffix: 'tpm');
      auth_cli.EnrollerSettings settings(String store) =>
          auth_cli.EnrollerSettings(
              AtClientPreference(posture: PqPosture.legacy)
                ..rootDomain = 'vip.ve.atsign.zone'
                ..rootPort = _eeRootPort
                ..namespace = 'wavi'
                ..cramSecret = _cramSecret(atSign),
              atKeysFilePath: keysFilePath,
              storagePath: 'test/storage/hive/$atSign-$store');

      // An ordinary software activation first.
      await activateThroughCli(atSign, settings('activate'));
      final plain = FileAtKeysIo(filePath: (_) => keysFilePath);
      final before = await plain.read(atSign);
      final enrollmentId = before.enrollmentToAuthenticateAs();
      expect(before.authenticationKeyPairFor(enrollmentId), isNotNull);

      Future<void> stopLive() async {
        for (final live in AtClientImpl.liveClientsFor(atSign)) {
          await live.stop();
        }
      }

      final withTpm = FileAtKeysIo(
          filePath: (_) => keysFilePath, apkamHardware: _hardware());
      Future<AtClient> open(FileAtKeysIo keys, String store) {
        final s = settings(store);
        return Atsign(atSign).open(
            keys: keys,
            preference: s.preference,
            storage: s.storageFor(atSign),
            lookUps: s.lookUps,
            secondaryAddressFinder: s.secondaryAddressFinder);
      }

      // Move its key into the TPM, over a connection the old key opened.
      await stopLive();
      final client = await open(withTpm, 'move');
      expect(client.connection.current.isOnline, isTrue);
      final moved = await moveApkamKeyToHardware(
          atSign: atSign,
          keys: withTpm,
          atLookUp: client.getRemoteSecondary()!.atLookUp,
          algorithm: algorithm);
      expect(moved, enrollmentId);
      await client.stop();

      final after = await plain.read(atSign);
      final held = after.hardwareAuthenticationKeyFor(enrollmentId)!;
      expect(held.custody, 'tpm2');
      expect(held.algorithm, algorithm);
      expect(after.authenticationKeyPairFor(enrollmentId), isNull);

      // The TPM now authenticates it.
      final reopened = await open(withTpm, 'after');
      expect(reopened.connection.current.isOnline, isTrue,
          reason: '${reopened.connection.current}');
      expect(AtClientImpl.signingAlgoOf(reopened), algorithm);
      await reopened.stop();

      // The keyfile alone does not.
      final without = await open(plain, 'without');
      expect(without.connection.current.isOnline, isFalse,
          reason: '${without.connection.current}');
      await without.stop();
      await stopLive();
    }, timeout: Timeout(Duration(minutes: 3)));
  }
}
