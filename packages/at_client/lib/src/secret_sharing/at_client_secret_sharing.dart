import 'package:at_client/src/client/at_client_spec.dart' show AtClient;
import 'package:at_client/src/mixins/apkam_signing.dart';
import 'package:at_client/src/mixins/envelope_signing.dart';
import 'package:at_client/src/secret_sharing/key_package_minting.dart'
    show KeyPackageMinting;
import 'package:at_client/src/secret_sharing/key_package_registration.dart';
import 'package:at_client/src/secret_sharing/pairwise_secret_sharing.dart';
import 'package:at_client/src/secret_sharing/secret_store.dart';
import 'package:at_commons/at_commons.dart' show StoppedException;
import 'package:at_utils/at_utils.dart' show AtSignLogger;
import 'package:meta/meta.dart' show internal;

/// Ready-made composition of the same-atSign secret-sharing mixins, for
/// apps that don't want to mix them into their own classes.
///
/// ```dart
/// final sharing = AtClientSecretSharing.forClient(atClient);
/// await sharing.register();
/// await sharing.startListening();
/// sharing.receivedSecrets.listen((r) => ...);
/// ```
///
/// Prefer [AtClientSecretSharing.forClient] over the plain constructor: a
/// secret-sharing instance is this APKAM keypair's recipient identity (its
/// KEM enc keypair, registered key package, and envelope listener) plus its
/// [SecretStore]. Reusing one instance per [AtClient] lets every consumer (the
/// app and SDK-internal ones, e.g. the namespace-key provider, which conveys
/// its privates as secrets) share a single store and a single registration
/// rather than minting duplicate enc keypairs. (Correctness does not depend on
/// it — kpid-addressed envelopes converge idempotently via
/// [SecretStore.putIfNewer] — but a single instance avoids redundant
/// registration and double delivery.)
///
/// > A recipient key package is APKAM-signed by the enrollment that generated
/// > it and verified against that enrollment's `_apsk` before anything is
/// > sealed to it, but the atServer serves the `_apsk` too — so the
/// > **operator** of the atSign's own atServer is still inside the
/// > confidentiality boundary. Durable storage of received secrets is an
/// > app-supplied hook.
class AtClientSecretSharing
    with
        ApkamSigning,
        EnvelopeSigning,
        KeyPackageRegistration,
        PairwiseSecretSharing {
  static final Expando<AtClientSecretSharing> _instances =
      Expando('AtClientSecretSharing');

  /// The shared secret-sharing instance for [atClient], created on first
  /// call. [persistence] and [publicKeyCacheSettings] take effect only on
  /// the creating call; later calls return the cached instance unchanged
  /// (one [SecretStorePersistence] per APKAM keypair — see
  /// [SecretStore.persistence]).
  factory AtClientSecretSharing.forClient(
    AtClient atClient, {
    SecretStorePersistence? persistence,
    ({
      Duration cacheExpiry
    })? publicKeyCacheSettings = const (cacheExpiry: Duration(minutes: 5)),
  }) {
    var instance = _instances[atClient];
    if (instance == null) {
      instance = AtClientSecretSharing(atClient,
          publicKeyCacheSettings: publicKeyCacheSettings);
      instance.secretStore.persistence = persistence;
      _instances[atClient] = instance;
    }
    return instance;
  }

  @override
  final AtClient atClient;

  @override
  final AtSignLogger logger = AtSignLogger('AtClientSecretSharing');

  @override
  final ({Duration cacheExpiry})? publicKeyCacheSettings;

  /// Direct construction creates an independent instance with its own
  /// enc keypair. Use [forClient] unless that is what you want (tests,
  /// custom compositions).
  /// [PairwiseSecretSharing.perEnrollmentSecretRequestGate] starts null — fail
  /// closed — until a composition installs a resolver.
  AtClientSecretSharing(
    this.atClient, {
    this.publicKeyCacheSettings = const (cacheExpiry: Duration(minutes: 5)),
  });

  /// Completes when the start-up of the client that owns this instance has
  /// finished. Set by that client; null for an instance no client owns.
  @internal
  Future<void>? clientStartupComplete;

  /// Retires this enrollment's active key-establishment key of [algorithm],
  /// one of `SecretSharingAlgos.keyAlgos`, in its keyfile and in its
  /// published key package, once this client's start-up has finished.
  ///
  /// The wait lasts as long as the whole start-up, with no bound of its own,
  /// and only the instance [AtClientSecretSharing.forClient] returns for a
  /// client the SDK started waits: one built with the plain constructor acts
  /// at once, and leaves the client's own instance holding the key active
  /// until its next periodic sweep. A timeout on the returned future does not
  /// stop the retirement, which still acts once start-up finishes; asking
  /// again is safe. When the client has stopped, or stops while the call
  /// waits for start-up, the call throws a [StoppedException] having written
  /// and published nothing.
  ///
  /// The retired key stays in the key package marked retired, so nothing new
  /// is sealed to it, and its private half is kept, so what was already
  /// sealed to it still opens. A publish that fails throws, leaving the key
  /// retired in the keyfile, and asking again publishes the key package
  /// again; asking when no key of [algorithm] is active publishes the key
  /// package only when the published one differs from the keyfile or cannot
  /// be checked. Once the publish succeeds the call waits for any reload of
  /// the keys already running, then makes the client hold what is filed, and
  /// does not throw: a client that cannot load its keys again is warned about,
  /// and goes on holding the key active until its periodic sweep loads them.
  ///
  /// Throws a [StateError], having written and published nothing, when this
  /// client's own `keyEstablishmentAlgorithms` names [algorithm], when the key
  /// is the enrollment's last active one, when the client runs as the primary
  /// enrollment, or when its `AtKeysIo` cannot write its keys; an
  /// [ArgumentError] when this build has no such algorithm.
  ///
  /// A client's start-up adds a key for every algorithm its list names and
  /// the enrollment has no active key for, so the retirement holds only while
  /// every program that runs on this keyfile omits [algorithm] from its list.
  Future<void> retireKeyEstablishmentAlgorithm(String algorithm) =>
      KeyPackageMinting(atClient, holder: this).retireKeyEstablishmentAlgorithm(
          algorithm,
          startupComplete: clientStartupComplete,
          refuseIfStopped: _throwIfClientStopped);

  void _throwIfClientStopped() {
    throwIfStopped();
    if (atClient.isStopped) {
      throw StoppedException('the client of ${atClient.getCurrentAtSign()} '
          'has stopped');
    }
  }
}
