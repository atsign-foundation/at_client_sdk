import 'dart:async';
import 'dart:io';

import 'package:at_client/at_client.dart';
import 'package:at_client_flutter/src/widgets/shared/failure_message.dart';
import 'package:at_lookup/at_lookup.dart' show AtLookUpException;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// What the dialogs show for each kind of failure, one failure at a time.
void main() {
  const atSign = '@alice';
  const timedOut = 'timed out, as the dialog says it';
  const unreachable =
      'The atServer for @alice could not be reached. Please check your '
      'connection and try again.';

  String shown(Object error, {String? unreachable}) => failureMessage(
    atSign,
    error,
    timedOut: timedOut,
    unreachable: unreachable,
  );

  group('a wait that ran out shows the dialog\'s timeout advice', () {
    final cases = <String, Object>{
      'AtTimeoutException': AtTimeoutException('no answer'),
      'TimeoutException': TimeoutException('no answer'),
      'AtLookUpException AT0023': AtLookUpException('AT0023', 'no answer'),
      'a timed-out read as AtClient.get throws it': _asGetThrows(
        AtTimeoutException('Waited for 5000 millis. No response'),
        'AT0023',
      ),
    };
    for (final MapEntry(key: name, value: error) in cases.entries) {
      test(name, () => expect(shown(error), timedOut));
    }

    test(
      'but not an error reply the atServer sent, as AtClient.get throws it',
      () {
        final reply = AtExceptionManager.createException(
          AtExceptionUtils.get('AT0023', 'Timeout waiting for response')
            ..originalError = AtLookUpException.errorReply(
              'AT0023',
              'Timeout waiting for response',
            ),
        );

        expect(
          shown(reply),
          'Something went wrong with @alice: Timeout waiting for response',
        );
      },
    );
  });

  group(
    'any other failure to reach a server shows that it was not reached',
    () {
      final cases = <String, Object>{
        'SocketException': const SocketException('Connection refused'),
        'SecondaryConnectException': SecondaryConnectException('refused'),
        'RootServerConnectivityException': RootServerConnectivityException(
          'refused',
        ),
        'SecondaryServerConnectivityException':
            SecondaryServerConnectivityException('refused'),
        'AtIOException': AtIOException('broken pipe'),
        'AtLookUpException AT0014 wrapping a socket failure': AtLookUpException(
          'AT0014',
          'Exception: Connecting to 127.0.0.1:1 : SocketException: Connection '
              'refused (OS Error: Connection refused, errno = 61)',
        ),
        'AtLookUpException AT0021': AtLookUpException('AT0021', 'refused'),
        'a lost connection as AtClient.get throws it': _asGetThrows(
          ConnectionInvalidException(
            'The connection went away before a response arrived',
          ),
          'AT0004',
        ),
      };
      for (final MapEntry(key: name, value: error) in cases.entries) {
        test(name, () => expect(shown(error), unreachable));
      }

      test('a request package:http makes to a port that refuses it', () async {
        final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final port = closed.port;
        await closed.close();

        final error = await http
            .get(Uri.http('127.0.0.1:$port', '/api/app/v3/activate'))
            .then<Object?>((_) => null, onError: (Object e) => e);

        expect(
          error,
          allOf(isA<http.ClientException>(), isA<SocketException>()),
          reason: 'the control: package:http refused it as a socket failure',
        );
        expect(shown(error!), unreachable);
      });

      test('in the words the dialog gives', () {
        expect(
          shown(const SocketException('refused'), unreachable: 'not reached'),
          'not reached',
        );
      });
    },
  );

  group('an atServer refusal shows its cause in plain words', () {
    AtConnectionState refused(AtConnectionCause cause) =>
        AtConnectionState.refused(cause);
    final cases = <String, (Object, String)>{
      'an expired enrollment': (
        AtOpenRefusedException(
          atSign,
          refused(AtConnectionCause.invalidEnrollment),
        ),
        "This device's enrollment for @alice has expired.",
      ),
      'keys the atServer did not accept': (
        AtOpenRefusedException(
          atSign,
          refused(AtConnectionCause.unauthenticated),
        ),
        "The atServer for @alice did not accept this device's keys.",
      ),
      'a refusal with no known code': (
        AtOpenRefusedException(atSign, refused(AtConnectionCause.otherRefusal)),
        'The atServer for @alice refused this device.',
      ),
      'a refusal of the keys alone': (
        AtCredentialRefusedException(
          atSign,
          refused(AtConnectionCause.revoked),
        ),
        "This device's access to @alice has been revoked.",
      ),
      'an atDirectory with no entry, however it is thrown': (
        SecondaryNotFoundException('No entry in atDirectory for alice'),
        '@alice is not in the atDirectory.',
      ),
      'a wrong CRAM secret, as at_lookup throws it': (
        UnAuthenticatedException(
          'AT0401-Exception: CRAM authentication failed',
        ),
        "The atServer for @alice did not accept this device's keys.",
      ),
      'a revoked enrollment, as at_lookup throws it': (
        AtLookUpException('AT0027', 'enrollment revoked'),
        "This device's access to @alice has been revoked.",
      ),
      'a denied enrollment, as at_lookup throws it': (
        AtLookUpException('AT0025', 'enrollment denied'),
        "This device's enrollment for @alice was denied.",
      ),
    };
    for (final MapEntry(key: name, value: (error, message)) in cases.entries) {
      test(name, () => expect(shown(error), message));
    }
  });

  group('an enrollment still waiting for approval', () {
    test('says to enroll again from this app', () {
      expect(
        shown(AtEnrollmentPendingException(atSign, ['e1'])),
        contains('Enroll this device again from this app'),
      );
    });
  });

  test("anything else shows its message's first line, and no FormatException "
      'source', () {
    const source = '{"aesPkamPrivateKey": "c2VjcmV0LWtleS1tYXRlcmlhbA=="';
    expect(
      shown(const FormatException('Unexpected end of input', source)),
      'Something went wrong with @alice: Unexpected end of input',
    );
  });

  test("anything else shows its message's control and bidi characters "
      'escaped, clipped to the message length', () {
    // NOTE: built from code points, so this source holds no bidi character.
    final rlo = String.fromCharCode(0x202e);
    final esc = String.fromCharCode(0x1b);
    final message = shown(Exception('a$esc[2Jb${rlo}c${'x' * 500}'));
    const prefix = 'Something went wrong with @alice: ';

    expect(message, startsWith('${prefix}a\\u001b[2Jb\\u202ec'));
    expect(message, isNot(contains(esc)));
    expect(message, isNot(contains(rlo)));
    expect(message, endsWith('...'));
    expect(
      message.length,
      lessThanOrEqualTo(prefix.length + maxMessageTextLength + '...'.length),
      reason: 'the error text is clipped, not shown in full',
    );
  });
}

/// What `AtClient.get` throws when at_lookup fails with [failure], which it
/// gives [code]: at_lookup's wrapping, rebuilt by its code with that wrapping
/// as its original error, and rethrown by [AtExceptionManager.createException].
AtClientException _asGetThrows(AtException failure, String code) {
  final wrapped = AtLookUpException(code, '$failure', cause: failure);
  return AtExceptionManager.createException(
    AtExceptionUtils.get(code, wrapped.errorMessage)..originalError = wrapped,
  );
}
