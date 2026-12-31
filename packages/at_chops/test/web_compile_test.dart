@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// Catalogue: features/at_chops/web_compile_and_released_bytes.feature
void main() {
  test('at_chops compiles to JavaScript with deprecated JS interop turned off',
      () async {
    final dir = Directory.systemTemp.createTempSync('at_chops_web_');
    addTearDown(() => dir.deleteSync(recursive: true));

    final result = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'js',
      '--no-deprecated-js-interop',
      'test/web/web_compile_entry.dart',
      '-o',
      '${dir.path}/out.js',
    ]);

    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
  }, timeout: Timeout(Duration(minutes: 5)));
}
