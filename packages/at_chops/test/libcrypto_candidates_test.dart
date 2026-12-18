import 'dart:ffi';
import 'dart:io';

import 'package:at_chops/at_chops_ffi.dart';
import 'package:at_chops/src/algorithm/ffi/libcrypto_candidates.dart';
import 'package:test/test.dart';

/// Opens [succeedAt] only, recording every name it is asked for.
({List<String> asked, DynamicLibrary? Function(String) open}) _recorder({
  String? succeedAt,
}) {
  final asked = <String>[];
  return (
    asked: asked,
    open: (name) {
      asked.add(name);
      return name == succeedAt ? DynamicLibrary.executable() : null;
    },
  );
}

void main() {
  group('Given no system libcrypto name opens', () {
    const expectedNames = {
      'macos': [
        '/opt/homebrew/lib/libcrypto.dylib',
        '/usr/local/lib/libcrypto.dylib',
      ],
      'linux': ['libcrypto.so.3', 'libcrypto.so'],
      'android': ['libcrypto.so.3', 'libcrypto.so'],
      'windows': <String>[],
      'ios': <String>[],
      'fuchsia': <String>[],
      'an os dart adds later': <String>[],
    };
    for (final MapEntry(key: os, value: names) in expectedNames.entries) {
      test(
          'when it runs on $os, then it tries exactly $names and returns '
          'null', () {
        final recorder = _recorder();
        final loadedPath = StringBuffer();

        final lib = openSystemLibCrypto(
          os,
          recorder.open,
          loadedPath: loadedPath,
        );

        expect(recorder.asked, names);
        expect(lib, isNull);
        expect(loadedPath.toString(), isEmpty);
      });
    }
  });

  group('Given the second Linux name opens', () {
    test(
        'when it runs on linux, then it returns that library, writes its name '
        'to loadedPath and tries nothing after it', () {
      final recorder = _recorder(succeedAt: 'libcrypto.so');
      final loadedPath = StringBuffer();

      final lib = openSystemLibCrypto(
        'linux',
        recorder.open,
        loadedPath: loadedPath,
      );

      expect(lib, isNotNull);
      expect(loadedPath.toString(), 'libcrypto.so');
      expect(recorder.asked, ['libcrypto.so.3', 'libcrypto.so']);
    });
  });

  group('Given AT_CHOPS_LIBCRYPTO_PATH is not set', () {
    test(
      'when tryLoadLibCrypto runs, then it opens the first system name for '
      'this OS that opens',
      () {
        String? expected;
        for (final name in libCryptoCandidates(Platform.operatingSystem)) {
          try {
            DynamicLibrary.open(name);
            expected = name;
            break;
          } on ArgumentError {
            continue;
          }
        }
        final loadedPath = StringBuffer();
        final lib = tryLoadLibCrypto(loadedPath: loadedPath);

        expect(lib == null ? null : loadedPath.toString(), expected);
      },
      skip: Platform.environment.containsKey('AT_CHOPS_LIBCRYPTO_PATH')
          ? 'AT_CHOPS_LIBCRYPTO_PATH is set'
          : false,
    );
  });
}
