import 'dart:ffi';

/// The system libcrypto names to try on [operatingSystem], a value of
/// `Platform.operatingSystem`, in order.
///
/// Only Linux and Android get bare names; macOS gets the two Homebrew paths,
/// and every other OS gets none.
List<String> libCryptoCandidates(String operatingSystem) =>
    switch (operatingSystem) {
      'macos' => const [
          '/opt/homebrew/lib/libcrypto.dylib',
          '/usr/local/lib/libcrypto.dylib',
        ],
      'linux' || 'android' => const ['libcrypto.so.3', 'libcrypto.so'],
      _ => const [],
    };

/// Returns the first of [operatingSystem]'s system libcrypto names that
/// [open] opens, writing that name to [loadedPath], or `null` when none does.
DynamicLibrary? openSystemLibCrypto(
  String operatingSystem,
  DynamicLibrary? Function(String name) open, {
  StringBuffer? loadedPath,
}) {
  for (final name in libCryptoCandidates(operatingSystem)) {
    final lib = open(name);
    if (lib != null) {
      loadedPath?.write(name);
      return lib;
    }
  }
  return null;
}
