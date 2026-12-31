@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

const String _envVar = 'AT_CHOPS_LIBCRYPTO_PATH';

const List<String> _otherOpenSsl3Libraries = [
  '/opt/homebrew/lib/libcrypto.dylib',
  '/usr/local/lib/libcrypto.dylib',
  '/usr/lib/x86_64-linux-gnu/libcrypto.so.3',
  '/usr/lib/aarch64-linux-gnu/libcrypto.so.3',
];

late Directory _buildDir;
late String _bundledExecutable;

/// Catalogue: features/at_chops/find_bundled_openssl.feature
///
/// Builds `bin/report_libcrypto.dart` with `dart build cli`, as an app that
/// depends on openssl3 is built, then runs the bundle with an environment the
/// test chose.
void main() {
  setUpAll(() async {
    _buildDir = Directory.systemTemp.createTempSync('at_chops_openssl3_build');
    final build = await Process.run(Platform.resolvedExecutable, [
      'build',
      'cli',
      '-t',
      'bin/report_libcrypto.dart',
      '-o',
      _buildDir.path,
    ]);
    if (build.exitCode != 0) {
      fail(
        'dart build cli failed (${build.exitCode}):\n'
        '${build.stdout}\n${build.stderr}',
      );
    }
    _bundledExecutable = '${_buildDir.path}/bundle/bin/report_libcrypto';
  });

  tearDownAll(() {
    if (_buildDir.existsSync()) _buildDir.deleteSync(recursive: true);
  });

  test('an app that bundles openssl3 gets the bundled library', () async {
    final run = await _runBundle(libraryPath: null);

    expect(
      run.report['loadedPath'],
      run.report['codeAssetId'],
      reason:
          'loadedPath is not openssl3\'s code-asset id; stderr: '
          '${run.stderr}',
    );
    expect(
      run.report['version'],
      run.report['bundledVersion'],
      reason:
          'the library tryLoadLibCrypto returned is not the one '
          'openssl3 reports for itself',
    );
    expect(
      run.report['supports'],
      {
        'ML-KEM-768': true,
        'ML-DSA-65': true,
        'AES-256-GCM': true,
        'AES-256-CTR': true,
      },
      reason:
          'at_chops cannot use every FFI algorithm through the bundled '
          'library',
    );
  });

  test('AT_CHOPS_LIBCRYPTO_PATH wins over the bundled library', () async {
    final other = _otherOpenSsl3Library();
    final run = await _runBundle(libraryPath: other);

    expect(
      run.report['loadedPath'],
      other,
      reason: 'the variable did not win; stderr: ${run.stderr}',
    );
    expect(
      run.report['version'],
      isNot(run.report['bundledVersion']),
      reason:
          'the library opened reports the bundled version, so it is '
          'the bundled library and not $other',
    );
  });

  test('an AT_CHOPS_LIBCRYPTO_PATH that cannot be opened falls through to the '
      'bundled library', () async {
    final missing = '${_buildDir.path}/no_such_libcrypto.so';
    final run = await _runBundle(libraryPath: missing);

    expect(
      run.stderr,
      contains('$_envVar="$missing"'),
      reason: 'no warning naming the path that could not be opened',
    );
    expect(run.stderr, contains('could not be opened'));
    expect(
      run.report['loadedPath'],
      run.report['codeAssetId'],
      reason:
          'loadedPath is not openssl3\'s code-asset id; stderr: '
          '${run.stderr}',
    );
  });
}

/// The real path of the first library in [_otherOpenSsl3Libraries] that
/// exists; fails the test when none does, since the scenario then proves
/// nothing.
String _otherOpenSsl3Library() {
  for (final candidate in _otherOpenSsl3Libraries) {
    if (File(candidate).existsSync()) {
      return File(candidate).resolveSymbolicLinksSync();
    }
  }
  fail(
    'no OpenSSL 3 library other than the bundled one on this host; looked '
    'for: ${_otherOpenSsl3Libraries.join(', ')}',
  );
}

typedef _Run = ({Map<String, Object?> report, String stderr});

Future<_Run> _runBundle({required String? libraryPath}) async {
  final environment = Map<String, String>.of(Platform.environment)
    ..remove(_envVar);
  if (libraryPath != null) environment[_envVar] = libraryPath;
  final result = await Process.run(
    _bundledExecutable,
    const [],
    environment: environment,
    includeParentEnvironment: false,
  );
  if (result.exitCode != 0) {
    fail(
      'the bundle exited ${result.exitCode}:\n'
      '${result.stdout}\n${result.stderr}',
    );
  }
  final lines = (result.stdout as String).trim().split('\n');
  return (
    report: jsonDecode(lines.last) as Map<String, Object?>,
    stderr: result.stderr as String,
  );
}
