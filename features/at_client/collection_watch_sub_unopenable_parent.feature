Feature: A watch with sub-collections carries on past a parent whose sub-collection cannot be opened

  watchWithSub and watchWithTree open a sub-collection for each parent they
  list. Where the sub-collection's namespace (subName, the parent's id and the
  collection's namespace) would be longer than 128 characters, the watch does
  not open it: the parent is still listed, with no children from that
  sub-collection, and the other parents are listed with theirs. Nothing is sent
  to the stream as an error. While the parent stays listed, the watch logs one
  warning for it, naming its owner, its id and each such sub-collection. Any
  other failure to open a sub-collection, such as a subName with a "." in it,
  is not caught by the watch. Reading an item sets no limit on the length of
  its id.

  Races: a parent that leaves the watched set and returns is checked again, and
  warned about again; two watches share nothing.
  Replay: none arises; nothing is sent.
  Denial of service: any Atsign that can share an item into the watched
  namespace can supply such a parent; a watch logs one warning for it, however
  often the watched set changes while it stays.
  Forgery: the id is another party's text in a log line, and so is the
  namespace of a sub-collection, which holds a parent's id; both are escaped and
  cannot start a new line.
  Impersonation: none arises; the parent is named by the owner its record
  has, and no other identity is taken on trust.

  Scenario: watchWithSub lists a parent whose sub-collection cannot be opened, with no children
    Given a collection holding parents A, B and C, in that order, where B's id makes its sub-collection's namespace longer than 128 characters
    And A and C each have one child in the sub-collection
    When the collection is watched with watchWithSub
    Then the snapshot lists A with its child, B with no children, and C with its child
    And nothing is sent to the stream as an error, and no error is left uncaught

  Scenario: watchWithTree lists a parent whose sub-collection cannot be opened, with no children
    Given a collection holding parents A, B and C, in that order, where B's id makes its sub-collection's namespace longer than 128 characters
    And A and C each have one child in the sub-collection
    When the collection is watched with watchWithTree and one sub-collection declared
    Then the snapshot lists A with its child, B with no children, and C with its child
    And nothing is sent to the stream as an error, and no error is left uncaught

  Scenario: A parent whose sub-collection cannot be opened is named in one warning
    Given the first scenario's collection, watched with watchWithSub
    When the set of parents changes twice more while B is still in it
    Then exactly one warning has been logged for B, naming B's owner and B's id with control characters escaped

  Scenario: A parent that leaves and returns is opened again
    Given the first scenario's collection, watched with watchWithSub, where B is this Atsign's own
    When B is deleted and then stored again under the same id
    Then B is listed with no children, and a second warning names it

  Scenario: watchWithTree lists a parent with the sub-collections that can be opened, and one warning names the others
    Given a parent whose id leaves room for the sub-collection "c" but not for "comments" or "likes", with one child in "c"
    When the collection is watched with watchWithTree and all three declared
    Then the parent is listed with its child under "c" and no children under the other two
    And exactly one warning is logged, naming "comments" and "likes"

  Scenario: A mistake in declaring a sub-collection is not reported as a parent that cannot be opened
    Given a collection holding one parent
    When it is watched with a sub-collection named "my.comments" or "__rr", or with a subFromJson and no subTypeTag
    Then one ArgumentError saying why is left uncaught
    And no warning is logged
