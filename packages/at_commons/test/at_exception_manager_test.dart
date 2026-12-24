import 'package:at_commons/at_commons.dart';
import 'package:test/test.dart';

void main() {
  group('AtExceptionManager.createException', () {
    test('carries the wrapped exception\'s originalError', () {
      final original = StateError('the original error');

      final fromPlain = AtExceptionManager.createException(
          AtException('went away')..originalError = original);
      final fromNotFound = AtExceptionManager.createException(
          KeyNotFoundException('no such key')..originalError = original);

      expect(fromPlain.runtimeType, AtClientException);
      expect(fromPlain.message, 'went away');
      expect(fromPlain.originalError, same(original));
      expect(fromNotFound, isA<AtKeyNotFoundException>());
      expect(fromNotFound.message, 'no such key');
      expect(fromNotFound.originalError, same(original));
    });

    test('sets no originalError when the wrapped exception has none', () {
      final fromPlain =
          AtExceptionManager.createException(AtException('went away'));
      final fromNotFound =
          AtExceptionManager.createException(KeyNotFoundException('no key'));

      expect(fromPlain.originalError, isNull);
      expect(fromNotFound.originalError, isNull);
    });

    test('returns an AtClientException as it is', () {
      final client = AtClientException.message('already wrapped');

      expect(AtExceptionManager.createException(client), same(client));
      expect(client.originalError, isNull);
    });
  });

  test(
      'Given an error reply with code AT0036, when it is turned into an exception, then it is an UpdateExpectationNotMetException with that message',
      () {
    final exception = AtExceptionUtils.get(
        r'AT0036', r'phone.wavi@alice is not at version 0');

    expect(exception, isA<UpdateExpectationNotMetException>());
    expect(exception.message, r'phone.wavi@alice is not at version 0');
  });

  test(
      'Given an UpdateExpectationNotMetException, when its code is looked up by its runtime type name in error_codes, then it is AT0036',
      () {
    final exception = UpdateExpectationNotMetException('not met');

    expect(error_codes[exception.runtimeType.toString()], r'AT0036');
  });
}
