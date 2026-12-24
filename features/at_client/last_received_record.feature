Feature: The notification service reads its last-received record under one name

  The service keeps the time and ids of the last notification it received in
  local:lastreceivednotification.<namespace>@<atSign>, and resumes from it.
  Records under any other name are neither read nor deleted.

  Races: the record is read, and written when there is none to use, before the
  monitor asks for notifications, so the start undoes no receipt's write.
  Replay: the ids stored at the record's millisecond are what drop a
  notification the atServer sends again; with no record to use, they are
  unknown for the run.
  DoS: the record is local and written only by this client.
  Forgery and impersonation: the same; nothing from another Atsign writes it.

  Scenario: Given a store with no current record and a record under an older name, when the service resolves where to resume from, then it resumes from its creation time, writes the creation time as the current record, and leaves the older record as it was
    Given a store with no current record and a record under an older name
    When the service resolves where to resume from
    Then it resumes from its creation time
    And writes the creation time as the current record
    And leaves the older record as it was

  Scenario: Given a store whose current record cannot be read, when the service resolves where to resume from, then it warns, resumes from its creation time, and the record holds the creation time
    Given a store whose current record cannot be read
    When the service resolves where to resume from
    Then it warns
    And resumes from its creation time
    And the record holds the creation time

  Scenario: Given a store whose current record is not JSON, when the service resolves where to resume from, then it warns, resumes from its creation time, and the record holds the creation time
    Given a store whose current record is not JSON
    When the service resolves where to resume from
    Then it warns
    And resumes from its creation time
    And the record holds the creation time
