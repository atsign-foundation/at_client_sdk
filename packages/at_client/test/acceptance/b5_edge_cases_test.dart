/// B5 · Edge cases.
///
/// Catalogue: `docs/projects/pq/acceptance.md` section 12.
library;

import 'package:at_client/at_client.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../test_utils/mocks.dart';
import 'proven_elsewhere.dart';

void main() {
  group('B5 · edge cases', () {
    test('UC-B5.1 · offline enrollment pulls the signing root later', () {
      // GIVEN alice2 was offline during the retrofit wave; pq_signing_root was
      //       created by alice1.
      // WHEN  alice2 next comes online and retrofits.
      // THEN  pq_signing_root has no namespace, so it has NO enroll:listns
      //       push — its requestSecret is the steady-state path, answered by any
      //       online holder and persisting until one answers. Namespaced nskey
      //       privates missed during the offline window arrive by the PUSH
      //       primary path once a holder is online, with requestSecret as the
      //       backstop.
      provenIn(
        'tests/at_functional_test/test/signing_root_pull_two_enrollments_test.dart',
        'a holder answers another enrollment and the private is filed',
        proves: 'between two genuinely distinct approved APKAM enrollments, a '
            'seeker holding no root private asks, a holder answers over the '
            'envelope channel, and the private is filed into the seeker\'s '
            'keyfile byte-for-byte — with the seeker asserted to start with '
            'nothing and the two enrollments asserted to differ - which is '
            'the asking half of "re-asked at every start until one does"',
        clauses: ['is the steady-state path'],
      );
      provenIn('packages/at_client/test/pq_signing_root_test.dart',
          'an enrollment that already holds it asks nobody',
          proves: 'the STOPPING half of the same arm: the every-start re-ask '
              'is guarded only by whether this enrollment already holds the '
              'private, so an enrollment that does asks nobody. Without it the '
              'clause would read as an unbounded broadcast',
          clauses: ['is the steady-state path']);
    });

    test('UC-B5.2 · reading legacy history after retrofit', () async {
      // GIVEN alice1 retrofitted; the old legacy enrollment aged out; the legacy
      //       ENCRYPTION key is retained.
      // WHEN  alice1 reads pre-PQ data.
      // THEN  it decrypts via the legacy provider (reads are universal) and
      //       providerId routes per value. PQ retrofit NEVER makes old data
      //       unreadable.
      const namespace = 'app_1.my_apps';
      final legacy = _RecordingProvider(legacyCryptoProviderId);
      final pq = _RecordingProvider(symmetricAesGcmCryptoProviderId);

      final client = MockAtClient();
      when(() => client.getCurrentAtSign()).thenReturn('@alice');
      client.getPreferences().crypto = CryptoConfig(
          defaultProviderId: symmetricAesGcmCryptoProviderId,
          providers: [legacy, pq]);
      final runtime = CryptoRuntime(client);

      AtKey record(String name, String providerId) => AtKey()
        ..key = name
        ..namespace = namespace
        ..sharedBy = '@alice'
        ..metadata =
            (Metadata()..appMetadata = AppMetadata(providerId: providerId));

      expect(
          await runtime.decryptForGet(
              record('written_in_2024', legacyCryptoProviderId), 'old'),
          '$legacyCryptoProviderId decrypted old');
      expect(
          await runtime.decryptForGet(
              record('written_today', symmetricAesGcmCryptoProviderId), 'new'),
          '$symmetricAesGcmCryptoProviderId decrypted new');

      expect(legacy.decryptCalls, 1,
          reason: 'the pre-retrofit record must reach the legacy provider — if '
              'it reached the PQ one, retrofitting made old data unreadable, '
              'which is the single thing this row exists to forbid');
      expect(pq.decryptCalls, 1,
          reason: 'and the post-retrofit record must reach the PQ one, or the '
              'routing is not per-value at all and one of these two passed by '
              'accident');

      // NOTE: `providerIdFor` is where the scheme for a new write is decided.
      // `encryptForPut` routes by the id already stamped on the key, so it
      // answers "legacy" for every unstamped key and proves nothing here.
      final fresh = AtKey()
        ..key = 'written_next'
        ..namespace = namespace
        ..sharedBy = '@alice'
        ..metadata = Metadata();
      expect(CryptoRuntime.providerIdFor(client, null, atKey: fresh),
          symmetricAesGcmCryptoProviderId,
          reason: 'reads stay universal; writes move forward');

      provenHere(
        proves: 'both halves above: a value written before the retrofit still '
            'opens through the legacy provider, and a value written after it '
            'is stamped with the PQ one. Routing is per value rather than per '
            'client, which is what stops a retrofit making old data '
            'unreadable',
        clauses: ['decrypts via the legacy provider (reads are universal)'],
      );
    });

    test('UC-B5.3 · two enrollments race to create the signing root', () {
      // GIVEN alice1 and alice3 both reach the mint step with pq_signing_root
      //       absent.
      // WHEN  both attempt to take the _rootlock@alice mint lock.
      // THEN  exactly one takes it and publishes; the other is refused the
      //       lock and falls through to REQUEST, having generated no keypair
      //       and filed nothing, so there is no orphaned data to discard.
      provenIn(
        'tests/at_functional_test/test/enrollment_chain_link_live_test.dart',
        'the enrollment that loses the race does not mint a second root',
        proves: 'the loser returns null rather than publishing or retrying, '
            'leaves the published record untouched — which is now its own '
            'check rather than the atServer refusing it — and a '
            'namespace-scoped enrollment declines to attempt the mint at all',
      );
      provenIn(
        'packages/at_client/test/pq_signing_root_test.dart',
        'losing the mint lock generates nothing and files nothing',
        proves: 'that the loser does no work rather than doing work it then '
            'discards: with the lock held elsewhere, mintIfAbsent returns '
            'null, nothing is published and nothing is filed. A loser that '
            'generated a keypair and dropped it would satisfy any assertion '
            'about the published record alone',
        clauses: ['The loser is refused the lock and falls through to'],
      );
    });

    test('UC-B5.4 · two enrollments race to mint a namespace nskey', () {
      // GIVEN alice1 and alice3 both decide namespace n needs an nskey, each
      //       having read the atServer rather than local storage.
      // WHEN  both attempt the _nskeylock.n@alice lock.
      // THEN  one takes it, re-reads under it, and adopts what a sibling
      //       published rather than overwriting it; the loser adopts a
      //       published key or fails loudly, never mints.
      provenIn(
        'packages/at_client/test/nskey_minting_test.dart',
        'every advertisement read on the mint path goes to the atServer',
        proves: 'the decision to mint is taken against the atServer, not '
            'against local storage where a sibling publication lags sync — '
            'reading that absence as a cold start is what mints a second key',
      );
      provenIn('packages/at_client/test/nskey_minting_test.dart',
          'a winner that published while this client took the lock is adopted',
          proves: 'the winner re-reads under the lock and adopts, so a sibling '
              'that published between the first read and the take is not '
              'overwritten',
          clauses: [
            'It **re-reads under the lock**, because a sibling may have '
                'published',
          ]);
      provenIn(
        'packages/at_client/test/nskey_minting_test.dart',
        'a loser with nothing published fails rather than minting',
        proves: 'the loser does not mint and does not wait on another '
            "device's crash — a put fails loudly and the retry is the next "
            'client start',
      );
    });

    test(
        'UC-B5.5 · a namespace key\'s mint lock is released once its turn is '
        'done', () {
      // GIVEN an enrollment holds the lock and its turn ends: it published a
      //       key, or adopted one already published.
      // WHEN  the turn ends without an error.
      // THEN  it deletes the lock, with at least 60 seconds of its lease left
      //       and only if the lock still names it; a turn that fails deletes
      //       nothing, and a lock key with no ttl is refused outright.
      // NOTE: no clause is pinned: the row's one clause states more than any
      // one citation here proves.
      provenIn('packages/at_client/test/pq_mint_lock_release_test.dart',
          'A client releases the lock once it has published a key',
          proves: 'the holder sends one forced, uncommitted delete of its '
              'lock after the key is published, and another client takes the '
              'lock at once');
      provenIn('packages/at_client/test/pq_mint_lock_release_test.dart',
          'A lock that no longer names this client is not deleted',
          proves: 'a lock whose value is not the one this take wrote is not '
              'deleted');
      provenIn('packages/at_client/test/pq_mint_lock_release_test.dart',
          'A lock taken again by a second ring of this process is not deleted',
          proves: 'a lock the same enrollment took again in the same process '
              'names a different take, and is not deleted');
      provenIn('packages/at_client/test/pq_mint_lock_release_test.dart',
          'Too little of the lease left by elapsed time',
          proves: 'a holder with less than a minute of its lease left by its '
              'own stopwatch deletes nothing');
      provenIn('packages/at_client/test/pq_mint_lock_release_test.dart',
          'A failed turn keeps the lock to its ttl',
          proves: 'a holder whose turn fails deletes nothing, so the ttl is '
              'its only release');
      provenIn('packages/at_client/test/pq_mint_lock_release_test.dart',
          'Too little of the lease left by the wall clock',
          proves: 'a holder that finishes with less than a minute of its '
              'lease left deletes nothing, so a delete landing late cannot '
              "free a successor's lock");
      provenIn(
        'packages/at_client/test/nskey_minting_test.dart',
        'a lock key with no ttl is refused outright',
        proves: 'a holder that fails leaves only the ttl to free the record, '
            'so a missing ttl would block minting permanently rather than '
            'late',
      );
    });

    test(
        'UC-B5.6 · a rotation while the mint lock is held is refused, then '
        'succeeds', () {
      // GIVEN the mint lock for namespace n is still held: its holder's turn
      //       failed or ended with under 60 seconds of its lease left, as the
      //       live test's 15-second lease does.
      // WHEN  the same enrollment asks to rotate n.
      // THEN  refused, naming the mint lock; accepted once the lock is gone.
      //
      // NOTE: cited live, not from a unit test: the interlock is the atServer
      // refusing a second create of an immutable record, and a mocked
      // executeVerb accepts the second take, so a unit test of this path is
      // green whether or not the lock is held. The citation stops at the
      // apostrophe because provenIn matches raw source and the cited test's
      // name is written with an escaped quote.
      provenIn(
        'tests/at_functional_test/test/nskey_rotation_live_test.dart',
        'a rotation inside the mint lock',
        proves: 'the refusal names the cooldown and says the retry waits the '
            'ttl out, and the same call from the same client for the same '
            'namespace is accepted once it lapses — the control without which '
            'the refusal would prove nothing',
        clauses: [
          'an error naming the mint lock and saying the retry must wait the '
              'ttl out'
        ],
      );

      provenIn(
        'packages/at_client/test/nskey_rotation_test.dart',
        'one namespace failing to rotate does not abandon the rest',
        proves: 'the revoke lands first and the loop then catches per '
            'namespace and carries on — the remaining namespaces are still '
            'rotated — and the one it could not rotate is named at SEVERE, '
            'which is the only thing that tells an operator the revoked '
            'enrollment still holds that generation. A namespace that failed '
            'is simply absent from the returned outcomes, so without the '
            'record the omission reads as success. The log assertion carries '
            'its own control: an INFO line the same call emits regardless, so '
            'an unbound recorder is reported as such instead of passing every '
            'level assertion by matching nothing',
        clauses: [
          'It catches per namespace, logs `severe`, and carries on to the '
              'others'
        ],
      );
    });

    test('UC-B5.7 · a winner that overruns its lease publishes nothing', () {
      // GIVEN alice1 takes the lock at T0 and is still minting at T0+ttl,
      //       while alice3 wins the next election and mints.
      // WHEN  alice1 reaches its publish.
      // THEN  it abandons, turning "two mints" into "one mint, by alice3".
      provenIn(
        'packages/at_client/test/nskey_minting_test.dart',
        'a mint that overruns its lease publishes nothing',
        proves: 'the abandon itself: a holder whose lease has run out throws '
            'rather than publishing, and no advertisement verb goes out — so '
            'the election window bounding when the three ATTEMPT does not '
            'have to bound how long the winner TAKES. ⚠️ This citation used '
            'to claim it also proved WHERE the deadline came from; it does '
            'not. Its fake hands out an already-spent lease, so the stamp is '
            'the fixture\'s rather than the production path\'s',
      );
      provenIn(
        'packages/at_client/test/nskey_minting_test.dart',
        'the lease is stamped BEFORE the take goes out, not after',
        proves: 'the half the row rests its SAFETY on, which is a direction '
            'rather than a behaviour. The atServer starts the ttl when it '
            'stores the record, at or after the send, so a deadline taken '
            'from the send makes the client give up slightly EARLY while one '
            'taken from the reply would have it believe it still held a lock '
            'the atServer had released — and publish over the enrollment that '
            'legitimately won the next election. With an instant take the two '
            'are indistinguishable, so the take is delayed and the deadline '
            'asserted to fall between them: it excludes the time in flight, '
            'and is still a full ttl from the send. Mutation-proven — moving '
            'the stamp after the take reddens it, quoting this assertion',
        clauses: ['a lease stamped *before* the take goes out'],
      );
    });

    test('UC-B5.8 · a client that configures nothing still takes part', () {
      // GIVEN a client built with no CryptoConfig at all.
      // WHEN  it resolves providers, and when a peer seals data to it.
      // THEN  the era default supplies the providers and it opens what the
      //       peer sealed — configuration selects behaviour, not capability.
      provenIn(
        'tests/at_functional_test/test/crypto_era_default_test.dart',
        'a client that named no CryptoConfig gets the default posture\'s providers',
        proves: 'the era default supplies the nskey providers to a client that '
            'named none, so an app that never mentions crypto is not silently '
            'excluded from PQ',
      );
      provenIn('tests/at_end2end_test/test/pq/era_default_read_test.dart',
          'bob, given no CryptoConfig at all, opens what alice sealed to him',
          proves: 'the other half, and the one that makes it a product claim '
              'rather than a resolver detail — cross-atSign, on the wire, with '
              'the receiving side configured with nothing',
          clauses: [
            'the era default supplies the nskey providers, and the client '
                'opens what the peer sealed',
          ]);
    });

    test('UC-B5.9 · a conveyed private is filed only if addressed here', () {
      // GIVEN privates are conveyed and swept off the atServer.
      // WHEN  the sweep meets one addressed to a different key package.
      // THEN  it is not filed. Arrival is not entitlement.
      provenIn(
        'tests/at_functional_test/test/conveyed_key_collection_test.dart',
        'a conveyed private is swept off the atServer and filed into the keyfile',
        proves: 'the positive control without which the refusal below could '
            'pass by the sweep simply not working',
      );
      provenIn(
          'tests/at_functional_test/test/conveyed_key_collection_test.dart',
          'a private addressed to another key package is not filed',
          proves:
              'the channel is a shared surface, so "it arrived" can never be '
              'the test for "it is mine" — this is what stops one enrollment '
              "collecting another's material by being first to look",
          clauses: [
            'Sweeping is not the same as accepting: the channel is a shared '
                'surface',
          ]);
    });

    test('UC-B5.10 · an unentitled enrollment does not ask for the root', () {
      // GIVEN an enrollment whose grants do not entitle it to the signing root.
      // WHEN  it reaches the point an entitled one would request it.
      // THEN  it does not ask — the check is on the seeker, before the request.
      provenIn('tests/at_functional_test/test/signing_root_pull_test.dart',
          'an enrollment not entitled to the root does not ask for it',
          proves: 'the refusal half of UC-B5.1. A pull path that asks '
              "unconditionally leaves the holder's answer as the only thing "
              'standing between an enrollment and material it may not hold',
          clauses: [
            'The check is on the seeker, before the request, not only on the '
                'holder',
          ]);
    });

    test('UC-B5.11 · an enrollment that missed the mint heals from a holder',
        () {
      // GIVEN a namespace was minted while this enrollment was absent.
      // WHEN  it next starts.
      // THEN  it requests the private from a holder rather than minting a
      //       rival generation.
      provenIn('tests/at_functional_test/test/nskey_self_heal_live_test.dart',
          'an enrollment that missed the mint pulls the private from a holder',
          proves: 'this is what makes an absent or losing enrollment inert '
              'rather than divergent, and why the nskey path needs no retire: a '
              'generation nobody advertises is never selected, because selection '
              'is by the kid in the envelope being opened',
          clauses: [
            'it **requests the private from a holder** and files it, rather '
                'than minting a rival generation',
          ]);
    });

    test('UC-B5.12 · the owner verifies her own advertisement as a peer would',
        () {
      // GIVEN alice published an nskey advertisement.
      // WHEN  alice herself resolves and verifies it.
      // THEN  she takes the same path a peer takes, though a re-read of bytes
      //       she already verified is not verified again; an unminted
      //       namespace resolves to nothing rather than to an error or a guess.
      provenIn('tests/at_functional_test/test/nskey_published_ring_test.dart',
          'the owner verifies her own advertisement the same way a peer would',
          proves: 'one verify path means a defect in verification cannot hide '
              'behind the common case — it is what makes "same-atSign and '
              'cross-atSign are the same code" tested rather than aspirational',
          clauses: [
            'she takes the **same verify path a peer takes**',
          ]);
      provenIn('packages/at_client/test/published_nskey_key_ring_test.dart',
          'an unchanged re-read is not verified again',
          proves: 'a re-read of her own advertisement returning the bytes '
              'already verified is re-read but not re-verified, counted on a '
              'verifier that delegates to the real one; its sibling tests hold '
              'the other arms — a changed own advertisement and a peer\'s '
              'unchanged one are both verified again',
          clauses: [
            'is not verified again, while a peer\'s always',
          ]);
      provenIn(
        'tests/at_functional_test/test/nskey_published_ring_test.dart',
        'a namespace nobody minted for resolves to nothing',
        proves: 'the absent case resolves to nothing rather than to an error '
            'or a guess, which is what lets a caller distinguish "not minted" '
            'from "minted and unreadable"',
      );
    });
  });
}

/// A [CryptoProvider] that names itself in its output and counts its decrypts,
/// so a routing assertion cannot pass by reaching the wrong provider.
///
/// Extends rather than implements: a member added to [CryptoProvider] with a
/// body reaches a subclass, while an implementer silently loses it and fails
/// at runtime with nothing the analyzer can say.
class _RecordingProvider extends CryptoProvider {
  @override
  final String id;

  int decryptCalls = 0;

  _RecordingProvider(this.id);

  @override
  Future<String> encrypt(
          CryptoContext context, AtKey atKey, String plaintext) async =>
      '$id encrypted $plaintext';

  @override
  Future<String> decrypt(
      CryptoContext context, AtKey atKey, String ciphertext) async {
    decryptCalls++;
    return '$id decrypted $ciphertext';
  }
}
