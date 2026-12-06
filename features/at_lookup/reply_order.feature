Feature: A connection whose replies are out of step with its commands is closed

  An atServer answers each command with one reply. A lookup reads that reply
  before it writes the next command, so a reply still unread when a command
  is about to go out is one no command was waiting for. Reading now would
  hand the new command the reply to another, so the lookup closes the
  connection, logs a warning, and fails the command without writing it.
  executeCommand throws ConnectionInvalidException; executeVerb throws
  AtLookUpException whose cause is that ConnectionInvalidException. The next
  command opens a new connection.

  Races: the check and the start of the write run with no await between
  them, so on Dart's single-threaded event loop no other command can be
  written in between; this does not depend on the request mutex. A reply
  that arrives before the close is still owed to a read already waiting.
  Replay: a reply already received when the next command is about to be
  written closes the connection, and nothing from the closed connection is
  reused on the new one. A stray line whose bytes arrive after that write
  cannot be told from the reply and is taken for it; the reply it displaced
  is then the unread one, so the command after it closes the connection.
  DoS: an atServer that sends extra replies costs the lookup one reconnect
  per command, not an unbounded queue of replies.
  Forgery and impersonation: only the atServer at the far end of the
  connection can send a stray line, and it already chooses every reply it
  sends, so closing the connection contains a faulty atServer rather than
  defending against another party.

  Scenario: Commands and replies in step are unaffected
    Given a lookup whose atServer answers each command with one reply
    When the caller runs two commands in turn
    Then each gets its own reply, over the one connection, which stays open

  Scenario: A command sent with an unread reply queued closes the connection
    Given a lookup whose atServer answered a command with two replies
    When the caller runs another command with executeCommand
    Then the command fails with ConnectionInvalidException, is never written, and the connection is closed with a warning

  Scenario: A verb sent with an unread reply queued fails with an AtLookUpException caused by the closed connection
    Given a lookup whose atServer answered a command with two replies
    When the caller runs a verb with executeVerb
    Then the verb fails with an AtLookUpException whose cause is ConnectionInvalidException, is never written, and the connection is closed

  Scenario: A reply that arrives after its command timed out is never taken for the next command's reply
    Given a lookup whose command timed out and whose connection was closed for it
    When the atServer's reply to that command arrives afterwards and the caller runs another command
    Then the late reply is dropped with the closed connection, and the next command is sent on a new connection and gets its own reply

  Scenario: The command after such a close is sent on a new connection
    Given a lookup that closed its connection for an unread reply
    When the caller runs another command
    Then the lookup opens a new connection and the command is the first thing written on it

  Scenario: A command sent with sendSync with an unread reply queued closes the connection
    Given a lookup whose atServer answered a command with two replies
    When the caller sends another command with sendSync
    Then the command fails with ConnectionInvalidException, is never written, and the connection is closed

  Scenario: A heartbeat probe due with an unread reply queued closes the connection
    Given a lookup that is listening for notifications and whose atServer has sent a reply no command was waiting for
    When the heartbeat interval elapses
    Then the connection is closed and the probe is never written to it

  Scenario: Starting notifications with an unread reply queued fails with ConnectionInvalidException
    Given a lookup whose atServer answered a command with two replies
    When the caller starts notifications
    Then starting fails with ConnectionInvalidException, nothing more is written, and the connection is closed

  Scenario: An authentication command sent with an unread reply queued fails and closes the connection
    Given a lookup whose authenticator sent a command and whose atServer answered it with two replies
    When the authenticator sends its next command
    Then that command fails with ConnectionInvalidException, is never written, and the connection is closed

  Scenario: A command sent when the connection opens with an unread reply queued fails and closes the connection
    Given a lookup whose connect step sent a command and whose atServer answered it with two replies
    When the connect step sends its next command
    Then that command fails with ConnectionInvalidException, is never written, and the connection is closed

  Scenario: A read on the closed connection is told this client closed it
    Given a lookup that closed its connection for an unread reply
    When the caller reads from that connection's listener
    Then the reply that arrived before the close is still returned, and the next read fails at once with a ConnectionInvalidException saying this client closed the connection
