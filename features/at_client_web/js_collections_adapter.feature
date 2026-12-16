Feature: The JS collections adapter translates onto AtCollection

  at_client_web carries an unexported Dart-side adapter that the JS bridge
  calls. It translates typed Dart inputs (maps, ItemAddress, WhereClause,
  Atsign, callbacks) into AtCollection calls and returns typed CItem,
  ItemListing, and CEvent values while raising JsCollectionsError (whose
  CollectionFailure kind the bridge maps to JS codes in js-api.md §6). It
  adds per-item write ordering (ItemLocks, one lock map shared by every
  adapter of a session) and the checks a write needs (owner, closed state,
  the type tag on update, unreadable-record handling), and builds no JS
  object shapes or messages. It adds no namespace qualification, no
  defaults, no sorting, no caching, no type filter. Items are addressed by
  id and owner.

  # Threats. Each answer names the scenario that holds it.
  #
  # Race: another device may write a recipient copy while this adapter updates
  #   or shares an item. Each write re-reads the item right before writing and
  #   never removes a recipient it did not read: "An update keeps a recipient
  #   copy another device writes during the update" and "A share keeps a
  #   recipient copy another device writes during the share". Two creates with
  #   one id at the same moment are serialised by the adapter: an explicit-id
  #   create queues behind the earlier write to that item, so the second sees
  #   the first and rejects ("Two creates with one id at once are serialised
  #   by the adapter").
  # Replay: a replayed notification only makes the collection re-read the stored,
  #   signed record. It creates no item and changes no item's type or owner:
  #   "Each upstream event is delivered once and cancel stops delivery".
  # DoS: AtCollection refuses a new item id longer than 64 characters ("A
  #   create with an id of 65 characters rejects with
  #   COLLECTION_INVALID_ARGUMENT"), a written type tag past its bound is
  #   refused and mapped to the type refusal rather than the reopen refusal,
  #   while a reopen with another type tag maps to the reopen message
  #   ("AtCollection's refusal of a write type tag rejects with
  #   COLLECTION_INVALID_ARGUMENT, not the reopen refusal", "a reopen type-tag
  #   refusal maps to the reopen message, not the type-bound one"), and an
  #   unreadable
  #   record is reported beside the readable items instead of failing the
  #   listing ("A list returns readable items and reports unreadable ones"),
  #   while a read that fails in transit fails the listing instead of being
  #   reported as an unreadable record: "a listing whose read fails in transit
  #   rejects COLLECTION_FAILED". A create with an id probes metadata once,
  #   and a probe that fails rejects rather than being retried: "create with
  #   an id whose existence check fails rejects COLLECTION_FAILED, not
  #   ALREADY_EXISTS". The refusals added at open and for an equality value
  #   are decided before any key is read or written, so they add no work an
  #   atServer or a peer can be made to do: DoS: n/a.
  # Forgery: an item's owner is the sharedBy of its key and never a field of its
  #   data or envelope: "An item's owner comes from the key's sharedBy, never from its data".
  #   A peer cannot make a transient failure look like corrupt data, because a
  #   transport failure fails the listing: "a listing whose read fails in transit rejects
  #   COLLECTION_FAILED". A remove deletes only an item it could read, so
  #   a value a peer corrupts cannot make it delete: "an own item whose stored
  #   value cannot be decoded is not removed", "an own item whose read the
  #   atServer refuses is not removed". A failed existence check against the atServer
  #   is not dressed up as another writer's record, so it rejects
  #   COLLECTION_FAILED rather than COLLECTION_ITEM_ALREADY_EXISTS: "create
  #   with an id whose existence check fails with a StateError cause rejects
  #   COLLECTION_FAILED". A failed lookup in local storage is no more an
  #   existing item and writes nothing: "create with an id whose local
  #   metadata lookup fails rejects COLLECTION_FAILED". A
  #   `where` value that is an object or an array is refused instead of being
  #   compared, so no clause can suggest structural equality it never had:
  #   "equality on an object or array value is refused".
  # Impersonation: a write to an item another atSign owns is refused before any
  #   key is written: "An update, share or remove of another owner's item rejects
  #   with COLLECTION_ITEM_NOT_OWNER". An unreadable item is no exception: "an
  #   unreadable item owned by another atSign cannot be removed".

  Scenario: An open passes namespace, expiration, type and eventSource through unchanged
    Given a client
    When the adapter opens "todos.demo" with type "Todo", 5 hours and each eventSource
    Then AtClient.collection is called with "todos.demo", 5 hours, writeTypeTag "Todo" and the matching EventSource
    And an open with no eventSource leaves the upstream default

  Scenario: An unknown eventSource rejects with COLLECTION_INVALID_ARGUMENT
    When the adapter opens a collection with eventSource "bogus"
    Then the open rejects with COLLECTION_INVALID_ARGUMENT

  Scenario: An empty type rejects with COLLECTION_INVALID_ARGUMENT
    When the adapter opens a collection with type "" and with a type of only whitespace
    Then the open rejects with COLLECTION_INVALID_ARGUMENT and a message stating the type bound
    And AtClient.collection is never called

  Scenario: AtCollection's refusal of a write type tag rejects with COLLECTION_INVALID_ARGUMENT, not the reopen refusal
    Given AtCollection refuses a writeTypeTag over 128 characters or holding a CR, LF, U+2028 or U+2029
    When the adapter opens the collection with that type
    Then the open rejects with COLLECTION_INVALID_ARGUMENT, a type refusal and the type-bound message
    And it does not carry the reopen refusal's message

  Scenario: a reopen type-tag refusal maps to the reopen message, not the type-bound one
    Given AtCollection refuses a reopen with another type tag by throwing ArgumentError naming "typeTag"
    When the adapter opens that namespace again with another type
    Then the open rejects with COLLECTION_INVALID_ARGUMENT, the refusal "typeTag" and the kind "ArgumentError"
    And the message is 'collection is already open with a different type'

  Scenario: A non-positive expirationMs rejects with COLLECTION_INVALID_ARGUMENT
    When the adapter opens a collection with expirationMs 0 or -1
    Then the open rejects with COLLECTION_INVALID_ARGUMENT
    And AtClient.collection is never called

  Scenario: an AtClient refusal of a reopen with another expiration maps to COLLECTION_INVALID_ARGUMENT naming reopenExpiration
    Given AtClient.collection refuses a reopen of the open collection with another default expiration by throwing an ArgumentError
    When the adapter opens that namespace again with another expirationMs
    Then the open rejects with COLLECTION_INVALID_ARGUMENT, the refusal "reopenExpiration" and the kind "ArgumentError"
    And the message is 'collection is already open with a different expiration'

  Scenario: a collection of type binary is refused at open
    When the adapter opens a collection with type "binary"
    Then the open rejects with COLLECTION_INVALID_ARGUMENT, the refusal "reservedType" and the message 'type "binary" is reserved for byte items'
    And AtClient.collection is never called

  Scenario: A failed open rejects with COLLECTION_FAILED naming the error kind
    Given AtClient.collection fails with a StateError
    When the adapter opens a collection
    Then the open rejects with COLLECTION_FAILED and kind "StateError"

  Scenario: JsCollectionsError is an AtException and keeps its fields
    Given a collection exception built with a kind, message, id, owner, cause type and failures
    When a Dart caller catches AtException
    Then the collection exception is caught
    And its kind, message, id, owner, cause type and failures are kept
    And it carries no error code

  Scenario: The error codes are the COLLECTION_ and COLLECTION_ITEM_ names
    Given every kind a collection exception can carry
    When the bridge maps an exception of each kind
    Then each kind gives a different code and the eleven codes are exactly those listed in js-api.md 6.1
    And item-level codes start with COLLECTION_ITEM_ and the rest with COLLECTION_

  Scenario: A record written through the adapter carries its declared type tag on the wire
    When the adapter creates an item in a collection opened with type "Todo"
    Then the stored envelope's type is "Todo"

  Scenario: A create returns the item with id, owner, type, data and sharedWith
    When the adapter creates an item shared with "bob"
    Then the item has its id, owner "@alice", type "Todo", data and sharedWith ["@bob"]

  Scenario: A create with an existing id rejects with COLLECTION_ITEM_ALREADY_EXISTS
    Given an item "i1"
    When the adapter creates another item "i1"
    Then the create rejects with COLLECTION_ITEM_ALREADY_EXISTS

  Scenario: create with an id whose existence check fails rejects COLLECTION_FAILED, not ALREADY_EXISTS
    Given a metadata lookup of "i1" sent to the atServer times out
    When the adapter creates an item with the id "i1"
    Then the create rejects with COLLECTION_FAILED and not COLLECTION_ITEM_ALREADY_EXISTS

  Scenario: create with an id whose existence check fails with a StateError cause rejects COLLECTION_FAILED
    Given a metadata lookup of "i1" sent to the atServer throws a StateError
    When the adapter creates an item with the id "i1"
    Then the create rejects with COLLECTION_FAILED and the kind "AtClientException"

  Scenario: create with an id whose local metadata lookup fails rejects COLLECTION_FAILED
    Given a metadata lookup of "i1" in local storage fails for a reason other than absence
    When the adapter creates an item with the id "i1"
    Then the create rejects with COLLECTION_FAILED and not COLLECTION_ITEM_ALREADY_EXISTS, and writes nothing

  Scenario: Two creates with one id at once are serialised by the adapter
    Given an adapter
    When two creates with the id "i1" are started without awaiting the first
    Then one create succeeds and the other rejects with COLLECTION_ITEM_ALREADY_EXISTS
    And the collection sees the first create finish before the second begins

  Scenario: A get addresses an item by id and owner
    Given @alice and @bob each own an item "a1" that @alice can read
    When the adapter gets "a1" owned by @bob and "a1" owned by @alice
    Then each get returns that owner's item
    And a get of an id nobody owns resolves to null

  Scenario: A get of an unreadable item rejects with COLLECTION_ITEM_UNREADABLE naming id and owner
    Given @bob shares "b1" with @alice and @alice cannot read it
    When the adapter gets "b1" owned by @bob
    Then the get rejects with COLLECTION_ITEM_UNREADABLE, id "b1", owner "@bob" and no cause text

  Scenario: An item's owner comes from the key's sharedBy, never from its data
    Given @bob shares "f1" with @alice and its stored envelope and data name @carol as owner
    When the adapter gets and lists "f1"
    Then the owner is "@bob" in both
    And a get of "f1" owned by @alice is null and an update of "f1" owned by @carol rejects with COLLECTION_ITEM_NOT_OWNER

  Scenario: A list returns readable items and reports unreadable ones
    Given a readable item and an unreadable shared item "b1" owned by @bob
    When the adapter lists the collection
    Then the list resolves with the readable item in items
    And unreadable holds one entry with id "b1", owner "@bob" and code COLLECTION_ITEM_UNREADABLE

  Scenario: a listing whose read fails in transit rejects COLLECTION_FAILED
    Given @bob shares an item with @alice and @alice's read of it times out
    When @alice lists the collection
    Then the list rejects with COLLECTION_FAILED and returns no unreadable entry
    And a get of that item rejects with COLLECTION_FAILED

  Scenario: a listing whose read the atServer refuses reports the record unreadable
    Given @bob shares an item with @alice and the atServer refuses @alice's read of it
    When @alice lists the collection
    Then the listing holds an unreadable entry for the item and does not reject

  Scenario: A list leaves out a stored record whose key names no Atsign, and logs a warning naming the key
    Given a readable item and a stored record in the collection whose key names no Atsign
    When the adapter lists the collection
    Then items holds the readable item
    And unreadable holds no entry for that record
    And a warning naming the record's key is logged

  Scenario: A list keeps the upstream order of items and recipients
    Given items created in an unsorted order with recipients in an unsorted order
    When the adapter lists the collection
    Then items and recipients come back in the order AtCollection returns them

  Scenario: Items of every type tag are listed with their type
    Given items tagged "Todo", "Other" and untagged
    When the adapter lists the collection
    Then all three are returned, each with its own type

  Scenario: An update replaces the data and keeps sharedWith, expiresAt and availableAt
    Given an item shared with @bob with an expiresAt and availableAt in the past
    When the adapter updates its data
    Then the stored item has the new data and the same sharedWith, expiresAt and availableAt

  Scenario: An update of another type's item rejects with COLLECTION_ITEM_WRONG_TYPE
    Given an item whose type tag is "Other"
    When a "Todo" adapter updates it
    Then the update rejects with COLLECTION_ITEM_WRONG_TYPE and the stored item is unchanged
    And share and remove of an item of any type are still allowed

  Scenario: An update adopts an untagged item and returns its stored createdAt
    Given an item with no type tag
    When the adapter updates its data
    Then the item's type is "Todo" and the returned createdAt is the stored one

  Scenario: An update of a missing item rejects with COLLECTION_ITEM_NOT_FOUND
    When the adapter updates an id that does not exist
    Then the update rejects with COLLECTION_ITEM_NOT_FOUND

  Scenario: An update, share or remove of another owner's item rejects with COLLECTION_ITEM_NOT_OWNER
    Given @bob shares "b1" with @alice and @alice owns no "b1"
    When @alice's adapter updates, shares or removes "b1" owned by @bob
    Then each rejects with COLLECTION_ITEM_NOT_OWNER and no item "b1" owned by @alice exists

  Scenario: An update addresses the owner's own item when an unreadable peer item shares the id
    Given @bob shares an unreadable "a1" with @alice and @alice owns "a1"
    When the adapter updates "a1" owned by @alice
    Then @alice's "a1" has the new data

  Scenario: An update keeps a recipient copy another device writes during the update
    Given an item shared with @bob
    And another device writes a recipient copy for @carol while the update is writing
    When the adapter updates the item's data
    Then @carol's recipient copy still exists

  Scenario: A share adds recipients and keeps existing ones
    Given an item shared with @carol
    When the adapter shares it with "bob"
    Then sharedWith is @carol and @bob, and both recipient copies exist

  Scenario: A share keeps a recipient copy another device writes during the share
    Given an item shared with @bob
    And another device writes a recipient copy for @carol while the share is writing
    When the adapter shares the item with @dave
    Then @carol's recipient copy still exists

  Scenario: A share of a missing item rejects with COLLECTION_ITEM_NOT_FOUND
    When the adapter shares an id that does not exist
    Then the share rejects with COLLECTION_ITEM_NOT_FOUND

  Scenario: a recipient that is not an atSign rejects a collection refusal
    Given a collection
    When a caller shares an item with "@a@b" or creates one shared with it
    Then the bridge rejects with COLLECTION_INVALID_ARGUMENT naming the invalid atSign
    And the adapter never sees the call

  Scenario: A partial write failure rejects with COLLECTION_PARTIAL_FAILURE naming the recipient
    Given writes of @bob's recipient copy fail
    When the adapter creates an item shared with @bob
    Then the create rejects with COLLECTION_PARTIAL_FAILURE listing a put for @bob

  Scenario: A partial failure on a create without an id rejects with the written id and owner
    Given writes of @bob's recipient copy fail
    When the adapter creates an item shared with @bob and no id
    Then the create rejects with COLLECTION_PARTIAL_FAILURE carrying the id and owner of the item that was written
    And a get of that id returns the item

  Scenario: An error kind is a name the adapter knows or "Unknown"
    Given an error of a type the adapter does not name, for an open and for a key-level write
    When the adapter rejects
    Then kind and each failure's kind are "Unknown"
    And the adapter source never reads a runtime type name

  Scenario: Every error kind the adapter can name is in the documented set
    Given the error kinds the adapter source names
    When they are compared with the set js-api.md section 6.1 documents
    Then each is documented, a partial failure's CollectionOpException included

  Scenario: A remove deletes the item and a missing item rejects with COLLECTION_ITEM_NOT_FOUND
    Given an item "i1"
    When the adapter removes "i1" twice
    Then the item is gone and the second remove rejects with COLLECTION_ITEM_NOT_FOUND

  Scenario: A remove of an item with sub-items rejects with COLLECTION_ITEM_HAS_SUB_ITEMS unless cascade
    Given an item with a sub-item
    When the adapter removes it without cascade, then with cascade
    Then the first rejects with COLLECTION_ITEM_HAS_SUB_ITEMS and the second removes both

  Scenario: an own item whose stored value cannot be decoded is not removed
    Given @alice's own item "u1" stored as "not json"
    When the adapter removes "u1" owned by @alice, with and without cascade
    Then each remove rejects with COLLECTION_ITEM_UNREADABLE and the stored key is kept

  Scenario: an own item whose read the atServer refuses is not removed
    Given @alice's own item "u1" and an atServer that refuses to read it
    When the adapter removes "u1" owned by @alice
    Then the remove rejects with COLLECTION_ITEM_UNREADABLE and the stored key is kept

  Scenario: a remove whose own read fails in transit rejects COLLECTION_FAILED
    Given @alice's own item "u1" and an atServer read that times out
    When the adapter removes "u1" owned by @alice
    Then the remove rejects with COLLECTION_FAILED and the stored key is kept

  Scenario: an unreadable item owned by another atSign cannot be removed
    Given @bob shares an unreadable "b1" with @alice
    When @alice's adapter removes "b1" owned by @bob
    Then the remove rejects with COLLECTION_ITEM_NOT_OWNER and the record is kept

  Scenario: Each where operator maps onto wherePath over nested and missing paths
    Given items with flat, nested, null and missing values
    When the adapter queries each operator
    Then each returns the items wherePath selects

  Scenario: Chained where clauses combine with AND
    When the adapter queries two clauses
    Then only items matching both are returned

  Scenario: An ordering where over mixed types rejects with COLLECTION_TYPE_MISMATCH
    Given items whose value at a path is a number, a string and a boolean
    When the adapter queries that path with "<"
    Then the query rejects with COLLECTION_TYPE_MISMATCH

  Scenario: an unknown where operator rejects a collection refusal
    When a caller queries with "like", "~" or "=<"
    Then each rejects with COLLECTION_INVALID_ARGUMENT naming the operator

  Scenario: A bad path or value rejects with COLLECTION_INVALID_ARGUMENT
    When the adapter queries with an empty path segment or a map value for "<"
    Then each rejects with COLLECTION_INVALID_ARGUMENT naming the problem

  Scenario: equality on an object or array value is refused
    When the adapter queries with "==" and "!=" over an object value and over an array value
    Then each rejects with COLLECTION_INVALID_ARGUMENT, the refusal "whereStructuredValue" and the operator's name as its subject
    And the message is 'where "<operator>" does not compare an object or array value'
    And a scalar value still matches

  Scenario: a where operator the adapter has no path form for is refused
    When the adapter queries with "like", "inSet", "between", "contains" or "startsWith"
    Then each rejects with COLLECTION_INVALID_ARGUMENT, the refusal "whereOperator" and the operator's name as its subject

  Scenario: A query returns matching readable items and reports unreadable ones
    Given a readable item and an unreadable shared item "b1" owned by @bob
    When the adapter queries the collection
    Then the query resolves with the matching readable item in items
    And unreadable holds one entry with id "b1", owner "@bob" and code COLLECTION_ITEM_UNREADABLE

  Scenario: A query with where clauses over a set with an unreadable record keeps upstream order
    Given items matching and not matching a where clause and an unreadable shared item
    When the adapter queries with the where clause
    Then items holds the matching readable items in the order AtCollection returns them
    And unreadable holds the unreadable record

  Scenario: An item id AtCollection refuses rejects with COLLECTION_INVALID_ARGUMENT
    When the adapter creates, gets, updates, shares or removes with the id "a:b", "a@b", "", "a.b" or "a b"
    Then each rejects with COLLECTION_INVALID_ARGUMENT
    And nothing is written

  Scenario: A create with an id starting with "_" rejects with COLLECTION_INVALID_ARGUMENT
    When the adapter creates an item with the id "_a"
    Then it rejects with COLLECTION_INVALID_ARGUMENT
    And nothing is written

  Scenario: A create with an id of 65 characters rejects with COLLECTION_INVALID_ARGUMENT
    When the adapter creates an item with an id of 65 "a" characters
    Then it rejects with COLLECTION_INVALID_ARGUMENT
    And nothing is written

  Scenario: A create with the id "A1" returns the item with the id "a1"
    When the adapter creates an item with the id "A1"
    Then the returned item's id is "a1"

  Scenario: A create with the id "A1" when "a1" exists rejects with COLLECTION_ITEM_ALREADY_EXISTS and the id "a1"
    Given an item created through the adapter with the id "a1"
    When the adapter creates an item with the id "A1"
    Then it rejects with COLLECTION_ITEM_ALREADY_EXISTS and the id "a1"

  Scenario: An update, share or remove of the missing id "B1" rejects with COLLECTION_ITEM_NOT_FOUND and the id "b1"
    Given no item with the id "b1"
    When the adapter updates, shares or removes the id "B1" owned by @alice
    Then it rejects with COLLECTION_ITEM_NOT_FOUND and the id "b1"

  Scenario: An update of the id "B1" owned by @bob rejects with COLLECTION_ITEM_NOT_OWNER and the id "b1"
    When the adapter updates the id "B1" owned by @bob
    Then it rejects with COLLECTION_ITEM_NOT_OWNER and the id "b1"

  Scenario: A get with the id "A1" returns the item created as "a1"
    Given an item created through the adapter with the id "a1"
    When the adapter gets the id "A1" owned by @alice
    Then it returns the item whose id is "a1"

  Scenario: A get addresses an item already stored under a 65-character id
    Given an item of @alice stored under an id of 65 "a" characters
    When the adapter gets that id owned by @alice
    Then it returns the item

  Scenario: An item id of 64 allowed characters round-trips
    When the adapter creates an item with a 64-character id of lowercase letters, digits, "_" and "-"
    Then a get of that id returns the item

  Scenario: Each upstream event is delivered once and cancel stops delivery
    Given a watch on the collection
    When an item is updated and deleted, then the watch is cancelled and the item updated again
    Then "updated" and "deleted" arrive once each with id and owner, and nothing after cancel

  Scenario: An event for an unreadable item is delivered with its id and owner
    Given @bob shares an unreadable "b1" with @alice
    When an update of "b1" arrives
    Then an "updated" event for "b1" owned by "@bob" is delivered and onError is not called
    And a get of it rejects with COLLECTION_ITEM_UNREADABLE

  Scenario: Events for other type tags and missing items are delivered
    Given an item tagged "Other"
    When it is updated, deleted on expiry, and an update for a missing id arrives
    Then all three events arrive, the delete with wasExpired true

  Scenario: Every CEvent subtype and an unknown one reach watch unchanged
    Given a watch on a collection whose events are controlled by the test
    When each CEvent subtype and an unknown subtype are emitted
    Then each arrives unchanged with its fields, including the unknown subtype

  Scenario: A stream error reaches onError as a collection error and later events still arrive
    Given a watch on a collection whose events are controlled by the test
    When the event stream emits a CItemReadException and then an event
    Then onError receives COLLECTION_ITEM_UNREADABLE and the event still arrives

  Scenario: The adapter is not exported and reaches no web-only API
    Given the libraries directly under lib/
    Then none reaches the adapter through exports or parts, directly or through lib/src
    And the adapter's package-local imports reach no dart:js_interop or package:web

  Scenario: An argument AtCollection refuses still rejects with COLLECTION_INVALID_ARGUMENT
    Given AtCollection throws an ArgumentError for an item id, a reopened typeTag or a where clause
    When the adapter operation that reached it rejects
    Then the bridge mapping gives COLLECTION_INVALID_ARGUMENT with kind "ArgumentError"
    And the message is AtCollection's own bounded text for an item id, 'collection is already open with a different type' for a reopened typeTag, 'collection is already open with a different expiration' for a default expiration and 'invalid argument' otherwise
