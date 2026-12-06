import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_lookup/at_lookup.dart' show AtLookupMuxable;

import '../exceptions.dart';
import 'portal_session.dart';
import 'session_queue.dart';

/// Thrown by [openOnline] when a client for the atSign as the same enrollment
/// is already live in this process. A [StateError], so a Dart caller of
/// `portalSession` sees the same type as ever; the bridge maps this type, and
/// no other `StateError`, to `already_open`.
class AlreadyOpenSessionError extends StateError {
  AlreadyOpenSessionError(String atSign)
      : super('a session for $atSign as this enrollment is already open');
}

/// Opens the client for [atSign] as [enrollmentId], on [lookUp]: the
/// connection that already authenticated as it. The client takes over
/// [lookUp], reads its @keys from [keysIo] and persists every change through
/// it.
///
/// Stopping the client stops [lookUp] and leaves [keysIo] open: whoever built
/// it closes it.
///
/// The client has in-memory storage, reads and writes go to the atServer
/// ([RemoteLocalPref.remoteOnly]), the monitor is off, and every other
/// connection runs over [transport]. It throws as `Atsign.open` does, and
/// throws a [PortalSessionOfflineException], after stopping the client, when
/// it did not come online. Opens for one atSign as one enrollment run one at
/// a time, with those of `portalSession`.
Future<AtClient> openSession({
  required AtLookupMuxable lookUp,
  required String atSign,
  required String enrollmentId,
  required WrittenAtKeysIo keysIo,
  required String app,
  required SessionTransport transport,
}) {
  final normalized = atSign.toAtsign();
  return queuedOpen(
      openLock(normalized, enrollmentId),
      () => openOnline(
          atSign: normalized,
          app: app,
          keys: keysIo,
          transport: transport,
          atLookUp: lookUp,
          logger: 'openSession'));
}

/// Builds the client for [atSign] on [keys] and [transport], with in-memory
/// storage, and returns it once online; shared by [openSession] and
/// `portalSession`. [prefs] defaults to a remote-only, monitor-off
/// preference for [app] and [transport]'s root; [atLookUp], when given, is
/// the connection the client takes over. [logger] names the caller in the
/// teardown warning.
///
/// Throws an [AlreadyOpenSessionError], before building anything, when a
/// client for [atSign] as the enrollment [keys] name is already live. Callers
/// hold the open lock of that enrollment, so no close or open can slip in
/// between this check and the build.
///
/// The client's first connect and the authentication it waits for are bounded
/// by the network timeout of [prefs] when it sets one (capped at
/// `AtNetworkTimeouts.maxAllowed`), else by the network default
/// (`AtNetworkTimeouts.effectiveDefault`), read as the open starts, so a
/// handshake and a PKAM that finish late still fit and a socket that never
/// answers fails at the budget; `AtConnection.defaultBudget` stays what every
/// other caller gets.
Future<AtClient> openOnline({
  required String atSign,
  required String app,
  required WrittenAtKeysIo keys,
  required SessionTransport transport,
  AtClientPreference? prefs,
  AtLookupMuxable? atLookUp,
  required String logger,
}) async {
  final preference = prefs ??
      (AtClientPreference()
        ..namespace = app
        ..rootDomain = transport.root.rootDomain
        ..rootPort = transport.root.rootPort
        ..remoteLocalPref = RemoteLocalPref.remoteOnly
        ..monitorAutoStart = false);
  if (AtClientImpl.holdsLiveClientAs(
      atSign, await _principalOf(atSign, keys))) {
    throw AlreadyOpenSessionError(atSign);
  }
  final client = await Atsign(atSign).open(
    keys: keys,
    preference: preference,
    namespace: app,
    storage: InMemoryAtClientStorage(atSign: atSign, closedByClient: true),
    atLookUp: atLookUp,
    lookUps: transport.lookUps,
    secondaryAddressFinder: transport.finder,
    // Read here, at call time: the network default is a mutable static, and
    // the client applies the preference's timeout to it only once built,
    // after this budget is read.
    connectBudget: preference.networkTimeout == null
        ? AtNetworkTimeouts.effectiveDefault
        : AtNetworkTimeouts.cap(preference.networkTimeout!),
  );
  try {
    final state = client.connection.current;
    if (!state.isOnline) {
      throw PortalSessionOfflineException(atSign, state);
    }
    return client;
  } catch (_) {
    // The open's own error is the one the caller needs, not a teardown's.
    try {
      await client.stop();
    } catch (e, st) {
      AtSignLogger(logger)
          .warning('stopping the client of $atSign failed', e, st);
    }
    rethrow;
  }
}

/// The enrollment `buildAtClient` will file the client under, which is how
/// at_client's own `_principalOf` answers it for an open that names none: the
/// keys' own enrollment when they hold authentication material (`primary`
/// stays the string `primary`), else null, as it is too when they cannot be
/// read.
Future<String?> _principalOf(String atSign, AtKeysIo keys) async {
  final AtKeys atKeys;
  try {
    atKeys = await keys.read(atSign);
  } on Exception {
    return null;
  }
  return atKeys.holdsAuthenticationMaterial
      ? atKeys.enrollmentToAuthenticateAs()
      : null;
}
