import 'package:at_chops/at_chops.dart' show SigningAlgoType;

/// Why `AtClient.ensureReachable` answered as it did.
///
/// An outcome, not a completion: a posture that does not seed and a namespace
/// that can never hold a key are configuration, so they are reported as
/// values here rather than thrown.
enum AtReachability {
  /// A key was already published for the namespace; this call did nothing.
  alreadyReachable,

  /// This call minted and published the key, and conveyed its private half to
  /// the atSign's other enrollments.
  published,

  /// This client's `PqPosture` does not seed namespace keys, so nothing here
  /// or in its startup will publish one. Returned promptly rather than after
  /// the timeout.
  postureDoesNotSeed,

  /// The namespace named can never hold a key of its own, so nothing here or
  /// in any client's startup will publish one for it.
  ///
  /// `*` and `__manage` are grants over other namespaces rather than
  /// namespaces data lives in, so a wildcard-only enrollment is authorised for
  /// nothing seedable. Decided from the namespace alone, with no round trip.
  ///
  /// Not "this enrollment was not granted that namespace": that arrives as
  /// [failed], carrying the atServer's refusal of the write.
  notAuthorised,

  /// This enrollment carries no key package, so it can't be conveyed a private
  /// and mints none.
  noKeyPackage,

  /// The work did not finish inside the timeout. Nothing is known about
  /// whether it eventually will: a mint that was in flight may still land.
  timedOut,

  /// It failed. `AtReachabilityResult.error` carries what threw.
  failed,
}

/// What `AtClient.ensureReachable` answered, and why.
class AtReachabilityResult {
  final AtReachability outcome;

  /// What threw, for [AtReachability.failed]; null otherwise.
  final Object? error;

  /// Whether this client holds the private half of every key the namespace
  /// offers peers to seal to, and so can open what a peer seals there now,
  /// and, after a restart, what it wrote there to its own atSign.
  ///
  /// Checked for both reachable outcomes and false for every other. False on a
  /// reachable namespace means peers can seal to it and this client cannot
  /// open what they seal: another enrollment published the key and its
  /// private has not reached this one, or never will because its grants do
  /// not cover the namespace. A write of its own sealed at that namespace,
  /// named with `sealToNamespace` or reached by the unpinned walk from its
  /// start level, still succeeds, sealed to that key, and is what it cannot
  /// read back. Also false when the check itself could not be made, which
  /// never changes [outcome].
  final bool holdsPrivate;

  const AtReachabilityResult(this.outcome,
      {this.error, this.holdsPrivate = false});

  /// Whether a peer can seal to this namespace now.
  ///
  /// True for both [AtReachability.alreadyReachable] and
  /// [AtReachability.published]; read this rather than comparing the outcome.
  bool get isReachable =>
      outcome == AtReachability.alreadyReachable ||
      outcome == AtReachability.published;

  @override
  String toString() => 'AtReachabilityResult(${outcome.name}'
      '${isReachable ? ', holdsPrivate: $holdsPrivate' : ''}'
      '${error == null ? '' : ', $error'})';
}

/// How a client's post-quantum start-up ended.
enum PqStartupEnd {
  /// Every step ran. Each step logs what it could not do rather than failing,
  /// so this says the steps ran, not that each did its work.
  finished,

  /// The client was stopped with steps still to run; those steps did not run.
  stopped,

  /// Start-up threw rather than running its steps to the end: before its first
  /// step, so none ran, or out of a step, so none after it ran.
  /// `PqStartupReport.error` says what it threw.
  failed,

  /// Every start-up gate was off, as for a client at `PqPosture.legacy`, so
  /// start-up had nothing to do.
  nothingAsked,
}

/// Whether the retrofit replaced this client's enrollment at its start.
enum RetrofitResult {
  /// The enrollment already authenticates as the posture asks.
  notDue,

  /// A new enrollment replaced it, and the client runs as the new one.
  replaced,

  /// The client runs on the enrollment it had; `RetrofitOutcome.reason` says
  /// why.
  notReplaced,
}

/// Why the retrofit did not replace this client's enrollment.
enum RetrofitNotReplacedReason {
  /// The keyfile could not be read, so whether a retrofit was due was not
  /// decided.
  keyfileUnreadable,

  /// The enrollment's record names no app and device to carry over.
  noAppOrDeviceToCarryOver,

  /// The retrofit returned no new enrollment id.
  noNewEnrollmentId,

  /// The retrofit threw before the client switched to a new enrollment; the
  /// next start tries again.
  threw,
}

/// What the retrofit did when this client opened, settled before
/// `AtClientImpl.create` returns.
class RetrofitOutcome {
  final RetrofitResult result;

  /// The enrollment the client opened on, for [RetrofitResult.replaced]; null
  /// when that was the atSign's own credential, and for every other result.
  final String? previousEnrollmentId;

  /// The enrollment the client now runs as, for [RetrofitResult.replaced];
  /// null otherwise.
  final String? newEnrollmentId;

  /// Why, for [RetrofitResult.notReplaced]; null otherwise.
  final RetrofitNotReplacedReason? reason;

  /// The text of what was thrown, for a [reason] that was thrown; null
  /// otherwise.
  final String? error;

  /// No retrofit was due.
  const RetrofitOutcome.notDue()
      : result = RetrofitResult.notDue,
        previousEnrollmentId = null,
        newEnrollmentId = null,
        reason = null,
        error = null;

  /// [newEnrollmentId] replaced [previousEnrollmentId].
  const RetrofitOutcome.replaced(
      {required this.previousEnrollmentId,
      required String this.newEnrollmentId})
      : result = RetrofitResult.replaced,
        reason = null,
        error = null;

  /// The enrollment was not replaced, for [reason].
  const RetrofitOutcome.notReplaced(RetrofitNotReplacedReason this.reason,
      {this.error})
      : result = RetrofitResult.notReplaced,
        previousEnrollmentId = null,
        newEnrollmentId = null;

  @override
  String toString() => switch (result) {
        RetrofitResult.notDue => 'RetrofitOutcome(notDue)',
        RetrofitResult.replaced => 'RetrofitOutcome(replaced '
            '${previousEnrollmentId ?? "the atSign's own credential"} with '
            '$newEnrollmentId)',
        RetrofitResult.notReplaced => 'RetrofitOutcome(notReplaced, '
            '${reason!.name}${error == null ? '' : ': $error'})',
      };
}

/// What a client's post-quantum start-up did, taken once as it ended.
///
/// It states facts and decides nothing, and holds no key material.
class PqStartupReport {
  /// The atSign the client runs as.
  final String atSign;

  /// The client's `enrollmentId` as it holds it: for the atSign's own
  /// credential that is null, empty or `primary`.
  final String? enrollmentId;

  final PqStartupEnd end;

  /// The text of what start-up threw, for [PqStartupEnd.failed]; null
  /// otherwise.
  final String? error;

  /// What the retrofit did before start-up began.
  final RetrofitOutcome? retrofit;

  /// True when every signing key this enrollment holds has a link recorded in
  /// its own advertisement, as start-up last read it; that is not a check that
  /// the link verifies to the signing root.
  ///
  /// False when one does not, whatever the reason: a refused link, or no
  /// enrollment yet able to vouch for it. Null when it does not apply or is
  /// not known: start-up was asked nothing, the client is on the atSign's own
  /// credential, whose keys take no link, the enrollment holds no signing key,
  /// or the keys or their links could not be read. A program that needs linked
  /// keys requires true.
  final bool? ownKeysLinked;

  /// The algorithm of each signing key this enrollment holds that this build
  /// can sign with; empty when it holds none, and null when they were not
  /// read.
  final List<SigningAlgoType>? signingKeyAlgorithms;

  PqStartupReport({
    required this.atSign,
    required this.enrollmentId,
    required this.end,
    this.error,
    required this.retrofit,
    required this.ownKeysLinked,
    required List<SigningAlgoType>? signingKeyAlgorithms,
  }) : signingKeyAlgorithms = signingKeyAlgorithms == null
            ? null
            : List.unmodifiable(signingKeyAlgorithms);

  @override
  String toString() => 'PqStartupReport($atSign, ${enrollmentId ?? 'primary'}, '
      '${end.name}${error == null ? '' : ': $error'}, retrofit: $retrofit, '
      'ownKeysLinked: $ownKeysLinked, signing keys: '
      '${signingKeyAlgorithms?.map((a) => a.name).join(', ') ?? 'not read'})';
}
