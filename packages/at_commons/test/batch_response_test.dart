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

    for (final (:row, :json) in [
      (row: 'not an object', json: r'7'),
      (row: 'an id that is not an integer', json: r'{"id":"1","response":{}}'),
      (row: 'a response that is not an object', json: r'{"id":1,"response":7}'),
      (row: 'data that is not text', json: r'{"id":1,"response":{"data":7}}'),
      (
        row: 'an error code that is not text',
        json: r'{"id":1,"response":{"error_code":7}}'
      ),
      (
        row: 'an error message that is not text',
        json: r'{"id":1,"response":{"error_message":7}}'
      ),
    ]) {
      test(
          'when read from an entry that cannot be read, then it throws InvalidResponseException ($row)',
          () {
        expect(() => BatchResponse.fromJson(jsonDecode(json)),
            throwsA(isA<InvalidResponseException>()));
      });
    }
  });

  group('Given BatchResponse.listFromReply', () {
    test(
        'when the reply answers both commands, then it returns the two answers in the order sent',
        () {
      final answers = BatchResponse.listFromReply(
          r'data:[{"id":1,"response":{"data":"0"}},{"id":2,"response":{"data":"abc-1"}}]',
          sent: 2);

      expect(answers.map((a) => a.id), [1, 2]);
      expect(answers.map((a) => a.response?.data), ['0', 'abc-1']);
      expect(answers.map((a) => a.response?.isError), [false, false]);
    });

    test(
        'when an entry carries an error code, then its response is an error with that code and message',
        () {
      final answers = BatchResponse.listFromReply(
          r'data:[{"id":1,"response":{"error_code":"AT0009","error_message":"UnAuthorized client in request"}}]',
          sent: 1);

      expect(answers.single.response?.isError, isTrue);
      expect(answers.single.response?.errorCode, 'AT0009');
      expect(answers.single.response?.errorMessage,
          'UnAuthorized client in request');
    });

    test('when an entry is skipped, then it is skipped and has no response',
        () {
      final answers = BatchResponse.listFromReply(
          r'data:[{"id":1,"response":{"error_code":"AT0009","error_message":"UnAuthorized client in request"}},{"id":2,"skipped":true}]',
          sent: 2);

      expect(answers.last.id, 2);
      expect(answers.last.skipped, isTrue);
      expect(answers.last.response, isNull);
    });

    test(
        'when an entry\'s response is empty, then it is not an error and has no data',
        () {
      final answers = BatchResponse.listFromReply(
          r'data:[{"id":1,"response":{"data":"0"}},{"id":2,"response":{}}]',
          sent: 2);

      expect(answers.last.skipped, isFalse);
      expect(answers.last.response?.isError, isFalse);
      expect(answers.last.response?.data, isNull);
    });

    for (final (:row, :reply) in [
      (row: 'the empty string', reply: ''),
      (row: 'data:oops', reply: 'data:oops'),
    ]) {
      test(
          'when the reply is not JSON, then it throws InvalidResponseException ($row)',
          () {
        expect(() => BatchResponse.listFromReply(reply, sent: 1),
            throwsA(isA<InvalidResponseException>()));
      });
    }

    test(
        'when the reply is not a list, then it throws InvalidResponseException',
        () {
      expect(() => BatchResponse.listFromReply(r'data:{"a":1}', sent: 1),
          throwsA(isA<InvalidResponseException>()));
    });

    test(
        'when an entry is not an object, then it throws InvalidResponseException',
        () {
      expect(() => BatchResponse.listFromReply(r'data:[7]', sent: 1),
          throwsA(isA<InvalidResponseException>()));
    });

    for (final (:row, :reply) in [
      (
        row: 'an id that is not an integer',
        reply: r'data:[{"id":"1","response":{"data":"x"}}]'
      ),
      (
        row: 'a response that is not an object',
        reply: r'data:[{"id":1,"response":7}]'
      ),
      (
        row: 'data that is not text',
        reply: r'data:[{"id":1,"response":{"data":7}}]'
      ),
      (
        row: 'an error code that is not text',
        reply: r'data:[{"id":1,"response":{"error_code":7}}]'
      ),
      (
        row: 'an error message that is not text',
        reply: r'data:[{"id":1,"response":{"error_message":7}}]'
      ),
    ]) {
      test(
          'when an entry cannot be read, then it throws InvalidResponseException ($row)',
          () {
        expect(() => BatchResponse.listFromReply(reply, sent: 1),
            throwsA(isA<InvalidResponseException>()));
      });
    }

    for (final (:row, :reply) in [
      (
        row: 'the second cannot',
        reply: r'data:[{"id":1,"response":{"data":"x"}},7]'
      ),
      (
        row: 'the first cannot',
        reply: r'data:[7,{"id":2,"response":{"data":"y"}}]'
      ),
    ]) {
      test(
          'when one entry can be read and the other cannot, then it throws InvalidResponseException ($row)',
          () {
        expect(() => BatchResponse.listFromReply(reply, sent: 2),
            throwsA(isA<InvalidResponseException>()));
      });
    }

    test(
        'when an entry is not skipped and has no response, then the message says the reply cannot be read',
        () {
      expect(
          () => BatchResponse.listFromReply(r'data:[{"id":1}]', sent: 1),
          throwsA(isA<InvalidResponseException>().having((e) => e.message,
              'message', startsWith('batch reply cannot be read'))));
    });

    test(
        'when the reply holds fewer entries than the commands sent, then the message gives both counts and says the commands may have run',
        () {
      expect(
          () => BatchResponse.listFromReply(
              r'data:[{"id":1,"response":{"data":"x"}}]',
              sent: 2),
          throwsA(isA<InvalidResponseException>().having(
              (e) => e.message,
              'message',
              allOf(contains('1 entries for 2 commands'),
                  contains('may have run')))));
    });

    for (final (:row, :sent, :reply) in [
      (
        row: 'the last command left out',
        sent: 2,
        reply: r'data:[{"id":1,"response":{"data":"x"}}]'
      ),
      (
        row: 'a command left out',
        sent: 2,
        reply: r'data:[{"id":2,"response":{"data":"x"}}]'
      ),
      (
        row: 'one entry too many',
        sent: 1,
        reply:
            r'data:[{"id":1,"response":{"data":"x"}},{"id":2,"response":{"data":"y"}}]'
      ),
      (
        row: 'out of order',
        sent: 2,
        reply:
            r'data:[{"id":2,"response":{"data":"y"}},{"id":1,"response":{"data":"x"}}]'
      ),
      (
        row: 'an id repeated',
        sent: 2,
        reply:
            r'data:[{"id":1,"response":{"data":"x"}},{"id":1,"response":{"data":"y"}}]'
      ),
      (
        row: 'an entry with no id',
        sent: 1,
        reply: r'data:[{"response":{"data":"x"}}]'
      ),
      (
        row: 'an id that is not a command\'s',
        sent: 1,
        reply: r'data:[{"id":9,"response":{"data":"x"}}]'
      ),
    ]) {
      test(
          'when the reply does not hold one entry for each command in the order sent, then it throws InvalidResponseException ($row)',
          () {
        expect(
            () => BatchResponse.listFromReply(reply, sent: sent),
            throwsA(isA<InvalidResponseException>().having((e) => e.message,
                'message', startsWith('batch reply cannot be read'))));
      });
    }

    test(
        'when the reply has no data: prefix and a value holds the text data:, then the value is kept whole',
        () {
      final answers = BatchResponse.listFromReply(
          r'[{"id":1,"response":{"data":"data:abc"}}]',
          sent: 1);

      expect(answers.single.response?.data, 'data:abc');
    });
  });
}
