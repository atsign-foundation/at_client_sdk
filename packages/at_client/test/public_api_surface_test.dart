/// Everything the public API *requires* must be nameable from the barrel.
///
/// This file imports `package:at_client/at_client.dart` and nothing else — no
/// `src/` paths, no `implementation_imports` ignore. That constraint is the
/// test: if a symbol an app is told to name stops being exported, this file
/// stops compiling.
library;

import 'dart:io';

import 'package:at_client/at_client.dart';
import 'package:test/test.dart';

void main() {
  group('the nskey surface is reachable through the barrel', () {
    test('CryptoConfig.nskey can be constructed by an outside caller', () {
      // An app can only do this if NskeyKeyRing and a concrete ring are both
      // exported.
      final NskeyKeyRing ring = InMemoryNskeyKeyRing();
      final config = CryptoConfig.nskey(keyRing: ring);

      expect(config.defaultProviderId, symmetricAesGcmCryptoProviderId);
      expect(config.lookup(nskeyCryptoProviderId), isNotNull);
      expect(config.lookup(symmetricAesGcmCryptoProviderId), isNotNull);
    });

    test('the retryable-read exception is nameable', () {
      final e = ContentKeyUnavailableException('kid', 'not here yet');
      expect(e, isA<AtDecryptionException>());
      expect(e.ckKid, 'kid');
    });

    test("a pending enrollment's approval limit exception is nameable", () {
      final e = AtEnrollmentApprovalTimeoutException(
          '@alice', 'e-1', const Duration(minutes: 5));
      expect(e, isA<AtEnrollmentException>());
      expect(e.limit, const Duration(minutes: 5));
    });

    test('the provider ids and family prefix are nameable', () {
      expect(nskeyCryptoProviderId, startsWith(nskeyProviderFamily));
      expect(legacyCryptoProviderId, isNotEmpty);
      expect(NskeyRecipientKind.nskey, isNotEmpty);
    });

    test('the published key ring and its verifier seam are nameable', () {
      expect(nskeyAdvertisementKey('@alice', 'wavi').key, '__nskey');
      // Named as types rather than constructed: the concrete verifier needs a
      // live AtClient, and importing a mock would cost this file the
      // barrel-only import that is the whole point of it.
      expect(ApkamSignedAdvertisedKeys, isA<Type>());
      expect(AdvertisedKeyVerifier, isA<Type>());
    });

    test('the cold-start surface is nameable', () {
      // An app is told to catch this by name and to ask before composing, so
      // both have to be reachable without an src/ import.
      final e = NamespaceKeyUnavailableException('@bob', 'app_1.my_apps');
      expect(e, isA<AtEncryptionException>());
      expect(e.atSign, '@bob');
      expect(e.namespace, 'app_1.my_apps');
      expect(CryptoRuntime, isA<Type>());
      expect(ReportsReadiness, isA<Type>());
    });

    test(
        'a share no grant lets the enrollment file reaches put and notify '
        'callers as its own type, and no legacy fallback takes it', () {
      final e = ContentKeyFilingRefusedException(
          '@bob', 'dev.x.atsc', 'holds no grant');
      expect(e.recipient, '@bob');
      expect(e.namespace, 'dev.x.atsc');
      expect(identical(AtExceptionManager.createException(e), e), isTrue,
          reason: 'put and notify hand a failure on through createException, '
              'which wraps any type that is not an AtClientException');
      expect(e, isNot(isA<AtEncryptionException>()),
          reason: 'a refusal by grant is not an encryption failure, so a '
              'handler for AtEncryptionException does not take it');
      expect(e, isNot(isA<NamespaceKeyUnavailableException>()),
          reason: 'the legacy fallback catches that type');
    });

    test('the rollout posture and its key-exchange axis are nameable', () {
      // Both the posture and EnrollmentKeyExchangeMode (an at_auth type,
      // show-narrowed onto this barrel) must be reachable, or the posture's
      // key-exchange value cannot be read or compared by an app that only
      // imports at_client.
      final preference = AtClientPreference(posture: PqPosture.pqActive);
      expect(preference.posture.keyExchangeMode, EnrollmentKeyExchangeMode.pq);
      expect(preference.disallowLegacyEncryption, true);
    });

    test('the data signing set can be built by an outside caller', () {
      // SigningAlgoType is an at_chops type, show-narrowed onto this barrel
      // for the same reason as EnrollmentKeyExchangeMode: the preference asks
      // for a Set of them and `AtClientImpl.signingAlgoType` hands one back,
      // so without it a caller is asked for a set it cannot build and given a
      // value it cannot name.
      final preference = AtClientPreference(
          dataSigningKeyAlgorithms: const {SigningAlgoType.mldsa65});

      expect(preference.dataSigningKeyAlgorithms, {SigningAlgoType.mldsa65});
      // Named against a posture whose default is a DIFFERENT algorithm, so
      // the assertion cannot pass on the default it would have taken anyway.
      final pqReady = AtClientPreference(posture: PqPosture.pqReady);
      expect(pqReady.dataSigningKeyAlgorithms, {SigningAlgoType.rsa2048});
    });
  });

  group('the atServer check and the logger are reachable through the barrel',
      () {
    test('an app checks an atSign and logs without at_lookup or at_utils', () {
      expect(checkAtSignServer, isA<Function>());
      expect(AtSignServerCheck(AtSignServerState.activated).state,
          AtSignServerState.activated);
      expect(AtSignLogger('public_api_surface_test'), isA<AtSignLogger>());
    });
  });

  group('a refused passphrase is reachable through the barrel', () {
    test('an app tells a refused passphrase from other unreadable keys', () {
      final unusable = AtKeysUnusableException.unreadable('@alice',
          source: '/keys/@alice_key.atKeys',
          error: AtKeysPassphraseException('the passphrase does not open it'));

      expect(unusable.error, isA<AtKeysPassphraseException>());
      expect(unusable.error, isA<AtDecryptionException>());
      expect(unusable.cause, AtKeysUnusableCause.unreadable);
    });
  });

  group('a refusal and its code are reachable through the barrel', () {
    test('an app names AtAuthErrorReplyException and reads its code', () {
      final refusal =
          AtAuthErrorReplyException('pkam: refused', errorCode: 'AT0027');
      expect(refusal.errorCode, 'AT0027');
    });
  });

  group('the post-quantum start-up report is reachable through the barrel', () {
    test('a program names the report, what it carries and the sealing refusal',
        () {
      final refusal = SealingSchemeMismatchException('no algorithm in common');
      expect(refusal, isA<AtEncryptionException>());
      expect(refusal.message, 'no algorithm in common');

      final report = PqStartupReport(
          atSign: '@alice',
          enrollmentId: 'e-1',
          end: PqStartupEnd.finished,
          retrofit: const RetrofitOutcome.notReplaced(
              RetrofitNotReplacedReason.noNewEnrollmentId),
          ownKeysLinked: true,
          signingKeyAlgorithms: const [SigningAlgoType.mldsa65]);
      expect(report.retrofit?.result, RetrofitResult.notReplaced);
      expect(report.signingKeyAlgorithms, [SigningAlgoType.mldsa65]);
    });
  });

  // The group above catches a surface REMOVAL; this one catches the opposite,
  // an `src/` file exported by accident. Every change to what a barrel exports
  // is a deliberate diff against a checked-in set — an intended change updates
  // the golden set in the SAME commit, and that edit is the review.
  group('the offline envelope verifier is reachable through the barrel', () {
    test('every name its calls take and return is nameable', () {
      final signer =
          PublishedApsk(atSign: '@alice', enrollmentId: 'e1', value: '');
      final SignedEnvelope envelope = SignedEnvelope.parse(
          '{"payload": "", "signatures": [{"protected": "e30", '
          '"signature": ""}]}',
          maxLength: 1024);
      final EnvelopeSignature entry = envelope.signature;
      final EnvelopeKeySelection selection =
          selectEnvelopeKey(envelope, signer: signer);

      expect(entry.alg, isNull);
      expect(selection, isA<EnvelopeRefused>());
      expect(EnvelopeRefusal.values, hasLength(11));
      expect([EnvelopeVerified, EnvelopeKeySelected, EnvelopeVerification],
          everyElement(isA<Type>()));
      expect(maxPublishedApskLength, 512 * 1024);
      expect(verifySignedEnvelope, isA<Function>());
      expect([ApskSigningKey, KeyEntryStatus], everyElement(isA<Type>()));
    });
  });

  group('the exported file surface is a reviewed golden', () {
    Set<String> exportsOf(String barrel) {
      final file = File('lib/$barrel');
      if (!file.existsSync()) {
        fail('cannot read lib/$barrel — run this from the at_client package '
            'root (dart test does so by default)');
      }
      final re = RegExp("export\\s+'([^']+)'");
      return file
          .readAsLinesSync()
          .map((line) => re.firstMatch(line)?.group(1))
          .whereType<String>()
          .toSet();
    }

    test('at_client.dart exports exactly the reviewed set', () {
      expect(exportsOf('at_client.dart'), _atClientBarrelExports,
          reason: 'The public export surface of at_client.dart changed. If '
              'intentional, update _atClientBarrelExports in the same commit.');
    });

    test('at_client_io.dart exports exactly the reviewed set', () {
      expect(exportsOf('at_client_io.dart'), _atClientIoBarrelExports,
          reason: 'The public export surface of at_client_io.dart changed. If '
              'intentional, update _atClientIoBarrelExports in the same '
              'commit.');
    });

    test('at_client_mixins.dart exports exactly the reviewed set', () {
      expect(exportsOf('at_client_mixins.dart'), _atClientMixinsBarrelExports,
          reason: 'The public export surface of at_client_mixins.dart changed. '
              'If intentional, update _atClientMixinsBarrelExports in the same '
              'commit.');
    });

    test('each storage backend barrel exports exactly its reviewed set', () {
      for (final MapEntry(key: barrel, value: reviewed)
          in _storageBarrelExports.entries) {
        expect(exportsOf(barrel), reviewed,
            reason: 'The export surface of $barrel changed. If intentional, '
                'update _storageBarrelExports in the same commit.');
      }
    });
  });
}

/// The exports of each storage backend's barrel, as reviewed.
const Map<String, Set<String>> _storageBarrelExports = {
  'hive.dart': {
    'package:at_client/src/storage/hive/hive_at_client_storage.dart',
  },
  'sqlite.dart': {
    'package:at_client/src/storage/sqlite/sqlite_at_client_storage.dart',
    'package:at_client/src/storage/sqlite/sqlite_sync_queue_store.dart',
  },
  'memory.dart': {
    'package:at_client/src/storage/memory/in_memory_at_client_storage.dart',
  },
};

/// The exports of `lib/at_client.dart`, as reviewed. A refactor that narrows or
/// widens this surface updates the set here in the same commit.
const Set<String> _atClientBarrelExports = {
  'package:at_client/src/client/at_client_impl.dart',
  // The client factory lives off the AtClient interface: a static there would
  // force at_client_spec.dart to import the impl.
  'package:at_client/src/client/at_client_factory.dart',
  'package:at_client/src/client/at_client_spec.dart',
  // AtClient.ensureReachable's result type. An app asking whether peers can
  // seal to it needs the outcome vocabulary, so the enum and its result travel
  // with the method.
  'package:at_client/src/client/at_reachability.dart',
  'package:at_client/src/client/data_event.dart',
  'package:at_client/src/client/request_options.dart',
  // AtClient.tryAcquireServerMutex and its lease.
  'package:at_client/src/client/server_mutex.dart',
  // The storage interface only: each backend has its own barrel, so an app
  // names the one it chooses.
  'package:at_client/src/storage/at_client_storage.dart',
  'package:at_client/src/crypto/crypto.dart',
  'package:at_client/src/crypto/crypto_runtime.dart',
  'package:at_client/src/key_stream/key_stream.dart',
  'package:at_client/src/lifecycle/at_connection.dart',
  'package:at_client/src/lifecycle/atsign_lifecycle.dart',
  'package:at_client/src/lifecycle/enrollments.dart',
  'package:at_client/src/lifecycle/pending_enrollment.dart',
  'package:at_client/src/listener/at_sign_change_listener.dart',
  'package:at_client/src/listener/switch_at_sign_event.dart',
  'package:at_client/src/manager/at_client_manager.dart',
  // Atsign.authenticatesAs's particulars: the app its from: names.
  'package:at_client/src/preference/at_client_particulars.dart',
  'package:at_client/src/preference/at_client_preference.dart',
  // AtClientPreference.notificationReplay's type: the policy an app names.
  'package:at_client/src/preference/notification_replay.dart',
  'package:at_client/src/preference/pq_posture.dart',
  // show-narrowed to the key stores an app names (AtKeys, AtKeysIo,
  // WrittenAtKeysIo, InMemoryAtKeysIo), what reading a keyfile that is not a
  // JSON object throws (AtKeysFormatException), what a refused passphrase
  // throws (AtKeysPassphraseException), the grant type an
  // enrollment's namespaces read as (NamespacePermission), and
  // EnrollmentKeyExchangeMode:
  // an app opens, activates and enrols through this package and must not
  // have to import at_auth for what those verbs take and answer.
  'package:at_auth/at_auth.dart',
  // show-narrowed to AtLookUpFactory and AtCommandExecutor, and to
  // SecondaryAddressFinder with what it answers (SecondaryAddress) and
  // FixedSecondaryAddressFinder: the communications leg of the platform
  // bundle, which the verbs take as lookUps: and secondaryAddressFinder:, for
  // the same reason again. From the io-free barrel, so the types an app
  // implements never read as io-bound. Also checkAtSignServer and what it
  // answers (AtSignServerCheck, AtSignServerState), which an app asks before
  // onboarding: is the atSign in the atDirectory, does its atServer answer,
  // is it activated.
  'package:at_lookup/at_lookup.dart',
  // show-narrowed to SigningAlgoType: AtClientPreference.dataSigningKeyAlgorithms
  // takes a set of them and AtClientImpl.signingAlgoType returns one.
  'package:at_chops/at_chops.dart',
  // show-narrowed to SignedEnvelope and EnvelopeSignature: what
  // verifySignedEnvelope and selectEnvelopeKey take, and its entries.
  'package:at_client/src/signing/envelope_signature.dart',
  // The experimental offline verifier of application envelopes.
  'package:at_client/src/signing/envelope_verification.dart',
  // show-narrowed to AtSignLogger, so an app logs through the SDK's logger
  // without importing at_utils.
  'package:at_utils/at_logger.dart',
  'package:at_client/src/response/at_notification.dart',
  'package:at_client/src/response/enrollment.dart',
  // show-narrowed to grantCovering: which of an enrollment's grants covers a
  // key, asked with the namespaces client.ownGrants() gives.
  'package:at_client/src/enroll/authorised_namespaces.dart',
  // show-narrowed to EnrollmentConveyanceException: approve() throws it after
  // a server-side approval whose conveyance refused the advertised package.
  'package:at_client/src/enroll/enrollment_conveyance.dart',
  'package:at_client/src/secret_sharing/algo_ids.dart',
  'package:at_client/src/rpc/at_rpc.dart',
  'package:at_client/src/rpc/at_rpc_types.dart',
  'package:at_client/src/service/enrollment_service.dart',
  'package:at_client/src/service/notification_service.dart',
  'package:at_client/src/service/sync_service.dart',
  'package:at_client/src/util/at_client_util.dart',
  'package:at_client/src/util/enroll_list_request_param.dart',
  'package:at_commons/at_commons.dart',
  'package:at_client/src/collections/collections.dart',
};

/// The exports of `lib/at_client_io.dart`, as reviewed: at_client.dart and
/// the pieces a native program needs `dart:io` for.
const Set<String> _atClientIoBarrelExports = {
  'package:at_client/at_client.dart',
  // show-narrowed to FileAtKeysIo, the keyfile store.
  'package:at_auth/at_auth_io.dart',
  // show-narrowed to secureSocketLookUps, TLS on TCP, and
  // CacheableSecondaryAddressFinder, the atDirectory asked over TLS.
  'package:at_lookup/at_lookup_io.dart',
};

/// The exports of `lib/at_client_mixins.dart`, as reviewed. A refactor that
/// narrows or widens this surface updates the set here in the same commit.
const Set<String> _atClientMixinsBarrelExports = {
  'package:at_client/src/mixins/at_client_bindings.dart',
  'package:at_client/src/mixins/apkam_signing.dart',
  'package:at_client/src/mixins/at_client_envelope_signer.dart',
  'package:at_client/src/mixins/envelope_signing.dart',
  // show-narrowed to SignedEnvelope, the type EnvelopeSigning.wrapAndSign
  // returns.
  'package:at_client/src/signing/envelope_signature.dart',
  'package:at_client/src/enroll/pq_native_onboard.dart',
  // `EnrollmentUpdater` is the one emitter of `enroll:update`, and the live
  // packs drive it directly to rekey and amend an enrollment they hold.
  'package:at_client/src/enroll/enrollment_update_request.dart',
  'package:at_client/src/enroll/enrollment_updater.dart',
  // `mintAdvertisedSigningKey` is the one home for minting the data signing
  // keypair an enrollment owns from birth, and `at_onboarding_cli` mints one
  // on the enrolment path — so it has to be reachable from outside at_client,
  // like the two activation flows above it.
  'package:at_client/src/enroll/signing_key_mint.dart',
  'package:at_client/src/secret_sharing/secret_sharing.dart',
  // Invitations sit here, off the AtClient API: `AtClientInvitations` takes a
  // client, and the `Invitations` mixin carries the same API. The link and
  // model files are the types that API takes and returns; the key file is the
  // content key's cipher, for code that seals or opens content itself.
  'package:at_client/src/mixins/invitations.dart',
  'package:at_client/src/invitations/invitation_key.dart',
  'package:at_client/src/invitations/invitation_link.dart',
  'package:at_client/src/invitations/models.dart',
};
