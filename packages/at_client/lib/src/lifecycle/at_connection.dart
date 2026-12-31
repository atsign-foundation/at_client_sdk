import 'dart:async';

import 'package:at_auth/at_auth.dart' show AtAuthErrorReplyException;
import 'package:at_client/src/util/close_without_waiting.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_lookup/at_lookup.dart' show AtLookUpException;
import 'package:at_utils/at_logger.dart';

/// How far a client got towards its atServer.
enum AtConnectionOutcome {
  /// Connected, and the atServer accepted this client's credentials.
  online,

  /// No atServer accepted or refused this client's credentials: no network,
  /// the atDirectory or atServer is unreachable, or the atServer answered
  /// the authentication with neither a challenge to sign nor a decision on
  /// the credentials. The client serves what its local storage holds.
  offline,

  /// The atServer was reached and rejected this client's credentials.
  /// [AtConnectionState.cause] says why.
  refused,
}

/// Why a connection is not [AtConnectionOutcome.online].
enum AtConnectionCause {
  /// Nothing has tried yet: the client was built and no verb has gone out.
  unattempted,

  /// The atDirectory or the atServer could not be reached, or the atServer
  /// answered the authentication with neither a challenge to sign nor a
  /// decision on the credentials.
  unreachable,

  /// The atDirectory was reached and answered that this atSign has no
  /// atServer: never provisioned, or reset.
  noAtServer,

  /// The atServer answered `AT0027`: this enrollment's access is revoked.
  revoked,

  /// The atServer answered `AT0401`: the credentials did not authenticate.
  unauthenticated,

  /// The atServer answered `AT0029`, or `AT0028` to a PKAM: the enrollment
  /// has expired, or the atServer no longer holds it.
  invalidEnrollment,

  /// The atServer answered `AT0026`: the enrollment is not yet approved.
  enrollmentNotApproved,

  /// The atServer answered `AT0025`: the enrollment was denied.
  enrollmentDenied,

  /// Reserved: nothing reports it. An answer with a code this build does not
  /// know is not read as a refusal.
  otherRefusal,

  /// The client stopped itself: nothing is connected because nothing is
  /// running. Reported once, as the last change, when the client is stopped.
  stopped,
}

/// What a client's connection to its atServer is, and why.
class AtConnectionState {
  final AtConnectionOutcome outcome;

  /// Why the outcome is not online; null when it is.
  final AtConnectionCause? cause;

  /// What threw, when something did.
  final Object? error;

  /// When this state was reached, in UTC.
  final DateTime at;

  AtConnectionState._(this.outcome, this.cause, this.error)
      : at = DateTime.now().toUtc();

  AtConnectionState.online() : this._(AtConnectionOutcome.online, null, null);

  AtConnectionState.offline(AtConnectionCause cause, {Object? error})
      : this._(AtConnectionOutcome.offline, cause, error);

  AtConnectionState.refused(AtConnectionCause cause, {Object? error})
      : this._(AtConnectionOutcome.refused, cause, error);

  bool get isOnline => outcome == AtConnectionOutcome.online;

  bool get isOffline => outcome == AtConnectionOutcome.offline;

  bool get isRefused => outcome == AtConnectionOutcome.refused;

  /// Whether [other] describes the same situation: outcome and cause, not
  /// the moment or the exception object.
  bool sameAs(AtConnectionState other) =>
      outcome == other.outcome && cause == other.cause;

  @override
  String toString() => 'AtConnectionState(${outcome.name}'
      '${cause == null ? '' : ', ${cause!.name}'}'
      '${error == null ? '' : ', $error'})';
}

/// A client's connection state: the current value, the transitions, and a
/// way to try again now.
///
/// The value moves when the client hears from the atServer, or fails to: a
/// verb that comes back moves it to online, one that cannot get out moves it
/// to offline, and one the atServer refuses moves it to refused. Nothing here
/// polls, so a client that talks to nobody stays where its last attempt left
/// it; [attempt] is for a caller that wants to know now.
class AtConnection {
  final AtSignLogger _logger;
  final Future<AtConnectionState> Function(Duration budget) _attempt;
  final FutureOr<void> Function()? _onOnline;
  final StreamController<AtConnectionState> _changes =
      StreamController<AtConnectionState>.broadcast();
  AtConnectionState _current =
      AtConnectionState.offline(AtConnectionCause.unattempted);
  bool _closed = false;

  /// How long [attempt] waits by default before reporting offline.
  static const Duration defaultBudget = Duration(seconds: 5);

  /// [attempt] performs one bounded connect and authenticate; [onOnline] runs
  /// on each transition INTO online, and its failure is logged rather than
  /// raised, since the connection is up whatever the callback did.
  AtConnection({
    required String atSign,
    required Future<AtConnectionState> Function(Duration budget) attempt,
    FutureOr<void> Function()? onOnline,
  })  : _logger = AtSignLogger('AtConnection ($atSign)'),
        _attempt = attempt,
        _onOnline = onOnline;

  AtConnectionState get current => _current;

  /// Every change of outcome or cause, in order. A report that repeats the
  /// current situation is not a change and is not emitted.
  Stream<AtConnectionState> get changes => _changes.stream;

  /// One bounded attempt to reach the atServer and authenticate, reported
  /// here and returned once the report, and whatever it records, is done.
  ///
  /// Once the client has stopped this answers offline with
  /// [AtConnectionCause.stopped] at once, and so does an attempt the stop
  /// lands in the middle of.
  Future<AtConnectionState> attempt({Duration budget = defaultBudget}) async {
    if (_closed) return _stoppedState;
    final state = await _attempt(budget);
    if (_closed) return _stoppedState;
    await report(state);
    return state;
  }

  /// Attempts until the connection is online, or refused, or [budget] is
  /// spent, pausing [retryInterval] between attempts, and returns where it
  /// ended. A refusal, and an atDirectory with no record of the atSign, are
  /// answers that waiting does not change, so they end the wait at once, and
  /// so does the client stopping.
  Future<AtConnectionState> awaitOnline({
    Duration budget = defaultBudget,
    Duration retryInterval = const Duration(seconds: 3),
  }) async {
    final deadline = DateTime.now().add(budget);
    var state = _closed ? _stoppedState : _current;
    while (!_settled(state)) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) break;
      state = await attempt(budget: remaining);
      if (_settled(state)) break;
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) break;
      final pause = Completer<void>();
      final timer =
          Timer(retryInterval < left ? retryInterval : left, pause.complete);
      await Future.any([pause.future, _closing.future]);
      timer.cancel();
      if (_closed) return _stoppedState;
    }
    return state;
  }

  static bool _settled(AtConnectionState state) =>
      state.isOnline ||
      state.isRefused ||
      state.cause == AtConnectionCause.noAtServer ||
      state.cause == AtConnectionCause.stopped;

  static AtConnectionState get _stoppedState =>
      AtConnectionState.offline(AtConnectionCause.stopped);

  final Completer<void> _closing = Completer<void>();

  /// Records [state] as what the connection is now.
  ///
  /// For the client's own connections to call; an application reads
  /// [current] and [changes]. The future completes when the online callback,
  /// if this transition ran it, has finished; a caller that does not need
  /// that may ignore it.
  Future<void> report(AtConnectionState state) {
    if (_closed) {
      _logger.finer('not recording $state: the client is stopping, and its '
          'connections fail with whatever the stop did to them');
      return Future.value();
    }
    final wasOnline = _current.isOnline;
    final changed = !state.sameAs(_current);
    _current = state;
    if (!changed) return Future.value();
    _logger.info('connection is now $state');
    if (!_changes.isClosed) _changes.add(state);
    final onOnline = _onOnline;
    if (state.isOnline && !wasOnline && onOnline != null) {
      return Future.sync(onOnline).catchError((Object e, StackTrace st) {
        _logger.warning('the online callback failed: $e\n$st');
      });
    }
    return Future.value();
  }

  /// Ends the reporting: the client is stopping, so what its connections
  /// fail with from here says nothing about the atServer. [current] becomes
  /// offline with [AtConnectionCause.stopped], emitted as the last change,
  /// and [changes] is done.
  Future<void> close() async {
    if (_closed) return;
    final reported = report(_stoppedState);
    _closed = true;
    _closing.complete();
    await reported;
    closeWithoutWaiting(_changes);
  }
}

/// The atServer's error codes that name a refusal of the credentials.
const Map<String, AtConnectionCause> _refusalCodes = {
  'AT0027': AtConnectionCause.revoked,
  'AT0401': AtConnectionCause.unauthenticated,
  'AT0029': AtConnectionCause.invalidEnrollment,
  'AT0025': AtConnectionCause.enrollmentDenied,
  'AT0026': AtConnectionCause.enrollmentNotApproved,
};

/// The codes an atServer refuses a `pkam:` or `cram:` with: [_refusalCodes],
/// and AT0028, which in reply to one names an expired enrollment and in
/// reply to any other verb a throttle or another enrollment.
const Map<String, AtConnectionCause> _authenticationRefusalCodes = {
  ..._refusalCodes,
  'AT0028': AtConnectionCause.invalidEnrollment,
};

/// The code at_lookup assigns to an [UnAuthenticatedException] it wraps.
const String _authenticationFailedCode = 'AT0401';

/// What a failed authentication says when the atServer's `from:` answer
/// carried no challenge to sign, as the exception's message or as the text
/// at_lookup wraps it in.
final List<RegExp> _noChallengeText = [
  RegExp(r'^(?:Exception: )?Refusing to sign a malformed from: challenge '),
  RegExp(r'^(?:Exception: )?Failed connecting to \S+\. '
      r'The authenticator reported failure$'),
];

/// The codes at_lookup assigns when it wraps a failure to reach the atServer.
const Set<String> _unreachableCodes = {
  'AT0004', // a socket error, AtIOException among them
  'AT0021', // SecondaryConnectException
  'AT0023', // AtTimeoutException
};

/// The code at_lookup assigns when the atDirectory says there is no atServer.
const String _noAtServerCode = 'AT0007';

/// The code at_lookup assigns to a wrapped exception it has no code for, and
/// to an empty response.
const String _unknownCode = 'AT0014';

/// Text a wrapped connectivity failure carries once its type is gone,
/// including the opening words of at_lookup's overall and idle-wait timeout
/// messages.
final List<Pattern> _unreachableText = [
  'SocketException',
  'HandshakeException',
  'Connection refused',
  'Connection timed out',
  'Connection reset',
  'Network is unreachable',
  'No route to host',
  'Failed host lookup',
  'unable to connect to atServer',
  'Request timed out',
  'timed out',
  RegExp(r'Connecting to \S+ :'),
  RegExp(r'^Full response not received after \d+ millis from remote atServer'),
  RegExp(r'^Waited for \d+ millis\. No response after '),
];

/// The opening words of at_lookup's message for an atDirectory with no entry
/// for an atSign, once its type is gone.
const String _noAtServerText = 'No entry in atDirectory for ';

/// What [error] says about the connection, or null when it says nothing:
/// a key that was not found, a value that failed to parse, a privilege the
/// enrollment lacks all mean the atServer answered, and the classification
/// for those is [AtConnectionState.online], while an error about the caller's
/// own arguments says nothing at all. An `AtLookUpException` whose code is
/// none of the refusal, unreachable or no-atServer codes is read as the
/// atServer answering only when at_lookup marks it as an error reply.
///
/// at_lookup's `executeVerb` throws an atServer's `error:` reply to the verb
/// as an `AtLookUpException` carrying the code the reply names, or `AT0014`
/// when it names none, and wraps every other failure as one carrying a code,
/// with the failure as its cause: an `AtLookUpException`'s own code, such as
/// a proxy's `error:` reply to its `from:`, or else the code `error_codes`
/// has for the exception's type, or `AT0014` for a type it has none for. An
/// `UnAuthenticatedException` raised by the authenticator is wrapped as
/// `AT0401` and read as its cause, whose
/// [AtAuthErrorReplyException.errorCode] is the atServer's own code.
/// No code is read out of a message's text.
///
/// An [AtException] that keeps an `AtLookUpException` as its
/// [AtException.originalError], as the one `RemoteSecondary` rebuilds and the
/// `AtClientException` `AtClient.get` rethrows do, is classified as that
/// failure when it reads as offline and is not an error reply that at_lookup
/// marks as one (`AtLookUpException.isErrorReply`): the connection went away,
/// no answer came in time, or there was no connection to make. An error reply
/// that at_lookup marks as one is not read this way.
///
/// An [AtException] with no code is read from its message alone for the
/// connectivity text its type lost in a wrapper: no answer in time is
/// [AtConnectionCause.unreachable], and an atDirectory with no entry for the
/// atSign is [AtConnectionCause.noAtServer].
AtConnectionState? classifyConnectionFailure(Object error) {
  if (error is AtLookUpException) {
    final cause = error.cause;
    if (cause is UnAuthenticatedException) {
      return _classifyAuthentication(cause.message, _replyCode(cause), error);
    }
    return _classifyCode(error.errorCode, error.errorMessage, error,
        isErrorReply: error.isErrorReply);
  }
  final original = error is AtException ? error.originalError : null;
  if (original is AtLookUpException && !original.isErrorReply) {
    final state = classifyConnectionFailure(original);
    if (state != null && state.isOffline) return state;
  }
  if (error is UnAuthenticatedException) {
    return _classifyAuthentication(error.message, _replyCode(error), error);
  }
  if (error is AtInvalidEnrollmentException) {
    return AtConnectionState.refused(AtConnectionCause.invalidEnrollment,
        error: error);
  }
  if (error is SecondaryNotFoundException) {
    return AtConnectionState.offline(AtConnectionCause.noAtServer,
        error: error);
  }
  if (error is UnAuthorizedException) {
    return AtConnectionState.online();
  }
  if (error is AtConnectException ||
      error is SecondaryConnectException ||
      error is AtTimeoutException ||
      error is AtIOException ||
      error is TimeoutException) {
    return AtConnectionState.offline(AtConnectionCause.unreachable,
        error: error);
  }
  if (error is AtException && error.message.startsWith(_noAtServerText)) {
    return AtConnectionState.offline(AtConnectionCause.noAtServer,
        error: error);
  }
  if (error is AtException && _readsUnreachable(error.message)) {
    return AtConnectionState.offline(AtConnectionCause.unreachable,
        error: error);
  }
  return null;
}

/// Whether [failure] says the atServer could not be reached, rather than that
/// it answered: a timeout, or no answer from anybody.
///
/// True for anything [classifyConnectionFailure] reads as a state whose cause
/// is [AtConnectionCause.unreachable] or [AtConnectionCause.noAtServer]: an
/// [AtTimeoutException] and a [TimeoutException] among them. A classification
/// with no cause, such as [UnAuthorizedException] read as
/// [AtConnectionOutcome.online], is not a transport failure, and neither is a
/// refusal: the atServer answered those.
bool isTransportFailure(Object failure) {
  final state = classifyConnectionFailure(failure);
  return state != null &&
      (state.cause == AtConnectionCause.unreachable ||
          state.cause == AtConnectionCause.noAtServer);
}

AtConnectionState? _classifyCode(String code, String message, Object error,
    {required bool isErrorReply}) {
  if (code == _authenticationFailedCode) {
    return _classifyAuthentication(message, null, error);
  }
  final refusal = _refusalCodes[code];
  if (refusal != null) {
    return AtConnectionState.refused(refusal, error: error);
  }
  if (code == _noAtServerCode) {
    return AtConnectionState.offline(AtConnectionCause.noAtServer,
        error: error);
  }
  if (_unreachableCodes.contains(code)) {
    return AtConnectionState.offline(AtConnectionCause.unreachable,
        error: error);
  }
  if (code == _unknownCode) {
    if (_readsUnreachable(message)) {
      return AtConnectionState.offline(AtConnectionCause.unreachable,
          error: error);
    }
    return null;
  }
  // NOTE: any other code is the atServer answering only when it is a reply.
  // One at_lookup assigned itself, to a command it refused before sending
  // for one, says nothing about the connection.
  return isErrorReply ? AtConnectionState.online() : null;
}

/// What a failed authentication says about the connection, from its
/// [message] and the [replyCode] the atServer's reply to a `pkam:` or
/// `cram:`, or to the `from:` before one, named: a `from:` answer with no
/// challenge to sign is unreachable, a refusal code refuses with its cause,
/// any other code says nothing, and a failure with no code, a verb's own
/// `AT0401` among them, is refused as unauthenticated.
AtConnectionState? _classifyAuthentication(
    String message, String? replyCode, Object error) {
  if (_noChallengeText.any((text) => text.hasMatch(message))) {
    return AtConnectionState.offline(AtConnectionCause.unreachable,
        error: error);
  }
  if (replyCode == null) {
    return AtConnectionState.refused(AtConnectionCause.unauthenticated,
        error: error);
  }
  final refusal = _authenticationRefusalCodes[replyCode];
  return refusal == null
      ? null
      : AtConnectionState.refused(refusal, error: error);
}

String? _replyCode(UnAuthenticatedException e) =>
    e is AtAuthErrorReplyException ? e.errorCode : null;

bool _readsUnreachable(String message) =>
    _unreachableText.any((pattern) => message.contains(pattern));

/// The atServer refused the keys: thrown by `Atsign.authenticatesAs` and
/// `Atsign.grantsHeldBy`.
///
/// [state] is the refusal `open` would have reported, with its cause: revoked,
/// unauthenticated, or an enrollment that is expired, not yet approved or
/// denied.
class AtCredentialRefusedException extends AtException {
  final String atSign;
  final AtConnectionState state;

  AtCredentialRefusedException(this.atSign, this.state)
      : super('the atServer refused $atSign\'s keys (${state.cause?.name})'
            '${state.error == null ? '' : ': ${state.error}'}'
            '${_enrollmentNote(state.cause)}');

  static String _enrollmentNote(AtConnectionCause? cause) => switch (cause) {
        AtConnectionCause.enrollmentNotApproved =>
          '; the enrollment awaits approval',
        AtConnectionCause.enrollmentDenied => '; the enrollment was denied',
        _ => '',
      };
}

/// `open` was refused, and this device holds nothing for the principal, so
/// there is no client to hand back: the first open of a principal on a device
/// must be online.
///
/// [state] carries the cause: revoked, unauthenticated, an expired or
/// unapproved enrollment, or an atSign the atDirectory has no atServer for.
class AtOpenRefusedException extends AtException {
  final String atSign;
  final AtConnectionState state;

  AtOpenRefusedException(this.atSign, this.state)
      : super('$atSign could not be opened: the atServer refused it '
            '(${state.cause?.name}) and this device has never held it online, '
            'so there is no local state to serve'
            '${state.error == null ? '' : ': ${state.error}'}');
}
