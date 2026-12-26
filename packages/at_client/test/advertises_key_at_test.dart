import 'dart:convert';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart' show AtClientEnvelopeSigner;
import 'package:at_client/src/signing/envelope_signature.dart'
    show EnvelopeType;
import 'package:at_lookup/at_lookup.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/envelope_tamper.dart';
import 'test_utils/get_failures.dart';
import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/remote_backed_client.dart';

const _alice = '@alice';
const _bob = '@bob';
const _namespace = 'fleet.atsc';
const _bobsKey = 'public:__nskey.$_namespace$_bob';

/// Records the owner of each advertisement it verifies.
class _Recording implements AdvertisedKeyVerifier {
  final AdvertisedKeyVerifier _inner;
  final List<String> owners = [];

  _Recording(AtClient client) : _inner = ApkamSignedAdvertisedKeys(client);

  @override
  Future<NskeyAdvertisement> verify(String owner, String payload) {
    owners.add(owner);
    return _inner.verify(owner, payload);
  }
}

/// Asking whether an Atsign has published a namespace key at exactly one
/// namespace.
///
/// Catalogue: features/at_client/advertises_key_at.feature
void main() {
  final logs = RecordedLogs();
  late Map<String, String> atServer;
  late MockAtClient alice;

  setUpAll(() {
    logs.installOn(level: 'info');
    registerFallbackValue(AtKey());
  });

  MockAtClient clientOf(String atSign) => buildRemoteBackedMockClient(
      atSign: atSign,
      enrollmentId: '${atSign.substring(1)}-1',
      remoteData: atServer,
      posture: PqPosture.pqActive);

  setUp(() {
    atServer = {};
    logs.records.clear();
    alice = clientOf(_alice);
  });

  /// An advertisement of a fresh key, signed by [atSign]'s enrollment, whose
  /// `_apsk` it publishes.
  Future<String> signedBy(String atSign) async {
    final signer = AtClientEnvelopeSigner(clientOf(atSign));
    atServer['public:_apsk.${atSign.substring(1)}-1.a.__e$atSign'] =
        await signer.publicSigningKeyValue;
    final pair = await XWingKeyPair.generate();
    return signer.wrapAndSignAndJsonEncode(
        NskeyAdvertisement.single(
                publicKey: pair.publicKeyBytes, alg: SecretSharingAlgos.xWing)
            .toPayload(),
        type: EnvelopeType.nskeyRing);
  }

  Future<void> publish(String namespace) async =>
      atServer['public:__nskey.$namespace$_bob'] = await signedBy(_bob);

  /// Gives alice's client namespace-key providers over a ring of its own.
  void configure({AdvertisedKeyVerifier? verifier}) =>
      alice.getPreferences().crypto = CryptoConfig.nskey(
          keyRing: PublishedNskeyKeyRing(alice, verifier: verifier));

  Future<bool> ask() => CryptoRuntime(alice).advertisesKeyAt(_bob, _namespace);

  void failLookups(Object failure) => when(() =>
          alice.get(any(), getRequestOptions: any(named: 'getRequestOptions')))
      .thenThrow(failure);

  test('a key published at exactly that namespace', () async {
    await publish(_namespace);

    expect(await ask(), isTrue,
        reason: 'the client has no namespace-key provider');

    final verifier = _Recording(alice);
    configure(verifier: verifier);

    expect(await ask(), isTrue);
    expect(verifier.owners, [_bob],
        reason: 'the ring the client is configured with is the one asked');
  });

  test('a key only at a broader namespace', () async {
    await publish('atsc');
    configure();

    expect(await ask(), isFalse);
    expect(await CryptoRuntime(alice).advertisesKeyAt(_bob, 'atsc'), isTrue,
        reason: 'the broader key is there to be found');
  });

  test('the atServer could not be asked', () async {
    await publish(_namespace);
    configure();

    for (final failure in [
      await thrownByGetFor(SecondaryConnectException('atServer unreachable')),
      await thrownByGetFor(
          AtLookUpException('AT0011', 'internal server exception')),
    ]) {
      failLookups(failure);

      await expectLater(ask(), throwsA(same(failure)));
    }
  });

  test('an advertisement that is not @bob\'s', () async {
    await publish(_namespace);
    final envelope = SignedEnvelope.fromJson(jsonDecode(atServer[_bobsKey]!));
    atServer[_bobsKey] = jsonEncode(envelope
        .withPayload(b64u('${unb64u(envelope.toJson()['payload'] as String)} '))
        .toJson());
    configure();

    await expectLater(ask(), throwsA(isA<AtSigningVerificationException>()),
        reason: 'the signature is not over these bytes');

    atServer[_bobsKey] = await signedBy('@mallory');

    await expectLater(ask(), throwsA(isA<AtSigningVerificationException>()),
        reason: 'another Atsign signed it');
  });

  test('a key withdrawn since it was last fetched', () async {
    await publish(_namespace);
    configure();
    expect(await CryptoRuntime(alice).canSealTo(_bob, _namespace), isTrue);

    atServer.remove(_bobsKey);

    expect(await ask(), isFalse);
    expect(await CryptoRuntime(alice).canSealTo(_bob, _namespace), isTrue,
        reason: 'the key is still in the cache the answer read past');
  });

  test('canSealTo is unchanged', () async {
    await publish(_namespace);
    configure();
    failLookups(await thrownByGetFor(
        SecondaryConnectException('atServer unreachable')));

    expect(await CryptoRuntime(alice).canSealTo(_bob, _namespace), isFalse);
    expect(
        logs.at('WARNING').where((m) =>
            m.contains('asking for its key there failed') &&
            m.contains('atServer unreachable')),
        hasLength(1));
  });
}
