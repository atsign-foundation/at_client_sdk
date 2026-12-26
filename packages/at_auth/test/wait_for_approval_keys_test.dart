import 'dart:convert';
import 'dart:io';

import 'package:at_auth/at_auth.dart';
import 'package:at_auth/at_auth_io.dart';
import 'package:at_chops/at_chops.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_demo_data/at_demo_data.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

class _MockAtLookUp extends Mock implements AtLookupImpl {}

class _FakeLookupVerbBuilder extends Fake implements LookupVerbBuilder {}

const _atSign = '@alice🛠';
const _enrollmentId = 'enrollment-1';
const _rootDomain = AtRootDomain('127.0.0.1', 6464);
const _pause = Duration(milliseconds: 10);

/// The atServer and approver of one enrollment, approving at the first poll
/// and sealing the two keys under [symmetricKey].
class _Approval {
  final _MockAtLookUp lookUp = _MockAtLookUp();

  /// The key a pq approver conveys, or else the one the request carried.
  String? symmetricKey;

  _Approval({String? conveyedKey}) : symmetricKey = conveyedKey {
    when(() => lookUp.executeVerb(any()))
        .thenAnswer((_) async => 'data:${encryptionPublicKeyMap[_atSign]}');
    when(() => lookUp.executeCommand(any(that: startsWith('enroll:')),
        auth: any(named: 'auth'))).thenAnswer((invocation) async {
      final command = invocation.positionalArguments.first as String;
      final params = jsonDecode(command.substring(command.indexOf('{')))
          as Map<String, dynamic>;
      final wrapped = params['encryptedAPKAMSymmetricKey'] as String?;
      if (wrapped != null) symmetricKey = _unwrap(wrapped);
      return 'data:{"enrollmentId":"$_enrollmentId","status":"pending"}';
    });
    when(() => lookUp.pkamAuthenticate()).thenAnswer((_) async => true);
    _answerKeyFetch(
        'default_enc_private_key', encryptionPrivateKeyMap[_atSign]!);
    _answerKeyFetch('default_self_enc_key', aesKeyMap[_atSign]!);
  }

  static String _unwrap(String wrapped) => utf8.decode((RsaEncryptionAlgo()
        ..atPrivateKey =
            AtPrivateKey.fromString(encryptionPrivateKeyMap[_atSign]!))
      .decrypt(base64Decode(wrapped)));

  void _answerKeyFetch(String keyName, String value) {
    when(() => lookUp.executeCommand(
        any(that: startsWith('keys:get:keyName:$_enrollmentId.$keyName')),
        auth: any(named: 'auth'))).thenAnswer((_) async {
      final iv = InitialisationVector.random(16);
      final sealed =
          StringAESEncryptor(AESKey(symmetricKey!)).encrypt(value, iv: iv);
      return 'data:${jsonEncode({
            'value': sealed,
            'iv': base64Encode(iv.ivBytes),
          })}';
    });
  }
}

/// A store that takes no write.
class _RefusingWritesKeysIo extends InMemoryAtKeysIo {
  @override
  Future<void> flush(Atsign atsign, AtKeys atKeys) async =>
      throw _WriteRefused();
}

class _WriteRefused implements Exception {}

/// A keyfile path in a directory of the running test's own, with nothing at it.
String _keyfilePath() {
  final dir = Directory.systemTemp.createTempSync('wait_for_approval_keys');
  addTearDown(() => dir.deleteSync(recursive: true));
  return '${dir.path}/alice.atKeys';
}

FileAtKeysIo _keyfileAt(String path) => FileAtKeysIo(filePath: (_) => path);

AtAuthSession _sessionOver(AtKeysIo keys) =>
    AtAuthSession(atSign: _atSign, rootDomain: _rootDomain, atKeysIo: keys);

AtEnrollmentRequest _legacyRequest(AtKeysIo keys) => AtEnrollmentRequest(
      session: _sessionOver(keys),
      appName: 'wavi',
      deviceName: 'pixel',
      otp: 'ABC123',
      namespaces: {'wavi': 'rw'},
      signingAlgo: SigningAlgoType.rsa2048,
      apkamKeyPair: (
        publicKey: pkamPublicKeyMap[_atSign]!,
        privateKey: pkamPrivateKeyMap[_atSign]!,
      ),
    );

Future<void> _wait(AtEnrollment enrollment, AtEnrollmentResponse response,
        _Approval approval) =>
    enrollment.waitForApproval(response,
        atLookup: approval.lookUp, retryInterval: _pause, logProgress: false);

/// Catalogue: features/at_auth/wait_for_approval_keys.feature
void main() {
  setUpAll(() => registerFallbackValue(_FakeLookupVerbBuilder()));

  test(
      "Given an enrollment submitted with AtEnrollment.submit whose session "
      "names a keyfile that does not exist yet, when it is approved and "
      "waitForApproval returns, then the keyfile, read back through a new "
      "FileAtKeysIo, holds the APKAM keypair, the enrollment id, the "
      "encryption keypair, the self encryption key and the symmetric key",
      () async {
    final path = _keyfilePath();
    final approval = _Approval();
    final enrollment = AtEnrollment.create();
    final response = await enrollment.submit(
        _legacyRequest(_keyfileAt(path)), approval.lookUp);
    expect(File(path).existsSync(), isFalse);

    await _wait(enrollment, response, approval);

    final stored = await _keyfileAt(path).read(_atSign);
    final apkam = stored.authenticationKeyPairFor(_enrollmentId);
    expect(apkam?.publicKey, pkamPublicKeyMap[_atSign]);
    expect(apkam?.privateKey, pkamPrivateKeyMap[_atSign]);
    expect(stored.storedEnrollmentId, _enrollmentId);
    final encryption = stored.encryptionKeyPair;
    expect(encryption?.atPublicKey.publicKey, encryptionPublicKeyMap[_atSign]);
    expect(
        encryption?.atPrivateKey.privateKey, encryptionPrivateKeyMap[_atSign]);
    expect(stored.selfEncryptionKey?.key, aesKeyMap[_atSign]);
    expect(stored.enrollmentSymmetricKey?.key, approval.symmetricKey,
        reason: 'the key the approver unwrapped from the request');
  });

  test(
      "Given an enrollment submitted with AtEnrollment.submit whose session "
      "names a keyfile that does not exist yet, when waitForApproval returns, "
      "then response.session names that store, the Atsign, the request's "
      "rootDomain and the enrollment id the atServer assigned", () async {
    final store = _keyfileAt(_keyfilePath());
    final approval = _Approval();
    final enrollment = AtEnrollment.create();
    final response =
        await enrollment.submit(_legacyRequest(store), approval.lookUp);

    await _wait(enrollment, response, approval);

    final session = response.session!;
    expect(session.atKeysIo, same(store));
    expect(session.atSign, _atSign);
    expect(session.rootDomain, _rootDomain);
    expect(session.enrollmentId, _enrollmentId);
  });

  test(
      "Given an AtEnrollmentRequest.pq whose metadataBuilder files a key "
      "package private half and whose resolver offers the conveyed key, when "
      "it is approved and waitForApproval returns, then the resolver was "
      "handed keys holding that private half under the assigned enrollment "
      "id, and the keyfile holds that private half, the conveyed symmetric key "
      "and the two keys decrypted under it", () async {
    const keyPackageId = 'kpid-1';
    const privateHalf = 'c2VlZA==';
    String? privateHalfIn(AtKeys keys) => keys
        .getKey(_enrollmentId, keyPackageId,
            CryptographicMaterialRole.privateDecapsulation)
        ?.bytes
        .toString();

    final path = _keyfilePath();
    final conveyedKey = AESKey.generate(32).key;
    final approval = _Approval(conveyedKey: conveyedKey);
    final handedToResolver = <String?>[];
    Stream<String> resolve(AtKeys keys, AtLookUp atLookUp) async* {
      handedToResolver.add(privateHalfIn(keys));
      yield conveyedKey;
    }

    final enrollment = AtEnrollment.create();
    final response = await enrollment.submit(
        AtEnrollmentRequest.pq(
          session: _sessionOver(_keyfileAt(path)),
          appName: 'wavi',
          deviceName: 'pixel',
          otp: 'ABC123',
          namespaces: {'wavi': 'rw'},
          signingAlgo: SigningAlgoType.mldsa65,
          metadataBuilder: (keysIo) async {
            final handed = await keysIo.read(_atSign);
            handed.addKey(CryptographicMaterial(
              keyId: keyPackageId,
              role: CryptographicMaterialRole.privateDecapsulation,
              algorithm: CryptographicMaterialAlgorithm.xWing,
              bytes: AtBytes.fromString(privateHalf),
              createdAt: DateTime.now().toUtc(),
            ));
            return {'keyPackage': 'signed-envelope'};
          },
          apkamSymmetricKeyResolver: resolve,
        ),
        approval.lookUp);

    await _wait(enrollment, response, approval);

    expect(handedToResolver, [privateHalf]);
    final stored = await _keyfileAt(path).read(_atSign);
    expect(privateHalfIn(stored), privateHalf);
    expect(stored.enrollmentSymmetricKey?.key, conveyedKey);
    expect(stored.encryptionKeyPair?.atPrivateKey.privateKey,
        encryptionPrivateKeyMap[_atSign]);
    expect(stored.selfEncryptionKey?.key, aesKeyMap[_atSign]);
  });

  test(
      "Given an enrollment whose session's store refuses the write, when "
      "waitForApproval runs, then it throws the store's own error", () async {
    final approval = _Approval();
    final enrollment = AtEnrollment.create();
    final response = await enrollment.submit(
        _legacyRequest(_RefusingWritesKeysIo()), approval.lookUp);

    await expectLater(
        _wait(enrollment, response, approval), throwsA(isA<_WriteRefused>()));
  });

  test(
      "Given a response lacking its Atsign, root domain or keys, when "
      "waitForApproval runs, then it refuses it with InvalidResponseException "
      "before anything is sent", () async {
    final keys = AtKeys.legacy(
      apkamPublicKey: pkamPublicKeyMap[_atSign],
      apkamPrivateKey: pkamPrivateKeyMap[_atSign],
      apkamSymmetricKey: apkamSymmetricKeyMap[_atSign],
    );
    AtEnrollmentResponse response(
            {String? atSign, AtRootDomain? rootDomain, AtKeys? atAuthKeys}) =>
        AtEnrollmentResponse(_enrollmentId, EnrollmentStatus.pending,
            atSign: atSign, rootDomain: rootDomain, atAuthKeys: atAuthKeys);
    final lacking = {
      'no Atsign': response(rootDomain: _rootDomain, atAuthKeys: keys),
      'empty Atsign':
          response(atSign: '', rootDomain: _rootDomain, atAuthKeys: keys),
      'no root domain': response(atSign: _atSign, atAuthKeys: keys),
      'no keys': response(atSign: _atSign, rootDomain: _rootDomain),
      'read back by fromJson': AtEnrollmentResponse.fromJson(
          response(atSign: _atSign, rootDomain: _rootDomain, atAuthKeys: keys)
              .toJson()),
    };
    final approval = _Approval(conveyedKey: apkamSymmetricKeyMap[_atSign]);
    final enrollment = AtEnrollment.create();

    for (final MapEntry(key: lack, value: incomplete) in lacking.entries) {
      await expectLater(_wait(enrollment, incomplete, approval),
          throwsA(isA<InvalidResponseException>()),
          reason: lack);
    }

    verifyNever(() => approval.lookUp.pkamAuthenticate());
    verifyNever(
        () => approval.lookUp.executeCommand(any(), auth: any(named: 'auth')));
  });
}
