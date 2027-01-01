import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:at_chops/at_chops.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_functional_test/src/at_keys_initializer.dart';
import 'package:at_functional_test/src/functional_storage.dart';
import 'package:crypto/crypto.dart';
import 'package:at_auth/at_auth.dart'
    show AtAuthSession, AtKeysIo, authenticatorFor;
import 'package:at_lookup/at_lookup.dart' show AtLookUp;
import 'package:at_client/at_client_io.dart';
import 'package:at_client/src/client/pq_startup_gates.dart' show PqStartupGates;
import 'package:at_client/src/crypto/nskey/nskey_records.dart'
    show nskeyMintLockKey;
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_commons/at_builders.dart'
    show DeleteVerbBuilder, LLookupVerbBuilder, ScanVerbBuilder;

import 'package:at_demo_data/at_demo_data.dart';
import 'package:test/test.dart';

/// Legacy in every axis but with the post-quantum providers configured — the
/// combination the post-quantum tests in this pack need, and one no deployment
/// should have.
///
/// Deliberately not one of `PqPosture`'s named constants: the rollout ladder
/// does not offer it as a stage.
final legacyPlusPqProviders = PqPosture(
  authenticationKeyAlgorithm: PqPosture.legacy.authenticationKeyAlgorithm,
  dataSigningKeyAlgorithms: PqPosture.legacy.dataSigningKeyAlgorithms,
  seedNamespaceKeys: PqPosture.legacy.seedNamespaceKeys,
  keyExchangeMode: PqPosture.legacy.keyExchangeMode,
  writesPqByDefault: PqPosture.legacy.writesPqByDefault,
  configuresPqProviders: true,
  disallowLegacyEncryption: PqPosture.legacy.disallowLegacyEncryption,
  mintLegacyMaterial: PqPosture.legacy.mintLegacyMaterial,
  sealsToKeyAlgorithms: PqPosture.legacy.sealsToKeyAlgorithms,
  keyEstablishmentAlgorithms: PqPosture.legacy.keyEstablishmentAlgorithms,
);

/// Waits until [notifications] reports a listening monitor on BOTH of its
/// public signals: `currentListenerStateStream` has emitted `listening`, and
/// `currentListenerState` reads `listening`.
///
/// `subscribe()` returns long before the monitor's socket has connected,
/// authenticated and written `monitor:`, and the atServer's inbound stream is
/// a broadcast with no backlog - so a notification created in that window is
/// never delivered on that connection and the send still reports `delivered`.
/// A gate is therefore mandatory before notifying anything.
///
/// Requiring both is what makes it a gate rather than a glimpse: the stream
/// is where the transition is observable, and the state is what a caller
/// reads afterwards. An emission followed by an immediate drop would satisfy
/// the stream alone.
///
/// ⚠️ What this proves is that at_lookup got `monitor:` out without error,
/// NOT that the atServer registered it - the atServer answers `monitor:` with
/// nothing at all, so no client can currently tell the two apart. Accepted
/// deliberately (gkc, 2026-09-10) rather than keep paying for the gate that
/// was sufficient: waiting for a notification to actually arrive, where the
/// only guaranteed one is the atServer's stats tick every 15s, cost ~7.5s a
/// time and was the largest single cost in this pack. Nothing here depends on
/// an atServer version: `listening` means the same against every one of them.
/// What would turn this back into a proof is an atServer that answers
/// `monitor:` at all.
/// The mint lock ttl a live test takes in place of the production two minutes.
///
/// A holder deletes its mint lock only with at least 60 seconds of its lease
/// left, and this is under that. So after a mint takes the lock, a rotation of
/// the same namespace is refused until the ttl lapses. A test that rotates
/// deletes the lock with [releaseMintLock], or waits it out with
/// [waitOutMintLock] when the lapse is what it tests.
///
/// NOTE: it must outlast a whole cold-start mint on a runner several times
/// slower than usual, because the holder carries the lock's lease and abandons
/// rather than publishing once the ttl has elapsed.
const liveMintLockTtl = Duration(seconds: 15);

/// What each enrollment listed for a namespace adds to a live test's mint
/// lock, for each key a conveyance carries and each conveyance the lock
/// reserves, when the mint conveys before it publishes.
///
/// A mint or a rotation reserves two conveyances and an add one, so a
/// rotation of one key may spend up to a second per listed enrollment on the
/// conveyance that runs before the holder's lease is spent.
const liveMintLockBudgetPerMember = Duration(milliseconds: 500);

/// Waits until the atServer no longer holds the mint lock on [namespace] of
/// [client]'s atSign, for up to [timeout] whatever ttl it was taken with,
/// reading it as [client].
///
/// Throws a [TimeoutException] if the lock is still held after [timeout], and
/// rethrows any failure to read it other than the record being absent.
Future<void> waitOutMintLock(AtClient client, String namespace,
    {Duration timeout = const Duration(seconds: 60)}) async {
  final lock = nskeyMintLockKey(client.getCurrentAtSign()!, namespace);
  final remote = client.getRemoteSecondary()!;
  final waited = Stopwatch()..start();
  while (true) {
    try {
      // NOTE: an expired record answers `data:null`, so this needs an
      // atServer from c3.16.2 or p3.16.5 on, where an expired lock stops
      // refusing a create at once.
      final answer =
          await remote.executeVerb(LLookupVerbBuilder()..atKey = lock);
      if (answer == 'data:null') return;
    } on KeyNotFoundException {
      return;
    }
    if (waited.elapsed >= timeout) {
      throw TimeoutException(
          'the atServer still holds the mint lock $lock after '
          '${waited.elapsed}',
          timeout);
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
}

/// Deletes the mint lock on [namespace] of [client]'s atSign from the
/// atServer, as [client], and returns once the atServer no longer holds it.
///
/// The delete is forced, because the lock is immutable, and leaves no commit
/// entry, as the lock's own write leaves none.
///
/// The caller must know the mint or rotation that took the lock has finished:
/// deleting the lock of one still running lets a second writer in. Throws a
/// [StateError] if the atServer holds no lock there: the caller named the
/// wrong client or namespace, or the lock's holder already deleted it, as one
/// does with a lease of 60 seconds or more.
Future<void> releaseMintLock(AtClient client, String namespace) async {
  final lock = nskeyMintLockKey(client.getCurrentAtSign()!, namespace);
  String? held;
  try {
    held = await client
        .getRemoteSecondary()!
        .executeVerb(LLookupVerbBuilder()..atKey = lock);
  } on KeyNotFoundException {
    held = null;
  }
  if (held == null || held == 'data:null') {
    throw StateError('the atServer holds no mint lock $lock to release');
  }
  await client.getRemoteSecondary()!.executeVerb(DeleteVerbBuilder()
    ..atKey = lock
    ..force = true
    ..noCommit = true);
  await waitOutMintLock(client, namespace,
      timeout: const Duration(seconds: 5));
}

Future<void> awaitMonitorListening(NotificationServiceImpl notifications,
    {Duration timeout = const Duration(seconds: 60)}) async {
  bool stateIsListening() =>
      notifications.currentListenerState ==
      NotificationListenerState.listening;

  final reached = Completer<void>();
  // Attached BEFORE the state is read, so a transition landing between the
  // two is caught here rather than waited for forever.
  final sub = notifications.currentListenerStateStream.listen((state) {
    if (state == NotificationListenerState.listening &&
        stateIsListening() &&
        !reached.isCompleted) {
      reached.complete();
    }
  });
  try {
    // Already listening: the emission happened before this call, and the
    // state is the durable half of the same fact.
    if (stateIsListening()) return;
    await reached.future.timeout(timeout,
        onTimeout: () => throw StateError(
            'the monitor never reached `listening` within $timeout, so '
            'at_lookup never got `monitor:` out; notifying now would repeat '
            'the race this gate exists to close'));
  } finally {
    await sub.cancel();
  }
}

/// A key's latest entry in an atServer's commit log.
typedef ServerCommitEntry = ({int? commitId, String operation});

class TestUtils {
  static AtSignLogger logger = AtSignLogger(' TestUtils ');

  /// Root server port for the virtualenv under test. Defaults to 64; a
  /// base-port virtualenv (set VIRTUALENV_BASE_PORT, e.g. via runLocal.sh)
  /// puts the root server at the base port itself.
  /// Where this pack's atServers are found.
  static AtRootDomain get rootDomain =>
      AtRootDomain('vip.ve.atsign.zone', rootServerPort);

  /// A session for an enrollment request on [atSign]: where its atServer is
  /// looked up, and the store the keys the submission mints are filed in
  /// once approved, in memory unless [keys] says otherwise.
  static AtAuthSession enrollmentSession(String atSign, {AtKeysIo? keys}) =>
      AtAuthSession(
          atSign: atSign,
          rootDomain: rootDomain,
          atKeysIo: keys ?? InMemoryAtKeysIo());

  /// A connection to [atSign]'s atServer that authenticates as nothing;
  /// the caller closes it.
  static AtLookUp unauthenticatedLookUp(String atSign) =>
      secureSocketLookUps()(
          atSign: atSign, rootDomain: rootDomain, authenticator: null);

  /// A connection to [atSign]'s atServer that authenticates as
  /// [enrollmentId] with the keypair [keys] holds for it, or as the
  /// enrollment the keys name when none is given; the caller closes it.
  static AtLookUp lookUpAs(String atSign, AtKeys keys,
          {String? enrollmentId}) =>
      secureSocketLookUps()(
          atSign: atSign,
          rootDomain: rootDomain,
          authenticator: authenticatorFor(
              InMemoryAtKeysIo.holding(atSign, keys), atSign,
              enrollmentId: enrollmentId));

  /// The atDirectory this pack's atServers are found through, asked over
  /// TLS, for a client to remember its answers in.
  static SecondaryAddressFinder get atDirectory =>
      CacheableSecondaryAddressFinder(
          rootDomain.rootDomain, rootDomain.rootPort);

  static int get rootServerPort =>
      int.tryParse(Platform.environment['VIRTUALENV_BASE_PORT'] ?? '') ?? 64;

  static FunctionalStorage? _storage;

  /// Names this test file, giving its clients storage no other file opens.
  ///
  /// Call once, first thing in `main()`. A `tearDownAll` registered here stops
  /// every client still running in the isolate and then closes every bundle
  /// it handed out, since these bundles are borrowed and a client only
  /// detaches from them.
  static void isolateStorage(String testFile) {
    final storage = FunctionalStorage(testFile);
    _storage = storage;
    tearDownAll(() async {
      // NOTE: a client stopped after its store closed keeps syncing into
      // `Box not found` until the isolate dies, so stop before closing.
      for (final client in List.of(AtClientImpl.atClientInstanceMap.values)) {
        await client.stop();
      }
      await storage.closeAll();
      if (identical(_storage, storage)) _storage = null;
    });
  }

  /// This file's storage. Throws rather than falling back to a shared one:
  /// silently sharing is what [isolateStorage] exists to stop.
  static FunctionalStorage get storage =>
      _storage ??
      (throw StateError('this test file has not called '
          'TestUtils.isolateStorage(<file name>) at the top of main(), so it '
          'has no storage of its own'));

  /// The bundle every client this file builds for [atSign] shares.
  static AtClientStorage storageFor(String atSign) => storage.forAtSign(atSign);

  /// A bundle for a second live principal on [atSign] — an enrolled client
  /// running beside the owner client that approved it. See
  /// [FunctionalStorage.forPrincipal] for why a retrofit does NOT come here.
  static AtClientStorage storageForPrincipal(String atSign, String label) =>
      storage.forPrincipal(atSign, label);

  /// Whatever `AtClientPreference` currently defaults its posture to.
  ///
  /// For the tests whose subject IS that default, and only those: it follows
  /// the SDK, so a release moving the default moves what such a test
  /// exercises.
  static PqPosture get sdkDefaultPosture => AtClientPreference().posture;

  /// The startup steps a post-quantum client in this pack runs when its test
  /// names none: every step except the start-time root step.
  ///
  /// ⚠️ That step mints a root on an atSign that has none, into the keyfile
  /// the client opened on. Most files here open a shared atSign on a keyfile
  /// that dies with the file, which would leave every later file a root whose
  /// private nobody holds. A test about that step names its gates.
  static const packStartupGates = PqStartupGates(anchorOwnKeys: false);

  /// A preference for [atsign] at [posture], carrying no storage path: what
  /// opens the store is the bundle passed to `open`, so a call site that
  /// forgets one fails loudly there rather than quietly opening the shared
  /// directory.
  ///
  /// [keyEstablishmentAlgorithms] is what this atSign mints and advertises;
  /// [sealsToKeyAlgorithms] is the order in which, as a sender, it picks among
  /// the keys a recipient advertises.
  ///
  /// [pqStartupGates] defaults to [packStartupGates] at a posture that
  /// configures the post-quantum providers.
  ///
  /// ⚠️ One atSign in one process holds one posture: every axis here is final
  /// at construction and [initAtClient] refuses a preference differing from
  /// the running client's, so two tests sharing an atSign share a posture.
  static AtClientPreference getPreference(String atsign,
      {required PqPosture posture,
      SigningAlgoType? authenticationKeyAlgorithm,
      Set<SigningAlgoType>? dataSigningKeyAlgorithms,
      List<String>? keyEstablishmentAlgorithms,
      List<String>? sealsToKeyAlgorithms,
      PqStartupGates? pqStartupGates}) {
    var preference = AtClientPreference(
        posture: posture,
        pqStartupGates: pqStartupGates ??
            (posture.configuresPqProviders ? packStartupGates : null),
        authenticationKeyAlgorithm: authenticationKeyAlgorithm,
        dataSigningKeyAlgorithms: dataSigningKeyAlgorithms,
        keyEstablishmentAlgorithms: keyEstablishmentAlgorithms,
        sealsToKeyAlgorithms: sealsToKeyAlgorithms);
    preference.rootDomain = 'vip.ve.atsign.zone';
    preference.rootPort = rootServerPort;
    preference.notificationReplay = const NotificationReplay.resume();
    return preference;
  }

  static String generatePKAMDigest(String atSign, String challenge) {
    var privateKey = pkamPrivateKeyMap[atSign]!;
    privateKey = privateKey.trim();
    challenge = challenge.trim();
    var sign = RsaSignatureAlgo.rsa2048().signBytesSync(
        Uint8List.fromList(utf8.encode(challenge)),
        secretKey: base64Decode(privateKey));
    return base64Encode(sign);
  }

  static String generateCramDigest(String atSign, String challenge) {
    var cramSecret = cramKeyMap[atSign];
    var combo = '$cramSecret$challenge';
    var bytes = utf8.encode(combo);
    var digest = sha512.convert(bytes);
    return digest.toString();
  }

  /// Builds this file's client for [currentAtSign] in [namespace] at
  /// [posture], with its encryption keys loaded, and makes it the current
  /// client of the process-wide manager.
  ///
  /// The client opens on [atKeysIo], or on the demo atSign's credentials
  /// held in memory with none; a store handed in that holds no credential is
  /// given the demo atSign's, so a test keeps what the client files there
  /// and the client authenticates from the same store. A [preference] built
  /// at a different
  /// posture is refused rather than silently winning; [storage] is for a
  /// caller with no file-level bundle, such as a child isolate, where
  /// [isolateStorage]'s static is null.
  ///
  /// The same atSign already current is kept, with its preference reset;
  /// passing [atKeysIo] rebuilds it, since a client's key source is fixed at
  /// construction. Another atSign current is stopped first, as switching
  /// always has, and so is any client already running as the principal the
  /// keys name, since `open` refuses a second one.
  static Future<AtClientManager> initAtClient(
      String currentAtSign, String namespace,
      {required PqPosture posture,
      AtClientPreference? preference,
      AtKeysIo? atKeysIo,
      AtClientStorage? storage}) async {
    // NOTE: `shout` hides `warning`, the level at which a notification dropped
    // in the delivery loop logs, making a drop and a non-arrival print the same
    // nothing. A test wanting the monitor's frame-by-frame detail must set
    // `finest` AFTER this call, which resets the level.
    AtSignLogger.root_level = 'info';
    if (preference != null && preference.posture != posture) {
      throw ArgumentError(
          'the supplied AtClientPreference for $currentAtSign was built at a '
          'different posture from the one named here. Every posture axis is '
          'final at construction, so this call cannot reconcile them — name '
          'the posture the preference was built with, or build it at the '
          'posture you want.');
    }
    preference ??= TestUtils.getPreference(currentAtSign, posture: posture);
    // The client reads its namespace off its preference, so a preference
    // built without one is given this call's before it reaches the client.
    preference.namespace ??= namespace;
    final manager = AtClientManager.getInstance();
    final loader = AtEncryptionKeysLoader.getInstance();

    final current = currentClientOf(manager);
    if (current != null &&
        current.getCurrentAtSign() == currentAtSign &&
        atKeysIo == null &&
        !current.isStopped) {
      // Some other test may have messed with the preferences. setPreferences
      // refuses a preference whose rollout axes differ from the running
      // client's.
      current.setPreferences(preference);
      await loader.setEncryptionKeys(current, currentAtSign);
      return manager;
    }

    await current?.stop();
    final keys = atKeysIo ??
        InMemoryAtKeysIo.holding(
            currentAtSign, loader.createAtKeysFromDemoKeys(currentAtSign));
    await seedIfCredentialless(currentAtSign, keys);
    await stopClientRunningAs(currentAtSign, keys);
    final client = await Atsign(currentAtSign).open(
        keys: keys,
        preference: preference,
        lookUps: secureSocketLookUps(),
        secondaryAddressFinder: TestUtils.atDirectory,
        namespace: namespace,
        storage: storage ?? storageFor(currentAtSign));
    manager.use(client);
    client.setPreferences(preference);
    // To setup encryption keys
    await loader.setEncryptionKeys(client, currentAtSign);
    return manager;
  }

  /// The manager's current client, or null while it holds none:
  /// `AtClientManager.atClient` throws rather than answering null.
  static AtClient? currentClientOf(AtClientManager manager) {
    try {
      return manager.atClient;
    } on StateError {
      return null;
    }
  }

  /// Files the demo atSign's credentials into [keys] when it holds none, or
  /// holds nothing at all: a test hands in a store of its own to keep what
  /// the client files there, and the client authenticates from that same
  /// store. Whatever the store already holds is kept.
  static Future<void> seedIfCredentialless(String atSign, AtKeysIo keys) async {
    if (keys is! WrittenAtKeysIo) return;
    final demo = AtEncryptionKeysLoader.getInstance().createAtKeysFromDemoKeys(
        atSign);
    final AtKeys held;
    try {
      held = await keys.read(atSign);
    } on Exception {
      await keys.write(atSign, demo);
      return;
    }
    if (held.holdsAuthenticationMaterial && held.encryptionKeyPair != null) {
      return;
    }
    final demoApkam = demo.authenticationKeyPairFor(null)!;
    final demoEncryption = demo.encryptionKeyPair!;
    await keys.update(Atsign(atSign), (stored) {
      if (stored.authenticationKeyPairFor(null) == null) {
        stored.fileLegacyMaterial(
            apkamPublicKey: demoApkam.publicKey,
            apkamPrivateKey: demoApkam.privateKey);
      }
      if (stored.encryptionKeyPair == null) {
        stored.fileLegacyMaterial(
            encryptionPublicKey: demoEncryption.atPublicKey.publicKey,
            encryptionPrivateKey: demoEncryption.atPrivateKey.privateKey);
      }
      if (stored.selfEncryptionKey == null) {
        stored.fileLegacyMaterial(
            selfEncryptionKey: demo.selfEncryptionKey!.key);
      }
      return true;
    });
  }

  /// Stops any client of [atSign] running as the principal [keys] name, so a
  /// client opened on [keys] replaces it rather than being refused.
  static Future<void> stopClientRunningAs(String atSign, AtKeysIo keys) async {
    final principal = (await keys.read(atSign)).enrollmentToAuthenticateAs();
    for (final live in AtClientImpl.liveClientsFor(atSign)) {
      if (live.enrollmentId == principal) await live.stop();
    }
  }

  static String formatCommand(String command) {
    if (!command.contains('\n')) return '$command\n';
    return command;
  }

  /// The latest entry the atServer's commit log holds for each key matching
  /// [regex], by full key name. A deleted key's operation is `-`.
  static Future<Map<String, ServerCommitEntry>> serverCommitEntries(
      AtClient client, String regex) async {
    final command = (ScanVerbBuilder()
          ..commitLog = true
          ..regex = regex)
        .buildCommand();
    final response =
        await client.getRemoteSecondary()!.executeCommand(command, auth: true);
    final entries =
        jsonDecode(response!.replaceFirst(RegExp('^data:'), '')) as List;
    return {
      for (final entry in entries.cast<Map<String, dynamic>>())
        entry['atKey'] as String: (
          commitId: entry['commitId'] as int?,
          operation: entry['operation'] as String,
        ),
    };
  }

  static Future<String?> executeCommandAndParse(AtClient? client, command,
      {bool auth = false, RemoteSecondary? remoteSecondary}) async {
    remoteSecondary ??= client?.getRemoteSecondary();
    command = formatCommand(command);
    logger.info('SENDING: $command');
    String? response = await remoteSecondary?.executeCommand(
      command,
      auth: auth,
    );
    logger.info('RECEIVED: $response');
    return response?.replaceFirst('data:', '');
  }
}
