import 'dart:ffi';
import 'dart:io';

import 'package:at_chops/at_chops_ffi.dart';
import 'package:at_chops/src/algorithm/ffi/libcrypto_candidates.dart';
import 'package:test/test.dart';

void main() {
  group('Given the OS tryLoadLibCrypto runs on', () {
    test('when it is macos, then it tries only the two Homebrew paths', () {
      expect(libCryptoCandidates('macos'), [
        '/opt/homebrew/lib/libcrypto.dylib',
        '/usr/local/lib/libcrypto.dylib',
      ]);
    });

    test(
      'when it is linux, then it tries libcrypto.so.3 then libcrypto.so',
      () {
        expect(libCryptoCandidates('linux'), [
          'libcrypto.so.3',
          'libcrypto.so',
        ]);
      },
    );

    test(
      'when it is android, then it tries libcrypto.so.3 then libcrypto.so',
      () {
        expect(libCryptoCandidates('android'), [
          'libcrypto.so.3',
          'libcrypto.so',
        ]);
      },
    );

    for (final os in ['windows', 'ios', 'fuchsia', 'an os dart adds later']) {
      test('when it is $os, then it tries no system name', () {
        expect(libCryptoCandidates(os), isEmpty);
      });
    }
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
