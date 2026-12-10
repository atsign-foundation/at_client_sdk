Feature: A collection read that fails in transit fails the listing, not the item

  AtCollection.getItemsAsStream yields a CItemReadException for a record this
  device cannot decode, so a caller can list the rest and know which item is
  unreadable. A transport failure is a different thing: the atServer did not
  answer, so nothing is known about the record. Its original exception is
  yielded unwrapped, and a listing that meets one fails with it.

  # Threats. Each answer names the scenario that holds it.
  #
  # Race: a read that times out says nothing about the record, so the listing
  #   fails with its original exception instead of continuing past a record
  #   another device may only have been slow to serve: "a read that times out
  #   fails the listing instead of marking the item unreadable".
  # Replay: a stored value that does not decode is still an unreadable record,
  #   however often it is read: "a value that cannot be decoded is still
  #   reported unreadable".
  # DoS: a slow or unreachable atServer cannot turn a whole collection into
  #   unreadable items for a caller to clean up, and a peer-supplied type tag
  #   cannot bloat a log line: "a read that times out fails the listing
  #   instead of marking the item unreadable", "an over-long stored type is
  #   named in one warning clipped to 80 characters".
  # Forgery: a peer cannot make a transient failure look like corrupt data and
  #   trigger cleanup, because only a decode failure is reported per item:
  #   "a read that times out fails the listing instead of marking the item
  #   unreadable".
  # Impersonation: a refusal is still reported per item, and never read as a
  #   transport failure: "a read refused as unauthorised is still reported
  #   unreadable".

  Scenario: a read that times out fails the listing instead of marking the item unreadable
    Given a collection holding one item whose read times out
    When the collection is listed
    Then the listing fails with the timeout exception and no CItemReadException is yielded
    And the same holds when the read fails because the atServer cannot be reached

  Scenario: get, getOrNull and getItems fail with the transport exception itself
    Given a collection holding one item whose read times out
    When the item is read with get or getOrNull, or the collection with getItems
    Then each fails with the timeout exception and no CItemReadException

  Scenario: a read that times out at the atServer fails the listing with the timeout, however the client has worded it
    Given a collection whose atServer read fails with at_lookup's timeout or no-atServer exception, which the client rethrows as a plain AtClientException carrying the same message
    When the collection is listed
    Then the listing fails with that exception and no CItemReadException is yielded

  Scenario: a failure that only mentions a timeout in its text is still reported unreadable
    Given a collection holding one item whose read fails with an error that is not an AtClientException, or whose message does not begin with a timeout message
    When the collection is listed
    Then the listing fails with a CItemReadException naming the item

  Scenario: isTransportFailure classes an unreachable atServer as a transport failure
    Given a timeout, a failure to connect, an IO failure or no atServer for an atSign
    And at_lookup's timeout or no-atServer message carried by a plain AtClientException
    When isTransportFailure is asked about it
    Then it answers true
    And it answers false for a refusal, an absent key, a malformed value or a bug

  Scenario: a value that cannot be decoded is still reported unreadable
    Given a collection holding one item whose stored value is not a valid envelope
    When the collection is listed
    Then the listing fails with a CItemReadException naming the item

  Scenario: a read refused as unauthorised is still reported unreadable
    Given a collection holding one item whose read is refused as unauthorised
    When the collection is listed
    Then the listing fails with a CItemReadException naming the item

  Scenario: a record whose type tag is over-long or holds a line break is read by raw cast, and one that is not a string is unreadable
    Given a collection holding one item whose envelope type is longer than 128 characters or holds a CR, LF, U+2028 or U+2029
    When the collection is listed
    Then the item is read with that type by raw cast and one warning names it escaped and clipped to 80 characters
    And a type of 128 characters or fewer with no such line break is read
    And an item whose envelope type is not a string is reported unreadable with a CItemReadException

  Scenario: an over-long stored type is named in one warning clipped to 80 characters
    Given a collection holding one item whose stored type tag is far longer than a log line
    When the collection is listed
    Then the item is read with that type and one warning names the tag escaped and clipped to 80 characters, marked with ...

  Scenario: a peer-supplied type tag is logged escaped when no factory is registered for it
    Given a collection holding one item whose type tag has no registered factory and holds U+0085, a bidirectional control, NUL or DEL
    When the collection is listed
    Then the item is read with that type and the warning names the tag escaped, in the message and in the suggested registration, never raw
