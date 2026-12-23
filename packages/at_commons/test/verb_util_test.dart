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
}
