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
