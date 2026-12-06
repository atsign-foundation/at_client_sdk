Feature: A write to the client's own atSign can require the namespace key it is sealed to

  A put or notify to the writer's own atSign can name one namespace with
  sealToNamespace, as a share can. The value is then sealed to this atSign's
  key at exactly that namespace, or not at all: the write never walks to a
  broader key, never mints one, and needs this client to hold the key's
  private, as every own write does, and a key whose private it does not
  hold is refused before any rotation could replace it. When nothing is
  advertised there, the
  write falls back to legacy where the posture and allowLegacyCryptoFallback
  allow, and is refused otherwise. When a key is advertised there whose
  private this client does not hold, the write is refused, with no fallback.
  A NoPorts client with a wide grant, for instance, writes to a daemon on
  its own atSign requiring <device>.sshnp, so a daemon that publishes no key
  there gets legacy rather than a value sealed to the sshnp key it cannot
  read. A key at the required namespace says that some enrollment of this
  atSign published it and that this client holds its private; it does not
  say which enrollment will read the value.

  A required namespace with no key there yet waits for this client's
  start-up only when start-up seeds exactly that namespace: then the write
  waits, at most 30 seconds,
  for the seeding step to finish, and looks again at exactly that namespace.
  Otherwise it waits only until start-up has said which namespaces it seeds.
  A broader namespace start-up seeds is never waited for, since seeding it
  publishes nothing at the required namespace.

  Readers are unchanged: the value carries the same stamps as an unpinned
  own write whose search starts at that namespace, which at_client 4.2.0
  reads.

  Races: a write made before the required namespace's key is first
  published gets legacy or a refusal, decided once; the next write looks
  again, since an own write does not remember a miss. A client enrolled
  after the key was minted is refused until the private is conveyed to it,
  as an unpinned own write is.
  Replay: nothing new crosses the wire; the value is bound to its owner and
  name as before.
  DoS: one lookup at exactly the required namespace per write, served from
  the key ring's cache once found. Whoever can withhold or replace the
  advertisement there, the atServer or an enrollment that may write that
  namespace, can already refuse the write outright.
  Forgery and impersonation: the value is sealed only to the public half of
  a private this client holds, so a substituted advertisement gives a
  refusal, never a seal to the substitute. Every enrollment of the atSign
  writes as the atSign, and a required namespace does not authenticate which
  enrollment published the key or which will read the value; it never lets
  a client seal its own data to a key whose private it does not hold.
  Downgrade: with allowLegacyCryptoFallback, whoever can withhold the
  advertisement at the required namespace turns the write into legacy, the
  cost that flag already accepts for a share; without it the write is
  refused.

  In these scenarios a.x.todos is read from its string form: its namespace
  field is todos, and the rest of the name is its key.

  Background:
    Given alice's client at pqActive, granted todos rw, and alice advertising a key at todos

  Scenario: A required namespace whose key the writer holds is sealed there
    Given alice advertising a key at x.todos whose private her client holds
    When alice's client puts a.x.todos to her own atSign, requiring the namespace x.todos
    Then the value is sealed to the key at x.todos, its content key is filed at x.todos, and a client holding the x.todos private reads it

  Scenario: A required namespace never climbs to a broader key
    Given alice advertising no key at x.todos
    When alice's client puts a.x.todos to her own atSign, requiring the namespace x.todos, with legacy fallback allowed
    Then the value is written with legacy encryption, not sealed to the key at todos

  Scenario: A required namespace with no key is refused without legacy fallback
    Given alice advertising no key at x.todos
    When alice's client puts a.x.todos to her own atSign, requiring the namespace x.todos, without legacy fallback
    Then the put throws NamespaceKeyUnavailableException naming alice and x.todos, and writes nothing

  Scenario: A required namespace whose private the writer does not hold is refused
    Given alice advertising a key at x.todos whose private her client does not hold
    When alice's client puts a.x.todos to her own atSign, requiring the namespace x.todos
    Then the put throws NskeyPrivateNotHeldException and writes nothing

  Scenario: A required namespace mints nothing
    Given alice advertising no key at x.todos, and her client allowed to write there
    When alice's client puts a.x.todos to her own atSign, requiring the namespace x.todos
    Then no key is published at x.todos

  Scenario: A required namespace the key's name does not end with is refused
    When alice's client puts a.todos to her own atSign, requiring the namespace x.todos
    Then the put throws ArgumentError

  Scenario: A notify to the writer's own atSign requiring a namespace is sealed as a put is
    Given alice advertising a key at x.todos whose private her client holds
    When alice's client notifies a.x.todos to her own atSign, requiring the namespace x.todos
    Then the value is sealed to the key at x.todos

  Scenario: A notify to the writer's own atSign requiring a namespace with no key falls back as a put does
    Given alice advertising no key at x.todos
    When alice's client notifies a.x.todos to her own atSign, requiring the namespace x.todos, with legacy fallback allowed
    Then the value is written with legacy encryption, not sealed to the key at todos

  Scenario: A write to the writer's own atSign that requires no namespace is unchanged
    Given alice advertising keys at todos and x.todos, and her client holding the todos private only
    When alice's client puts a.x.todos to her own atSign
    Then the value is sealed to the key at todos

  Scenario: A required namespace that start-up seeds is waited for
    Given alice's client's start-up seeding x.todos and not yet finished
    When alice's client puts a.x.todos to her own atSign, requiring the namespace x.todos
    Then the put completes once start-up has published the x.todos key, sealed to that key

  Scenario: A required namespace that start-up fails to seed ends the wait with its reason
    Given a put to alice's own atSign requiring x.todos, waiting for start-up to seed x.todos
    When start-up's seeding of x.todos fails
    Then the put throws NamespaceKeyUnavailableException naming x.todos and carrying start-up's reason

  Scenario: The wait for a required namespace is bounded
    Given a put to alice's own atSign requiring x.todos, waiting for start-up to seed x.todos
    When 30 seconds pass without start-up publishing the x.todos key
    Then the put throws NamespaceKeyUnavailableException naming x.todos and saying start-up has not yet published its key

  Scenario: A required namespace that start-up does not seed waits only for start-up to say what it seeds
    Given alice's client's start-up seeding todos only, and alice advertising no key at x.todos
    When alice's client puts a.x.todos to her own atSign, requiring the namespace x.todos, with legacy fallback allowed
    Then the put waits only until start-up has said it seeds todos, and the value is written with legacy encryption
