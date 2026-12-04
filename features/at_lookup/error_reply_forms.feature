Feature: A lookup reads an atServer's error reply as its code, in every form

  An atServer writes an error reply as error:<code>-<text>,
  error:<code>:<text>, or error:{"errorCode":"<code>","errorDescription":"<text>"}.
  A lookup takes the code and the text after it from each form, so whoever
  handles the exception sees the code the atServer sent.

  Races: none arise; one reply is read where it arrived.
  Replay: none arise; an error reply carries no secret and no freshness.
  DoS: the reply is already read and bounded; taking its code is one
       anchored match or one JSON decode.
  Forgery and impersonation: the reply comes from the client's own atServer
  over its TLS connection; taking the code it wrote grants nothing. A lookup
  sets isErrorReply only on the reply to the command it sent, so a caller can
  tell the atServer's answer to its command from a refusal met earlier on the
  connection, such as a proxy's.

  Scenario: A colon-form reply is read as its code
    Given an atServer that answers a verb with error:AT0027:The enrollment id: 9821c174-cd2a-4a96-b3a9-ea4eb8e13db9 is revoked
    When a lookup executes that verb
    Then it throws an AtLookUpException with code AT0027 and the text after the colon

  Scenario: A dash-form or JSON reply is read as its code
    Given an atServer that answers a verb with error:AT0015-key not found, or with the same code and text as JSON
    When a lookup executes that verb
    Then it throws an AtLookUpException with code AT0015 and text "key not found"

  Scenario: A reply with no code at its head is an unknown error
    Given an atServer that answers a verb with an error: reply that does not start with a code
    When a lookup executes that verb
    Then it throws an AtLookUpException with code AT0014 whose text holds the reply

  Scenario: A code is read only where a dash, a colon or the end of the reply follows it
    Given a reply error:AT00271-x, or error:AT0027 followed by a space, or error:AT0027 alone
    When errorResponseCode reads it
    Then the first two read as no code, and the last reads as AT0027

  Scenario: A reply's code and the exception a lookup throws for it agree
    Given an error: reply in any form an atServer writes, or one naming no code
    When errorResponseCode reads it and errorResponseException builds the exception for it
    Then both give the code the reply names, and a reply naming none reads as no code and is thrown as AT0014

  Scenario: An authenticator's refusal reaches a verb's caller as a failed authentication
    Given a lookup whose authenticator throws an UnAuthenticatedException of any subtype
    When a caller runs executeVerb with a command that needs authentication
    Then it fails with an AtLookUpException whose code is AT0401 and whose cause is the authenticator's exception

  Scenario: A JSON reply is read whole
    Given a reply error:{"errorCode":"AT0015","errorDescription":"x"} followed by other text, or cut short
    When errorResponseCode reads it
    Then it reads as no code, and a code that appears only in an errorDescription, or with no string errorCode, is never read

  Scenario: The atServer's error reply to a command is marked as an error reply
    Given an atServer that answers a verb with error:AT0009-not authorised, or with the same code and text in the colon or the JSON form
    When a lookup runs that verb with executeVerb, or sends it with executeCommand
    Then it throws an AtLookUpException with code AT0009, that text, no cause, and isErrorReply true

  Scenario: No reply, or a reply that names no code, is not marked as an error reply
    Given an atServer that does not answer a verb in time, or answers it with an error: reply that does not start with a code
    When a lookup runs that verb
    Then what it throws is not marked as an error reply: for a reply naming no code, an AtLookUpException with code AT0014; for no answer in time, an AtLookUpException with code AT0023 through executeVerb and an AtTimeoutException through executeCommand

  @forgery
  Scenario: A refusal met before the command's reply is not marked as the reply
    Given a lookup whose proxy answers the connection's from: preamble with error AT0009, or whose authenticator is refused, or whose connection is lost before the reply
    When a caller runs a verb with executeVerb, or sends a command with executeCommand
    Then what it throws is not an AtLookUpException with isErrorReply true
