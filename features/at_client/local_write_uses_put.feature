Feature: The key store's put stores what its putAll stores

  LocalSecondary writes a value and its metadata to the key store. On the
  in-memory, Hive and SQLite client stores, put stores the same record as
  putAll and announces the same change. Writing a new record, put holds the key
  to the maximum key length on all three.

  Races, replay, DoS, forgery and impersonation: none new; the same write, by
  the same caller, to the same store.

  Scenario: Same stored record, new key
    # packages/at_client/test/storage/put_put_all_parity_test.dart
    #   test 'Same stored record, new key', once for each store
    Given an empty store
    When the same value and metadata are written to one key through put and to another through putAll
    Then the two stored records' metadata are equal field for field apart from the key

  Scenario: Same stored record, existing key
    # packages/at_client/test/storage/put_put_all_parity_test.dart
    #   test 'Same stored record, existing key', once for each store
    Given two records that already exist with the same other metadata, a ttl, a ttb, appMetadata and a version above 0
    When the same value and metadata are written to one through put and to the other through putAll
    Then the two stored records' metadata are equal field for field apart from the key

  Scenario: Same change event
    # packages/at_client/test/storage/put_put_all_parity_test.dart
    #   test 'Same change event', once for each store
    Given a listener on the store's changes
    When a write creates a key and then one replaces it, through put and through putAll
    Then put announces what putAll announces: added, then updated

  Scenario: A local write of a new key over the maximum length is refused on every store
    # packages/at_client/test/storage/put_put_all_parity_test.dart
    #   test 'A local write of a new key over the maximum length is refused on every store', once for each store
    Given a client store holding no record for a key longer than the maximum key length
    When a value is written to it through LocalSecondary
    Then a DataStoreException is thrown, nothing is stored and nothing is queued for push, on the in-memory, Hive and SQLite client stores
