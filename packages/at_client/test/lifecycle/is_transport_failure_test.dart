import 'dart:async';

import 'package:at_client/at_client.dart';
import 'package:test/test.dart';

/// Catalogue: features/at_client/collection_read_failures.feature
void main() {
  group('isTransportFailure', () {
    test('is true for a failure that says the atServer could not be reached',
        () {
      for (final failure in <Object>[
        AtTimeoutException('Waited for 10 millis. No response'),
        TimeoutException('no answer'),
        SecondaryConnectException('unable to connect to atServer'),
        AtConnectException('connection refused'),
        AtIOException('socket closed'),
        SecondaryNotFoundException('no atServer for @alice'),
      ]) {
        expect(isTransportFailure(failure), isTrue,
            reason: '${failure.runtimeType}: $failure');
      }
    });

    test(
        'is true for at_lookup\'s timeout and no-atServer messages once '
        'AtClient.get has rethrown them as a plain AtClientException', () {
      for (final message in <String>[
        'Full response not received after 5000 millis from remote atServer',
        'Waited for 5000 millis. No response after 1000 millis',
        'No entry in atDirectory for alice',
      ]) {
        final failure = AtClientException.message(message);
        expect(isTransportFailure(failure), isTrue, reason: message);
      }
      expect(
          classifyConnectionFailure(
                  AtClientException.message('No entry in atDirectory for bob'))!
              .cause,
          AtConnectionCause.noAtServer);
      expect(
          classifyConnectionFailure(AtClientException.message(
                  'Waited for 5000 millis. No response after 1000 millis'))!
              .cause,
          AtConnectionCause.unreachable);
    });

    test('is false for a message that only resembles those', () {
      for (final message in <String>[
        'Waited for some millis. No response after the deadline',
        'Full response not received after a while from remote atServer',
        'The note said: No entry in atDirectory for alice',
        'Waited for 5000 millis',
      ]) {
        expect(isTransportFailure(AtClientException.message(message)), isFalse,
            reason: message);
      }
    });

    test('is false for an answer from the atServer or an unrelated error', () {
      for (final failure in <Object>[
        UnAuthorizedException('not allowed'),
        KeyNotFoundException('no such key'),
        FormatException('not json'),
        StateError('a bug'),
      ]) {
        expect(isTransportFailure(failure), isFalse,
            reason: '${failure.runtimeType}: $failure');
      }
    });
  });
}
