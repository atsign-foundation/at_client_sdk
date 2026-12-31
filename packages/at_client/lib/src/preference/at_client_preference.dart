import 'package:at_chops/at_chops.dart';
import 'package:meta/meta.dart' show internal, visibleForTesting;
import 'package:at_client/src/crypto/crypto_seam.dart';
import 'package:at_client/src/crypto/nskey/nskey_provider.dart'
    show NamespaceKeyUnavailableException;
import 'package:at_client/src/crypto/nskey/nskey_records.dart';
import 'package:at_client/src/client/pq_startup_gates.dart' show PqStartupGates;
import 'package:at_client/src/preference/posture_floor.dart'
    show raisedDataSigning, strongerOf;
import 'package:at_client/src/preference/notification_replay.dart';
import 'package:at_client/src/preference/pq_posture.dart';
import 'package:at_client/src/secret_sharing/algo_ids.dart';
import 'package:at_client/src/signing/envelope_signature.dart'
    show canSignEnvelopeWith;
import 'package:at_client/src/service/notification_service.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_client/src/preference/at_client_particulars.dart';

/// Class to hold attributes for client preferences.
/// Set the preferences for your application and pass it to `Atsign.open` or
/// `buildAtClient`.
class AtClientPreference {
  /// Never encrypt *new* data with the legacy (pre-post-quantum) provider:
  /// take a post-quantum path, or refuse the write.
  ///
  /// ⚠️ Set by [posture] alone — no constructor argument and no setter — and
  /// it overrides [allowLegacyCryptoFallback], which says the opposite.
  final bool disallowLegacyEncryption;

  /// How far into the post-quantum rollout this client runs — every rollout
  /// axis set as a group, and a floor an explicit axis may raise but not lower.
  ///
  /// ⚠️ An existing enrollment holding an authentication key weaker than this
  /// asks for is retrofitted at the next start, with no opt-out. An app that
  /// wants less names [PqPosture.legacy] rather than weakening an axis of a
  /// stronger posture, and is still raised to the floor its own key material
  /// sets.
  final PqPosture posture;

  /// Which of the post-quantum startup's steps this client runs, or null to
  /// let [posture] decide — every step when it configures post-quantum
  /// providers, none when it does not.
  ///
  /// A named set only turns steps off. A client whose posture configures no
  /// post-quantum providers, as the default [PqPosture.legacy] does, runs no
  /// step whatever set is named. When its keyfile raises its posture at
  /// start, the named set applies.
  ///
  /// ⚠️ Read once, by a startup the client's constructor fires unawaited, so
  /// naming a set here is the only way to change it: a set handed to a client
  /// that is already running cannot be applied, which is why
  /// [rolloutDifferencesFrom] reports it.
  @visibleForTesting
  final PqStartupGates? pqStartupGates;

  /// Which post-quantum startup steps this client's bootstrap runs: none
  /// when [posture] does not configure the post-quantum providers, else the
  /// set [pqStartupGates] names, else every step.
  ///
  /// The one home for that rule — a client reads this rather than deriving it,
  /// and it resolves [pqStartupGates] here because only this library may.
  @internal
  PqStartupGates get resolvedPqStartupGates => posture.configuresPqProviders
      ? (pqStartupGates ?? const PqStartupGates())
      : const PqStartupGates.inert();

  /// Which algorithms this client keeps an **active signing key** for — the
  /// keys that sign what its enrollment attests to, which is a different job
  /// from the APKAM authentication key that proves possession on a connection.
  ///
  /// ⚠️ Empty is not "unsigned": the enrollment signs with its APKAM
  /// authentication key, whose public half stays published as its signing key.
  final Set<SigningAlgoType> dataSigningKeyAlgorithms;

  /// The algorithm this client's APKAM **authentication** key is minted under
  /// when a retrofit names none — the key that proves possession on a
  /// connection, which only the atServer verifies.
  ///
  /// Not to be confused with [dataSigningKeyAlgorithms], which is what the
  /// enrollment signs *content* with and which every peer verifies.
  final SigningAlgoType authenticationKeyAlgorithm;

  /// The key-establishment algorithms this client will **seal to**, strongest
  /// first — which of a recipient's advertised keys it is willing to use, where
  /// [keyEstablishmentAlgorithms] is what this atSign publishes.
  ///
  /// ⚠️ Narrowing it is choosing to refuse: a recipient advertising only a
  /// dropped algorithm is refused rather than downgraded.
  final List<String> sealsToKeyAlgorithms;

  AtClientPreference(
      {this.posture = PqPosture.legacy,
      @visibleForTesting this.pqStartupGates,
      SigningAlgoType? authenticationKeyAlgorithm,
      Set<SigningAlgoType>? dataSigningKeyAlgorithms,
      List<String>? sealsToKeyAlgorithms,
      List<String>? keyEstablishmentAlgorithms})
      : disallowLegacyEncryption = posture.disallowLegacyEncryption,
        authenticationKeyAlgorithm =
            authenticationKeyAlgorithm ?? posture.authenticationKeyAlgorithm,
        dataSigningKeyAlgorithms = _signableOrRefuse(
            dataSigningKeyAlgorithms ?? posture.dataSigningKeyAlgorithms),
        sealsToKeyAlgorithms = _sealableOrRefuse(
            sealsToKeyAlgorithms ?? posture.sealsToKeyAlgorithms),
        keyEstablishmentAlgorithms = _advertisableOrRefuse(
            keyEstablishmentAlgorithms ?? posture.keyEstablishmentAlgorithms) {
    seedNamespaceKeys = posture.seedNamespaceKeys;

    // NOTE: in this body a bare parameter name is the caller's nullable value,
    // null exactly when the caller named none, while `this.`-qualified it is
    // the resolved field.

    if (this.dataSigningKeyAlgorithms.isEmpty &&
        this.authenticationKeyAlgorithm != SigningAlgoType.rsa2048) {
      throw ArgumentError.value(
          this.authenticationKeyAlgorithm,
          'authenticationKeyAlgorithm',
          'an enrollment holding no data signing key signs with its '
              'authentication key, and that key is what `_apsk` advertises — so '
              'it must be one the bare form can state, which is rsa2048. Give '
              'dataSigningKeyAlgorithms a member, or authenticate with rsa2048');
    }

    final asked = authenticationKeyAlgorithm;
    if (asked != null &&
        asked != posture.authenticationKeyAlgorithm &&
        SigningAlgoType.strongestOf(
                {asked, posture.authenticationKeyAlgorithm}) ==
            posture.authenticationKeyAlgorithm) {
      throw ArgumentError.value(
          asked,
          'authenticationKeyAlgorithm',
          'is weaker than ${posture.authenticationKeyAlgorithm.name}, which '
              'this posture names. A posture is a floor: name a posture that '
              'wants ${asked.name}, or PqPosture.legacy, which drives no '
              'upgrade beyond the floor its keyfile\'s key material sets');
    }
  }

  /// A copy of this preference raised to [floor]: [posture] as
  /// [PqPosture.raisedTo] raises it, [authenticationKeyAlgorithm] and
  /// [dataSigningKeyAlgorithms] the same way, and every other field, the
  /// never-raised [seedNamespaceKeys] among them, as it is. This preference
  /// itself when nothing is raised.
  @internal
  AtClientPreference raisedTo(PqPosture floor) {
    final raisedPosture = posture.raisedTo(floor);
    final authentication = strongerOf(
        authenticationKeyAlgorithm, floor.authenticationKeyAlgorithm);
    final dataSigning = raisedDataSigning(
        dataSigningKeyAlgorithms, floor.dataSigningKeyAlgorithms);
    if (identical(raisedPosture, posture) &&
        authentication == authenticationKeyAlgorithm &&
        identical(dataSigning, dataSigningKeyAlgorithms)) {
      return this;
    }
    return AtClientPreference(
        posture: raisedPosture,
        pqStartupGates: pqStartupGates,
        authenticationKeyAlgorithm: authentication,
        dataSigningKeyAlgorithms: dataSigning,
        sealsToKeyAlgorithms: sealsToKeyAlgorithms,
        keyEstablishmentAlgorithms: keyEstablishmentAlgorithms)
      // ignore: deprecated_member_use_from_same_package
      ..hiveStoragePath = hiveStoragePath
      ..cramSecret = cramSecret
      ..namespace = namespace
      ..rootDomain = rootDomain
      ..rootPort = rootPort
      ..networkTimeout = networkTimeout
      ..maxDataSize = maxDataSize
      ..syncRegex = syncRegex
      ..syncBatchSize = syncBatchSize
      ..syncPageLimit = syncPageLimit
      ..fileEncryptionChunkSize = fileEncryptionChunkSize
      ..monitorHeartbeatInterval = monitorHeartbeatInterval
      ..monitorHeartbeatResponseTimeout = monitorHeartbeatResponseTimeout
      ..monitorSilenceTimeout = monitorSilenceTimeout
      ..monitorAutoStart = monitorAutoStart
      ..expiryCheckTimeInterval = expiryCheckTimeInterval
      ..notificationReplay = notificationReplay
      ..atClientParticulars = atClientParticulars
      ..remoteLocalPref = remoteLocalPref
      ..crypto = crypto
      ..allowLegacyCryptoFallback = allowLegacyCryptoFallback
      ..seedNamespaceKeys = seedNamespaceKeys;
  }

  /// Where [other] would change what a **running** client does — one line per
  /// differing axis, empty when the two are interchangeable.
  ///
  /// Compared by value rather than identity, and only over the axes fixed at
  /// construction: the mutable [seedNamespaceKeys] and [crypto] are excluded.
  /// [pqStartupGates] is compared as named, whatever the posture, since a
  /// keyfile can raise a client to a posture at which the named set applies.
  List<String> rolloutDifferencesFrom(AtClientPreference other) {
    final differences = <String>[];

    void compare(String axis, Object? asked, Object? running) {
      if (asked != running) {
        differences.add('$axis (asked $asked, running $running)');
      }
    }

    compare('posture.writesPqByDefault', other.posture.writesPqByDefault,
        posture.writesPqByDefault);
    compare('posture.configuresPqProviders',
        other.posture.configuresPqProviders, posture.configuresPqProviders);
    compare('posture.keyExchangeMode', other.posture.keyExchangeMode.name,
        posture.keyExchangeMode.name);
    compare('pqStartupGates', other.pqStartupGates, pqStartupGates);
    compare('authenticationKeyAlgorithm', other.authenticationKeyAlgorithm.name,
        authenticationKeyAlgorithm.name);
    compare('disallowLegacyEncryption', other.disallowLegacyEncryption,
        disallowLegacyEncryption);
    // NOTE: order is meaning in both lists — it picks the algorithm — so they
    // are compared as strings rather than as sets.
    compare('sealsToKeyAlgorithms', '${other.sealsToKeyAlgorithms}',
        '$sealsToKeyAlgorithms');
    compare('keyEstablishmentAlgorithms', '${other.keyEstablishmentAlgorithms}',
        '$keyEstablishmentAlgorithms');

    final asked = other.dataSigningKeyAlgorithms;
    final running = dataSigningKeyAlgorithms;
    if (asked.length != running.length || !asked.containsAll(running)) {
      // NOTE: rendered strongest-first because a Set iterates in insertion
      // order, so two equal sets would otherwise print differently.
      String spell(Set<SigningAlgoType> algorithms) =>
          '{${SigningAlgoType.strongestFirst.where(algorithms.contains).map((a) => a.name).join(', ')}}';
      differences.add('dataSigningKeyAlgorithms (asked ${spell(asked)}, '
          'running ${spell(running)})');
    }
    return differences;
  }

  /// [algorithms] unmodifiable, or an [ArgumentError] naming the first member
  /// this build cannot seal under.
  ///
  /// Unmodifiable because the check runs once, and a list the caller retains
  /// would otherwise be a way past it.
  static List<String> _sealableOrRefuse(List<String> algorithms) {
    for (final algorithm in algorithms) {
      if (!SecretSharingAlgos.keyAlgos.contains(algorithm)) {
        throw ArgumentError.value(algorithm, 'sealsToKeyAlgorithms',
            'this build seals to ${SecretSharingAlgos.keyAlgos.join(', ')}');
      }
    }
    return List.unmodifiable(algorithms);
  }

  /// [algorithms] unmodifiable, or an [ArgumentError] — naming the first
  /// member this build cannot mint a key for, or refusing an empty list.
  ///
  /// Empty is refused where [_sealableOrRefuse] permits it: a client that seals
  /// to nothing writes to nobody, while an atSign advertising nothing can
  /// **receive** nothing and looks like a working enrollment that silently
  /// never gets its data.
  static List<String> _advertisableOrRefuse(List<String> algorithms) {
    if (algorithms.isEmpty) {
      throw ArgumentError.value(
          algorithms,
          'keyEstablishmentAlgorithms',
          'an atSign advertising no key-establishment key can receive nothing '
              'sealed to it. Name at least one of '
              '${SecretSharingAlgos.keyAlgos.join(', ')}');
    }
    for (final algorithm in algorithms) {
      if (!SecretSharingAlgos.keyAlgos.contains(algorithm)) {
        throw ArgumentError.value(algorithm, 'keyEstablishmentAlgorithms',
            'this build mints ${SecretSharingAlgos.keyAlgos.join(', ')}');
      }
    }
    return List.unmodifiable(algorithms);
  }

  /// [algorithms] unmodifiable, or an [ArgumentError] naming the first member
  /// this build produces no envelope signature for.
  ///
  /// Unmodifiable because the field is only as final as its contents: an app
  /// holding the set it passed could otherwise add an algorithm afterwards and
  /// get past the check.
  static Set<SigningAlgoType> _signableOrRefuse(
      Set<SigningAlgoType> algorithms) {
    for (final algorithm in algorithms) {
      if (!canSignEnvelopeWith(algorithm)) {
        final signable = SigningAlgoType.strongestFirst
            .where(canSignEnvelopeWith)
            .map((signableAlgorithm) => signableAlgorithm.name)
            .join(', ');
        throw ArgumentError.value(algorithm.name, 'dataSigningKeyAlgorithms',
            'this build signs under $signable');
      }
    }
    return Set.unmodifiable(algorithms);
  }

  /// Read by nothing in at_client, which opens a client only on the
  /// [AtClientStorage] it is given. at_client_flutter's flows and dialogs
  /// still read it when an app gives them no storage.
  @Deprecated('at_client ignores this: pass an AtClientStorage, such as '
      'HiveAtClientStorage(atSign: ..., storagePath: ..., '
      'closedByClient: true) for the same store. Removed in 5.0.0.')
  String? hiveStoragePath;

  /// The atSign's CRAM secret, read by a `RemoteSecondary` built without an
  /// `AtKeysIo`; a client authenticates from its `AtKeysIo` and ignores it.
  String? cramSecret;

  /// Specifies the namespace of an app.
  String? namespace;

  /// Domain of the root server. Defaults to root.atsign.org
  String rootDomain = 'root.atsign.org';

  /// Port of the root server. Defaults to 64
  int rootPort = 64;

  /// The process-wide default network timeout: the timeout for each network
  /// operation the SDK makes, such as a connect, an atDirectory lookup, or the
  /// wait for a response's next bytes. One SDK call can make several in
  /// sequence, so its wall-clock can be a multiple of this. When set on the
  /// `AtClientPreference` used to create an `AtClient`, it becomes
  /// `AtNetworkTimeouts.defaultTimeout` for the whole process (capped at
  /// `AtNetworkTimeouts.maxAllowed`, 60s). When null, the existing default
  /// (30s) applies.
  Duration? networkTimeout;

  /// The maximum size of the value that a secondary server can store.
  /// A command longer than [maxDataSize] throws [BufferOverFlowException]; a
  /// notify whose sealed value is longer is refused in its result, and no
  /// `notify:` is sent. Lengths are counted in UTF-16 code units, not bytes:
  /// text outside ASCII is up to three times as many bytes on the wire as it
  /// is counted here.
  int maxDataSize = 10230000;

  /// regex to perform sync
  String? syncRegex;

  /// Number of keys to batch for sync to secondary server
  int syncBatchSize = 5;

  /// The number of keys to pull from cloud secondary to local secondary in a single call.
  int syncPageLimit = 25;

  /// Default chunk size for file encryption and decryption
  int fileEncryptionChunkSize = 4096;

  /// The NotificationService maintains a connection which monitors for new
  /// notifications being delivered from the atServer. Because network weather
  /// is real, and because it is generally essential for client programs to
  /// receive notifications consistently, a heartbeat `no-op` command is sent
  /// to the atServer periodically, at this interval
  Duration monitorHeartbeatInterval = Duration(seconds: 59);

  /// When a heartbeat is sent by the notifications monitor, we wait for this
  /// length of time to receive a response. If no response is received, then
  /// the connection is closed, and the notifications monitor will reconnect.
  ///
  /// See also [monitorHeartbeatInterval]
  Duration monitorHeartbeatResponseTimeout = Duration(seconds: 10);

  /// How long the notifications monitor tolerates a connection that answers
  /// heartbeats while delivering nothing, before rebuilding it.
  ///
  /// A heartbeat proves the socket is alive, not that notifications are still
  /// arriving on it; without this a client can sit reporting
  /// [NotificationListenerState.listening] while permanently deaf. The
  /// atServer writes a stats notification to every monitor connection on its
  /// own timer, so a healthy connection is never silent for long.
  ///
  /// [Duration.zero] turns the check off, which is what an atServer
  /// configured to send no stats notifications needs - against one of those,
  /// silence is normal and this would rebuild a healthy connection.
  Duration monitorSilenceTimeout = Duration(seconds: 60);

  /// - when true, then the notifications monitor will be started either the
  /// first time that [NotificationService.subscribe] is called by the
  /// application code, or 30 seconds after creation of the
  /// [NotificationService] if there have been no subscriptions.
  /// - when false, then the notifications monitor
  /// will not be started until explicitly requested to do so by the
  /// application calling [NotificationService.startListening]
  bool monitorAutoStart = true;

  /// Time interval for the scheduled task that removes expired keys from local keyStore
  ///
  /// Please provide duration ONLY in minutes e.g. Duration(minutes: x) [x should be between 1 and 59]
  Duration expiryCheckTimeInterval = Duration(minutes: 10);

  /// Where the monitor's notification replay starts.
  /// Defaults to [NotificationReplay.resume]: the last notification the store
  /// holds, or the service's creation time when it holds none. Notifications
  /// are not a history: keep history in records.
  ///
  /// Notifications received since the notification service was created are
  /// delivered once under every policy, including any that arrived before
  /// the monitor connected.
  ///
  /// The service reads this once, when it first resolves its start. Changing
  /// it afterwards does not affect that service; build a new notification
  /// service to change policy.
  NotificationReplay notificationReplay = const NotificationReplay.resume();

  /// Alias of [notificationReplay]. Reads false only for connect. Setting false
  /// selects connect; setting true selects resume only when the policy is
  /// connect.
  @Deprecated('Set notificationReplay instead. '
      'Use NotificationReplay.connect() for false and resume() for true.')
  bool get fetchOfflineNotifications =>
      notificationReplay != const NotificationReplay.connect();

  @Deprecated('Set notificationReplay instead. '
      'Use NotificationReplay.connect() for false and resume() for true.')
  set fetchOfflineNotifications(bool value) {
    if (!value) {
      notificationReplay = const NotificationReplay.connect();
    } else if (notificationReplay == const NotificationReplay.connect()) {
      notificationReplay = const NotificationReplay.resume();
    }
  }

  AtClientParticulars atClientParticulars = AtClientParticulars();

  /// Where a get, getMeta, put, putMeta, delete or key scan goes when the
  /// call leaves `useRemoteAtServer` unset: local storage, which sync keeps in
  /// step with the atServer, or the atServer itself.
  ///
  /// A `local:` key always stays on the device, an uncached key another
  /// Atsign owns is always looked up on the atServer, and a notification
  /// always goes to the atServer, whatever this says.
  RemoteLocalPref remoteLocalPref = RemoteLocalPref.localOnly;

  /// Configures the crypto providers used for encrypted puts and reads.
  ///
  /// The default, [CryptoConfig.eraDefault], resolves to the client's era
  /// default, chosen by its [PqPosture], as [CryptoConfig.forClient] describes.
  /// Assign a config only to register a custom provider or to hold a named
  /// config deliberately.
  ///
  /// ⚠️ Assigning a config that registers a [pqCryptoProviderIds] provider is
  /// refused when [posture] configures none, and the check runs at assignment
  /// only — [CryptoConfig.providers] is held by reference.
  CryptoConfig get crypto => _crypto;

  set crypto(CryptoConfig config) {
    if (!posture.configuresPqProviders) {
      final refused =
          config.providers.map((p) => p.id).where(pqCryptoProviderIds.contains);
      if (refused.isNotEmpty) {
        throw ArgumentError.value(
            refused.join(', '),
            'crypto',
            'this preference runs a posture that configures no post-quantum '
                'providers, and this config registers them. A client cannot '
                'both stand in for a build that predates these schemes and be '
                'given them. Name a posture that configures them, or a config '
                'that does not register them');
      }
    }
    _crypto = config;
  }

  CryptoConfig _crypto = const CryptoConfig.eraDefault();

  /// Whether a write that cannot go out under [crypto]'s scheme may fall back
  /// to legacy encryption instead of failing with
  /// [NamespaceKeyUnavailableException].
  ///
  /// ⚠️ Off by default: the fallback is a silent downgrade to RSA, and it is
  /// forward-only — the first write after the destination publishes a key is
  /// post-quantum, but records already written under it stay legacy-encrypted.
  bool allowLegacyCryptoFallback = false;

  /// Whether this client mints and publishes namespace keys at start.
  ///
  /// Defaulted from [posture] and assignable afterwards, unlike the axes fixed
  /// at construction; minting publishes a permanent, discoverable record.
  bool seedNamespaceKeys = false;

  /// Which key-establishment algorithms this atSign **mints and advertises** —
  /// ids from [SecretSharingAlgos.keyAlgos], strongest-preferred first, where
  /// [sealsToKeyAlgorithms] is which of a recipient's this client will use.
  ///
  /// ⚠️ The first entry is the one anything minting a single key takes, so
  /// reordering changes what a new enrollment, an activation or a retrofit
  /// mints, and nothing for an enrollment that already holds its keys.
  /// Dropping an entry retires nothing: the enrollment's key package goes on
  /// offering that key until a program retires it with
  /// `AtClientSecretSharing.retireKeyEstablishmentAlgorithm`, and a namespace
  /// key goes on offering it until a client whose list omits it rotates the
  /// namespace key.
  final List<String> keyEstablishmentAlgorithms;
}

/// Where an operation goes when the call leaves `useRemoteAtServer` unset;
/// see [AtClientPreference.remoteLocalPref].
enum RemoteLocalPref {
  /// The default - operate on local storage, and rely on the background
  /// sync processing to push changes to the remote atServer.
  localOnly,

  /// Send the operation to the atServer, without reading or writing local
  /// storage for it; sync, when it runs, still pulls the change into local
  /// storage. A call that sets `useRemoteAtServer` to false still uses local
  /// storage.
  remoteOnly,
}
