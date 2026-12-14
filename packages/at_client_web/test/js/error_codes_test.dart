import 'dart:async';

import 'package:at_auth/at_auth.dart' show AtEnrollmentResponse;
import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart' show KeyPackageStatus;
import 'package:at_client/passkey.dart'
    show PasskeyLostException, PkamRefusedException;
import 'package:at_client_web/src/exceptions.dart';
import 'package:at_client_web/src/js/error_codes.dart';
import 'package:at_client_web/src/log_text.dart' show singleLine;
import 'package:at_client_web/src/session/session_open.dart'
    show AlreadyOpenSessionError;
import 'package:at_lookup/at_lookup.dart' show AtLookUpException;
import 'package:test/test.dart';

import 'error_code_inventory.dart';

/// A `TypeError` raised the way one is in practice.
TypeError _typeError() {
  try {
    Object value = 'text';
    value as int;
  } on TypeError catch (e) {
    return e;
  }
  throw StateError('unreachable');
}

void main() {
  final cases = <String, (Object, String)>{
    'AtOpenRefusedException': (
      AtOpenRefusedException(
          '@alice', AtConnectionState.refused(AtConnectionCause.revoked)),
      'pkam_refused'
    ),
    'PortalSessionOfflineException': (
      PortalSessionOfflineException(
          '@alice', AtConnectionState.offline(AtConnectionCause.unreachable)),
      'offline'
    ),
    'AtEnrollmentPendingException': (
      AtEnrollmentPendingException('@alice', ['eid']),
      'onboarding_incomplete'
    ),
    'EnrollmentConveyanceException': (
      EnrollmentConveyanceException('conveyance refused',
          response: AtEnrollmentResponse('eid', EnrollmentStatus.approved),
          keyPackageStatus: KeyPackageStatus.rejected),
      'enrollment_conveyance_failed'
    ),
    'AtEnrollmentException (denied)': (
      AtEnrollmentException('The enrollment: eid is denied'),
      'enrollment_denied'
    ),
    'StoppedException': (StoppedException('wait cancelled'), 'closed'),
    'StoppedException (the session is closed)': (
      StoppedException('the session is closed'),
      'closed'
    ),
    'InvalidArgumentException': (
      InvalidArgumentException('opts', expected: 'an object'),
      'invalid_argument'
    ),
    'EnrollmentInFlightException': (
      EnrollmentInFlightException(),
      'enrollment_in_flight'
    ),
    'UnsupportedKeyMaterialException': (
      UnsupportedKeyMaterialException('@alice'),
      'unsupported'
    ),
    'UnsupportedOperationException': (
      UnsupportedOperationException(UnsupportedOperation.secureContext),
      'unsupported'
    ),
    'UnsupportedError': (UnsupportedError('no locks'), 'unsupported'),
    'ManageAccessRequiredException': (
      ManageAccessRequiredException(),
      'unsupported'
    ),
    'InvalidKeyException': (
      InvalidKeyException(KeyRefusal.sharedWithMissing),
      'bad_key'
    ),
    'AtNoCredentialException': (AtNoCredentialException('@alice'), 'bad_key'),
    'InvalidAtSignException': (InvalidAtSignException('bad'), 'bad_key'),
    'AtClientException': (
      AtClientException('AT0001', 'Unable to connect'),
      'internal'
    ),
    'AlreadyOpenException': (AlreadyOpenException(), 'already_open'),
    'AlreadyOpenSessionError': (
      AlreadyOpenSessionError('@alice'),
      'already_open'
    ),
    'SetupLockTimeoutException': (SetupLockTimeoutException('lock'), 'timeout'),
    'PasskeyLostException': (
      PasskeyLostException('@alice', 'prompt cancelled'),
      'internal'
    ),
    'PasskeyLostException (pkam refused)': (
      PasskeyLostException('@alice', 'refused',
          cause: PkamRefusedException('eid')),
      'pkam_refused'
    ),
    'IndexedDbException': (
      IndexedDbException('open failed', browserError: 'QuotaExceededError'),
      'storage_failed'
    ),
    'AtLookUpException AT0001': (AtLookUpException('AT0001', 'x'), 'internal'),
    'AtLookUpException AT0401': (
      AtLookUpException('AT0401', 'x'),
      'pkam_refused'
    ),
    'NotifyFailedException send failed': (
      NotifyFailedException(NotifyFailure.sendFailed),
      'notify_failed'
    ),
    'NotifyFailedException offline': (
      NotifyFailedException(NotifyFailure.offline),
      'offline'
    ),
    'NotifyFailedException timeout': (
      NotifyFailedException(NotifyFailure.timeout),
      'timeout'
    ),
    'JsCollectionsError carries its own code': (
      JsCollectionsError(CollectionFailure.notFound),
      'COLLECTION_ITEM_NOT_FOUND'
    ),
    'JsCollectionsError partial failure': (
      JsCollectionsError(CollectionFailure.partialFailure),
      'COLLECTION_PARTIAL_FAILURE'
    ),
    'JsCollectionsError invalid argument': (
      JsCollectionsError(CollectionFailure.invalidArgument),
      'COLLECTION_INVALID_ARGUMENT'
    ),
    'JsCollectionsError not owner': (
      JsCollectionsError(CollectionFailure.notOwner),
      'COLLECTION_ITEM_NOT_OWNER'
    ),
    'JsCollectionsError already exists': (
      JsCollectionsError(CollectionFailure.alreadyExists),
      'COLLECTION_ITEM_ALREADY_EXISTS'
    ),
    'JsCollectionsError has sub items': (
      JsCollectionsError(CollectionFailure.hasSubItems),
      'COLLECTION_ITEM_HAS_SUB_ITEMS'
    ),
    'JsCollectionsError unreadable': (
      JsCollectionsError(CollectionFailure.unreadable),
      'COLLECTION_ITEM_UNREADABLE'
    ),
    'JsCollectionsError type mismatch': (
      JsCollectionsError(CollectionFailure.typeMismatch),
      'COLLECTION_TYPE_MISMATCH'
    ),
    'JsCollectionsError wrong type': (
      JsCollectionsError(CollectionFailure.wrongType),
      'COLLECTION_ITEM_WRONG_TYPE'
    ),
    'JsCollectionsError failed': (
      JsCollectionsError(CollectionFailure.failed),
      'COLLECTION_FAILED'
    ),
    'JsCollectionsError too deep': (
      JsCollectionsError(CollectionFailure.tooDeep),
      'COLLECTION_ITEM_TOO_DEEP'
    ),
    'an unknown Exception': (Exception('x'), 'internal'),
    'a non-exception value': ('text', 'internal'),
  };

  for (final MapEntry(key: name, value: (error, code)) in cases.entries) {
    test('$name maps to $code', () => expect(errorCodeOf(error), code));
  }

  test('an at_lookup failure is told from its error code', () {
    for (final (code, mapped) in [
      ('AT0401', 'pkam_refused'),
      ('AT0021', 'internal'),
      ('AT0023', 'internal'),
      ('AT9999', 'internal'),
    ]) {
      expect(errorCodeOf(AtLookUpException(code, inventorySentinel)), mapped,
          reason: code);
    }
  });

  test('every code the bridge can reject with is produced by one mapping', () {
    const mapped = {
      'pkam_refused',
      'offline',
      'timeout',
      'storage_failed',
      'onboarding_incomplete',
      'enrollment_conveyance_failed',
      'enrollment_denied',
      'invalid_argument',
      'enrollment_in_flight',
      'closed',
      'unsupported',
      'bad_key',
      'already_open',
      'notify_failed',
      'internal',
    };
    final produced = cases.values.map((c) => c.$2).toSet();
    expect(produced.containsAll(mapped), isTrue,
        reason: '${mapped.difference(produced)}');
    final sessionCodes =
        produced.where((c) => !c.startsWith('COLLECTION_')).toSet();
    expect(sessionCodes, mapped);
    expect(atErrorCodes.toSet(), sessionCodes);
    final collection = {
      for (final kind in CollectionFailure.values) collectionErrorCode(kind)
    };
    expect(collection, hasLength(11));
    expect(collectionErrorCodes.toSet(), collection);
    expect(
        produced.where((c) => c.startsWith('COLLECTION_')).toSet(), collection);
  });

  test(
      'every inventoried exception maps to the code the table pins and a bounded, one-line message that echoes no value',
      () {
    for (final (:error, :code) in exceptionInventory) {
      final name = error.runtimeType.toString();
      expect(errorCodeOf(error), code, reason: name);
      final message = atErrorMessage(error);
      expect(singleLine(message), message, reason: '$name is one line');
      expect(message.length, lessThanOrEqualTo(maxErrorMessageLength),
          reason: '$name is bounded');
      expect(message, isNot(contains(inventorySentinel)),
          reason: '$name echoes a value');
      expect(message, isNot(contains('Exception')),
          reason: '$name leaks a type');
    }
  });

  test(
      'a Dart Error and the types the table pins as unexpected map to internal',
      () {
    final errors = <Object>[
      StateError(inventorySentinel),
      ArgumentError(inventorySentinel),
      RangeError(inventorySentinel),
      AssertionError(inventorySentinel),
      _typeError(),
    ];
    for (final error in errors) {
      expect(errorCodeOf(error), 'internal', reason: '${error.runtimeType}');
      expect(atErrorMessage(error), 'internal error');
    }
    // An unexpected non-Error type is internal too; FormatException is not
    // the AtKeys format exception the map names.
    for (final error in [
      FormatException(inventorySentinel),
      inventorySentinel
    ]) {
      expect(errorCodeOf(error), 'internal');
      expect(atErrorMessage(error), 'internal error');
    }
  });

  test('every closed rejection carries the same fixed message', () {
    for (final error in [
      StoppedException('the session is closed'),
      StoppedException('wait cancelled on client 0x7f'),
    ]) {
      expect(errorCodeOf(error), 'closed');
      expect(atErrorMessage(error), 'the session is closed');
    }
    expect(atErrorMessage(StoppedException('x')), isNot(contains('Exception')));
  });

  test('every closed rejection also matches the exception a session throws',
      () {
    expect(atErrorMessage(SessionClosedException()),
        atErrorMessage(StoppedException('x')));
  });

  test('a setup lock that is not granted rejects timeout with a fixed message',
      () {
    final error = SetupLockTimeoutException(inventorySentinel);
    expect(errorCodeOf(error), 'timeout');
    expect(atErrorMessage(error), 'another tab is setting up this atSign');
  });

  test(
      'a passkey sign-in that did not complete rejects internal with the generic message',
      () {
    final error = PasskeyLostException('@alice', inventorySentinel,
        cause: Exception(inventorySentinel));
    expect(errorCodeOf(error), 'internal');
    expect(atErrorMessage(error), 'internal error');
    expect(atErrorMessage(error), isNot(contains(inventorySentinel)));
  });

  test(
      'a passkey lost to an atServer refusal rejects pkam_refused with a fixed message',
      () {
    final error = PasskeyLostException('@alice', inventorySentinel,
        cause: PkamRefusedException('eid'));
    expect(errorCodeOf(error), 'pkam_refused');
    expect(
        atErrorMessage(error), 'the atServer refused this passkey enrollment');
  });

  test('a storage failure names the browser error and never a value', () {
    final quota = atErrorMessage(IndexedDbException(inventorySentinel,
        browserError: 'QuotaExceededError'));
    expect(quota, contains('QuotaExceededError'));
    expect(quota, isNot(contains(inventorySentinel)));
    final blocked = IndexedDbException('open blocked by another connection');
    expect(errorCodeOf(blocked), 'storage_failed');
    expect(atErrorMessage(blocked), 'the browser storage failed');
  });

  group('a storage failure echoes the browser error name, bounded', () {
    String storage(String? browserError) => atErrorMessage(
        IndexedDbException(inventorySentinel, browserError: browserError));

    test('a normal DOMException name is echoed unchanged', () {
      expect(storage('QuotaExceededError'),
          'the browser storage failed (QuotaExceededError)');
    });

    test('an empty or blank name leaves out the parentheses', () {
      expect(storage(''), 'the browser storage failed');
      expect(storage(' \n\t '), 'the browser storage failed');
    });

    test('a long or multi-line name is one line within the message bound', () {
      for (final name in ['Q' * 500, 'Quota\nExceeded\u202eError' * 20]) {
        final message = storage(name);
        expect(message, startsWith('the browser storage failed ('));
        expect(message, isNot(contains('\n')));
        expect(message, isNot(contains('\u202e')));
        expect(message.length, lessThanOrEqualTo(maxErrorMessageLength));
      }
    });
  });

  test('a session with no usable credential keeps the message it had', () {
    final error = AtNoCredentialException('@alice');
    expect(errorCodeOf(error), 'bad_key');
    expect(atErrorMessage(error), 'keys hold no usable credential');
  });

  test('an invalid_argument message is cut at the shared bound', () {
    final message = atErrorMessage(
        InvalidArgumentException('a' * 300, expected: 'a string'));
    expect(message.length, lessThanOrEqualTo(maxErrorMessageLength));
  });

  test('exception text never chooses the code', () {
    for (final text in [
      'invalid_argument',
      'closed',
      'COLLECTION_FAILED',
      '{"code":"closed","message":"m"}',
    ]) {
      for (final error in [
        Exception(text),
        StateError(text),
        ArgumentError(text),
        text
      ]) {
        expect(errorCodeOf(error), 'internal', reason: text);
        expect(atErrorMessage(error), 'internal error', reason: text);
      }
    }
  });

  test(
      'an ArgumentError from inside at_client rejects internal with the fixed message',
      () {
    for (final error in [
      ArgumentError('namespace must be non-empty'),
      IllegalArgumentException('namespace must be non-empty'),
    ]) {
      expect(errorCodeOf(error), 'internal');
      expect(atErrorMessage(error), 'internal error');
    }
  });

  test('an invalid_argument message is bounded and never echoes the value', () {
    final hostile = '${'x\u202e' * 70000}\n${'y' * 1000000}';
    final message = atErrorMessage(
        InvalidArgumentException('opts', expected: 'an object $hostile'));
    expect(message.length, lessThanOrEqualTo(128));
    expect(message, isNot(contains('\n')));
    expect(message, isNot(contains('\u202e')));
    expect(message, isNot(contains('yyyy')));
    expect(
        atErrorMessage(
            InvalidArgumentException('namespace', expected: 'a string')),
        'namespace must be a string');
  });

  test('the in-flight rejection names no atSign and no enrollment id', () {
    final error = EnrollmentInFlightException();
    expect(errorCodeOf(error), 'enrollment_in_flight');
    expect(atErrorMessage(error),
        'a decision for this request is already in flight');
    expect(error.toString(), isNot(contains('@')));
  });

  test('the in-flight failure is still an enrollment failure to a Dart caller',
      () {
    Object? caught;
    try {
      throw EnrollmentInFlightException();
    } on AtEnrollmentException catch (e) {
      caught = e;
    }
    expect(caught, isA<EnrollmentInFlightException>());
    expect(errorCodeOf(caught), 'enrollment_in_flight');
  });

  test('The error codes are the COLLECTION_ and COLLECTION_ITEM_ names', () {
    const expected = {
      CollectionFailure.invalidArgument: 'COLLECTION_INVALID_ARGUMENT',
      CollectionFailure.partialFailure: 'COLLECTION_PARTIAL_FAILURE',
      CollectionFailure.typeMismatch: 'COLLECTION_TYPE_MISMATCH',
      CollectionFailure.failed: 'COLLECTION_FAILED',
      CollectionFailure.notFound: 'COLLECTION_ITEM_NOT_FOUND',
      CollectionFailure.notOwner: 'COLLECTION_ITEM_NOT_OWNER',
      CollectionFailure.alreadyExists: 'COLLECTION_ITEM_ALREADY_EXISTS',
      CollectionFailure.unreadable: 'COLLECTION_ITEM_UNREADABLE',
      CollectionFailure.hasSubItems: 'COLLECTION_ITEM_HAS_SUB_ITEMS',
      CollectionFailure.wrongType: 'COLLECTION_ITEM_WRONG_TYPE',
      CollectionFailure.tooDeep: 'COLLECTION_ITEM_TOO_DEEP',
    };
    expect(expected.keys.toSet(), CollectionFailure.values.toSet());
    for (final MapEntry(:key, :value) in expected.entries) {
      expect(errorCodeOf(JsCollectionsError(key)), value);
      expect(collectionErrorCode(key), value);
    }
    expect(expected.values.toSet(), hasLength(11));
  });

  group('the bridge authors every message JS sees', () {
    String text(Object e) => atErrorMessage(e);

    test('a session argument error names its parameter from the fields', () {
      expect(text(InvalidArgumentException('regex')),
          'regex must be a valid regular expression');
      expect(
          text(InvalidArgumentException('owner', expected: 'a valid atSign')),
          'owner must be a valid atSign');
      expect(text(InvalidArgumentException.missing('opts')),
          'opts must not be null');
    });

    test('a key refusal is worded from its enum, never from exception text',
        () {
      for (final refusal in KeyRefusal.values) {
        final message = text(InvalidKeyException(refusal));
        expect(message, isNotEmpty, reason: refusal.name);
        expect(message.length, lessThanOrEqualTo(maxErrorMessageLength));
      }
      expect(text(InvalidKeyException(KeyRefusal.sharedWithMissing)),
          'notify needs sharedWith');
      expect(text(InvalidKeyException(KeyRefusal.keysJson)),
          'keys is not valid JSON');
      expect(
          text(InvalidKeyException.field(
              InvalidArgumentException('key', expected: 'a string'))),
          'key must be a string');
    });

    test('each alternative of a shared message arm is worded with that message',
        () {
      const expected = {
        alreadyOpenMessage: [
          'AlreadyOpenException',
          'AlreadyOpenSessionError',
          'AtStorageInUseException',
        ],
        'the atServer refused the session': [
          'UnAuthenticatedException',
          'PkamRefusedException',
        ],
        'onboarding is incomplete: log in with the passkey to finish it': [
          'PasskeyOnboardingIncompleteException',
          'MissingAtKeysDocumentException',
        ],
        'the enrollment request was denied or is not pending': [
          'AtEnrollmentException',
          'AtInvalidEnrollmentException',
        ],
        'the keys cannot be used': [
          'AtKeysUnusableException',
          'AtKeysValidationException',
          'AtKeysParseException',
          'AtKeysFormatException',
          'AtKeysSourceAbsentException',
          'AtKeysFileOverwriteException',
        ],
        'the key was refused': [
          'AtKeyException',
          'InvalidAtKeyException',
        ],
        'the key material cannot sign or be verified': [
          'AtSigningException',
          'AtSigningVerificationException',
        ],
        'the key material cannot encrypt or decrypt': [
          'AtEncryptionException',
          'AtDecryptionException',
        ],
      };
      final byType = {
        for (final (:error, code: _) in exceptionInventory)
          error.runtimeType.toString(): error
      };
      for (final MapEntry(key: message, value: types) in expected.entries) {
        for (final type in types) {
          final error = byType[type];
          expect(error, isNotNull, reason: '$type is in the inventory');
          expect(atErrorMessage(error!), message, reason: type);
        }
      }
    });

    test('a notify failure is worded from its kind, never from at_client text',
        () {
      const expected = {
        NotifyFailure.sendFailed: (
          'notify_failed',
          'sending the notification failed'
        ),
        NotifyFailure.offline: ('offline', 'the atServer could not be reached'),
        NotifyFailure.timeout: (
          'timeout',
          "the notification's outcome was not known in time"
        ),
      };
      expect(expected.keys.toSet(), NotifyFailure.values.toSet());
      for (final MapEntry(key: kind, value: (code, message))
          in expected.entries) {
        final error = NotifyFailedException(kind);
        expect(errorCodeOf(error), code, reason: kind.name);
        expect(atErrorMessage(error), message, reason: kind.name);
      }
    });

    test('a transport failure outside notify keeps the code and message it had',
        () {
      for (final error in [
        AtConnectException('x'),
        SecondaryConnectException('x'),
        AtIOException('x'),
        UnAuthorizedException('x'),
        AtTimeoutException('x'),
        TimeoutException('x'),
      ]) {
        expect(errorCodeOf(error), 'internal', reason: '${error.runtimeType}');
        expect(atErrorMessage(error), 'internal error',
            reason: '${error.runtimeType}');
      }
    });

    test('an unsupported operation is worded by the bridge, not by its error',
        () {
      for (final error in [
        UnsupportedError('x' * 5000),
        UnsupportedError('line\nbreak sentinel-7\u202e'),
        UnsupportedError('a secure context (HTTPS) is required'),
      ]) {
        final message = text(error);
        expect(message, 'the operation is not supported here');
        expect(message, isNot(contains('sentinel')));
      }
    });

    test('an unsupported operation raised here keeps its text, from its enum',
        () {
      expect(
          text(UnsupportedOperationException(
              UnsupportedOperation.secureContext)),
          'a secure context (HTTPS) is required');
      for (final operation in UnsupportedOperation.values) {
        expect(errorCodeOf(UnsupportedOperationException(operation)),
            'unsupported');
      }
    });

    test('a collection rejection is worded from its kind and fields alone', () {
      final cases = <JsCollectionsError, String>{
        JsCollectionsError(CollectionFailure.notFound): 'item not found',
        JsCollectionsError(CollectionFailure.alreadyExists):
            'item already exists',
        JsCollectionsError(CollectionFailure.hasSubItems): 'item has sub-items',
        JsCollectionsError(CollectionFailure.failed): 'operation failed',
        JsCollectionsError(CollectionFailure.typeMismatch):
            'a where clause compared values of different types',
        JsCollectionsError(CollectionFailure.tooDeep):
            'item data nests deeper than 64 levels',
        JsCollectionsError(CollectionFailure.partialFailure, failures: const [
          {'op': 'put'},
          {'op': 'put'}
        ]): '2 key-level write(s) failed',
        JsCollectionsError(CollectionFailure.notOwner,
            id: 'A1',
            owner: '@bob',
            collectionOwner: '@alice'): 'item is owned by another atSign',
        JsCollectionsError(CollectionFailure.wrongType,
            id: 'a1',
            foundType: 'Note',
            expectedType: 'Todo'): 'item has another type',
        JsCollectionsError(CollectionFailure.unreadable, id: 'a1'):
            'item could not be read',
        JsCollectionsError(CollectionFailure.unreadable,
            id: 'a1', owner: '@bob'): 'item could not be read',
        JsCollectionsError(CollectionFailure.invalidArgument):
            'invalid argument',
        JsCollectionsError(CollectionFailure.invalidArgument,
                refusal: CollectionRefusal.collectionName):
            'collection name must be a valid key name',
        JsCollectionsError(CollectionFailure.invalidArgument,
                refusal: CollectionRefusal.type):
            'type must be a non-empty string of at most 128 characters with no line break',
        JsCollectionsError(CollectionFailure.invalidArgument,
                refusal: CollectionRefusal.reservedType):
            'type "binary" is reserved for byte items',
        JsCollectionsError(CollectionFailure.invalidArgument,
            refusal: CollectionRefusal.expiration): 'expirationMs must be > 0',
        JsCollectionsError(CollectionFailure.invalidArgument,
                refusal: CollectionRefusal.reopenExpiration):
            'collection is already open with a different expiration',
        JsCollectionsError(CollectionFailure.invalidArgument,
            refusal: CollectionRefusal.eventSource,
            subject: 'x'): 'unknown eventSource',
        JsCollectionsError(CollectionFailure.invalidArgument,
            refusal: CollectionRefusal.wherePath,
            subject: 'a..b'): 'empty segment in where path',
        JsCollectionsError(CollectionFailure.invalidArgument,
            refusal: CollectionRefusal.whereOperator,
            subject: '=<'): 'unknown where operator',
        JsCollectionsError(CollectionFailure.invalidArgument,
            refusal: CollectionRefusal.whereValue,
            subject: 'lt'): 'where operator needs a number or string value',
        JsCollectionsError(CollectionFailure.invalidArgument,
                refusal: CollectionRefusal.whereStructuredValue,
                subject: 'neq'):
            'where operator does not compare an object or array value',
        JsCollectionsError(CollectionFailure.invalidArgument,
            refusal: CollectionRefusal.atSign): 'invalid atSign',
        JsCollectionsError(CollectionFailure.invalidArgument,
            refusal: CollectionRefusal.itemId,
            subject: 'id must not be empty'): 'invalid item id',
        JsCollectionsError(CollectionFailure.invalidArgument,
                refusal: CollectionRefusal.typeTag):
            'collection is already open with a different type',
      };
      for (final MapEntry(key: error, value: expected) in cases.entries) {
        expect(text(error), expected, reason: error.toString());
      }
      expect(cases.keys.map((error) => error.refusal).toSet(),
          {...CollectionRefusal.values, null},
          reason: 'every refusal, and the unrefused default, needs a case');
    });

    test('a collection message names no id, owner, type or subject', () {
      const hostile = 'sentinel\n\u202e';
      for (final error in [
        JsCollectionsError(CollectionFailure.notOwner,
            id: 'sentinel-id',
            owner: '@sentinel-owner',
            collectionOwner: '@sentinel-collection'),
        JsCollectionsError(CollectionFailure.unreadable,
            id: 'sentinel-id', owner: '@sentinel-owner'),
        JsCollectionsError(CollectionFailure.wrongType,
            id: 'sentinel-id',
            foundType: 'sentinel-found',
            expectedType: 'sentinel-expected'),
        for (final refusal in CollectionRefusal.values)
          JsCollectionsError(CollectionFailure.invalidArgument,
              refusal: refusal, subject: '${hostile}sentinel-subject'),
      ]) {
        final message = text(error);
        expect(message, isNot(contains('sentinel')), reason: message);
        expect(message, isNot(contains('\n')));
        expect(message, isNot(contains('\u202e')));
        expect(message.length, lessThanOrEqualTo(maxErrorMessageLength));
      }
    });

    test('an item id refusal is worded by the bridge, not by AtCollection', () {
      final message = text(JsCollectionsError(CollectionFailure.invalidArgument,
          refusal: CollectionRefusal.itemId, subject: 'id\n${'z' * 400}'));
      expect(message, 'invalid item id');
    });

    test('a Dart caller still reads a message on each exception', () {
      expect(InvalidArgumentException('regex').message, contains('regex'));
      expect(
          JsCollectionsError(CollectionFailure.notFound).message, isNotEmpty);
    });
  });
}
