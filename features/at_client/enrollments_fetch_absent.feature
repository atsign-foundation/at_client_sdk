Feature: Enrollments.fetch of an enrollment the atServer does not hold

  client.enrollments.fetch(id) sends enroll:fetch for that id. An atServer
  that holds no record of the id answers AT0015, key not found, and fetch
  throws that answer as a KeyNotFoundException. It does not answer null for
  it, though its return type allows null.

  Race, replay, DoS, forgery and impersonation: the call is one read on the
  client's authenticated connection, and nothing about what is sent, to whom
  or how often differs between a held id and one that is not.

  Scenario: Given an enrollment id the atServer holds no record of, when a client fetches it, then fetch throws KeyNotFoundException
    Given an atServer that holds no enrollment record for an id
    When a client of that atSign calls enrollments.fetch with the id
    Then fetch throws KeyNotFoundException
