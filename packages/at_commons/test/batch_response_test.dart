import 'dart:convert';

import 'package:at_commons/at_commons.dart';
import 'package:test/test.dart';

void main() {
  group('Given a BatchResponse', () {
    test(
        'when it answers a command, then its JSON is {"id":1,"response":{"data":"42"}}',
        () {
      final entry = BatchResponse(1, Response()..data = '42');

      expect(jsonEncode(entry.toJson()), r'{"id":1,"response":{"data":"42"}}');
      expect('$entry', startsWith(r'1, Response{'));
    });

    test('when it is skipped, then its JSON is {"id":2,"skipped":true}', () {
      final entry = BatchResponse.skipped(2);

      expect(jsonEncode(entry.toJson()), r'{"id":2,"skipped":true}');
    });

    test(
        'when read from {"id":1,"response":{"data":"42"}}, then it carries that response and is not skipped',
        () {
      final entry = BatchResponse.fromJson(
          jsonDecode(r'{"id":1,"response":{"data":"42"}}'));

      expect(entry.id, 1);
      expect(entry.response?.data, '42');
      expect(entry.skipped, isFalse);
    });

    test(
        'when read from {"id":2,"skipped":true}, then it is skipped and carries no response',
        () {
      final entry =
          BatchResponse.fromJson(jsonDecode(r'{"id":2,"skipped":true}'));

      expect(entry.id, 2);
      expect(entry.skipped, isTrue);
      expect(entry.response, isNull);
    });

    test('when read from {"id":1}, then it throws InvalidResponseException',
        () {
      expect(
          () => BatchResponse.fromJson(jsonDecode(r'{"id":1}')),
          throwsA(isA<InvalidResponseException>()
              .having((e) => e.message, 'message', contains('entry 1'))));
    });

    test(
        'when read from {"id":1,"response":{"error_code":"AT0015","error_message":"key not found"}}, then its response is an error with that code',
        () {
      final entry = BatchResponse.fromJson(jsonDecode(
          r'{"id":1,"response":{"error_code":"AT0015","error_message":"key not found"}}'));

      expect(entry.response?.isError, isTrue);
      expect(entry.response?.errorCode, 'AT0015');
    });

    test('when it is skipped, then it prints as 2, skipped', () {
      expect('${BatchResponse.skipped(2)}', r'2, skipped');
    });

    test(
        'when read from {"id":1,"skipped":false,"response":{"data":"4"}}, then it is not skipped and carries that response',
        () {
      final entry = BatchResponse.fromJson(
          jsonDecode(r'{"id":1,"skipped":false,"response":{"data":"4"}}'));

      expect(entry.skipped, isFalse);
      expect(entry.response?.data, '4');
    });
  });
}
