Feature: An app asks which of an enrollment's grants covers a key

  grantCovering, exported from package:at_client/at_client.dart, takes an
  enrollment's grants (each namespace and its access, r or rw) and a key, and
  answers with the grant that covers the key, the access it gives and the
  key's namespace, or with nothing. A key is given whole, with its atSign.
  The key is lower-cased before it is read, as every key this package sends
  is; a grant's name is compared as the atServer holds it, as spelt, so a
  grant spelt in another case covers nothing.
  It is the matching rule alone, not the whole of an atServer's decision.
  An atServer wants __manage granted by name, lets every enrollment read
  __atserver and any public: key and write its own per-enrollment namespace,
  and gives nothing to an enrollment that is revoked, expired or not
  approved. It decides an update, lookup or notify on the key as sent, so a
  program that sends an upper-case key without this package can be refused
  where this function says covered.
  The client's own local access check uses the same function, so it
  lower-cases the key too.

  Races: none arise; the answer comes from the two arguments alone.
  Replay: none arises; nothing is sent or accepted.
  DoS: none arises; a call walks the grants at most twice, and the caller
  supplies both arguments.
  Forgery and impersonation: none arise here; the answer tells a caller
  what the grants it handed in would cover, and the atServer decides every
  operation. Grants a caller did not get from its own atServer or its own
  keys are only that caller's claim.

  Scenario: A grant on the key's namespace covers the key
    Given grants {sshnp: rw}
    When an app asks which grant covers @bob:a.b.sshnp@alice
    Then the answer is the grant sshnp, the access rw and the namespace sshnp

  Scenario: A dotted grant covers a key whose name ends with it after a dot
    Given grants {pump.sshnp: rw}
    When an app asks which grant covers a.pump.sshnp@alice
    Then the answer is the grant pump.sshnp and the access rw

  Scenario: A dotted grant does not cover a key beside it or above it
    Given grants {pump.sshnp: rw}
    When an app asks which grant covers a.valve.sshnp@alice or a.sshnp@alice
    Then there is no answer

  Scenario: A grant equal to the key's whole name does not cover it
    Given grants {pump.sshnp: rw}
    When an app asks which grant covers pump.sshnp@alice
    Then there is no answer

  Scenario: A grant on the key's namespace wins over a dotted grant and over *, even when it gives less
    Given grants {*: rw, pump.sshnp: rw, sshnp: r}
    When an app asks which grant covers a.pump.sshnp@alice
    Then the answer is the grant sshnp and the access r

  Scenario: Of two dotted grants that both match, the first listed covers the key
    Given grants {b.c: rw, a.b.c: r}
    When an app asks which grant covers x.a.b.c@alice
    Then the answer is the grant b.c and the access rw

  Scenario: * covers a key no other grant covers
    Given grants {buzz: r, *: rw}
    When an app asks which grant covers a.sshnp@alice
    Then the answer is the grant * and the access rw

  Scenario: A key spelt in another case gets the answer its lower-case spelling gets
    Given grants {cmp.rotation: r}
    When an app asks which grant covers X.CMP.Rotation@ALICE
    Then the answer is the grant cmp.rotation and the access r

  Scenario: The client's local access check lower-cases the key as well
    Given an enrolled client granted {cmp.rotation: rw}
    When its local access check is asked whether it may put X.CMP.Rotation@alice
    Then it may

  Scenario: A grant spelt in another case covers nothing
    Given grants {Pump.SSHNP: rw}
    When an app asks which grant covers a.pump.sshnp@alice
    Then there is no answer

  Scenario: A key given without its atSign does not parse, and only * answers for it
    Given grants {sshnp: rw}
    When an app asks which grant covers a.sshnp
    Then there is no answer
    Given grants {sshnp: rw, *: r}
    When an app asks which grant covers a.sshnp
    Then the answer is the grant * and the access r, with no namespace

  Scenario: A key holding a space gets no answer
    Given grants {sshnp: rw}
    When an app asks which grant covers " a.sshnp@alice" or "a.sshnp @alice"
    Then there is no answer

  Scenario: No grants cover nothing
    Given grants {}
    When an app asks which grant covers a.sshnp@alice
    Then there is no answer

  Scenario: An app that imports only package:at_client/at_client.dart can ask
    Given a library that imports package:at_client/at_client.dart and nothing else from at_client
    When it calls grantCovering with grants {sshnp: rw} and a.sshnp@alice
    Then it compiles, and the answer is the grant sshnp and the access rw
