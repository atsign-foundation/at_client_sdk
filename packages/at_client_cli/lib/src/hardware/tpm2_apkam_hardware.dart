// SPIKE: a TPM 2.0 key store for APKAM keys, driven through tpm2-tools.
//
// A real backend would call the TPM Software Stack directly (tpm2-tss ESAPI
// over FFI); running the tools is what makes this small enough for a spike.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:at_auth/at_auth.dart';
import 'package:at_chops/at_chops.dart' show SigningAlgoType;
import 'package:at_commons/at_commons.dart' show AtSigningException;
import 'package:path/path.dart' as p;

/// Runs one tpm2-tools command with [arguments], in [workingDirectory], and
/// returns once it has exited.
///
/// The default runs the tool on this machine. A test runs it wherever its
/// TPM is.
typedef Tpm2ToolRunner = Future<ProcessResult> Function(
    String tool, List<String> arguments, String workingDirectory);

/// APKAM keys generated in, and never released by, this machine's TPM 2.0.
///
/// A key is a child of the storage primary key in the owner hierarchy, made
/// `fixedTPM`, `fixedParent` and sign-only, with the private half generated
/// inside the TPM. What the keyfile keeps is the TPM's wrapped copy of the
/// key, which only that TPM can load, so nothing is stored in the TPM itself.
///
/// The key has no authorisation value: anything on this machine that can
/// reach the TPM and read the keyfile can sign with it. What it cannot do is
/// take the key elsewhere.
class Tpm2ApkamHardware extends ApkamHardware {
  final Tpm2ToolRunner _run;

  /// Whether to flush the TPM's transient objects after every command.
  ///
  /// Needed where nothing manages the TPM's object memory for its callers,
  /// as with a simulator reached over a socket. Through the kernel's
  /// resource manager (`/dev/tpmrm0`), which is where tpm2-tools goes by
  /// default, it is not.
  final bool flushTransient;

  Tpm2ApkamHardware({Tpm2ToolRunner? run, this.flushTransient = false})
      : _run = run ?? _runLocally;

  @override
  String get custody => 'tpm2';

  static Future<ProcessResult> _runLocally(
          String tool, List<String> arguments, String workingDirectory) =>
      Process.run(tool, arguments, workingDirectory: workingDirectory);

  @override
  Future<HardwareApkamKey> mint(SigningAlgoType algorithm) =>
      _inWorkDirectory((dir) async {
        await _primary(dir);
        await _tool(dir, 'tpm2_create', [
          '-C',
          'primary.ctx',
          '-G',
          _template(algorithm),
          '-a',
          'fixedtpm|fixedparent|sensitivedataorigin|userwithauth|sign',
          '-u',
          'key.pub',
          '-r',
          'key.priv',
          '-Q',
        ]);
        final public = await File(p.join(dir, 'key.pub')).readAsBytes();
        final private = await File(p.join(dir, 'key.priv')).readAsBytes();
        await _load(dir);
        await _tool(dir, 'tpm2_readpublic',
            ['-c', 'key.ctx', '-f', 'der', '-o', 'public.der', '-Q']);
        final der = await File(p.join(dir, 'public.der')).readAsBytes();
        return HardwareApkamKey(
            custody: custody,
            algorithm: algorithm,
            publicKeyBytes: _publicKeyBytes(algorithm, der),
            reference: Uint8List.fromList(utf8.encode(jsonEncode({
              'public': base64Encode(public),
              'private': base64Encode(private),
            }))));
      });

  @override
  Future<ApkamSigner> signerFor(HardwareApkamKey key) async {
    if (key.custody != custody) {
      throw AtSigningException(
          'a "${key.custody}" key is not held by a $custody key store');
    }
    _template(key.algorithm);
    return _Tpm2ApkamSigner(this, key);
  }

  Future<String> _sign(HardwareApkamKey key, Uint8List message) =>
      _inWorkDirectory((dir) async {
        final Map<String, dynamic> blobs;
        try {
          blobs = jsonDecode(utf8.decode(key.reference));
          await File(p.join(dir, 'key.pub'))
              .writeAsBytes(base64Decode(blobs['public']));
          await File(p.join(dir, 'key.priv'))
              .writeAsBytes(base64Decode(blobs['private']));
        } on Exception {
          // NOTE: no detail: a decode failure's text quotes what it read.
          throw AtSigningException(
              'the keyfile\'s $custody key reference cannot be read');
        }
        // The TPM hashes the message itself, so nothing here chooses or
        // computes the digest the key signs.
        await File(p.join(dir, 'message.bin')).writeAsBytes(message);
        await _primary(dir);
        await _load(dir);
        await _tool(dir, 'tpm2_sign', [
          '-c',
          'key.ctx',
          '-g',
          'sha256',
          '-f',
          'plain',
          '-o',
          'signature.bin',
          'message.bin',
        ]);
        final signature =
            await File(p.join(dir, 'signature.bin')).readAsBytes();
        if (key.algorithm == SigningAlgoType.ecc_secp256r1) {
          final parts = eccSignatureFromDer(signature);
          return eccPkamSignature(parts.r, parts.s);
        }
        return base64Encode(signature);
      });

  /// The storage primary key: the same key every time, because the TPM
  /// derives it from its owner seed and this template.
  Future<void> _primary(String dir) => _tool(dir, 'tpm2_createprimary',
      ['-C', 'o', '-G', 'ecc', '-c', 'primary.ctx', '-Q']);

  Future<void> _load(String dir) => _tool(dir, 'tpm2_load', [
        '-C',
        'primary.ctx',
        '-u',
        'key.pub',
        '-r',
        'key.priv',
        '-c',
        'key.ctx',
        '-Q',
      ]);

  Future<void> _tool(String dir, String tool, List<String> arguments) async {
    final ProcessResult result;
    try {
      result = await _run(tool, arguments, dir);
    } on ProcessException catch (e) {
      throw AtSigningException('$tool could not be run (${e.message}): '
          'the $custody key store needs tpm2-tools');
    }
    if (result.exitCode != 0) {
      throw AtSigningException('$tool failed with exit code '
          '${result.exitCode}: ${'${result.stderr}'.trim()}');
    }
    if (flushTransient && tool != 'tpm2_flushcontext') {
      await _tool(dir, 'tpm2_flushcontext', ['-t']);
    }
  }

  /// The tail of the operations queued on this TPM.
  Future<void> _queue = Future.value();

  /// Runs [body] in a directory of its own, after every operation already
  /// queued here: a client authenticates several connections at once, and a
  /// TPM's object memory does not stretch to several keys loaded at once.
  Future<T> _inWorkDirectory<T>(Future<T> Function(String dir) body) {
    final result = _queue.then((_) async {
      final dir = await Directory.systemTemp.createTemp('at_tpm2_');
      try {
        return await body(dir.path);
      } finally {
        await dir.delete(recursive: true);
      }
    });
    _queue = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  static String _template(SigningAlgoType algorithm) => switch (algorithm) {
        SigningAlgoType.rsa2048 => 'rsa2048:rsassa-sha256:null',
        SigningAlgoType.ecc_secp256r1 => 'ecc256:ecdsa-sha256:null',
        _ => throw AtSigningException('a $_custodyName key store holds '
            'rsa2048 or ecc_secp256r1 APKAM keys, not ${algorithm.name}'),
      };

  static const _custodyName = 'tpm2';

  /// The keyfile's bytes for a public key the TPM exported as X.509 [der]:
  /// the DER itself for RSA, and the SEC1 point it ends with for P-256.
  static Uint8List _publicKeyBytes(SigningAlgoType algorithm, Uint8List der) {
    if (algorithm == SigningAlgoType.rsa2048) return der;
    if (der.length != 91 || der[26] != 0x04) {
      throw AtSigningException(
          'the TPM exported a P-256 public key of an unexpected shape');
    }
    return Uint8List.sublistView(der, 26);
  }
}

class _Tpm2ApkamSigner extends ApkamSigner {
  final Tpm2ApkamHardware _hardware;
  final HardwareApkamKey _key;

  _Tpm2ApkamSigner(this._hardware, this._key);

  @override
  SigningAlgoType get algorithm => _key.algorithm;

  @override
  String get publicKey => _key.wirePublicKey;

  @override
  Future<String> sign(Uint8List message) => _hardware._sign(_key, message);
}
