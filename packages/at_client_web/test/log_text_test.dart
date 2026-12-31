import 'package:at_client_web/src/log_text.dart';
import 'package:test/test.dart';

void main() {
  test('sanitizeLogText escapes control and bidi characters as \\u escapes',
      () {
    expect(sanitizeLogText('a\x01b\u202ec'), r'"a\u0001b\u202ec"');
  });

  test('sanitizeLogText bounds the text with an ellipsis', () {
    expect(sanitizeLogText('x' * 20, maxLength: 10), '"xxxxxxx..."');
  });

  test('singleLine turns every control and bidi character into a space', () {
    expect(singleLine('a\nb\u202ec\x7f'), 'a b c ');
  });

  test('truncateText never splits a surrogate pair', () {
    // Seven units of eight: the cut at four falls between the halves of the
    // emoji (units 3 and 4), so the guard drops its high half.
    const value = 'abc\u{1F600}def';
    final cut = truncateText(value, 7);
    expect(cut, 'abc...');
    expect(cut.codeUnits.where((u) => u & 0xFC00 == 0xD800), isEmpty);
  });

  test(
      'truncateText keeps the first maxLength units, with no ellipsis, at 3 or fewer',
      () {
    expect(truncateText('abcdef', 0), '');
    expect(truncateText('abcdef', 1), 'a');
    expect(truncateText('abcdef', 3), 'abc');
    expect(truncateText('abcdef', 4), 'a...');
    expect(truncateText('abc', 3), 'abc');
    expect(truncateText('', 0), '');
  });

  test('truncateText clamps a negative bound to 0', () {
    expect(truncateText('abcdef', -1), '');
    expect(truncateText('abcdef', -100), '');
    expect(truncateText('', -1), '');
  });

  test('truncateText splits no surrogate pair at a bound of 3 or fewer', () {
    expect(truncateText('\u{1F600}x', 1), '');
    expect(truncateText('ab\u{1F600}', 3), 'ab');
    expect(truncateText('a\u{1F600}bcd', 5), 'a...');
    expect(truncateText('\u{1F600}\u{1F600}', 2), '\u{1F600}');
  });

  test(
      'the shared log text sanitizer escapes, bounds and flattens untrusted '
      'text', () {
    // Eleven units; the bound of ten cuts at seven, between the emoji halves.
    const untrusted = 'a\x01\u202eb\nc\u{1F600}def';
    final quoted = sanitizeLogText(untrusted, maxLength: 10);
    expect(quoted, startsWith('"'));
    expect(quoted, isNot(contains('\n')));
    expect(quoted, contains(r'\u0001'));
    expect(quoted, contains(r'\u202e'));
    expect(quoted, endsWith('c..."'));
    expect(singleLine(untrusted), 'a  b c\u{1F600}def');
    final cut = truncateText(untrusted, 10);
    expect(cut, 'a\x01\u202eb\nc...');
    expect(cut.codeUnits.where((u) => u & 0xFC00 == 0xD800), isEmpty);
  });
}
