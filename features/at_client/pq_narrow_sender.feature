Feature: At pqActive, a sender that may not write at its recipient's key level files the content key at its own level

  A share is sealed to the recipient's key at the level that key was found at
  (pq_share_level.feature says how that level is found). Its content key travels in
  two records on the writer's atSign: the recipient's record,
  @<recipient>:<ckKid>.__ck.<level>@<writer>, sealed to the recipient's key,
  and the writer's copy, <ckKid>.__ck.<level>@<writer>, sealed to the
  writer's own key. The value's ckNs names <level>, the filing level: where
  the recipient's record is, and the scope its content key is cached and
  reused under. The level the record is sealed to stays in the record's own
  ns field. No field is added to a value.
  The writer's level is the most specific namespace the writer holds a write
  grant on that the value's full name ends with, beneath the recipient's key
  level; whether it may write a content-key record there is decided as the
  atServer decides it (the first grant the record's name ends with). A value
  whose name has labels between its first label and that namespace, such as
  a session id, is filed at that namespace too, so a writer keeps one content
  key per recipient per grant. The level comes from the grants start-up
  already reads (the keyfile's record, refined by start-up's own grant read),
  never from a round trip on the write path and never from a key the writer
  holds.
  When the writer may write the recipient's record at the recipient's key
  level, everything is as before: the filing level is that key's level, and
  the two levels are the same. Only when it may not, as when a device
  enrollment holding pump.dev.x.atsc:rw shares with a service whose key is at
  dev.x.atsc, are both records filed at the writer's level, which is then
  beneath the level the recipient's record is sealed to.
  Shapes that stay as they are: the writer's level equal to the recipient's;
  the recipient's level more specific than the writer's; a write to the
  client's own atSign; a public or unencrypted value, or a notification with
  no value; and the atSign's own credential, or an enrollment holding *:rw,
  which may write anywhere and so files at the recipient's level and never at
  a level of its own. A read-only grant at the recipient's level counts as
  may not write there. A reader holding only r at the recipient's level opens
  a value filed this way if it holds the key, and a reader whose cached copy
  of the record goes missing fetches it again from the filing level. Every
  comparison of a name or level is on folded forms.
  A reader built before this change, handed a value filed at the writer's
  level, cannot open it and drops it with a warning: it reads the right
  record but caches the content key under the record's ns and looks for it
  under the value's ckNs. Readers carry the change before any writer files
  this way, and the writer's warning is how its operator learns a silent drop
  is possible. Because the new filing happens only where the send was
  refused before, nothing that worked before changes for an old reader.

  Races: the recipient's record is written before the value that cites it,
  with the value's own routing, as before; filing it elsewhere does not change
  the order. A restart between a cut and its pointer cuts a fresh key.
  Replay: nothing new to capture. A value's ciphertext is bound to its writer,
  recipient and full name, so a captured value re-filed under another
  device's name does not open. The record itself is not bound to where it is
  filed; re-filing it needs write at the other level, which only a wider
  grant has, and that party can already send as either device.
  DoS: the reader does one lookup at the one level the value names, after
  checking it against the value's own name, so a value cannot make a reader
  walk levels or read outside the writer's atSign. Records are stored on the
  writer's own atServer. The writer's own copy and key replacement bound the
  records a narrow sender writes; it does not write a new one at every start.
  Forgery: who could supply a false filing level is the value's writer, or
  its atServer. The reader's check keeps one invariant: whoever wrote the
  recipient's record was allowed to write the value's name on the writer's
  atSign. It does not say which enrollment that was.
  Impersonation: the recipient's record is looked up on the value's sharedBy
  atSign only. The atServers prove the sending atSign to each other; nothing
  proves the enrollment. A device's identity to its recipient is therefore
  the sending atSign, plus that atSign's atServer having accepted the name.
  An enrollment whose grant covers another device's name (dev.x.atsc:rw, or
  * on the same atSign) can send as that device, and the recipient cannot
  tell.
  The background the scenarios name: @plant has enrollments pump, holding
  pump.dev.x.atsc:rw, and valve, holding valve.dev.x.atsc:rw, each started and
  with its key published at its own namespace; @alice has enrollment policy,
  holding dev.x.atsc:rw, which has published public:__nskey.dev.x.atsc@alice,
  and @alice publishes nothing at pump.dev.x.atsc; every client runs at
  pqActive.

  Scenario: A sender that may not write at the recipient's key level shares a notification
    Given the background
    When pump notifies @alice:report.pump.dev.x.atsc@plant with a value, sealToNamespace dev.x.atsc
    Then the notify succeeds
    And the recipient's record is @alice:<ckKid>.__ck.pump.dev.x.atsc@plant, sealed to the key @alice advertises at dev.x.atsc, with ns dev.x.atsc
    And nothing is written, or attempted, at <ckKid>.__ck.dev.x.atsc on @plant
    And the value's metadata names ckNs pump.dev.x.atsc, and carries the same fields as any value before this change
    And policy is handed the value and opens it
    And pump logs, at warning, that it filed at its own level and that a recipient built before this change cannot open the value

  Scenario: The same for a stored share, read by its recipient
    Given the background, and a policy client that holds no content key from @plant yet
    When pump puts @alice:device_info.pump.dev.x.atsc@plant, and policy looks it up
    Then policy opens it, reading the recipient's record from the filing level the value names

  Scenario: A writer that may write at the recipient's level files there, as today
    Given an enrollment console on @plant holding dev.x.atsc:rw, which therefore also holds pump's private at pump.dev.x.atsc
    When console shares @alice:report.pump.dev.x.atsc@plant
    Then the recipient's record is @alice:<ckKid>.__ck.dev.x.atsc@plant, the value names ckNs dev.x.atsc, and a reader built before this change opens the value
    And console gets no copy of its own, with a warning, as before this change; giving it one is not part of this change

  Scenario: The direction towards the narrow party is unchanged
    Given the background
    When policy notifies @plant:success.r1.pump.dev.x.atsc@alice, sealToNamespace pump.dev.x.atsc
    Then the recipient's record is at pump.dev.x.atsc, sealed to pump's key there, and the value names ckNs pump.dev.x.atsc
    And pump opens it, and valve is not handed it

  @race @dos
  Scenario: The narrow sender keeps its own copy, at its own level
    Given pump has shared a notification as in the first scenario
    Then @plant's atServer holds the writer's copy <ckKid>.__ck.pump.dev.x.atsc@plant, sealed to pump's own key there, naming its destination and ckNs
    When a second client of the pump enrollment, with empty storage, looks up the stored share @alice:device_info.pump.dev.x.atsc@plant
    Then it opens it
    When pump restarts and notifies @alice again under the same level
    Then the value cites the same ckKid, and no new record is written

  Scenario: Two daemons serving one device read each other's shares
    Given a second enrollment on @plant that also holds pump.dev.x.atsc:rw
    When the first puts @alice:device_info.pump.dev.x.atsc@plant
    Then the second opens it, from the writer's copy

  Scenario: A content key is never used outside the level it was filed at
    Given @carol advertises a key only at atsc, and pump holds pump.dev.session.atsc:rw and pump.dev.authz.atsc:rw
    When pump shares one value under each namespace with @carol
    Then the two values cite different content keys, each filed at the level its value's name ends with
    And a @carol enrollment holding atsc:rw opens both

  @forgery @dos
  Scenario: A reader refuses a ckNs the value's own name does not end with
    Given policy is handed @alice:report.pump.dev.x.atsc@plant whose metadata names a ckNs of, in turn, valve.dev.x.atsc, pump.dev.x.atsc.other, other.atsc, an empty string and a non-string
    Then each time policy refuses the value with a decryption error that names the mismatch, reads no record at that level, and drops the value with a warning naming it and its sender, without parking it for a retry
    And given the same value with ckNs PUMP.dev.x.atsc, it is treated as pump.dev.x.atsc
    And given a value naming ckNs pump.dev.x.atsc whose record there says it is sealed at ns valve.dev.x.atsc, or at other.atsc, policy refuses it the same way

  @dos
  Scenario: Replacing a content key works for a narrow sender, and cleans up where it was filed
    Given pump's current content key towards @alice is filed at pump.dev.x.atsc, with its writer's copy
    When @alice publishes a new key at dev.x.atsc, and a pump client started after that shares again
    Then the value cites a fresh content key sealed to the new key and filed at pump.dev.x.atsc
    When pump replaces its content key and asks for the superseded one to be deleted
    Then the recipient's record and the writer's copy of the superseded key are deleted at pump.dev.x.atsc, nothing is attempted at dev.x.atsc, and the replacement does not throw
    And policy's cached content key for the superseded ckKid is evicted when its record goes

  Scenario: A required level the recipient does not advertise is refused
    Given @carol advertises a key at atsc and none at dev.x.atsc
    When pump notifies @carol:report.pump.dev.x.atsc@plant, sealToNamespace dev.x.atsc
    Then it is refused before anything is written, and never sealed to the atsc key

  @impersonation
  Scenario: A sibling on the writer's Atsign gains nothing
    Given pump has shared a notification as in the first scenario
    When valve notifies @alice:report.pump.dev.x.atsc@plant
    Then @plant's atServer refuses it, and policy is handed nothing, whether or not valve already holds a current content key towards @alice
    When valve looks up, or deletes, @alice:<ckKid>.__ck.pump.dev.x.atsc@plant or pump's writer's copy
    Then @plant's atServer refuses each

  @race
  Scenario: A narrow sender can share before its own key is published
    Given the background, except that pump's client has only just started and has not yet published its key at pump.dev.x.atsc
    When pump notifies as in the first scenario
    Then it is sent without waiting for that key, policy opens it, and the recipient's record is filed at pump.dev.x.atsc, which the grant alone allows
    And it goes without the writer's copy, with a warning, and the first share after the key is published cuts a fresh content key with one
    And given pump's keyfile records no grants, the share waits, inside the 30 seconds an own write already waits, for the grant read start-up makes, then goes as above, and if the bound passes it is refused, naming what it waited for
    And given a client whose start-up seeds nothing, nothing changes for it: its narrow share is refused by its atServer, as before this change

  Scenario: A name no grant of the writer covers is refused, never downgraded
    Given a client at pqReady with allowLegacyCryptoFallback, holding only valve.dev.x.atsc:rw
    When it notifies @alice:report.pump.dev.x.atsc@plant
    Then it is refused before any content key is cut, with an error the legacy fallback does not catch, and policy is handed nothing under any scheme
