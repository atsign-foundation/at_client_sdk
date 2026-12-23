import 'package:at_commons/at_commons.dart';
import 'package:test/test.dart';

void main() {
  group('A group of positive value formatter tests', () {
    test('newline in value', () {
      var value = 'charlies \n angels';
      value = VerbUtil.replaceNewline(value);
      expect(value, 'charlies ~NL~ angels');
    });

    test('multiple newline in values', () {
      var value = 'charlies \n angels\n angels';
      value = VerbUtil.replaceNewline(value);
      expect(value, 'charlies ~NL~ angels~NL~ angels');
    });
  });

  group('A group of negative value formatter tests', () {
    test('no newline in value', () {
      var value = 'charlies angels';
      value = VerbUtil.replaceNewline(value);
      expect(value, 'charlies angels');
    });
  });

  group('Given VerbUtil.parseBatch', () {
    test(
        'when the command is batch:[{"id":1,"command":"delete:public:a@alice"}], then abortOnFailure is false and entriesJson is the list',
        () {
      var parsed = VerbUtil.parseBatch(
          r'batch:[{"id":1,"command":"delete:public:a@alice"}]');
      expect(parsed.abortOnFailure, isFalse);
      expect(
          parsed.entriesJson, r'[{"id":1,"command":"delete:public:a@alice"}]');
    });

    test(
        'when the command is batch:abortOnFailure:[{"id":1,"command":"delete:public:a@alice"}], then abortOnFailure is true and entriesJson is the list',
        () {
      var parsed = VerbUtil.parseBatch(
          r'batch:abortOnFailure:[{"id":1,"command":"delete:public:a@alice"}]');
      expect(parsed.abortOnFailure, isTrue);
      expect(
          parsed.entriesJson, r'[{"id":1,"command":"delete:public:a@alice"}]');
    });

    test(
        'when abortOnFailure is spelt in another letter case, then abortOnFailure is true and entriesJson is the list',
        () {
      for (var command in [
        r'batch:abortonfailure:[1]',
        r'batch:ABORTONFAILURE:[1]',
        r'batch:AbortOnFailure:[1]'
      ]) {
        var parsed = VerbUtil.parseBatch(command);
        expect(parsed.abortOnFailure, isTrue, reason: command);
        expect(parsed.entriesJson, r'[1]', reason: command);
      }
    });

    test(
        'when another word stands where abortOnFailure may, then abortOnFailure is false and entriesJson is everything after batch:',
        () {
      for (var (command, rest, kind) in [
        (r'batch:stopOnFailure:[1]', r'stopOnFailure:[1]', 'another word'),
        (r'batch:abortOnFailure[1]', r'abortOnFailure[1]', 'no colon'),
        (
          r'batch:abortOnFailure',
          r'abortOnFailure',
          'the command ends inside the flag'
        ),
        (
          r'batch:xbortOnFailure:[1]',
          r'xbortOnFailure:[1]',
          'another first letter'
        ),
        (
          r'batch: abortOnFailure:[1]',
          r' abortOnFailure:[1]',
          'a space before the flag'
        ),
        (
          'batch:abortOnFa\u0130lure:[1]',
          'abortOnFa\u0130lure:[1]',
          'a non-ASCII letter'
        ),
        (
          'batch:abortOnFailure\u001A[1]',
          'abortOnFailure\u001A[1]',
          'a control character for the colon'
        ),
      ]) {
        var parsed = VerbUtil.parseBatch(command);
        expect(parsed.abortOnFailure, isFalse, reason: kind);
        expect(parsed.entriesJson, rest, reason: kind);
      }
    });

    test(
        'when abortOnFailure is given twice, then abortOnFailure is true and entriesJson starts with the second',
        () {
      var parsed =
          VerbUtil.parseBatch(r'batch:abortOnFailure:abortOnFailure:[1]');
      expect(parsed.abortOnFailure, isTrue);
      expect(parsed.entriesJson, r'abortOnFailure:[1]');
    });

    test('when nothing follows batch: or the flag, then entriesJson is empty',
        () {
      var bare = VerbUtil.parseBatch(r'batch:');
      expect(bare.abortOnFailure, isFalse);
      expect(bare.entriesJson, r'');

      var flagged = VerbUtil.parseBatch(r'batch:abortOnFailure:');
      expect(flagged.abortOnFailure, isTrue);
      expect(flagged.entriesJson, r'');
    });

    test(
        'when the list holds a line separator, or is 5 million characters long, then entriesJson is the list',
        () {
      var separated = VerbUtil.parseBatch('batch:["a\u2028b"]');
      expect(separated.abortOnFailure, isFalse);
      expect(separated.entriesJson, '["a\u2028b"]');

      var long =
          VerbUtil.parseBatch('batch:abortOnFailure:["${'x' * 5000000}"]');
      expect(long.abortOnFailure, isTrue);
      expect(long.entriesJson, hasLength(5000004));
      expect(long.entriesJson, startsWith(r'["x'));
      expect(long.entriesJson, endsWith(r'x"]'));
    });

    test(
        'when the command does not start with batch:, then it throws InvalidSyntaxException',
        () {
      for (var command in [
        r'xbatch:[1]',
        r'BATCH:[1]',
        r'update:public:a@alice 1',
        r''
      ]) {
        expect(() => VerbUtil.parseBatch(command),
            throwsA(isA<InvalidSyntaxException>()),
            reason: command);
      }
    });
  });

  group('Given VerbUtil.parseUpdateExpect', () {
    test(
        'when the command is update:expect:none:phone.wavi@alice 123, then it expects none and the command is update:phone.wavi@alice 123',
        () {
      var parsed = VerbUtil.parseUpdateExpect(
          r'update:expect:none:phone.wavi@alice 123');
      expect(parsed.expect, const UpdateExpect.none());
      expect(parsed.command, r'update:phone.wavi@alice 123');
    });

    test(
        'when the command is update:expect:3:public:__nskey.wavi@alice abc, then it expects version 3 and the command is update:public:__nskey.wavi@alice abc',
        () {
      var parsed = VerbUtil.parseUpdateExpect(
          r'update:expect:3:public:__nskey.wavi@alice abc');
      expect(parsed.expect, UpdateExpect.version(3));
      expect(parsed.command, r'update:public:__nskey.wavi@alice abc');
    });

    test(
        'when the command is update:nc:expect:3:ttl:1000:phone.wavi@alice v, then it expects version 3 and the command is update:nc:ttl:1000:phone.wavi@alice v',
        () {
      var parsed = VerbUtil.parseUpdateExpect(
          r'update:nc:expect:3:ttl:1000:phone.wavi@alice v');
      expect(parsed.expect, UpdateExpect.version(3));
      expect(parsed.command, r'update:nc:ttl:1000:phone.wavi@alice v');
    });

    test(
        'when the command carries no expect, then the expectation is null and the command is as sent',
        () {
      for (var command in [
        r'update:phone.wavi@alice 123',
        r'update:nc:ttl:1000:phone.wavi@alice v'
      ]) {
        var parsed = VerbUtil.parseUpdateExpect(command);
        expect(parsed.expect, isNull, reason: command);
        expect(parsed.command, command);
      }
    });

    for (var word in [r'EXPECT:NONE', r'Expect:None']) {
      test(
          'when expect and none are written in another letter case ($word), then it expects none',
          () {
        var parsed = VerbUtil.parseUpdateExpect(
            'update:$word:phone.wavi@alice 123');
        expect(parsed.expect, const UpdateExpect.none());
        expect(parsed.command, r'update:phone.wavi@alice 123');
      });
    }

    for (var (digits, version) in [
      (r'0', 0),
      (r'999999999999999', 999999999999999)
    ]) {
      test(
          'when the expected version is $digits, then it expects that version',
          () {
        var parsed = VerbUtil.parseUpdateExpect(
            'update:expect:$digits:phone.wavi@alice 123');
        expect(parsed.expect, UpdateExpect.version(version));
        expect(parsed.command, r'update:phone.wavi@alice 123');
      });
    }

    for (var (command, kind) in [
      (r'update:expect:latest:phone.wavi@alice 123', 'latest'),
      (r'update:expect::phone.wavi@alice 123', 'empty'),
      (r'update:expect:-1:phone.wavi@alice 123', '-1'),
      (r'update:expect:1.5:phone.wavi@alice 123', '1.5'),
      (r'update:expect:01:phone.wavi@alice 123', '01'),
      (
        r'update:expect:1234567890123456:phone.wavi@alice 123',
        '1234567890123456'
      ),
      (r'update:expect:none phone.wavi@alice 123', 'none with no colon'),
      (r'update:expect: 3:k@alice 1', 'a space before the digits'),
      (
        'update:expect:non\u0435:phone.wavi@alice 123',
        'none with a Cyrillic letter'
      ),
    ]) {
      test(
          'when the token is not none or a version ($kind), then it throws InvalidSyntaxException',
          () {
        expect(() => VerbUtil.parseUpdateExpect(command),
            throwsA(isA<InvalidSyntaxException>()));
      });
    }

    test(
        'when expect is followed by json, then it throws InvalidSyntaxException',
        () {
      expect(
          () => VerbUtil.parseUpdateExpect(
              r'update:expect:none:json:{"key":"phone.wavi"}'),
          throwsA(isA<InvalidSyntaxException>()));
    });

    test(
        'when expect comes after a metadata token, then the expectation is null and the command is as sent',
        () {
      const command = r'update:ttl:1000:expect:none:phone.wavi@alice 123';
      var parsed = VerbUtil.parseUpdateExpect(command);
      expect(parsed.expect, isNull);
      expect(parsed.command, command);
    });

    for (var command in [
      r'update:phone.wavi@alice a:expect:3:b',
      r'update:expect@alice 123'
    ]) {
      test(
          'when the key or the value holds :expect: ($command), then the expectation is null and the command is as sent',
          () {
        var parsed = VerbUtil.parseUpdateExpect(command);
        expect(parsed.expect, isNull);
        expect(parsed.command, command);
      });
    }

    test(
        'when the command is update:meta:phone.wavi@alice:ttr:10, then the expectation is null and the command is as sent',
        () {
      var parsed = VerbUtil.parseUpdateExpect(
          r'update:meta:phone.wavi@alice:ttr:10');
      expect(parsed.expect, isNull);
      expect(parsed.command, r'update:meta:phone.wavi@alice:ttr:10');
    });

    test(
        'when the command does not start with update:, then it throws InvalidSyntaxException',
        () {
      for (var command in [
        r'xupdate:expect:none:phone.wavi@alice 123',
        r'UPDATE:expect:none:phone.wavi@alice 123',
        r'delete:phone.wavi@alice',
        r''
      ]) {
        expect(() => VerbUtil.parseUpdateExpect(command),
            throwsA(isA<InvalidSyntaxException>()),
            reason: command);
      }
    });

    test(
        'when the value is 5,000,000 characters long, then it returns the expectation and the whole command',
        () {
      var parsed = VerbUtil.parseUpdateExpect(
          'update:expect:3:phone.wavi@alice ${'x' * 5000000}');
      expect(parsed.expect, UpdateExpect.version(3));
      expect(parsed.command, hasLength(5000024));
      expect(parsed.command, startsWith(r'update:phone.wavi@alice x'));
      expect(parsed.command, endsWith(r'xx'));
    });

    for (var command in [
      r'update:expect:3:JSON:{"key":"phone.wavi"}',
      r'update:expect:none:Json:{"key":"phone.wavi"}'
    ]) {
      test(
          'when expect is followed by json in another letter case ($command), then it throws InvalidSyntaxException',
          () {
        expect(() => VerbUtil.parseUpdateExpect(command),
            throwsA(isA<InvalidSyntaxException>()));
      });
    }

    for (var command in [
      r'update:expect:3:meta:phone.wavi@alice:ttr:10',
      r'update:expect:3:META:phone.wavi@alice:ttr:10'
    ]) {
      test(
          'when expect is followed by meta ($command), then it throws InvalidSyntaxException',
          () {
        expect(() => VerbUtil.parseUpdateExpect(command),
            throwsA(isA<InvalidSyntaxException>()));
      });
    }

    for (var command in [
      r'update:expect:3:nc:phone.wavi@alice 123',
      r'update:expect:3:NC:phone.wavi@alice 123'
    ]) {
      test(
          'when expect is followed by nc ($command), then it throws InvalidSyntaxException',
          () {
        expect(() => VerbUtil.parseUpdateExpect(command),
            throwsA(isA<InvalidSyntaxException>()));
      });
    }

    test(
        'when nc is written in another letter case before expect, then it expects the version and the command keeps nc as sent',
        () {
      var parsed = VerbUtil.parseUpdateExpect(
          r'update:NC:expect:3:phone.wavi@alice v');
      expect(parsed.expect, UpdateExpect.version(3));
      expect(parsed.command, r'update:NC:phone.wavi@alice v');
    });

    for (var (command, rest) in [
      (r'update:expect:3:json@alice 1', r'update:json@alice 1'),
      (r'update:expect:3:meta@alice 1', r'update:meta@alice 1'),
      (r'update:expect:3:nc@alice 1', r'update:nc@alice 1')
    ]) {
      test(
          'when the key after expect is named json, meta or nc ($command), then it expects the version and the command is as sent without the token',
          () {
        var parsed = VerbUtil.parseUpdateExpect(command);
        expect(parsed.expect, UpdateExpect.version(3));
        expect(parsed.command, rest);
      });
    }

    for (var command in [
      r'update:expect:3:expect:none:k@alice v',
      r'update:expect:3:EXPECT:4:k@alice v'
    ]) {
      test(
          'when expect is followed by expect ($command), then it throws InvalidSyntaxException',
          () {
        expect(() => VerbUtil.parseUpdateExpect(command),
            throwsA(isA<InvalidSyntaxException>()));
      });
    }

    test(
        'when the key after expect is named expect, then it expects the version and the command is as sent without the token',
        () {
      var parsed =
          VerbUtil.parseUpdateExpect(r'update:expect:3:expect@alice 1');
      expect(parsed.expect, UpdateExpect.version(3));
      expect(parsed.command, r'update:expect@alice 1');
    });

    for (var command in [
      r'update:expect:nonexyz:k@alice 1',
      r'update:expect:none1:k@alice 1'
    ]) {
      test(
          'when the token starts with none and is longer ($command), then it throws InvalidSyntaxException',
          () {
        expect(() => VerbUtil.parseUpdateExpect(command),
            throwsA(isA<InvalidSyntaxException>()));
      });
    }

    test(
        'when nc and expect are followed by json, then it throws InvalidSyntaxException',
        () {
      expect(
          () => VerbUtil.parseUpdateExpect(
              r'update:nc:expect:3:json:{"key":"phone.wavi"}'),
          throwsA(isA<InvalidSyntaxException>()));
    });

    test(
        'when nothing follows the token, then it expects the version and the command is update: alone',
        () {
      var parsed = VerbUtil.parseUpdateExpect(r'update:expect:3:');
      expect(parsed.expect, UpdateExpect.version(3));
      expect(parsed.command, r'update:');
      expect(VerbUtil.getVerbParam(VerbSyntax.update, parsed.command), isNull);
    });
  });
}
