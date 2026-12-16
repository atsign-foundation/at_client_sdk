import 'dart:async';

import 'package:at_client/at_client.dart';
import 'package:test/test.dart';

import '../test_utils/get_failures.dart';
import 'at_lookup_messages.dart';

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
        'is true for at_lookup\'s lost connection, timeouts and missing '
        'atDirectory entry as AtClient.get rethrows them', () async {
      for (final failure in <AtException>[
        ConnectionInvalidException(connectionWentAway),
        AtTimeoutException(atLookupResponseOverdue(5000)),
        AtTimeoutException(
            atLookupServerQuiet(5000, '2026-12-07 10:00:00.000 ')),
        SecondaryNotFoundException(atLookupNoDirectoryEntry('alice')),
      ]) {
        final thrown = await thrownByGetFor(failure);
        expect(thrown.runtimeType, AtClientException, reason: '$failure');
        expect(thrown.message, 'Exception: ${failure.message}',
            reason: 'the message get throws, with at_lookup\'s prefix');
        expect(isTransportFailure(thrown), isTrue, reason: '$failure');
      }
      expect(
          classifyConnectionFailure(await thrownByGetFor(
                  SecondaryNotFoundException(atLookupNoDirectoryEntry('bob'))))!
              .cause,
          AtConnectionCause.noAtServer);
      expect(
          classifyConnectionFailure(await thrownByGetFor(AtTimeoutException(
                  atLookupServerQuiet(5000, '1000 millis'))))!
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
