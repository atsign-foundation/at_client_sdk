Feature: A listing with sharedWith holds the keys shared with that Atsign and no other's

  AtClient.getKeys and getAtKeys with sharedWith list the keys whose
  recipient is exactly that Atsign, on the device and from the atServer.
  Non-empty text that is not an Atsign lists nothing, with one warning. With
  sharedBy naming another Atsign, every key in the answer is shared with this
  client, so sharedWith lists them all when it is this client's Atsign and
  none otherwise. A sharedBy that is empty or not an Atsign is sent to the
  atServer as given, and sharedWith is then not applied.

  Races: nothing is awaited between the call and an answer given without a
  scan.
  Replay, forgery and impersonation: none arise; the caller names its own
  client's listing.
  DoS: a sharedBy that is not an Atsign costs at most one scan.

  Scenario: Given sharedBy is empty or text that is not an Atsign, when keys are listed with sharedWith @bob, then the scan is sent with that sharedBy as given and the atServer's refusal reaches the caller
    Given sharedBy is empty or text that is not an Atsign
    When keys are listed with sharedWith @bob
    Then the scan is sent with that sharedBy as given and the atServer's refusal reaches the caller

  Scenario: Given sharedBy and sharedWith are both text that is not an Atsign, when keys are listed, then the scan is sent and no sharedWith warning is logged
    Given sharedBy and sharedWith are both text that is not an Atsign
    When keys are listed
    Then the scan is sent and no sharedWith warning is logged

  Scenario: Given @alice has shared records with @bob and with @bobby, when she lists the keys shared with @bob from the device, then only @bob's are listed
    Given @alice has shared records with @bob and with @bobby
    When she lists the keys shared with @bob from the device
    Then only @bob's are listed

  Scenario: Given the atServer answers a scan with a self key, a public key, a cached key, a key shared with @bob and one shared with @bobby, when she lists the keys shared with @bob from the atServer, then only @bob's is listed
    Given the atServer answers a scan with a self key, a public key, a cached key, a key shared with @bob and one shared with @bobby
    When she lists the keys shared with @bob from the atServer
    Then only @bob's is listed

  Scenario: Given the atServer answers a scan with a key shared with @Bob and one shared with @bobby, when she lists the keys shared with @bob from the atServer, then only the @Bob key is listed
    Given the atServer answers a scan with a key shared with @Bob and one shared with @bobby
    When she lists the keys shared with @bob from the atServer
    Then only the @Bob key is listed

  Scenario: Given the atServer of @alice answers @bob's scan with names that carry no recipient, when @bob lists the keys shared by @alice with @bob, then they are all listed
    Given the atServer of @alice answers @bob's scan with names that carry no recipient
    When @bob lists the keys shared by @alice with @bob
    Then they are all listed

  Scenario: Given @alice has shared records with @bob, when @bob lists the keys shared by @alice with @carol, then none is listed and no scan is sent
    Given @alice has shared records with @bob
    When @bob lists the keys shared by @alice with @carol
    Then none is listed and no scan is sent

  Scenario: Given @alice has shared records with @bob and with @bobby, when she lists keys with sharedBy her own Atsign and sharedWith @bob, then only @bob's are listed
    Given @alice has shared records with @bob and with @bobby
    When she lists keys with sharedBy her own Atsign and sharedWith @bob
    Then only @bob's are listed

  Scenario: Given text that is not an Atsign as sharedWith, when keys are listed from the atServer, with sharedBy naming another Atsign, from the device or by a scan of local storage without sharedBy, then nothing is listed, nothing is thrown, one warning is logged and no scan is sent to an atServer
    Given text that is not an Atsign as sharedWith
    When keys are listed from the atServer, with sharedBy naming another Atsign, from the device or by a scan of local storage without sharedBy
    Then nothing is listed, nothing is thrown, one warning is logged and no scan is sent to an atServer

  Scenario: When the shared-with text is empty, then every key is listed as with none given
    When the shared-with text is empty
    Then every key is listed as with none given

  Scenario: Given @alice has shared records with @bob and with @bobby, when a scan for the keys shared with @bob is run on local storage, then only @bob's are listed
    Given @alice has shared records with @bob and with @bobby
    When a scan for the keys shared with @bob is run on local storage
    Then only @bob's are listed
