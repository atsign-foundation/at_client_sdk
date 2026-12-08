/// Catalogue: features/at_client/pq_mint_lock_refusal.feature
library;

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart' show AtClientEnvelopeSigner;
import 'package:at_client/src/signing/envelope_signature.dart'
    show EnvelopeType;
import 'package:at_commons/at_builders.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/ml_dsa_keyfile.dart' show keysHoldingApkam;
import 'test_utils/mocks.dart';
import 'test_utils/test_keypairs.dart';

/// A bare mock, shadowing the shared one in `test_utils/mocks.dart` whose
/// concrete `getPreferences()` override cannot be stubbed.
class MockAtClient extends Mock implements AtClient {}

/// A client of alice that loses the mint election at sshnp, and what it reads
/// there once it has.
void main() {
  const atSign = '@alice';
  const namespace = 'sshnp';

  /// The enrollment of alice that signed what is published at sshnp.
  const minter = 'enroll-minter';

  setUpAll(() {
    registerFallbackValue(AtKey());
    registerFallbackValue(FakeUpdateVerbBuilder());
  });

  final pair = pkamKeyPairFor(atSign, 'enroll-a');

  /// Alice's client, enrollment `enroll-a`, whose take of the mint lock the
  /// atServer refuses because another client of alice holds it.
  ///
  /// The atServer serves [advertised] at `public:__nskey.sshnp@alice`, and one
  /// `_apsk` for every enrollment of alice, except that [revoked]'s has been
  /// moved to `.r.__e` as a revocation leaves it.
  ({MockAtClient client, List<AtKey> updates}) client(
      {String? advertised, String? revoked}) {
    final atClient = MockAtClient();
    final secondary = MockRemoteSecondary();
    final lookUp = MockAtLookUp();
    final local = MockLocalSecondary();
    final updates = <AtKey>[];

    when(() => atClient.getCurrentAtSign()).thenReturn(atSign);
    when(() => atClient.enrollmentId).thenReturn('enroll-a');
    when(() => atClient.atKeysIo)
        .thenAnswer((_) => keysHoldingApkam(atSign, 'enroll-a', pair));
    when(() => atClient.getLocalSecondary()).thenReturn(local);
    when(() => local.getPkamPublicKey())
        .thenAnswer((_) async => pair.atPublicKey.publicKey);
    when(() => local.getPkamPrivateKey())
        .thenAnswer((_) async => pair.atPrivateKey.privateKey);
    when(() => atClient.getRemoteSecondary()).thenReturn(secondary);
    // NOTE: an adoption holding no private half files the verified record and
    // asks for the private through these; left unstubbed they answer null.
    when(() => local.executeVerb(any(),
            cameFromServer: any(named: 'cameFromServer')))
        .thenAnswer((_) async => 'data:1');
    when(() => atClient.getAtKeys(
            regex: any(named: 'regex'),
            showHiddenKeys: any(named: 'showHiddenKeys'),
            useRemoteAtServer: any(named: 'useRemoteAtServer')))
        .thenAnswer((_) async => []);
    when(() => secondary.executeCommand(any(that: startsWith('enroll:listns')),
        auth: any(named: 'auth'))).thenAnswer((_) async => 'data:[]');
    when(() => secondary.atLookUp).thenReturn(lookUp);
    when(() => atClient.get(any(),
            getRequestOptions: any(named: 'getRequestOptions')))
        .thenAnswer((inv) async {
      final key = inv.positionalArguments[0] as AtKey;
      final name = key.toString();
      if (key.key == '__nskey') {
        if (advertised == null) throw AtKeyNotFoundException(name);
        return AtValue()..value = advertised;
      }
      if (revoked != null && name == 'public:_apsk.$revoked.a.__e$atSign') {
        throw AtKeyNotFoundException(name);
      }
      return AtValue()..value = pair.atPublicKey.publicKey;
    });
    when(() => secondary.executeVerb(any())).thenAnswer((inv) async {
      final builder = inv.positionalArguments[0] as Object;
      if (builder is UpdateVerbBuilder) {
        updates.add(builder.atKey);
        if (builder.atKey.key == '_nskeylock') {
          throw IllegalStateException('Immutable records may not be updated');
        }
      }
      return 'data:1';
    });
    return (client: atClient, updates: updates);
  }

  /// An advertisement of [published] signed by [minter], with the same keypair
  /// the fixture serves as every enrollment's `_apsk`.
  Future<String> signedByMinter(XWingKeyPair published) async {
    final other = MockAtClient();
    final otherLocal = MockLocalSecondary();
    when(() => other.getCurrentAtSign()).thenReturn(atSign);
    when(() => other.enrollmentId).thenReturn(minter);
    when(() => other.atKeysIo)
        .thenAnswer((_) => keysHoldingApkam(atSign, minter, pair));
    when(() => other.getLocalSecondary()).thenReturn(otherLocal);
    when(() => otherLocal.getPkamPublicKey())
        .thenAnswer((_) async => pair.atPublicKey.publicKey);
    when(() => otherLocal.getPkamPrivateKey())
        .thenAnswer((_) async => pair.atPrivateKey.privateKey);
    return await AtClientEnvelopeSigner(other).wrapAndSignAndJsonEncode(
        NskeyAdvertisement.single(
          publicKey: published.publicKeyBytes,
          alg: SecretSharingAlgos.xWing,
          suites:
              SecretSharingAlgos.openableSuitesFor(SecretSharingAlgos.xWing),
        ).toPayload(),
        type: EnvelopeType.nskeyRing);
  }

  Future<PublishedNskeyKeyRing> ring(MockAtClient atClient) async {
    final io = InMemoryAtKeysIo();
    await io.write(atSign, AtKeys());
    return PublishedNskeyKeyRing(atClient,
        privateFiling: NskeyPrivateFiling(keysIo: io, atSign: atSign));
  }

  Iterable<AtKey> advertisementWrites(List<AtKey> updates) =>
      updates.where((k) => k.key.startsWith('__nskey'));

  test('Nothing published while another client holds the lock', () async {
    final c = client();

    await expectLater(
        (await ring(c.client)).mintAndPublish(namespace),
        throwsA(isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
                contains('holds the mint lock for $atSign:$namespace'),
                contains('has published no advertisement yet'),
                contains('retry once the lock is released, at the latest when '
                    'its ttl elapses'),
                isNot(contains('does not verify'))))),
        reason: 'Nothing published while another client holds the lock: the '
            'refusal says another client holds the lock and nothing is '
            'published there yet');
    expect(c.updates.where((k) => k.key == '_nskeylock'), hasLength(1),
        reason: 'the control: the lock was asked for and refused, so the '
            'refusal is the one a lost election raises');
    expect(advertisementWrites(c.updates), isEmpty,
        reason: 'and it is refused as before: nothing is minted');
  });

  test(
      'A published key that does not verify while another client holds the '
      'lock', () async {
    final c = client(
        advertised: await signedByMinter(await XWingKeyPair.generate()),
        revoked: minter);

    await expectLater(
        (await ring(c.client)).mintAndPublish(namespace),
        throwsA(isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
                contains('holds the mint lock for $atSign:$namespace'),
                contains('the advertisement published there does not verify'),
                contains('enrollment $minter was revoked or superseded'),
                contains('a new one can be minted once the lock is '
                    'released, at the latest when its ttl elapses'),
                isNot(contains('published no advertisement'))))),
        reason: 'A published key that does not verify while another client '
            'holds the lock: the refusal says the key published does not '
            'verify, quotes the verifier\'s reason, says a new key can be '
            'minted once the lock expires, and does not say nothing is '
            'published');
    expect(advertisementWrites(c.updates), isEmpty,
        reason: 'and it is refused as before: nothing is minted');
  });

  test('A published key that verifies is adopted, lock or not', () async {
    final published = await XWingKeyPair.generate();
    final c = client(advertised: await signedByMinter(published));

    final adopted = await (await ring(c.client)).mintAndPublish(namespace);

    expect(adopted.nskeyKid, nskeyKidOf(published.publicKeyBytes),
        reason: 'A published key that verifies is adopted, lock or not: the '
            'same advertisement as the refused case, its signer not revoked');
    expect(c.updates.where((k) => k.key == '_nskeylock'), hasLength(1),
        reason: 'the control: the lock was refused, so the adoption is the '
            'loser\'s');
    expect(advertisementWrites(c.updates), isEmpty,
        reason: 'and nothing is minted over it');
  });
}
