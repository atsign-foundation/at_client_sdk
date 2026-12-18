Feature: at_chops finds an OpenSSL the app bundles through the openssl3 package

  at_chops does not depend on openssl3. An app opts in by depending on openssl3 3.5.10+1 or a later
  3.x, directly or through another package. at_chops looks for the library by openssl3's public
  code-asset id.
  Search order: AT_CHOPS_LIBCRYPTO_PATH, then openssl3's bundled library, then the system names.
  Races: none; each call opens the library and keeps no state between calls. Replay: no protocol
  change.
  DoS: an app that does not opt in downloads nothing and builds as before; an app that opts in
  takes openssl3's build-time download on itself.
  Forgery and impersonation: whoever can set the process's environment or write beside its
  executable can already substitute the library and already holds the device; only a package
  named openssl3 in the app's own dependencies can supply openssl3's code-asset id, and whoever
  chooses those dependencies already controls the app; openssl3 checks the size and SHA-256 of
  what it downloads.

  Scenario: an app that bundles openssl3 gets the bundled library
    Given an app that depends on openssl3 and was built with dart build
    And AT_CHOPS_LIBCRYPTO_PATH is not set
    When the app calls tryLoadLibCrypto
    Then it returns openssl3's bundled library
    And loadedPath names openssl3's code-asset id

  Scenario: AT_CHOPS_LIBCRYPTO_PATH wins over the bundled library
    Given an app that depends on openssl3 and was built with dart build
    And AT_CHOPS_LIBCRYPTO_PATH names another OpenSSL 3 library
    When the app calls tryLoadLibCrypto
    Then it returns the library AT_CHOPS_LIBCRYPTO_PATH names

  Scenario: an AT_CHOPS_LIBCRYPTO_PATH that cannot be opened falls through to the bundled library
    Given an app that depends on openssl3 and was built with dart build
    And AT_CHOPS_LIBCRYPTO_PATH names a file that is not there
    When the app calls tryLoadLibCrypto
    Then it warns that the path could not be opened
    And it returns openssl3's bundled library

  Scenario: an app that does not depend on openssl3 still builds with dart compile exe and finds the system library
    Given an app that depends on at_chops and not on openssl3
    When it is built with dart compile exe and calls tryLoadLibCrypto
    Then the build succeeds
    And it returns the first system library that opens, or null when none does
