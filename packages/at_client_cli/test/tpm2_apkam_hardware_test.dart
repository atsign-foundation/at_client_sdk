// SPIKE. Runs against a software TPM in a container:
//
//   docker run -d --name tpmspike -u $(id -u):$(id -g) -v $DIR:$DIR <image>
//   TMPDIR=$DIR AT_TPM2_TEST_CONTAINER=tpmspike dart test test/tpm2_apkam_hardware_test.dart
//
// where <image> has swtpm listening on 2321 and tpm2-tools installed.
// ignore_for_file: deprecated_member_use
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:at_auth/at_auth.dart';
import 'package:at_auth/at_auth_io.dart' show FileAtKeysIo;
import 'package:at_chops/at_chops.dart';
import 'package:at_client_cli/src/hardware/tpm2_apkam_hardware.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:test/test.dart';

final _container = Platform.environment['AT_TPM2_TEST_CONTAINER'];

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

/// What the atServer's `ApkamSignatureVerifier.verify` does for rsa2048 and
/// ecc_secp256r1, call for call.
bool _atServerVerifies(Uint8List message, String base64Signature,
    String publicKey, SigningAlgoType algorithm) {
  final input = AtSigningVerificationInput(
      message, base64Decode(base64Signature), publicKey)
    ..signingAlgoType = algorithm
    ..hashingAlgoType = HashingAlgoType.sha256
    ..signingMode = AtSigningMode.pkam;
  return AtChopsImpl(AtChopsKeys.create(null, null)).verify(input).result;
}

/// Answers `from:` with a challenge and `pkam:` as the atServer would for an
/// enrollment whose record holds [publicKey].
class _FakeAtServer implements AtCommandExecutor {
  final String publicKey;
  final SigningAlgoType algorithm;
  static const challenge = '_6f9619ff-8b86-4d01-b42d-00cf4fc964ff@alice:'
      '7d444840-9dc0-41d1-80b4-00c04fd430c8';
  String? pkamCommand;

  _FakeAtServer(this.publicKey, this.algorithm);

  @override
  Future<String> sendSync(String command,
      {int? maxWaitMilliSeconds, int? transientWaitTimeMillis}) async {
    if (command.startsWith('from:')) return 'data:$challenge';
    pkamCommand = command.trim();
    final match = RegExp(VerbSyntax.pkam).firstMatch(pkamCommand!)!;
    expect(match.namedGroup('signingAlgo'), algorithm.name);
    final verified = _atServerVerifies(
        Uint8List.fromList(utf8.encode(challenge)),
        match.namedGroup('signature')!,
        publicKey,
        algorithm);
    return verified ? 'data:success' : 'error:AT0401-pkam failed';
  }
}

void main() {
  final skip = _container == null
      ? 'set AT_TPM2_TEST_CONTAINER to a container running swtpm'
      : null;

  for (final algorithm in [
    SigningAlgoType.rsa2048,
    SigningAlgoType.ecc_secp256r1
  ]) {
    group('${algorithm.name} in a TPM', skip: skip, () {
      test('A signature verifies as the atServer verifies it', () async {
        final hardware = _hardware();
        final key = await hardware.mint(algorithm);
        final signer = await hardware.signerFor(key);
        final message = Uint8List.fromList(utf8.encode('a challenge'));
        // Several, since an ECDSA signature differs each time and its
        // components vary in length and in whether s is high.
        for (var i = 0; i < 8; i++) {
          final signature = await signer.sign(message);
          expect(
              _atServerVerifies(
                  message, signature, signer.publicKey, algorithm),
              isTrue);
        }
        expect(
            _atServerVerifies(Uint8List.fromList(utf8.encode('another')),
                await signer.sign(message), signer.publicKey, algorithm),
            isFalse);
      });

      test('A keyfile holding only the key reference authenticates',
          () async {
        final hardware = _hardware();
        final key = await hardware.mint(algorithm);
        final dir = await Directory.systemTemp.createTemp('at_tpm2_keys_');
        addTearDown(() => dir.delete(recursive: true));
        final path = '${dir.path}/@alice_key.atKeys';

        final writer = FileAtKeysIo(filePath: (_) => path);
        await writer.write(
            '@alice',
            AtKeys()
              ..fileHardwareApkamMaterial(enrollmentId: 'e1', key: key));

        final stored = await File(path).readAsString();
        expect(stored, contains('custody:tpm2'));

        final server = _FakeAtServer(key.wirePublicKey, algorithm);
        final withHardware =
            FileAtKeysIo(filePath: (_) => path, apkamHardware: hardware);
        expect(
            await authenticatorFor(withHardware, '@alice',
                enrollmentId: 'e1')(server),
            isTrue);
        expect(server.pkamCommand, contains('enrollmentId:e1'));

        // The same keyfile with no key store cannot sign at all.
        await expectLater(
            authenticatorFor(writer, '@alice', enrollmentId: 'e1')(server),
            throwsA(isA<AtKeyNotFoundException>()));
        expect((await writer.read('@alice')).authenticationKeyPairFor('e1'),
            isNull);
      });
    });
  }
}
