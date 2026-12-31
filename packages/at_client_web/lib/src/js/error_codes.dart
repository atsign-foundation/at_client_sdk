import 'package:at_auth/at_auth.dart';
import 'package:at_auth/passkey.dart'
    show
        PasskeyCeremonyException,
        PasskeyRecordAuthenticationException,
        PrfUnavailableException,
        UnsupportedPasskeyRecordException;
import 'package:at_client/at_client.dart';
import 'package:at_client/passkey.dart'
    show
        AtServerAtKeysWriteException,
        MissingAtKeysDocumentException,
        PasskeyLostException,
        PasskeyOnboardingIncompleteException,
        PkamRefusedException,
        PublicKeyMismatchException;
import 'package:at_lookup/at_lookup.dart' show AtLookUpException;

import '../collections/js_collections_adapter.dart' show maxItemDataDepth;
import '../exceptions.dart';
import '../log_text.dart';
import '../session/session_open.dart' show AlreadyOpenSessionError;

// The one place an exception becomes an error code and a message for JS.
// Both are pure functions of the thrown type and its structured fields: no
// exception's own text ever chooses a code, and the bridge authors every
// message JS sees. The only text it passes through from an exception is the id
// refusal AtCollection words itself (CollectionRefusal.itemId), the browser's
// own error name on a storage failure (IndexedDbException.browserError), and
// the id and owner an error carries, each bounded by [boundedRejectionText];
// every other message is fixed here or built from structured fields.

/// The `AtError.code` for [error]: one string per typed exception the
/// session layer throws (including [AlreadyOpenSessionError], the one
/// `StateError` that has a code of its own), a `COLLECTION_*` code for a
/// collection failure, and `internal` for anything else, every other
/// `StateError` among it.
String errorCodeOf(Object error) => switch (error) {
      InvalidArgumentException() => 'invalid_argument',
      JsCollectionsError(:final kind) => collectionErrorCode(kind),
      NotifyFailedException(:final kind) => switch (kind) {
          NotifyFailure.sendFailed => 'notify_failed',
          NotifyFailure.offline => 'offline',
          NotifyFailure.timeout => 'timeout',
        },
      // A lost passkey whose cause is an atServer refusal of the key it
      // derives is terminal, so it takes the refusal code. Any other lost
      // passkey (a cancelled prompt, no enrollment pointer, a corrupt one)
      // reaches the default arm as `internal`.
      PasskeyLostException(cause: PkamRefusedException()) => 'pkam_refused',
      AtOpenRefusedException() ||
      AtCredentialRefusedException() ||
      PkamRefusedException() ||
      UnAuthenticatedException() =>
        'pkam_refused',
      PortalSessionOfflineException() => 'offline',
      SetupLockTimeoutException() => 'timeout',
      IndexedDbException() ||
      AtServerAtKeysWriteException() =>
        'storage_failed',
      AtEnrollmentPendingException() ||
      PasskeyOnboardingIncompleteException() ||
      MissingAtKeysDocumentException() =>
        'onboarding_incomplete',
      EnrollmentConveyanceException() => 'enrollment_conveyance_failed',
      EnrollmentInFlightException() => 'enrollment_in_flight',
      AtEnrollmentException() ||
      AtInvalidEnrollmentException() =>
        'enrollment_denied',
      SessionClosedException() || StoppedException() => 'closed',
      UnsupportedKeyMaterialException() ||
      UnsupportedOperationException() ||
      UnsupportedError() ||
      ManageAccessRequiredException() ||
      PrfUnavailableException() ||
      UnsupportedPasskeyRecordException() =>
        'unsupported',
      AlreadyOpenException() ||
      AlreadyOpenSessionError() ||
      AtStorageInUseException() =>
        'already_open',
      InvalidKeyException() ||
      InvalidAtSignException() ||
      AtKeysUnusableException() ||
      AtKeysValidationException() ||
      AtKeysParseException() ||
      AtKeysFormatException() ||
      AtKeysSourceAbsentException() ||
      AtKeysFileOverwriteException() ||
      AtKeyException() ||
      InvalidAtKeyException() ||
      AtSigningException() ||
      AtSigningVerificationException() ||
      AtEncryptionException() ||
      AtDecryptionException() ||
      PasskeyRecordAuthenticationException() ||
      PublicKeyMismatchException() ||
      PasskeyCeremonyException() ||
      AtAuthenticationException() =>
        'bad_key',
      AtLookUpException(:final errorCode) => _lookUpCode(errorCode),
      _ => 'internal',
    };

/// The code for an at_lookup failure, from its own error code: a failed
/// authentication keeps its meaning, and any other code is unexpected.
String _lookUpCode(String errorCode) => switch (errorCode) {
      'AT0401' => 'pkam_refused',
      _ => 'internal',
    };

/// The `COLLECTION_*` code for a collection failure of [kind].
String collectionErrorCode(CollectionFailure kind) => switch (kind) {
      CollectionFailure.invalidArgument => 'COLLECTION_INVALID_ARGUMENT',
      CollectionFailure.notFound => 'COLLECTION_ITEM_NOT_FOUND',
      CollectionFailure.notOwner => 'COLLECTION_ITEM_NOT_OWNER',
      CollectionFailure.alreadyExists => 'COLLECTION_ITEM_ALREADY_EXISTS',
      CollectionFailure.hasSubItems => 'COLLECTION_ITEM_HAS_SUB_ITEMS',
      CollectionFailure.unreadable => 'COLLECTION_ITEM_UNREADABLE',
      CollectionFailure.typeMismatch => 'COLLECTION_TYPE_MISMATCH',
      CollectionFailure.wrongType => 'COLLECTION_ITEM_WRONG_TYPE',
      CollectionFailure.partialFailure => 'COLLECTION_PARTIAL_FAILURE',
      CollectionFailure.failed => 'COLLECTION_FAILED',
      CollectionFailure.tooDeep => 'COLLECTION_ITEM_TOO_DEEP',
    };

/// The codes [errorCodeOf] returns that are not `COLLECTION_*` ones: the
/// closed set, sorted. `tool/manifest.dart` publishes it as `errorCodes` in
/// `bridge-manifest.json`.
const atErrorCodes = <String>[
  'already_open',
  'bad_key',
  'closed',
  'enrollment_conveyance_failed',
  'enrollment_denied',
  'enrollment_in_flight',
  'internal',
  'invalid_argument',
  'notify_failed',
  'offline',
  'onboarding_incomplete',
  'pkam_refused',
  'storage_failed',
  'timeout',
  'unsupported',
];

/// Every [collectionErrorCode] value, sorted: the closed set of
/// `COLLECTION_*` codes a [JsCollectionsError] can carry.
/// `tool/manifest.dart` publishes it as `collectionErrorCodes` in
/// `bridge-manifest.json`.
const collectionErrorCodes = <String>[
  'COLLECTION_FAILED',
  'COLLECTION_INVALID_ARGUMENT',
  'COLLECTION_ITEM_ALREADY_EXISTS',
  'COLLECTION_ITEM_HAS_SUB_ITEMS',
  'COLLECTION_ITEM_NOT_FOUND',
  'COLLECTION_ITEM_NOT_OWNER',
  'COLLECTION_ITEM_TOO_DEEP',
  'COLLECTION_ITEM_UNREADABLE',
  'COLLECTION_ITEM_WRONG_TYPE',
  'COLLECTION_PARTIAL_FAILURE',
  'COLLECTION_TYPE_MISMATCH',
];

/// The message JS sees for [error]: fixed here, or built from the exception's
/// fields, each echoed field bounded to one line. An argument message names the
/// parameter, never the value it received; a collection refusal may quote its
/// subject, cut to one bounded line.
String atErrorMessage(Object error) => switch (error) {
      InvalidArgumentException() => _argumentMessage(error),
      JsCollectionsError() => _collectionMessage(error),
      NotifyFailedException(:final kind) => switch (kind) {
          NotifyFailure.sendFailed => 'sending the notification failed',
          NotifyFailure.offline => 'the atServer could not be reached',
          NotifyFailure.timeout =>
            "the notification's outcome was not known in time",
        },
      AtOpenRefusedException(:final state) =>
        'the atServer refused the session (${state.cause?.name ?? 'refused'})',
      AtCredentialRefusedException(:final state) =>
        'the atServer refused the credential (${state.cause?.name ?? 'refused'})',
      PortalSessionOfflineException(:final state) =>
        'the session could not reach the atServer (${state.cause?.name ?? 'offline'})',
      AtEnrollmentPendingException() =>
        'onboarding is incomplete: no usable credential',
      PasskeyOnboardingIncompleteException() ||
      MissingAtKeysDocumentException() =>
        'onboarding is incomplete: log in with the passkey to finish it',
      EnrollmentConveyanceException(:final keyPackageStatus) =>
        'enrollment approved on server, but key conveyance failed (${keyPackageStatus.name})',
      EnrollmentInFlightException() => enrollmentInFlightMessage,
      AtEnrollmentException() ||
      AtInvalidEnrollmentException() =>
        'the enrollment request was denied or is not pending',
      SessionClosedException() || StoppedException() => sessionClosedMessage,
      UnsupportedKeyMaterialException() =>
        'the keys carry unsupported cryptographic material',
      ManageAccessRequiredException() => manageAccessRequiredMessage,
      UnsupportedOperationException(:final operation) => switch (operation) {
          UnsupportedOperation.secureContext =>
            'a secure context (HTTPS) is required',
        },
      // An UnsupportedError maps by type alone: its text is never read or
      // shown, whoever raised it (the setup lock's included).
      UnsupportedError() => 'the operation is not supported here',
      PrfUnavailableException() =>
        'passkey PRF is not available in this browser',
      UnsupportedPasskeyRecordException() =>
        'the stored passkey record is not supported',
      InvalidKeyException() => _keyMessage(error),
      AtNoCredentialException() => 'keys hold no usable credential',
      AtKeysUnusableException() ||
      AtKeysValidationException() ||
      AtKeysParseException() ||
      AtKeysFormatException() ||
      AtKeysSourceAbsentException() ||
      AtKeysFileOverwriteException() =>
        'the keys cannot be used',
      AtKeyException() || InvalidAtKeyException() => 'the key was refused',
      AtSigningException() ||
      AtSigningVerificationException() =>
        'the key material cannot sign or be verified',
      AtEncryptionException() ||
      AtDecryptionException() =>
        'the key material cannot encrypt or decrypt',
      PasskeyLostException(cause: PkamRefusedException()) =>
        'the atServer refused this passkey enrollment',
      PasskeyRecordAuthenticationException() =>
        'the passkey record could not be authenticated',
      PublicKeyMismatchException() =>
        'the keys do not match the published public keys',
      PasskeyCeremonyException() =>
        'the passkey ceremony did not produce a credential',
      AtAuthenticationException() => 'authentication failed',
      InvalidAtSignException() => 'atSign is not valid',
      UnAuthenticatedException() ||
      PkamRefusedException() =>
        'the atServer refused the session',
      SetupLockTimeoutException() => 'another tab is setting up this atSign',
      IndexedDbException(:final browserError) => _storageMessage(browserError),
      AtServerAtKeysWriteException() =>
        'the passkey key store is not available',
      AlreadyOpenException() ||
      AlreadyOpenSessionError() ||
      AtStorageInUseException() =>
        alreadyOpenMessage,
      AtLookUpException(:final errorCode) => switch (_lookUpCode(errorCode)) {
          'pkam_refused' => 'the atServer refused the session',
          _ => 'internal error',
        },
      _ => 'internal error',
    };

/// [value] on one line and at most [maxErrorMessageLength] long: the one bound
/// every message and every echoed rejection field shares, so a peer-chosen id
/// or owner cannot carry control characters or unbounded text into JS.
String boundedRejectionText(String value) =>
    truncateText(singleLine(value), maxErrorMessageLength);

/// What each parameter the session validates by itself has to be, for an
/// [InvalidArgumentException] that names no `expected`. The namespace is not
/// here: the opener refuses it as an [ArgumentError] and the bridge words it.
const _expectedOf = {
  'regex': 'a valid regular expression',
};

/// The storage failure's message, naming the browser's own error name (such as
/// `QuotaExceededError`) when it gave one. The whole message is bounded, so a
/// long name is cut and never carries a line break; a blank name is left out.
String _storageMessage(String? browserError) {
  const message = 'the browser storage failed';
  final name = browserError == null ? '' : singleLine(browserError).trim();
  return name.isEmpty ? message : boundedRejectionText('$message ($name)');
}

String _keyMessage(InvalidKeyException error) =>
    boundedRejectionText(switch (error) {
      InvalidKeyException(:final field?) => _argumentMessage(field),
      InvalidKeyException(:final refusal) => switch (refusal) {
          KeyRefusal.publicKey => 'public keys cannot be sent with notify',
          KeyRefusal.cachedKey => 'cached keys cannot be sent with notify',
          KeyRefusal.sharedWithMissing => 'notify needs sharedWith',
          KeyRefusal.sharedWithInvalid => 'sharedWith must be a valid atSign',
          KeyRefusal.sharedByInvalid => 'sharedBy must be a valid atSign',
          KeyRefusal.sharedByMismatch =>
            'sharedBy must match the session atSign',
          KeyRefusal.atKey => 'key is not a valid atKey',
          KeyRefusal.keysJson => 'keys is not valid JSON',
          KeyRefusal.keysDocument => 'keys is not a usable .atKeys document',
          KeyRefusal.field => 'key is not valid',
        },
    });

String _argumentMessage(InvalidArgumentException error) {
  final name = error.parameter;
  if (error.missing) return boundedRejectionText('$name must not be null');
  final expected = error.expected ?? _expectedOf[error.parameter] ?? 'valid';
  return boundedRejectionText('$name must be $expected');
}

String _collectionMessage(JsCollectionsError error) {
  final id = _token(error.id ?? '');
  final owner = _atSign(error.owner);
  return boundedRejectionText(switch (error.kind) {
    CollectionFailure.invalidArgument => _refusalMessage(error),
    CollectionFailure.notFound => 'item not found',
    CollectionFailure.notOwner =>
      'item $id is owned by $owner, not ${_atSign(error.collectionOwner)}',
    CollectionFailure.alreadyExists => 'item already exists',
    CollectionFailure.hasSubItems => 'item has sub-items',
    CollectionFailure.unreadable => error.owner == null
        ? 'item $id could not be read'
        : 'item $id owned by $owner could not be read',
    CollectionFailure.typeMismatch =>
      'a where clause compared values of different types',
    CollectionFailure.wrongType =>
      'item $id is a ${_token(error.foundType ?? '')}, '
          'not a ${_token(error.expectedType ?? '')}',
    CollectionFailure.partialFailure =>
      '${error.failures.length} key-level write(s) failed',
    CollectionFailure.failed => 'operation failed',
    CollectionFailure.tooDeep =>
      'item data nests deeper than $maxItemDataDepth levels',
  });
}

/// The at_client [PredicateOp] each `where` operator JS writes names: the one
/// table of JS operator spellings, read by the bridge to parse a query and by
/// [atErrorMessage] to word a refusal.
const whereOps = <String, PredicateOp>{
  '==': PredicateOp.eq,
  '!=': PredicateOp.neq,
  '<': PredicateOp.lt,
  '<=': PredicateOp.lte,
  '>': PredicateOp.gt,
  '>=': PredicateOp.gte,
  'isNull': PredicateOp.isNull,
  'isNotNull': PredicateOp.isNotNull,
};

/// [whereOps] read backwards: a [PredicateOp] name to the spelling JS writes.
final _whereTokens = {
  for (final MapEntry(key: token, value: op) in whereOps.entries) op.name: token
};

/// [subject] as JS wrote the operator it names: a [PredicateOp] name maps back
/// through [whereOps]; any other text (an operator the caller wrote that no
/// [PredicateOp] names) is its own spelling.
String _operatorToken(String subject) => _whereTokens[subject] ?? subject;

String _refusalMessage(JsCollectionsError error) {
  final subject = _token(error.subject ?? '');
  final operator = _token(_operatorToken(error.subject ?? ''));
  return switch (error.refusal) {
    CollectionRefusal.collectionName =>
      'collection name must be a valid key name',
    CollectionRefusal.type =>
      'type must be a non-empty string of at most 128 characters '
          'with no line break',
    CollectionRefusal.reservedType =>
      'type "binary" is reserved for byte items',
    CollectionRefusal.expiration => 'expirationMs must be > 0',
    CollectionRefusal.reopenExpiration =>
      'collection is already open with a different expiration',
    CollectionRefusal.eventSource => 'unknown eventSource $subject',
    CollectionRefusal.wherePath => 'empty segment in where path $subject',
    CollectionRefusal.whereOperator => 'unknown where operator $subject',
    CollectionRefusal.whereValue =>
      'where $operator needs a number or string value',
    CollectionRefusal.whereStructuredValue =>
      'where $operator does not compare an object or array value',
    CollectionRefusal.atSign => 'invalid atSign',
    CollectionRefusal.itemId => error.subject ?? 'invalid argument',
    CollectionRefusal.typeTag =>
      'collection is already open with a different type',
    null => 'invalid argument',
  };
}

/// [atSign] on one line; an atSign is validated where it is built.
String _atSign(String? atSign) => singleLine(atSign ?? '');

/// [value] as one quoted token of at most 64 characters, control and
/// direction characters escaped.
String _token(String value) => sanitizeLogText(value, maxLength: 64);
