@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

const String _envVar = 'AT_CHOPS_LIBCRYPTO_PATH';
const String _openssl3CodeAssetId =
    'package:openssl3/src/third_party/openssl.g.dart';

const List<String> _systemCandidates = [
  '/opt/homebrew/lib/libcrypto.dylib',
  '/usr/local/lib/libcrypto.dylib',
  'libcrypto.so.3',
  'libcrypto.so',
];

/// Catalogue: features/at_chops/find_bundled_openssl.feature
void main() {
  late Directory buildDir;

  setUpAll(() {
    buildDir = Directory.systemTemp.createTempSync('at_chops_system_openssl');
  });

  tearDownAll(() {
    if (buildDir.existsSync()) buildDir.deleteSync(recursive: true);
  });

  test('an app that does not depend on openssl3 still builds with dart compile '
      'exe and finds the system library', () async {
    final executable = '${buildDir.path}/report_system_libcrypto';
    final build = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      'bin/report_system_libcrypto.dart',
      '-o',
      executable,
    ]);
    expect(
      build.exitCode,
      0,
      reason:
          'dart compile exe refused the app:\n'
          '${build.stdout}\n${build.stderr}',
    );

    final environment = Map<String, String>.of(Platform.environment)
      ..remove(_envVar);
    final run = await Process.run(
      executable,
      const [],
      environment: environment,
      includeParentEnvironment: false,
    );
    expect(run.exitCode, 0, reason: '${run.stdout}\n${run.stderr}');
    final lines = (run.stdout as String).trim().split('\n');
    final report = jsonDecode(lines.last) as Map<String, Object?>;

    expect(report['loadedPath'], isNot(_openssl3CodeAssetId));
    expect(
      report['loadedPath'],
      anyOf(isNull, isIn(_systemCandidates)),
      reason: 'loadedPath is neither null nor a system candidate',
    );
    expect(
      run.stderr,
      isNot(contains('at_chops warning')),
      reason: 'an app without openssl3 must fall through silently',
    );
  });

  test('dart compile exe refuses a bin/ entry whose package depends on '
      'openssl3', () async {
    final build = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      'bin/report_libcrypto.dart',
      '-o',
      '${buildDir.path}/report_libcrypto',
    ], workingDirectory: '../at_chops_openssl3');
    expect(
      build.exitCode,
      isNot(0),
      reason:
          'dart compile exe no longer refuses a package with a build hook, '
          'so the build check above proves nothing',
    );
    expect(build.stderr, contains('does not support build hooks'));
  });
}
