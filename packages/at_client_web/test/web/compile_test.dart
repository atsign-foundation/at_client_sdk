@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// Both browser entry points compile for dart2js and dart2wasm.
void main() {
  for (final entry in [
    'web/at_client_web_entry.dart',
    'web/at_client_bridge_entry.dart',
  ]) {
    for (final (target, output) in [('js', 'out.js'), ('wasm', 'out.wasm')]) {
      test('$entry compiles under dart2$target', () async {
        final dir = Directory.systemTemp.createTempSync('at_client_web_');
        addTearDown(() => dir.deleteSync(recursive: true));

        final result = await Process.run(Platform.resolvedExecutable,
            ['compile', target, entry, '-o', '${dir.path}/$output']);

        expect(result.exitCode, 0,
            reason: '${result.stdout}\n${result.stderr}');
      }, timeout: Timeout(Duration(minutes: 5)));
    }
  }

  /// Catalogue: features/at_chops/web_compile_and_released_bytes.feature
  test(
      'both at_client_web entry points compile under dart2js with deprecated '
      'JS interop turned off', () async {
    for (final entry in [
      'web/at_client_web_entry.dart',
      'web/at_client_bridge_entry.dart',
    ]) {
      final dir = Directory.systemTemp.createTempSync('at_client_web_');
      addTearDown(() => dir.deleteSync(recursive: true));

      final result = await Process.run(Platform.resolvedExecutable, [
        'compile',
        'js',
        '--no-deprecated-js-interop',
        entry,
        '-o',
        '${dir.path}/out.js',
      ]);

      expect(result.exitCode, 0,
          reason: '$entry\n${result.stdout}\n${result.stderr}');
    }
  }, timeout: Timeout(Duration(minutes: 10)));
}
