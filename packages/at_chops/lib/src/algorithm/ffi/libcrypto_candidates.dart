/// The system libcrypto names to try on [operatingSystem], a value of
/// `Platform.operatingSystem`, in order.
///
/// Only Linux and Android get bare names; macOS gets full paths, and every
/// other OS gets none.
List<String> libCryptoCandidates(String operatingSystem) =>
    switch (operatingSystem) {
      'macos' => const [
          // Homebrew, Apple Silicon
          '/opt/homebrew/lib/libcrypto.dylib',
          // Homebrew, Intel
          '/usr/local/lib/libcrypto.dylib',
        ],
      'linux' || 'android' => const ['libcrypto.so.3', 'libcrypto.so'],
      _ => const [],
    };
