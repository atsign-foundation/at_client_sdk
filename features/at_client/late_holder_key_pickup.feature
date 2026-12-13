Feature: A running program files a key a holder sends after it asked

  A program whose keyfile lacks the private half of a key its Atsign
  advertises asks the Atsign's other enrollments for it when it starts. A
  holder that starts later answers with an envelope stored on the atServer and
  a wake-up notification. On the wake-up the program reads the atServer and
  files the private, with no new message and no restart, and a notification
  parked while it waited for that key is delivered once the key is filed.

  A wake-up marks a read of the atServer as owed. When the read it triggers
  fails, the next periodic sweep reads the atServer, and the sweeps keep doing
  so until a read completes that started after the latest wake-up. Only a
  read that could not fetch something keeps the read owed: the listing, an
  envelope, or its signer's _apsk, whatever the reason. An envelope that is
  gone when fetched, that the read refuses or cannot open once fetched, or
  whose handler fails does not. With no wake-up received, a program that
  leaves clientRunsSync at its default sweeps only its local store, as before.

  The program still needs a new message that uses the key, or a restart, when
  the holder runs at_client below 4.4.0, when the holder's wake-up is refused
  or lost on its fallback path, when the ask is older than its 7 days, when
  the program's start-up ask failed or found no other enrollment to ask, when
  its keyfile cannot be written, and when the app has turned its monitor off.

  Races: a wake-up that arrives while a read is in flight keeps the read owed
  when its own read fails, because the owed mark clears only for a read that
  started after the latest wake-up.
  Replay, forgery and impersonation: none arise anew; every envelope a read
  finds is verified and consumed as before, and the owed mark decides only
  when the atServer is read.
  DoS: each wake-up already triggers one read of the atServer, and the
  periodic sweep adds at most one a minute until a read completes. A program
  whose reads can no longer succeed, such as one whose enrollment is revoked
  after a wake-up and before a read completes, makes one refused read and
  logs one warning a minute until it is restarted.

  Scenario: a program that runs no sync files the private a holder started after its ask answers, with no new message
    # packages/at_client/test/pairwise_secret_sharing_test.dart
    #   test 'a program that runs no sync files the private a holder started after its ask answers, with no new message'
    # tests/at_functional_test/test/late_holder_key_pickup_live_test.dart
    #   test 'a program that runs no sync files the private a holder started after its ask answers, with no new message'
    Given @alice's enrollment A, which runs no sync, whose keyfile lacks the private half of a generation @alice advertises, and which has started, asked the other enrollments and is listening, and no enrollment holding that private is running
    When enrollment B, whose keyfile holds that private, starts
    Then A's keyfile holds the private, and A was sent no notification other than B's wake-up in between

  Scenario: a notification parked before the holder started is delivered once after the private is filed
    # tests/at_functional_test/test/late_holder_key_pickup_live_test.dart
    #   test 'a notification parked before the holder started is delivered once after the private is filed'
    Given @alice's enrollment A as above, and a notification sealed to that generation that arrived before any holder started and is parked
    When enrollment B, whose keyfile holds that private, starts within the park's bounds
    Then the notification is delivered once to A's subscription, after the private is filed

  Scenario: a wake-up whose read fails is retried by the next periodic sweep
    # packages/at_client/test/pairwise_secret_sharing_test.dart
    #   test 'a wake-up whose read fails is retried by the next periodic sweep'
    Given a listening enrollment that runs no sync and leaves clientRunsSync at its default, and a stored answer whose wake-up arrives while the atServer cannot be read
    When the next periodic sweep runs and the atServer can be read
    Then that sweep reads the atServer, and the private is filed

  Scenario: with no wake-up received, the periodic sweep reads only the local store
    # packages/at_client/test/pairwise_secret_sharing_test.dart
    #   test 'with no wake-up received, the periodic sweep reads only the local store'
    Given a listening enrollment that leaves clientRunsSync at its default and has received no wake-up
    When its periodic sweep runs
    Then it reads its local store and not the atServer

  Scenario: a wake-up that arrives while a read is in flight keeps the next sweep remote when its own read fails
    # packages/at_client/test/pairwise_secret_sharing_test.dart
    #   test 'a wake-up that arrives while a read is in flight keeps the next sweep remote when its own read fails'
    Given a read of the atServer in flight, started by a wake-up, that has already listed the stored envelopes
    When a second answer is stored, its wake-up arrives, the read it triggers fails, and then the first read completes
    Then the next periodic sweep reads the atServer, and the second private is filed

  Scenario: an envelope a read refuses does not keep the atServer read owed
    # packages/at_client/test/pairwise_secret_sharing_test.dart
    #   test 'an envelope a read refuses does not keep the atServer read owed'
    Given a listening enrollment that runs no sync, and a stored envelope addressed to it that cannot be verified
    When its wake-up arrives and the read it triggers completes
    Then the next periodic sweep reads only the local store

  Scenario: a wake-up sent while the program's monitor was disconnected is delivered when it reconnects and the private is filed
    # packages/at_client/test/pairwise_secret_sharing_test.dart
    #   test 'a wake-up the atServer holds from while the program's monitor was down is in the replay NotificationReplay.connect asks for, and the read it starts files the private'
    Given @alice's enrollment A as above, under NotificationReplay.connect, whose monitor connection is down when enrollment B answers
    When A's monitor reconnects
    Then B's wake-up is delivered to A, and A's keyfile holds the private
