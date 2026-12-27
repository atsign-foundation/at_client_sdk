Feature: A filtered subscription delivers one namespace and ends with the client

  NotificationService.subscribeFiltered delivers the notifications for a key
  named exactly the namespace it is given, or with one segment before it. The
  namespace is matched literally. With a set of accepted senders, a
  notification from any other sender is not delivered: it is logged at warning
  with its key. The stream ends when the client stops, or when
  stopAllSubscriptions is called.

  Races: nothing is added to the stream once it is closed.
  Replay: the service's own check for a notification it has already delivered
  sits below this stream.
  DoS: notifications for a paused listener are held until it resumes, as for
  any single-subscription stream.
  Forgery and impersonation: the sender filter compares the sender the
  client's own atServer reports.

  Scenario: Given a listened filtered subscription, when the client stops, then the stream ends
    Given a listened filtered subscription
    When the client stops
    Then the stream ends

  Scenario: Given a listened filtered subscription, when stopAllSubscriptions is called, then the stream ends
    Given a listened filtered subscription
    When stopAllSubscriptions is called
    Then the stream ends

  Scenario: Given a filtered subscription that accepts only @bob, when @bob and @carol each send a matching notification, then only @bob's is delivered and a warning names the one ignored
    Given a filtered subscription that accepts only @bob
    When @bob and @carol each send a matching notification
    Then only @bob's is delivered
    And a warning names the one ignored

  Scenario: Given a filtered subscription obtained before the client stopped, when it is first listened to after the stop, then the listener gets a StoppedException and the stream ends
    Given a filtered subscription obtained before the client stopped
    When it is first listened to after the stop
    Then the listener gets a StoppedException
    And the stream ends

  Scenario: Given a listened filtered subscription, when its listener cancels, then the service's own subscription behind it is cancelled
    Given a listened filtered subscription
    When its listener cancels
    Then the service's own subscription behind it is cancelled

  Scenario: Given a filtered subscription for foo.my_app, when notifications arrive for a key in foo.my_app, for one with one segment before it and for one with two, then the first two are delivered and the third is not
    Given a filtered subscription for foo.my_app
    When notifications arrive for a key in foo.my_app, for one with one segment before it and for one with two
    Then the first two are delivered
    And the third is not

  Scenario: Given a filtered subscription for foo.my_app, when notifications arrive for a key in fooxmy_app and for one in foo.my_app2, then neither is delivered
    Given a filtered subscription for foo.my_app
    When notifications arrive for a key in fooxmy_app and for one in foo.my_app2
    Then neither is delivered
