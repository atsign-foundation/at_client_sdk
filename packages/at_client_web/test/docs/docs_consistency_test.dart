@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// The text of a file under the repository root, read from the package
/// directory that `dart test` makes the current directory.
String readRepo(String rel) => _read('${Directory.current.path}/../../$rel');

/// The text of a file under this package (`packages/at_client_web/`).
String readPkg(String rel) => _read('${Directory.current.path}/$rel');

String _read(String path) {
  final file = File(path);
  if (!file.existsSync()) fail('looked for $path and it is missing');
  return file.readAsStringSync();
}

/// The text from the line equal to [startHeading] up to, but not including,
/// the next heading of the same or a higher level.
String section(String text, String startHeading) {
  final lines = text.split('\n');
  final start = lines.indexOf(startHeading);
  if (start < 0) {
    fail('no section headed "$startHeading": the document has no such line');
  }
  final level = _headingLevel(lines[start]);
  if (level == null) {
    fail('"$startHeading" is not a markdown heading line');
  }
  for (var i = start + 1; i < lines.length; i++) {
    final other = _headingLevel(lines[i]);
    if (other != null && other <= level) {
      return lines.sublist(start, i).join('\n');
    }
  }
  return lines.sublist(start).join('\n');
}

int? _headingLevel(String line) {
  final match = RegExp(r'^(#{1,6}) ').firstMatch(line);
  return match?.group(1)!.length;
}

/// The codes in the first column of the tables in [sectionText], in row
/// order and with a repeated code repeated. Every data
/// row must open with a single backquoted token, and any other row throws a
/// [FormatException] naming it, so a row cannot list a code the test misses.
/// The first row of each table is its header, a row of dashes its separator,
/// and a line that does not start with '|' is not part of a table.
List<String> parseCodeTable(String sectionText) {
  final codes = <String>[];
  var inTable = false;
  for (final line in sectionText.split('\n')) {
    if (!line.trimLeft().startsWith('|')) {
      inTable = false;
      continue;
    }
    if (!inTable) {
      inTable = true; // the header row
      continue;
    }
    final cells = line.split('|').map((c) => c.trim()).toList();
    final filled = cells.where((c) => c.isNotEmpty);
    if (filled.isNotEmpty &&
        filled.every((c) => RegExp(r'^:?-+:?$').hasMatch(c))) {
      continue; // the separator row
    }
    final token = RegExp(r'^`([^`]+)`$').firstMatch(cells[1]);
    if (token == null) {
      throw FormatException(
          'the first cell of this row is not a single backquoted code: $line');
    }
    codes.add(token.group(1)!);
  }
  return codes;
}

/// The codes in the tables under [heading] in js-api.md, in row order.
List<String> listedCodes(String heading) =>
    parseCodeTable(section(readRepo('docs/projects/wasm/js-api.md'), heading));

/// The codes that occur more than once in [codes], each once, sorted.
List<String> duplicatedCodes(List<String> codes) => {
      for (final code in codes)
        if (codes.where((c) => c == code).length > 1) code
    }.toList()
      ..sort();

/// Fails with the codes [heading]'s table lists more than once, the codes it
/// lacks and the ones it adds to the manifest's list under [manifestKey].
void expectTableMatchesManifest(String heading, String manifestKey) {
  final manifest = ((jsonDecode(readPkg('bridge-manifest.json'))
          as Map<String, dynamic>)[manifestKey] as List<dynamic>)
      .cast<String>()
      .toSet();
  final rows = listedCodes(heading);
  final duplicated = duplicatedCodes(rows);
  expect(duplicated, isEmpty,
      reason: 'js-api.md "$heading" lists a code more than once: '
          '${duplicated.join(', ')}');
  final listed = rows.toSet();
  final missing = manifest.difference(listed).toList()..sort();
  final extra = listed.difference(manifest).toList()..sort();
  expect(missing, isEmpty,
      reason: 'js-api.md "$heading" is missing manifest $manifestKey: '
          '${missing.join(', ')}');
  expect(extra, isEmpty,
      reason: 'js-api.md "$heading" lists codes bridge-manifest.json does not '
          'define in $manifestKey: ${extra.join(', ')}');
}

void main() {
  test('js-api section 6.2 lists exactly the manifest error codes', () {
    expectTableMatchesManifest(
        '### 6.2 Session error codes (alpha)', 'errorCodes');
  });

  test('js-api section 6.1 lists exactly the manifest collection error codes',
      () {
    expectTableMatchesManifest(
        '### 6.1 Collection error codes', 'collectionErrorCodes');
  });

  group('duplicate codes', () {
    test('a table with a repeated code reports that code once, sorted', () {
      final codes = parseCodeTable([
        '| Code | Meaning |',
        '| --- | --- |',
        '| `zeta` | first |',
        '| `alpha` | first |',
        '| `zeta` | again |',
        '| `alpha` | again |',
        '| `zeta` | and again |',
        '| `once` | only |',
      ].join('\n'));
      expect(duplicatedCodes(codes), ['alpha', 'zeta']);
    });

    test('a table of distinct codes reports nothing', () {
      final codes = parseCodeTable([
        '| Code | Meaning |',
        '| --- | --- |',
        '| `alpha` | first |',
        '| `beta` | second |',
      ].join('\n'));
      expect(duplicatedCodes(codes), isEmpty);
    });

    test('a code repeated across two tables of one section is reported', () {
      // parseCodeTable reads every table in the text and a blank line ends
      // one, so the second table's header row is skipped and its codes are
      // appended to the first table's.
      final codes = parseCodeTable([
        '| Code | Meaning |',
        '| --- | --- |',
        '| `alpha` | first table |',
        '| `beta` | first table |',
        '',
        'Some prose between the tables.',
        '',
        '| Code | Meaning |',
        '| --- | --- |',
        '| `beta` | second table |',
        '| `gamma` | second table |',
      ].join('\n'));
      expect(codes, ['alpha', 'beta', 'beta', 'gamma']);
      expect(duplicatedCodes(codes), ['beta']);
    });
  });
}
