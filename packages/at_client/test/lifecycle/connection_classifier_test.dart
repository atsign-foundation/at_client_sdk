import 'dart:async';

import 'package:at_client/at_client.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:test/test.dart';

import 'at_lookup_messages.dart';

/// What each failure a connection can raise says about the connection.
///
/// The error codes and the message shapes are raw literals on purpose: the
/// codes are the atServer's wire vocabulary, and the texts are what at_lookup
/// and the address finder produce today, captured from a run against a
/// refused port. A change to either is a change to what this classifies.
void main() {
  // What the authenticator raises when the atServer refuses the credentials:
  // the atServer's own `error:` line, appended to at_lookup's sentence.
  const revokedText =
      'Failed connecting to @alice. error:AT0027:Apkam Access Revoked';
  const unauthenticatedText =
      'Failed connecting to @alice. error:AT0401:Client authentication failed';
  const expiredText =
      'Failed connecting to @alice. error:AT0029:Apkam Enrollment Expired';
  const deniedText =
      'Failed connecting to @alice. error:AT0025:Apkam Auth Denied';
  const pendingText =
      'Failed connecting to @alice. error:AT0026:Apkam Auth Failed';

  // What the address finder raises when the atDirectory refuses the connect,
  // as captured from a run; once at_lookup's executeVerb has wrapped it, the
  // type is gone and only this text is left.
  const refusedConnectText =
      'Exception: Connecting to 127.0.0.1:1 : SocketException: Connection '
      'refused (OS Error: Connection refused, errno = 61), address = '
      '127.0.0.1, port = 55288';

  void expectClassified(Object error, AtConnectionOutcome outcome,
      AtConnectionCause? cause, String reason) {
    final state = classifyConnectionFailure(error);
    expect(state, isNotNull, reason: '$reason: $error was not classified');
    expect(state!.outcome, outcome, reason: reason);
    expect(state.cause, cause, reason: reason);
    if (outcome != AtConnectionOutcome.online) {
      expect(state.error, same(error), reason: 'the state carries what threw');
    }
  }

  group('a refusal is read from the atServer\'s code', () {
    test('typed, as the authenticator raises it', () {
      expectClassified(
          AtAuthErrorReplyException(revokedText, errorCode: 'AT0027'),
          AtConnectionOutcome.refused,
          AtConnectionCause.revoked,
          'AT0027 is a revoked enrollment');
      expectClassified(
          AtAuthErrorReplyException(unauthenticatedText, errorCode: 'AT0401'),
          AtConnectionOutcome.refused,
          AtConnectionCause.unauthenticated,
          'AT0401 is a credential that did not authenticate');
      expectClassified(
          AtAuthErrorReplyException(expiredText, errorCode: 'AT0029'),
          AtConnectionOutcome.refused,
          AtConnectionCause.invalidEnrollment,
          'AT0029 is an expired enrollment');
      expectClassified(
          AtAuthErrorReplyException(deniedText, errorCode: 'AT0025'),
          AtConnectionOutcome.refused,
          AtConnectionCause.enrollmentDenied,
          'AT0025 is a denied enrollment');
      expectClassified(
          AtAuthErrorReplyException(pendingText, errorCode: 'AT0026'),
          AtConnectionOutcome.refused,
          AtConnectionCause.enrollmentNotApproved,
          'AT0026 is an enrollment not yet approved');
      expectClassified(
          UnAuthenticatedException('Auth failed'),
          AtConnectionOutcome.refused,
          AtConnectionCause.unauthenticated,
          'a refusal carrying no code is still a refusal');
    });

    test(
        'Given a PKAM refusal, when executeVerb wraps it, then the classifier '
        'reads the code from what it wrapped', () {
      expectClassified(
          AtLookUpException('AT0401', 'Exception: $revokedText',
              cause:
                  AtAuthErrorReplyException(revokedText, errorCode: 'AT0027')),
          AtConnectionOutcome.refused,
          AtConnectionCause.revoked,
          'the wrapped refusal\'s AT0027 outranks the wrapper\'s AT0401');
      expectClassified(
          AtLookUpException('AT0401', 'Exception: Auth failed',
              cause: UnAuthenticatedException('Auth failed')),
          AtConnectionOutcome.refused,
          AtConnectionCause.unauthenticated,
          'with no code in what it wrapped the refusal stands');
    });

    test(
        'Given an exception whose message merely contains error:AT0027, '
        'then the classifier reads no code from it', () {
      expectClassified(
          UnAuthenticatedException(revokedText),
          AtConnectionOutcome.refused,
          AtConnectionCause.unauthenticated,
          'an authentication failure with no code is refused as such');
      expectClassified(
          AtLookUpException('AT0401', 'Exception: $revokedText'),
          AtConnectionOutcome.refused,
          AtConnectionCause.unauthenticated,
          'a wrapper that wraps nothing typed has only its own code');
      expect(classifyConnectionFailure(AtException(revokedText)), isNull,
          reason: 'text is not a code');
      expect(
          classifyConnectionFailure(AtLookUpException(
              'AT0014', 'Unknown server error: $revokedText')),
          isNull,
          reason: 'text in an unknown error is not a code');
    });

    test('as an error response the atServer sent to a verb', () {
      expectClassified(
          AtLookUpException('AT0027', 'Apkam Access Revoked'),
          AtConnectionOutcome.refused,
          AtConnectionCause.revoked,
          'an error: line decoded by at_lookup carries the code itself');
      expectClassified(
          AtInvalidEnrollmentException('Apkam Enrollment Expired'),
          AtConnectionOutcome.refused,
          AtConnectionCause.invalidEnrollment,
          'the typed form RemoteSecondary rebuilds for AT0029');
    });
  });

  group('no atServer reached is offline', () {
    test('the atDirectory has no atServer for the atSign', () {
      expectClassified(
          SecondaryNotFoundException('No entry in atDirectory for alice'),
          AtConnectionOutcome.offline,
          AtConnectionCause.noAtServer,
          'typed');
      expectClassified(
          AtLookUpException('AT0007', 'No entry in atDirectory for alice'),
          AtConnectionOutcome.offline,
          AtConnectionCause.noAtServer,
          'wrapped');
    });

    test('the atDirectory or atServer cannot be reached, typed', () {
      expectClassified(
          RootServerConnectivityException(refusedConnectText),
          AtConnectionOutcome.offline,
          AtConnectionCause.unreachable,
          'the finder\'s own type');
      expectClassified(
          SecondaryConnectException(
              'unable to connect to atServer for @alice on host:1234'),
          AtConnectionOutcome.offline,
          AtConnectionCause.unreachable,
          'the connect to the atServer failed');
      expectClassified(
          AtTimeoutException('AtLookup.findAtServer for alice timed out'),
          AtConnectionOutcome.offline,
          AtConnectionCause.unreachable,
          'a timeout is nothing reached');
      expectClassified(
          TimeoutException('Future not completed'),
          AtConnectionOutcome.offline,
          AtConnectionCause.unreachable,
          'the attempt\'s own budget expiring');
      expectClassified(
          AtIOException('WebSocket to atserver.example:443 is closed'),
          AtConnectionOutcome.offline,
          AtConnectionCause.unreachable,
          'a transport\'s failed write, whatever its message says');
    });

    test(
        'the atDirectory or atServer cannot be reached, type lost in the '
        'wrapper and read from the text', () {
      expectClassified(
          AtLookUpException('AT0014', refusedConnectText),
          AtConnectionOutcome.offline,
          AtConnectionCause.unreachable,
          'the finder\'s exception has no code, so it arrives as AT0014');
      expectClassified(
          AtLookUpException('AT0021',
              'Exception: unable to connect to atServer for @alice on h:1'),
          AtConnectionOutcome.offline,
          AtConnectionCause.unreachable,
          'SecondaryConnectException has a code');
      expectClassified(
          AtLookUpException('AT0004',
              'Exception: WebSocket to atserver.example:443 is closed'),
          AtConnectionOutcome.offline,
          AtConnectionCause.unreachable,
          'a transport\'s failed write, wrapped by executeVerb');
      expectClassified(
          AtLookUpException('AT0014', 'Request timed out'),
          AtConnectionOutcome.offline,
          AtConnectionCause.unreachable,
          'an empty response is nothing answering');
    });

    test(
        'at_lookup\'s timeout and no-atServer messages, on an '
        'AtClientException that keeps no originalError', () {
      for (final message in [
        atLookupResponseOverdue(5000),
        atLookupServerQuiet(5000, '1000 millis'),
      ]) {
        expectClassified(
            AtClientException.message(message),
            AtConnectionOutcome.offline,
            AtConnectionCause.unreachable,
            'a response that never came');
      }
      expectClassified(
          AtClientException.message(atLookupNoDirectoryEntry('alice')),
          AtConnectionOutcome.offline,
          AtConnectionCause.noAtServer,
          'the atDirectory has no atServer for the atSign');
      expect(
          classifyConnectionFailure(AtClientException.message(
              'Waited for some millis. No response after a while')),
          isNull,
          reason: 'only the digits form is at_lookup\'s');
    });

    test('a connection lost during a read or an authentication', () {
      const lostRead = 'The connection went away before a response arrived';
      const lostAuthentication = 'The connection this authentication began '
          'on closed before it finished, so the rest of it is sent on no '
          'other connection';
      for (final text in [lostRead, lostAuthentication]) {
        expectClassified(
            ConnectionInvalidException(text),
            AtConnectionOutcome.offline,
            AtConnectionCause.unreachable,
            'as pkamAuthenticate and executeCommand raise it');
        expectClassified(
            AtLookUpException('AT0004', 'Exception: $text'),
            AtConnectionOutcome.offline,
            AtConnectionCause.unreachable,
            'as executeVerb wraps it, with a socket error\'s code');
      }
    });
  });

  group('the atServer answering is online, whatever it said', () {
    test('a server error about the request', () {
      expectClassified(
          AtLookUpException.errorReply('AT0015', 'key not found'),
          AtConnectionOutcome.online,
          null,
          'a missing key was looked up on a live connection');
      expectClassified(
          AtLookUpException.errorReply('AT0022', 'bad argument'),
          AtConnectionOutcome.online,
          null,
          'the atServer refusing an argument is the atServer answering');
      expectClassified(
          UnAuthorizedException(
              'Cannot perform llookup on x due to insufficient privilege'),
          AtConnectionOutcome.online,
          null,
          'a privilege refusal is the atServer answering');
    });
  });

  group('nothing about the connection is null', () {
    test('local and caller-side failures', () {
      expect(classifyConnectionFailure(KeyNotFoundException('phone@alice')),
          isNull,
          reason: 'a local keystore miss says nothing about the atServer');
      expect(classifyConnectionFailure(ArgumentError('bad')), isNull);
      expect(
          classifyConnectionFailure(AtLookUpException(
              'AT0022', 'a command is one line',
              cause: IllegalArgumentException('a command is one line'))),
          isNull,
          reason: 'a command at_lookup refused before sending it says '
              'nothing about the atServer');
      expect(classifyConnectionFailure(AtException('something else')), isNull,
          reason: 'an AtException carrying neither a code nor connectivity '
              'text is not read as either');
    });

    test("a proxy's coded refusal of the from: preamble", () {
      // at_lookup throws a proxy's `error:` reply to the preamble through
      // this function, unmarked: no atServer has answered.
      final refusal = errorResponseException('error:AT0015-no such atSign');
      expect(refusal.isErrorReply, isFalse,
          reason: 'the control: at_lookup does not mark it as a reply');
      expect(classifyConnectionFailure(refusal), isNull,
          reason: 'a proxy refusing to route says nothing of the atServer');
    });
  });

  group('an exception rebuilt from an at_lookup failure', () {
    String shape(AtConnectionState? state) =>
        state == null ? 'null' : '${state.outcome.name}/${state.cause?.name}';

    test(
        'is not classified by an original that does not read as offline, '
        'which classifies as it does without originalError', () {
      for (final original in [
        AtLookUpException('AT0022', 'bad argument',
            cause: IllegalArgumentException('bad argument')),
        AtLookUpException('AT0027', 'enrollment revoked'),
      ]) {
        final control = classifyConnectionFailure(original);
        expect(control?.isOffline ?? false, isFalse,
            reason: 'the control: the original alone is not offline');
        final rebuilt =
            AtExceptionUtils.get(original.errorCode, original.errorMessage);
        final without = shape(classifyConnectionFailure(rebuilt));

        rebuilt.originalError = original;

        expect(shape(classifyConnectionFailure(rebuilt)), without,
            reason: original.errorCode);
        expect(isTransportFailure(rebuilt), isFalse);
      }
    });
  });

  group('Given the atServer refuses an enrollment\'s keys', () {
    String messageFor(AtConnectionCause cause) =>
        AtCredentialRefusedException('@alice', AtConnectionState.refused(cause))
            .message;

    test(
        'when it is not yet approved, then the message says it awaits '
        'approval', () {
      expect(messageFor(AtConnectionCause.enrollmentNotApproved),
          endsWith('; the enrollment awaits approval'));
    });

    test('when it was denied, then the message says so', () {
      expect(messageFor(AtConnectionCause.enrollmentDenied),
          endsWith('; the enrollment was denied'));
    });

    test('when it is revoked, then the message says neither', () {
      final message = messageFor(AtConnectionCause.revoked);
      expect(message, isNot(contains('awaits approval')));
      expect(message, isNot(contains('was denied')));
      expect(message, contains('@alice'));
    });
  });
}
