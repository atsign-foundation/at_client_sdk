import 'dart:async';
import 'dart:convert';

import 'package:at_auth/src/auth/models/at_auth_session.dart';
import 'package:at_auth/src/enroll/enrollment_progress.dart';
import 'package:at_auth/src/enroll/models/at_enrollment_response.dart';
import 'package:at_auth/src/exception/at_auth_exceptions.dart';
import 'package:at_auth/src/auth/at_authenticator.dart';
import 'package:at_auth/src/keys/io/memory_io.dart';
import 'package:at_auth/src/keys/at_keys.dart';
import 'package:at_auth/src/keys/io/at_keys_io.dart';
import 'package:at_chops/at_chops.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:at_utils/at_logger.dart';
import 'package:at_utils/at_progress.dart';

/// The second half of an enrollment, from the submitted request to a usable
/// keyset.
///
/// A request is decided by somebody else, on their own schedule, so there is
/// nothing to await but the atServer's answer: PKAM authentication is retried
/// until it succeeds, which is both the approval signal and the earliest
/// moment this enrollment may read anything. What approval released — the
/// symmetric key, the encryption private key, the self encryption key — is
/// then collected and decrypted here, and persisted if the requesting app
/// supplied somewhere to put it.
class EnrollmentHandshake {
  final AtSignLogger _logger = AtSignLogger('EnrollmentHandshake');

  final EnrollmentProgress _progress;

  /// What the handshake's `from:` carries, as `authenticatorFor` completes it.
  final Map<String, dynamic> clientConfig;

  EnrollmentHandshake(this._progress, {required this.clientConfig});

  /// Waits over [atLookup] for the enrollment in [enrollmentResponse] to be
  /// approved, then collects what the approval released into its keys.
  ///
  /// [atLookup] is left open for the caller to close. Once [cancelled]
  /// completes, with a value or an error, no further poll starts and the wait
  /// throws [StoppedException].
  Future<void> waitForApproval(
    AtEnrollmentResponse enrollmentResponse, {
    required Duration retryInterval,
    required bool logProgress,
    required int maxRetries,
    required AtLookupMuxable atLookup,
    Future<void>? cancelled,
    Duration? approvalTimeout,
  }) async {
    if (enrollmentResponse.atSign == null ||
        enrollmentResponse.atSign!.isEmpty) {
      throw InvalidResponseException(
          'atSign is not available in the enrollment response');
    }
    if (enrollmentResponse.rootDomain == null) {
      throw InvalidResponseException(
          'rootDomain is not available in the enrollment response');
    }
    if (enrollmentResponse.atAuthKeys == null) {
      throw InvalidResponseException(
          'AtAuthKeys are not avaialbe in the enrollemnt response');
    }

    await _handshake(enrollmentResponse, atLookup,
        retryInterval: retryInterval,
        logProgress: logProgress,
        maxRetries: maxRetries,
        cancelled: cancelled,
        approvalTimeout: approvalTimeout);
  }

  Future<void> _handshake(
    AtEnrollmentResponse enrollmentResponse,
    AtLookupMuxable atLookup, {
    required Duration retryInterval,
    required bool logProgress,
    required int maxRetries,
    Future<void>? cancelled,
    Duration? approvalTimeout,
  }) async {
    // PKAM here proves possession of this enrollment's APKAM keypair, which is
    // all the authenticator reads from these keys: typed material under the
    // enrollment id where the keyfile holds it, the flat pair as rsa2048
    // otherwise. The encryption private key and the symmetric key are what
    // the handshake is about to fetch, and nothing on the way to them is
    // built around their absence.
    final AtKeys handshakeKeys = enrollmentResponse.atAuthKeys!;
    final String handshakeEnrollmentId = enrollmentResponse.enrollmentId;

    // NOTE: a key source for the handshake alone, never a keyfile.
    // ignore: invalid_use_of_visible_for_testing_member
    final memory = InMemoryAtKeysIo();
    await memory.write(enrollmentResponse.atSign!, handshakeKeys);
    atLookup.authenticator = authenticatorFor(
      memory,
      enrollmentResponse.atSign!,
      enrollmentId: handshakeEnrollmentId,
      clientConfig: clientConfig,
    );

    await _waitForPkamAuthSuccess(
      atLookup,
      enrollmentResponse.enrollmentId,
      retryInterval,
      logProgress: logProgress,
      maxRetries: maxRetries,
      cancelled: cancelled,
      atSign: enrollmentResponse.atSign!,
      approvalTimeout: approvalTimeout,
    );

    // fetch the following keys from the atServer
    Map<String, dynamic> encPrivKeyResponse =
        await _getDefaultEncryptionPrivateKey(
      atLookup,
      enrollmentResponse.atSign!,
      enrollmentResponse.enrollmentId,
    );

    Map<String, dynamic> selfEncKeyResponse = await _getSelfEncryptionKey(
      atLookup,
      enrollmentResponse.atSign!,
      enrollmentResponse.enrollmentId,
    );

    // Both are encrypted under this enrollment's apkamSymmetricKey. A pq
    // request collects that key now, from what the approver conveyed to its
    // key package; a legacy one generated it and already holds it.
    final keys = enrollmentResponse.atAuthKeys!;
    final resolver = enrollmentResponse.apkamSymmetricKeyResolver;
    final ({String selfEncryptionKey, String encryptionPrivateKey}) decrypted;
    if (resolver == null) {
      decrypted = _decryptUnder(keys.apkamSymmetricKey!.toString(),
          selfEncKeyResponse: selfEncKeyResponse,
          encPrivKeyResponse: encPrivKeyResponse);
    } else {
      final (key, opened) = await _firstConveyedKeyThatDecrypts(
          resolver(keys, atLookup),
          selfEncKeyResponse: selfEncKeyResponse,
          encPrivKeyResponse: encPrivKeyResponse);
      keys.apkamSymmetricKey = AtBytes.fromString(key);
      decrypted = opened;
    }

    // set the fetched & decrypted keys in the reference
    keys.defaultSelfEncryptionKey =
        AtBytes.fromString(decrypted.selfEncryptionKey);
    keys.defaultEncryptionPrivateKey =
        AtBytes.fromString(decrypted.encryptionPrivateKey);

    // If the requesting app supplied a session with a writable key destination,
    // persist the completed keyset there and hand back a ready-to-use session.
    // Otherwise this is the legacy path: leave atAuthKeys populated for the
    // caller to persist and hand back no session.
    final keysIo = enrollmentResponse.session?.atKeysIo;
    if (keysIo is WrittenAtKeysIo) {
      await keysIo.flush(enrollmentResponse.atSign!.toAtsign(),
          enrollmentResponse.atAuthKeys!);
      enrollmentResponse.session = AtAuthSession(
        atSign: enrollmentResponse.atSign!,
        rootDomain: enrollmentResponse.rootDomain!,
        atKeysIo: keysIo,
        enrollmentId: enrollmentResponse.enrollmentId,
      );
    } else {
      enrollmentResponse.session = null;
    }
  }

  /// The first of [candidates] under which both fetched keys decrypt, with
  /// what they decrypt to.
  ///
  /// A candidate that fails is one an approval that never landed conveyed, so
  /// the next is tried; none is kept until it has decrypted both.
  Future<(String, ({String selfEncryptionKey, String encryptionPrivateKey}))>
      _firstConveyedKeyThatDecrypts(
    Stream<String> candidates, {
    required Map<String, dynamic> selfEncKeyResponse,
    required Map<String, dynamic> encPrivKeyResponse,
  }) async {
    await for (final candidate in candidates) {
      try {
        final decrypted = _decryptUnder(candidate,
            selfEncKeyResponse: selfEncKeyResponse,
            encPrivKeyResponse: encPrivKeyResponse);
        // NOTE: a wrong key fails AES padding or UTF-8 decoding almost always,
        // not always; a self encryption key that is not base64 is the rest.
        base64Decode(decrypted.selfEncryptionKey);
        return (candidate, decrypted);
      } catch (e) {
        _logger.info('A conveyed apkamSymmetricKey does not decrypt the keys '
            'this enrollment was approved with, so an approval that did not '
            'land conveyed it; trying the next: $e');
      }
    }
    throw AtEnrollmentException('No conveyed apkamSymmetricKey decrypts the '
        'keys this enrollment was approved with');
  }

  /// Decrypts both fetched keys under [apkamSymmetricKey].
  ({String selfEncryptionKey, String encryptionPrivateKey}) _decryptUnder(
    String apkamSymmetricKey, {
    required Map<String, dynamic> selfEncKeyResponse,
    required Map<String, dynamic> encPrivKeyResponse,
  }) {
    final aesEncryption = StringAESEncryptor(AESKey(apkamSymmetricKey));

    // A record written by a legacy approver carries no `iv` field — those
    // values were encrypted under the zero IV — so its absence selects the
    // legacy IV rather than crashing. The record's vintage is the writing
    // approver's, not this client's.
    InitialisationVector ivOf(Map<String, dynamic> keyResponse) =>
        keyResponse['iv'] == null
            ? InitialisationVector.legacy()
            : InitialisationVector.fromBase64(keyResponse['iv']);

    return (
      selfEncryptionKey: aesEncryption.decrypt(selfEncKeyResponse['value'],
          iv: ivOf(selfEncKeyResponse)),
      encryptionPrivateKey: aesEncryption.decrypt(encPrivKeyResponse['value'],
          iv: ivOf(encPrivKeyResponse)),
    );
  }

  Future<Map<String, dynamic>> _getDefaultEncryptionPrivateKey(
      AtLookUp atLookUp, String atSign, String enrollmentId) async {
    String cmd =
        "keys:get:keyName:$enrollmentId.default_enc_private_key.__manage$atSign\n";
    _logger.finer('cmd: $cmd');
    String? lookupResult = await atLookUp.executeCommand(cmd);
    if (lookupResult == null || lookupResult.isEmpty) {
      throw AtEnrollmentException(
          'Unable to lookup encryption privateKey key. Server response is null/empty');
    }
    var jsonString = lookupResult.replaceFirst(RegExp(r'^data:'), '');
    Map<String, dynamic> map = jsonDecode(jsonString);
    return map;
  }

  Future<Map<String, dynamic>> _getSelfEncryptionKey(
      AtLookUp atLookUp, String atSign, String enrollmentId) async {
    String cmd =
        "keys:get:keyName:$enrollmentId.default_self_enc_key.__manage$atSign\n";
    _logger.finer('cmd: $cmd');
    String? lookupResult = await atLookUp.executeCommand(cmd);
    if (lookupResult == null || lookupResult.isEmpty) {
      throw AtEnrollmentException(
          'Unable to lookup encryption privateKey key. Server response is null/empty');
    }
    var jsonString = lookupResult.replaceFirst(RegExp(r'^data:'), '');

    var map = jsonDecode(jsonString);
    return map;
  }

  Future<void> _waitForPkamAuthSuccess(
    AtLookUp atLookUp,
    String enrollmentIdFromServer,
    Duration retryInterval, {
    required bool logProgress,
    required int maxRetries,
    Future<void>? cancelled,
    required String atSign,
    Duration? approvalTimeout,
  }) async {
    var isCancelled = false;
    Completer<void>? sleeping;
    void wake() {
      final pause = sleeping;
      if (pause != null && !pause.isCompleted) pause.complete();
    }

    void cancel() {
      isCancelled = true;
      wake();
    }

    var limitPassed =
        approvalTimeout != null && approvalTimeout <= Duration.zero;
    final limit = approvalTimeout == null || limitPassed
        ? null
        : Timer(approvalTimeout, () {
            limitPassed = true;
            wake();
          });

    unawaited(
        cancelled?.then((_) => cancel(), onError: (Object _) => cancel()));
    StoppedException cancelledWait() => StoppedException(
        'the wait for enrollment $enrollmentIdFromServer was cancelled');
    // NOTE: one microtask, so a cancel that has already completed is seen
    // before the first poll.
    await Future<void>.value();
    // [maxRetries] is a budget for failures to REACH the atServer, and only
    // those. An enrollment nobody has decided yet is not a failure — the
    // decision is a person's, taken on their own schedule — so a pending
    // answer spends nothing and restores what earlier failures spent. What
    // the budget buys is an exit from an atServer that is genuinely gone,
    // which is why only an unbroken run of failures can exhaust it.
    int consecutiveUnreachable = 0;
    // The same budget, spent by a different thing: a refusal that is neither
    // "not yet decided" nor "denied". Its own counter, because reaching the
    // atServer and understanding what it said are separate questions.
    int consecutiveUnresolvableRefusals = 0;
    try {
      while (true) {
        if (isCancelled) throw cancelledWait();
        final startedOnceLimitPassed = limitPassed;
        var found = ApprovalWaitLastPoll.undecided;
        _logger.info('Attempting pkam auth');
        if (logProgress) {
          _progress.add('PKAM', 'attempting PKAM auth', ProgressEventType.info);
        }
        bool pkamAuthSucceeded = false;
        bool reachedAtServer = true;
        try {
          // _attemptPkamAuth returns boolean value true when authentication is successful.
          // Returns UnAuthenticatedException when authentication fails.
          pkamAuthSucceeded = await atLookUp.pkamAuthenticate();
        } on StoppedException {
          rethrow;
        } on UnAuthenticatedException catch (e) {
          // A refusal is an ANSWER: the atServer was reached and reported on the
          // enrollment, so this costs nothing against the budget.
          // Error codes AT0401 and AT0026 indicate authentication failure due to unapproved enrollment. Retry until the enrollment is approved.
          // The variable _pkamAuthSucceeded is false, allowing for PKAM authentication retries.
          final code = e is AtAuthErrorReplyException ? e.errorCode : null;
          if (code == 'AT0401' || code == 'AT0026') {
            consecutiveUnresolvableRefusals = 0;
            _logger.info('Pkam auth failed: ${e.message}');
          }
          // Error code AT0025 represents Enrollment denied. Therefore, no need to retry; throw exception.
          else if (code == 'AT0025') {
            throw AtEnrollmentDeniedException(
                'The enrollment: $enrollmentIdFromServer is denied');
          }
          // NOTE AT0028 also names a throttled request, but the atServer
          // throttles enrollment requests, never PKAM, so here it means the
          // enrollment expired or never existed, as AT0029 does.
          else if (code == 'AT0028' || code == 'AT0029') {
            final refusal = 'Enrollment $enrollmentIdFromServer has expired or '
                'does not exist: ${e.message}';
            _logger.severe(refusal);
            _progress.add('PKAM', refusal, ProgressEventType.error);
            throw AtEnrollmentExpiredException(refusal);
          } else {
            // Neither "not yet decided" nor "denied", so waiting cannot turn it
            // into an approval — an enrollment revoked mid-wait answers here,
            // as does a key the atServer will not verify. There was no else at
            // all: such a refusal left the catch unlogged and unthrown, and the
            // poll then ran every retryInterval for the life of the process
            // saying nothing. A short run is tolerated in case it is transient;
            // an unbroken one ends the wait carrying the atServer's own
            // sentence, which is the only thing that makes the next occurrence
            // diagnosable.
            consecutiveUnresolvableRefusals++;
            found = ApprovalWaitLastPoll.refused;
            final refusal =
                'Enrollment $enrollmentIdFromServer was refused for a reason '
                'this wait cannot resolve: ${e.message}';
            if (!startedOnceLimitPassed &&
                consecutiveUnresolvableRefusals > maxRetries) {
              _logger.severe(refusal);
              _progress.add('PKAM', refusal, ProgressEventType.error);
              throw AtEnrollmentException(refusal);
            }
            _logger.warning(refusal);
          }
        } catch (e) {
          reachedAtServer = false;
          found = ApprovalWaitLastPoll.unreachable;
          consecutiveUnreachable++;
          String message =
              'Exception occurred when authenticating the atSign caused by ${e.toString()}';
          if (!startedOnceLimitPassed && consecutiveUnreachable > maxRetries) {
            message +=
                ' Activation failed after $maxRetries consecutive attempts';
            _logger.severe(message);
            _progress.add('PKAM', message, ProgressEventType.error);
            rethrow;
          }
          _logger.severe(message);
        }
        if (reachedAtServer) {
          consecutiveUnreachable = 0;
        }
        // NOTE: an approval that answers a poll made before the cancel ends
        // with the cancel.
        if (isCancelled) throw cancelledWait();
        if (pkamAuthSucceeded) {
          if (logProgress) {
            _progress.add(
                'PKAM',
                'Enrollment has been approved'
                    ' (PKAM auth success)',
                ProgressEventType.success);
          }
          _logger.info('Authentication succeeded - request was approved');
          return;
        } else {
          if (startedOnceLimitPassed) {
            throw AtEnrollmentApprovalTimeoutException(
                atSign, enrollmentIdFromServer, approvalTimeout!,
                lastPoll: found);
          }
          // NOTE: a limit that passed during this poll ends the pause before
          // the next one at once.
          if (limitPassed && !startedOnceLimitPassed) continue;
          if (logProgress) {
            _progress.add(
                'PKAM',
                'Auth failed, not yet approved.'
                    ' Will retry in ${retryInterval.inSeconds} seconds',
                ProgressEventType.info);
          }
          _logger.info('Will retry pkam in ${retryInterval.inSeconds} seconds');
          final pause = sleeping = Completer<void>();
          final timer = Timer(retryInterval, () {
            if (!pause.isCompleted) pause.complete();
          });
          await pause.future;
          timer.cancel();
          sleeping = null;
        }
      }
    } finally {
      limit?.cancel();
    }
  }
}
