Feature: executeVerb refuses a builder it has no way to send

  executeVerb sends the commands of the verb builders it knows. Given a
  builder of any other type it sends nothing and says so, naming the type.
  The from, pkam, keys and monitor builders are such types.

  Races, replay, DoS, forgery and impersonation: none arise. No other party
  supplies the builder, and nothing is sent.

  Scenario: A builder executeVerb has no way to send
    Given an at_lookup connection to an atServer
    When executeVerb is called with a FromVerbBuilder, KeysVerbBuilder, MonitorVerbBuilder or PkamVerbBuilder
    Then it throws an AtLookUpException with code AT0022 whose message names the builder's type
    And nothing is sent to the atServer
