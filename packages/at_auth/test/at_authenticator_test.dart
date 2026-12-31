// The atServer's check of a `pkam:` signature is modelled with the AtChops
// call it makes, so its types are named here on purpose.
// ignore_for_file: deprecated_member_use

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:at_auth/at_auth.dart';
import 'package:at_chops/at_chops.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_demo_data/at_demo_data.dart' as demo;
import 'package:at_lookup/at_lookup.dart';
import 'package:test/test.dart';
import 'test_utils/holds_none_of.dart';
import 'test_utils/pkam_pin.dart';

/// Records what the authenticator sent, and with which budgets, and hands back
/// scripted atServer replies.
class RecordingExecutor implements AtCommandExecutor {
  final List<String> sent = [];
  final List<int?> maxWaits = [];
  final List<int?> transientWaits = [];
  final List<String> replies;

  RecordingExecutor(this.replies);

  @override
  Future<String> sendSync(String command,
      {int? maxWaitMilliSeconds, int? transientWaitTimeMillis}) async {
    sent.add(command);
    maxWaits.add(maxWaitMilliSeconds);
    transientWaits.add(transientWaitTimeMillis);
    return replies.removeAt(0);
  }
}

void main() {
  // The PKAM pin's atSign and challenge, so the signature asserted below is
  // the one frozen in test_utils/pkam_pin.dart.
  const atSign = pkamPinAtSign;
  const challenge = pkamPinChallenge;
  const cramSecret = 'cramsecret123';

  /// Captured with `shasum -a 512` over `cramsecret123` + the challenge, so
  /// the expectation does not come from the same code it is checking.
  const expectedCramDigest =
      'a6c61879f2bd17254e233a74578c9be0304e556d0517e5c0fdb1d6444047a041'
      '99fdba06b01c3765cfc2ca6a1d57124f5da58f05fea1f777a705814e2d54e766';

  /// Demo material, so the PKAM leg performs a real RSA signature rather than
  /// stopping short of the thing it exists to do.
  AtKeys signingKeys() => AtKeys()
    ..apkamPublicKey = AtBytes.fromString(demo.pkamPublicKeyMap[atSign]!)
    ..apkamPrivateKey = AtBytes.fromString(demo.pkamPrivateKeyMap[atSign]!)
    ..defaultEncryptionPublicKey =
        AtBytes.fromString(demo.encryptionPublicKeyMap[atSign]!)
    ..defaultEncryptionPrivateKey =
        AtBytes.fromString(demo.encryptionPrivateKeyMap[atSign]!)
    ..defaultSelfEncryptionKey = AtBytes.fromString(demo.aesKeyMap[atSign]!);

  group('which credential applies', () {
    test('no keys yet means CRAM, and the digest is over secret+challenge',
        () async {
      final io = InMemoryAtKeysIo();
      final executor = RecordingExecutor(['data:$challenge', 'data:success']);

      final ok =
          await authenticatorFor(io, atSign, cramSecret: cramSecret)(executor);

      expect(ok, isTrue);
      expect(executor.sent.first, startsWith('from:$atSign'));
      expect(executor.sent.last, 'cram:$expectedCramDigest\n');
    });

    test('CRAM keeps at_lookup\'s tighter budgets', () async {
      final io = InMemoryAtKeysIo();
      final executor = RecordingExecutor(['data:$challenge', 'data:success']);

      await authenticatorFor(io, atSign, cramSecret: cramSecret)(executor);

      expect(executor.maxWaits, [10000, 10000],
          reason: 'a secret is accepted promptly or not at all, and this leg '
              'runs during onboarding where a slow failure is the worse one');
      expect(executor.transientWaits, [4000, 4000]);
    });

    test('keys present means PKAM, signed and sent', () async {
      final io = InMemoryAtKeysIo();
      await io.write(atSign, signingKeys());
      final executor = RecordingExecutor(['data:$challenge', 'data:success']);

      final ok = await authenticatorFor(io, atSign)(executor);

      expect(ok, isTrue);
      expect(executor.sent.first, startsWith('from:$atSign'));
      expect(executor.sent.last, startsWith('pkam:'));
      expect(executor.sent.last, contains('signingAlgo:rsa2048'),
          reason: 'a null algorithm resolves to the flat fields\' RSA keypair, '
              'which is what at_lookup signed with by default');
      expect(executor.sent.last, contains(':sha256:$expectedPkamSignature'),
          reason: 'the signature the atServer verifies, not merely that one '
              'was sent');
      expect(executor.maxWaits, [null, null],
          reason: 'PKAM takes the process-wide defaults, unlike CRAM');
    });

    test('ONE closure answers CRAM then PKAM as the keystore changes',
        () async {
      // The reason the closure re-reads the keystore instead of closing over
      // it. An instance that CRAM-onboards and then PKAM-authenticates is one
      // instance and two answers, and nothing tells it the phase changed.
      final io = InMemoryAtKeysIo();
      final authenticate = authenticatorFor(io, atSign, cramSecret: cramSecret);

      final first = RecordingExecutor(['data:$challenge', 'data:success']);
      expect(await authenticate(first), isTrue);
      expect(first.sent.last, startsWith('cram:'));

      // onboarding completes and the keys land
      await io.write(atSign, signingKeys());

      final second = RecordingExecutor(['data:$challenge', 'data:success']);
      expect(await authenticate(second), isTrue);
      expect(second.sent.last, startsWith('pkam:'),
          reason: 'the same closure must now choose PKAM, having re-read the '
              'keystore rather than remembered its first answer');
    });
  });

  group('the keyfile\'s keypair', () {
    test('a keyfile holding no authentication keypair cannot sign', () async {
      final io = InMemoryAtKeysIo();
      await io.write(
          atSign,
          AtKeys()
            ..defaultEncryptionPublicKey =
                AtBytes.fromString(demo.encryptionPublicKeyMap[atSign]!));
      final executor = RecordingExecutor(['data:$challenge', 'data:success']);

      await expectLater(() => authenticatorFor(io, atSign)(executor),
          throwsA(isA<AtKeyNotFoundException>()));
      expect(executor.sent, isEmpty,
          reason: 'with nothing to sign, no from: goes out to ask for a '
              'challenge');
    });

    test(
        'is refused when the keyfile names an algorithm this build cannot '
        'sign with', () async {
      // The keyfile holds THIS enrollment's key, under an algorithm from a
      // newer client, beside the flat fields of another enrollment.
      final io = InMemoryAtKeysIo();
      await io.write(
          atSign,
          AtKeys()
            ..apkamPublicKey =
                AtBytes.fromString(demo.pkamPublicKeyMap[atSign]!)
            ..apkamPrivateKey =
                AtBytes.fromString(demo.pkamPrivateKeyMap[atSign]!)
            ..fileApkamMaterial(
                enrollmentId: 'future-algorithm',
                algorithm:
                    CryptographicMaterialAlgorithm.of('sphincs-plus-256s'),
                publicKey: 'dHlwZWQtcHVibGlj',
                privateKey: 'dHlwZWQtcHJpdmF0ZQ=='));

      final refused = RecordingExecutor(['data:$challenge', 'data:success']);
      await expectLater(
          () => authenticatorFor(io, atSign, enrollmentId: 'future-algorithm')(
              refused),
          throwsA(isA<AtKeyNotFoundException>()));
      expect(refused.sent, isEmpty,
          reason: 'the refusal lands before anything is sent, not after the '
              'flat fields have signed for somebody else');

      // The control: the same keyfile, for an enrollment it holds no typed
      // material for, signs with the flat fields under rsa2048.
      final accepted = RecordingExecutor(['data:$challenge', 'data:success']);
      expect(
          await authenticatorFor(io, atSign, enrollmentId: 'never-held-here')(
              accepted),
          isTrue);
      expect(accepted.sent.last, contains('signingAlgo:rsa2048'));
    });
  });

  group('the legacy credential', () {
    // A caller holding nothing but a PKAM private key on a preference - which
    // is what at_lookup's ladder supported, and why deleting the ladder would
    // otherwise require every such caller to gain a keystore.
    test('authenticates with no keystore at all', () async {
      final executor = RecordingExecutor(['data:$challenge', 'data:success']);

      final ok = await authenticatorForPrivateKey(
          atSign, demo.pkamPrivateKeyMap[atSign]!)(executor);

      expect(ok, isTrue);
      expect(executor.sent.first, startsWith('from:$atSign'));
      expect(executor.sent.last, startsWith('pkam:'));
      expect(executor.sent.last, contains('signingAlgo:rsa2048'),
          reason: 'a keyless caller names no enrollment, so it has no record '
              'to read an algorithm from, and rsa2048 is what at_lookup '
              'signed with');
      expect(executor.sent.last, contains(':sha256:$expectedPkamSignature'),
          reason: 'the same key signs the same challenge to the same bytes '
              'whether it arrived in a keyfile or on its own');
    });

    test('still refuses a challenge naming another atSign', () async {
      final executor = RecordingExecutor([
        'data:_9e8169dc-5618-44ec-ab43-1a5b2144c581@bob\u{1F6E0}'
            ':c3d345fc-5691-4f90-bc34-17cba31f060f'
      ]);

      await expectLater(
          () => authenticatorForPrivateKey(
              atSign, demo.pkamPrivateKeyMap[atSign]!)(executor),
          throwsA(predicate((dynamic e) =>
              e is UnAuthenticatedException &&
              e.message.contains('Refusing to sign a malformed from:'))));
      expect(executor.sent, hasLength(1),
          reason: 'it must refuse before sending any signature');
    });
  });

  group('refusals', () {
    test('a challenge that does not name this atSign is refused', () async {
      final io = InMemoryAtKeysIo();
      await io.write(atSign, signingKeys());
      final executor = RecordingExecutor([
        'data:_9e8169dc-5618-44ec-ab43-1a5b2144c581@bob🛠'
            ':c3d345fc-5691-4f90-bc34-17cba31f060f'
      ]);

      await expectLater(
          () => authenticatorFor(io, atSign)(executor),
          throwsA(predicate((dynamic e) =>
              e is UnAuthenticatedException &&
              e.message.contains('Refusing to sign a malformed from:'))));
      expect(executor.sent, hasLength(1),
          reason: 'it must refuse before sending any signature');
    });

    test('no keys and no CRAM secret leaves nothing to authenticate with',
        () async {
      final io = InMemoryAtKeysIo();
      final executor = RecordingExecutor([]);

      await expectLater(
          () => authenticatorFor(io, atSign)(executor),
          throwsA(predicate((dynamic e) =>
              e is UnAuthenticatedException &&
              e.message.contains('no CRAM secret'))));
      expect(executor.sent, isEmpty);
    });

    test('a PKAM refusal from the atServer is raised, not returned', () async {
      final io = InMemoryAtKeysIo();
      await io.write(atSign, signingKeys());
      final executor = RecordingExecutor(
          ['data:$challenge', 'error:AT0401-Exception: auth failed']);

      await expectLater(() => authenticatorFor(io, atSign)(executor),
          throwsA(isA<UnAuthenticatedException>()));
    });
  });

  group('Given an atServer that answers from: with an error: reply', () {
    final replies = {
      'dash': 'error:AT0011-Internal server exception',
      'colon': 'error:AT0011:Internal server exception',
      'JSON': 'error:{"errorCode":"AT0011",'
          '"errorDescription":"Internal server exception"}',
    };
    replies.forEach((form, reply) {
      test(
          'when the keys authenticate, then the $form reply is raised as '
          'the atServer wrote it, and nothing is signed', () async {
        final io = InMemoryAtKeysIo();
        await io.write(atSign, signingKeys());
        final executor = RecordingExecutor([reply]);

        await expectLater(
            () => authenticatorFor(io, atSign)(executor),
            throwsA(isA<UnAuthenticatedException>().having((e) => e.message,
                'message', 'Failed connecting to $atSign. $reply')));
        expect(executor.sent, hasLength(1),
            reason: 'it must refuse before sending any signature');
      });

      test(
          'when the legacy credential authenticates, then the $form reply '
          'is raised as the atServer wrote it, and nothing is signed',
          () async {
        final executor = RecordingExecutor([reply]);

        await expectLater(
            () => authenticatorForPrivateKey(
                atSign, demo.pkamPrivateKeyMap[atSign]!)(executor),
            throwsA(isA<UnAuthenticatedException>().having((e) => e.message,
                'message', 'Failed connecting to $atSign. $reply')));
        expect(executor.sent, hasLength(1),
            reason: 'it must refuse before sending any signature');
      });
    });
  });

  group('Given an atServer that answers from: with nothing', () {
    test(
        'when the keys authenticate, then it reports failure, and nothing '
        'is signed', () async {
      final io = InMemoryAtKeysIo();
      await io.write(atSign, signingKeys());
      final executor = RecordingExecutor(['']);

      expect(await authenticatorFor(io, atSign)(executor), isFalse);
      expect(executor.sent, hasLength(1),
          reason: 'it must not answer an empty from: with a signature');
    });

    test(
        'when the legacy credential authenticates, then it reports '
        'failure, and nothing is signed', () async {
      final executor = RecordingExecutor(['']);

      expect(
          await authenticatorForPrivateKey(
              atSign, demo.pkamPrivateKeyMap[atSign]!)(executor),
          isFalse);
      expect(executor.sent, hasLength(1),
          reason: 'it must not answer an empty from: with a signature');
    });
  });

  /// Catalogue: features/at_client/pkam_no_challenge.feature
  test(
      'An error: answer to an activation\'s from: is raised as the '
      'atServer wrote it', () async {
    const reply = 'error:AT0011-Internal server exception';
    final executor = RecordingExecutor([reply]);

    await expectLater(
        () => authenticatorForCramSecret(atSign, cramSecret)(executor),
        throwsA(isA<AtAuthErrorReplyException>()
            .having((e) => e.message, 'message',
                'Cram authentication failed for $atSign: $reply')
            .having((e) => e.errorCode, 'errorCode', 'AT0011')));
    expect(executor.sent, hasLength(1),
        reason: 'no cram: is sent for an error: answer');
  });

  group('Given an atSign and its CRAM secret', () {
    test(
        'when the atServer refuses CRAM authentication, then the exception '
        'names the atSign and the atServer\'s reason, and its text doesn\'t '
        'contain the secret', () async {
      final random = Random.secure();
      final cramAtSign = '@cram${random.nextInt(1 << 32)}';
      final secret =
          List.generate(128, (_) => random.nextInt(16).toRadixString(16))
              .join();
      final reason =
          'error:AT0401-Exception: refused ${random.nextInt(1 << 32)}';
      final executor = RecordingExecutor(['data:$challenge', reason]);

      final thrown =
          await authenticatorForCramSecret(cramAtSign, secret)(executor)
              .then<Object?>((_) => null, onError: (Object e) => e);

      expect('$thrown', holdsNoneOf(secret),
          reason: 'the exception holds none of the secret');
      expect(thrown, isA<UnAuthenticatedException>());
      expect('$thrown', contains(cramAtSign));
      expect('$thrown', contains(reason));
    });
  });

  /// A keyfile whose PKAM key pair is [pkam].
  AtKeys keysHolding(RsaKeyPair pkam) => signingKeys()
    ..apkamPublicKey = AtBytes.fromString(pkam.atPublicKey.publicKey)
    ..apkamPrivateKey = AtBytes.fromString(pkam.atPrivateKey.privateKey);

  group('Given an atSign whose RSA PKAM key pair is 1024-bit', () {
    late RsaKeyPair pkam;

    setUpAll(() => pkam = RsaKeyPair.generate(keySize: 1024));

    /// The signature [command] carries, checked against the PKAM public key
    /// by the call an atServer makes to verify an rsa2048 `pkam:`.
    Future<bool> verifies(String command) async {
      final match = RegExp(r'^pkam:signingAlgo:rsa2048:hashingAlgo:sha256:'
              r'(?<signature>[^:\n]+)\n$')
          .firstMatch(command);
      expect(match, isNotNull,
          reason: 'the command carries rsa2048 and sha256: $command');
      final input = AtSigningVerificationInput(
          Uint8List.fromList(utf8.encode(challenge)),
          base64Decode(match!.namedGroup('signature')!),
          pkam.atPublicKey.publicKey)
        ..signingAlgoType = SigningAlgoType.rsa2048
        ..hashingAlgoType = HashingAlgoType.sha256
        ..signingMode = AtSigningMode.pkam;
      return await AtChopsImpl(AtChopsKeys.create(null, null))
          .verify(input)
          .result;
    }

    test(
        'when it authenticates from its keys file, then the pkam: command '
        'carries signingAlgo rsa2048 and a signature over the from: challenge '
        'that verifies against its PKAM public key', () async {
      final io = InMemoryAtKeysIo();
      await io.write(atSign, keysHolding(pkam));
      final executor = RecordingExecutor(['data:$challenge', 'data:success']);

      expect(await authenticatorFor(io, atSign)(executor), isTrue);
      expect(executor.sent, hasLength(2));
      expect(await verifies(executor.sent.last), isTrue,
          reason: 'the 1024-bit key signs the challenge, checked as an '
              'atServer checks an rsa2048 pkam:');
    });

    test(
        'when it authenticates with its bare private key, then the pkam: '
        'command carries signingAlgo rsa2048 and a signature over the from: '
        'challenge that verifies against its PKAM public key', () async {
      final executor = RecordingExecutor(['data:$challenge', 'data:success']);

      expect(
          await authenticatorForPrivateKey(
              atSign, pkam.atPrivateKey.privateKey)(executor),
          isTrue);
      expect(executor.sent, hasLength(2));
      expect(await verifies(executor.sent.last), isTrue,
          reason: 'the 1024-bit key signs the challenge, checked as an '
              'atServer checks an rsa2048 pkam:');
    });
  });

  group('Given an atSign whose RSA PKAM key pair is 4096-bit', () {
    test(
        'when it authenticates from its keys file, then it throws '
        'AtSigningException and sends no pkam: command', () async {
      final io = InMemoryAtKeysIo();
      await io.write(atSign, keysHolding(RsaKeyPair.generate(keySize: 4096)));
      final executor = RecordingExecutor(['data:$challenge', 'data:success']);

      await expectLater(
          () => authenticatorFor(io, atSign)(executor),
          throwsA(isA<AtSigningException>()
              .having((e) => e.message, 'message', contains('4096-bit'))));
      expect(executor.sent, hasLength(1),
          reason: 'only 1024- and 2048-bit RSA keys sign a PKAM challenge');
    });
  });

  group('Given an atSign whose RSA PKAM private key is not readable', () {
    test(
        'when it authenticates with its bare private key, then it throws '
        'AtSigningException and sends no pkam: command', () async {
      final executor = RecordingExecutor(['data:$challenge', 'data:success']);

      await expectLater(
          () => authenticatorForPrivateKey(
              atSign, base64Encode(utf8.encode('not a key')))(executor),
          throwsA(isA<AtSigningException>()));
      expect(executor.sent, hasLength(1),
          reason: 'only the from: command was sent');
    });
  });
}
