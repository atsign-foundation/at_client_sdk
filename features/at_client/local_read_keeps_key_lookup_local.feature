Feature: A read kept to local storage keeps its content key lookup local

  Opening a value another Atsign shared, or one sealed under a content key,
  takes keys the reader reads by name. A get with useRemoteAtServer set to
  false, whose value local storage holds, reads those keys from what the
  client holds and from local storage only. A value under legacy encryption is
  outside this: its shared key is looked up as it is for any other read.

  Threats:
  - @dos: a sharer cannot make another Atsign's reads kept to local storage send lookups by naming a content key or namespace key the reader lacks.
  - @race: a value that syncs before its key record fails a local-only read until the record arrives; the same read then succeeds. Nothing is dropped.
  - @forgery, @impersonation, @replay: none new; a key record opens under the same checks for every read.

  Scenario: A read kept to local storage does not ask an atServer for its content key
    Given a value another Atsign shared with this one is in local storage
    And the content key it names is neither cached nor in local storage
    When the app gets the value with useRemoteAtServer set to false
    Then the get throws ContentKeyUnavailableException
    And the client sends no command to any atServer

  Scenario: A read kept to local storage opens a value whose content key record is in local storage
    Given a value another Atsign shared with this one is in local storage
    And the cached copy of its content key's record is in local storage
    When the app gets the value with useRemoteAtServer set to false
    Then the get returns the value
    And the client sends no command to any atServer

  Scenario: A read kept to local storage tries both names of an own content key locally and neither on the atServer
    Given a value this Atsign wrote for itself is in local storage
    And the content key it names is neither cached nor in local storage under either name
    When the app gets the value with useRemoteAtServer set to false
    Then the get throws ContentKeyUnavailableException
    And the client sends no command to any atServer

  Scenario: A read kept to local storage stays local under a preference that routes reads to the atServer
    Given the client's preference routes reads to the atServer
    And a value another Atsign shared with this one is in local storage
    And the content key it names is neither cached nor in local storage
    When the app gets the value with useRemoteAtServer set to false
    Then the get throws ContentKeyUnavailableException
    And the client sends no command to any atServer

  Scenario: A read that names no routing still fetches a missing content key from the atServer
    Given a value another Atsign shared with this one is in local storage
    And the content key it names is on the atServer and not in local storage
    When the app gets the value with no request options
    Then the get returns the value

  Scenario: A notification's value still fetches a missing content key from the atServer
    Given a notification arrives whose value names a content key not in local storage
    And that content key's record is on the atServer
    When the client decrypts the notification
    Then the app receives the value

  Scenario: A read kept to local storage does not fetch or ask for this Atsign's own namespace key
    Given a value another Atsign shared with this one is in local storage
    And the cached copy of its content key's record is in local storage
    And that record names a generation of this Atsign's namespace key that this client does not hold
    When the app gets the value with useRemoteAtServer set to false
    Then the get throws NskeyPrivateUnavailableException
    And the client sends no command to any atServer

  Scenario: A read kept to local storage still looks up a legacy shared key
    Given a legacy-encrypted value another Atsign shared with this one is in local storage
    And its shared key is on that Atsign's atServer and not in local storage
    When the app gets the value with useRemoteAtServer set to false
    Then the get returns the value

  Scenario: A get that had to look the value up on the atServer still fetches its keys
    Given a value another Atsign shared with this one is not in local storage
    And the value and its content key's record are on that Atsign's atServer
    When the app gets the value with useRemoteAtServer set to false
    Then the get returns the value
