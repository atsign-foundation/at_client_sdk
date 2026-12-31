import 'dart:convert';

import 'package:at_commons/at_commons.dart';
import 'package:test/test.dart';

void main() {
  group('Given a Response', () {
    test(
        'when read from {"error_code":"AT0015","error_message":"key not found"}, then it is an error',
        () {
      final response = Response.fromJson(jsonDecode(
          r'{"error_code":"AT0015","error_message":"key not found"}'));

      expect(response.isError, isTrue);
    });

    test('when read from {"data":"42"}, then it is not an error', () {
      final response = Response.fromJson(jsonDecode(r'{"data":"42"}'));

      expect(response.isError, isFalse);
    });

    test('when read from {"error_code":"AT0015"}, then it is an error', () {
      final response =
          Response.fromJson(jsonDecode(r'{"error_code":"AT0015"}'));

      expect(response.isError, isTrue);
    });

    test(
        'when read from {"error_code":"AT0015","data":"x"}, then it is an error',
        () {
      final response =
          Response.fromJson(jsonDecode(r'{"error_code":"AT0015","data":"x"}'));

      expect(response.isError, isTrue);
    });
  });
}
