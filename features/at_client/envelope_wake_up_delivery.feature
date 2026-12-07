Feature: Key-sharing wake-ups are at_client's own and reach no application subscription

  A wake-up is the notification at_client sends after storing a key-sharing
  envelope: no value, from the client's Atsign to itself, its key holding the
  __ssenv marker. Every notification whose key holds the dotted marker is
  withheld from a subscription, whoever sent it, unless that subscription's
  own regex contains __ssenv, as at_client's envelope listener's does.

  Races: none new; delivery order and the envelope listener's sweep are
  unchanged.
  Replay: a wake-up redelivered, by alice's atServer or a monitor replay,
  starts one more scan of alice's own atServer, as now.
  DoS: an Atsign sending many keys of this shape costs alice's client one
  scan each, as now, and no application subscription sees them.
  Forgery: another Atsign can send a key of this shape; it reaches no
  application subscription, and only starts a scan of alice's own atServer,
  whose envelopes are signature-checked before use.
  Impersonation: none arises; the sending atServer sets the sender, and the
  rule reads only the key.

  Scenario: A subscription over a whole namespace receives no wake-up
    Given alice's client has an application subscription matching every key in sshnp
    When a wake-up for an envelope in sshnp arrives
    Then the application subscription receives nothing
    And alice's client looks for the envelope on the atServer

  Scenario: A wake-up whose key carries a further namespace is withheld too
    Given alice's client has an application subscription matching every key in sshrvd
    When a wake-up arrives whose key ends with the envelope's namespace and then sshrvd
    Then the application subscription receives nothing

  Scenario: A subscription with no regex receives no wake-up
    Given alice's client has an application subscription with no regex
    When a wake-up arrives
    Then the application subscription receives nothing

  Scenario: A notification with a key of that shape from another Atsign is withheld too
    Given alice's client has an application subscription matching every key in sshnp
    When bob notifies alice with a key holding the wake-up marker, in sshnp
    Then the application subscription receives nothing

  Scenario: Any other notification with no value still reaches the application
    Given alice's client has an application subscription matching every key in sshnp
    When a notification with no value and an ordinary key in sshnp arrives
    Then the application subscription receives it

  Scenario: A subscription whose regex names the wake-up marker receives wake-ups
    Given alice's client has an application subscription whose regex contains __ssenv
    When a wake-up arrives
    Then that subscription receives it
