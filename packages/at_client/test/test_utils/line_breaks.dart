/// The characters a reader refuses inside a collection type tag: CR, LF,
/// U+2028 and U+2029.
const _refusedLineBreaks = ['\r', '\n', '\u2028', '\u2029'];

/// Runs [body] once per refused line break, with the tag `a<char>b` and a
/// `U+xx` reason naming the character.
void forEachRefusedLineBreak(void Function(String tag, String reason) body) {
  for (final lineBreak in _refusedLineBreaks) {
    body('a${lineBreak}b', _reason(lineBreak));
  }
}

/// [forEachRefusedLineBreak] for an async [body], awaited one character at a
/// time.
Future<void> forEachRefusedLineBreakAsync(
    Future<void> Function(String tag, String reason) body) async {
  for (final lineBreak in _refusedLineBreaks) {
    await body('a${lineBreak}b', _reason(lineBreak));
  }
}

String _reason(String lineBreak) =>
    'U+${lineBreak.codeUnitAt(0).toRadixString(16)}';
