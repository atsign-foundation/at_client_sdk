/// The nskey subsystem's wire vocabulary — reserved record names and
/// provider ids — in one place.
///
/// Every name here is **frozen wire vocabulary**: records on live atServers
/// already carry these spellings — several as immutable or write-once records
/// — so a changed byte strands data rather than renaming it. Each emitted
/// form is pinned as a raw string in `test/wire_literal_pins_test.dart`; an
/// intended change (there should be none) edits the pin in the same commit,
/// and that edit is the review.
///
/// | record             | shape                                                                 |
/// |--------------------|-----------------------------------------------------------------------|
/// | advertisement      | `public:__nskey.<ns>@<owner>`                                         |
/// | nskey mint lock    | `_nskeylock.<ns>@<owner>`                                             |
/// | CK conveyance      | `<ckKid>.__ck.<ckNs>@<owner>` for an own value, and                   |
/// |                    | `@<recipient>:<ckKid>.__ck.<ckNs>@<sender>` for a share               |
/// | CK sibling copy    | `<ckKid>.__ck.<ckNs>@<sender>`, naming its recipient                  |
/// | current-CK pointer | `__ckcur.<destination>.<ckNs>.<enrollmentId>.a.__e@<atSign>`          |
/// |                    | for a key sealed at `<ckNs>`, and                                     |
/// |                    | `__ckcur.<destination>.<ckNs>.seal-<n>.<enrollmentId>.a.__e@<atSign>` |
/// |                    | for one sealed at the last `<n>` labels of `<ckNs>`                   |
/// | signing root       | `public:pq_signing_root@<atSign>`                                     |
/// | root mint lock     | `_rootlock@<atSign>`                                                  |
///
/// At-rest ids freeze the same way — existing keyfiles hold them and scans
/// match on them: the `nskey.<ns>.<kid>` AtKeys id and the `__nskey.<kid>`
/// substrate secret name (both below), plus the root's `root:<algo>:<n>` slot
/// family, whose grammar lives in `AtKeys.keyIdPrefix`/`AtKeys.isRoleKeyId`
/// with `PqSigningRoot.keyIdRole` naming the role.
///
/// Deliberately absent: each payload's version constant stays beside its
/// codec (`nskeyAdvertisementVersion`, `PqSigningRoot.currentVersion`, the
/// signed-envelope version). The formats version independently, and one
/// shared constant would move them in lockstep.
library;

import 'package:at_client/src/signing/envelope_signature.dart' show quotedClaim;
import 'package:at_client/src/util/at_key_grammar.dart'
    show isAtKeyAtSign, isAtKeyNamespace, isIdShaped;
import 'package:at_commons/at_commons.dart'
    show AtDecryptionException, AtKey, EnrollmentConstants, Metadata;

/// The record name an nskey advertisement is published under, in the
/// namespace the key serves: `public:__nskey.<ns>@<owner>`.
const String nskeyAdvertisementRecordName = '__nskey';

/// The at-key an nskey's public half is published under.
///
/// The **double** underscore is what makes eager publication both safe and
/// workable. Safe: an unauthenticated scan ignores `showhidden`, and a
/// `public:__` key is revealed only *by* `showhidden`, so an outsider cannot
/// enumerate which namespaces — which apps — an atSign uses, while `plookup`
/// still serves the key to anyone who knows the namespace. Workable: a *single*
/// underscore key is hidden from every scan but is written with **commit id -1**,
/// so it sits outside the commit log and sync can never push it.
AtKey nskeyAdvertisementKey(String owner, String namespace) => AtKey()
  ..key = nskeyAdvertisementRecordName
  ..namespace = namespace
  ..sharedBy = owner
  ..metadata = (Metadata()..isPublic = true);

/// The record name of the mint/rotate interlock: `_nskeylock.<ns>@<owner>`.
const String nskeyMintLockRecordName = '_nskeylock';

/// The at-key of the mint/rotate interlock for `(owner, namespace)`.
///
/// The metadata is contract, not tuning: the atServer's refusal of a second
/// **immutable** create is the interlock itself, and the [ttl] is what
/// releases it — nothing deletes this record — so it doubles as the cooldown
/// before another election may be held. Long enough that an ordinary mint
/// never races its own expiry. The design lives on `MintLock`.
AtKey nskeyMintLockKey(String owner, String namespace,
        {Duration ttl = mintLockTtl}) =>
    AtKey()
      ..key = nskeyMintLockRecordName
      ..namespace = namespace
      ..sharedBy = owner
      ..metadata = (Metadata()
        ..immutable = true
        ..ttl = ttl.inMilliseconds);

/// How long a mint lock is held.
///
/// **The only thing that releases a lock**, since the winner deliberately does
/// not delete it — so it is both a cooldown on holding another election and
/// what stops a holder that dies mid-mint blocking its own atSign forever.
///
/// It is also the winner's own budget: a holder carries the matching
/// `ServerMutexLease` and refuses to publish once this has elapsed, so an
/// overrunning mint abandons rather than writing over the enrollment that won
/// the next election.
///
/// ⚠️ It is also how long this enrollment is refused a mint whenever its own
/// lock is still held and no valid advertisement is published, since its own
/// lock refuses it as another client's would: a client that died between
/// taking the lock and publishing, on its next start, and a process that
/// finds its advertisement missing or failing verification within the ttl of
/// its own mint or rotation. A mint that conveys before publishing holds the
/// lock for longer, this plus a budget for each enrollment listed, never past
/// the atServer's 15-minute limit, and the refusal lasts as long.
/// [signingRootMintLockTtl] is sized against that cost instead.
const Duration mintLockTtl = Duration(minutes: 2);

/// How long the **signing root's** mint lock is held.
///
/// Much shorter than [mintLockTtl], and sized against a different risk. A
/// client that takes this lock and exits before publishing is refused for the
/// whole ttl, and a client whose lifetime is shorter than the ttl never mints
/// a root at all. Two of an atSign's clients racing to mint the root, which
/// is what the cooldown guards, is not a situation normal operation produces;
/// a short-lived client relaunching is.
///
/// **The floor is how long a mint may legitimately take**, because the winner
/// carries the matching `ServerMutexLease` and abandons rather than publishing
/// once it is spent — keygen, filing and the publish call, with room for several
/// round trips on a slow link and a far slower CPU. An overrun costs a retry
/// at the next start, not damage.
const Duration signingRootMintLockTtl = Duration(seconds: 15);

/// The leading segment of the current-CK pointer record:
/// `__ckcur.<destination>.<ckNs>.<enrollmentId>.a.__e@<atSign>` for a key
/// sealed at its filing level, and
/// `__ckcur.<destination>.<ckNs>.seal-<n>.<enrollmentId>.a.__e@<atSign>` for
/// one sealed above it.
const String currentCkPointerRecordName = '__ckcur';

/// The at-key remembering which CK [enrollmentId] of [sharedBy] is currently
/// writing under for [destination] in [ckNs], the level that CK is filed at,
/// sealed to the destination's nskey at [sealNs], which is [ckNs] or a level
/// [ckNs] ends with.
///
/// A key sealed at [ckNs] has the name every pointer at_client 4.0 to 4.2
/// wrote has, `__ckcur.<destination>.<ckNs>`; from 4.1.0-rc.2 that includes
/// a share's key sealed above its filing level. One sealed above it adds
/// a last label `seal-<n>`, `<n>` counting the labels of [sealNs]. A
/// namespace's last label holds only word characters, so no name of the
/// first shape ends in a label with a hyphen, and a destination holds no dot,
/// so each name belongs to one destination, filing level and seal level.
///
/// It lives in the enrollment's own reserved namespace, which the atServer
/// lets that enrollment alone read and write, and moves aside when the
/// enrollment is revoked. The destination's `@` is stripped — the emitted
/// segment is `bob`, not `@bob` — and the double underscore hides the record
/// from an ordinary scan.
AtKey currentCkPointerKey(
        {required String? sharedBy,
        required String enrollmentId,
        required String destination,
        required String ckNs,
        required String sealNs}) =>
    AtKey()
      ..key = '$currentCkPointerRecordName.${destination.replaceAll('@', '')}'
          '.$ckNs'
          '${sealNs == ckNs ? '' : '.seal-${sealNs.split('.').length}'}'
      ..namespace = '$enrollmentId.${EnrollmentConstants.perEnrollmentApproved}'
      ..sharedBy = sharedBy
      ..metadata = Metadata();

/// The leading segment of a client's record that it verified its own
/// namespace-key advertisement:
/// `local:__nskeyverified.<namespace>.<enrollmentId>.a.__e@<atSign>`.
const String verifiedAdvertisementRecordName = '__nskeyverified';

/// The local at-key holding [enrollmentId]'s record that it verified
/// [sharedBy]'s advertisement for [namespace]. Local, so it never syncs.
AtKey verifiedAdvertisementKey(
        {required String sharedBy,
        required String enrollmentId,
        required String namespace}) =>
    AtKey()
      ..key = '$verifiedAdvertisementRecordName.$namespace'
      ..namespace = '$enrollmentId.${EnrollmentConstants.perEnrollmentApproved}'
      ..sharedBy = sharedBy
      ..isLocal = true
      ..metadata = Metadata();

/// The record name of the atSign's signing root:
/// `public:pq_signing_root@<atSign>`, no namespace.
const String pqSigningRootRecordName = 'pq_signing_root';

/// The at-key the signing root is published under.
///
/// **Mutable**, like the nskey advertisement beside it: the root is an
/// ordinary signing key, so retiring one entry and advertising its successor
/// is a rewrite of this record, which an immutable record makes
/// unimplementable. Stopping two of the owner's privileged enrollments each
/// minting a root is [pqSigningRootMintLockKey]'s job instead.
AtKey pqSigningRootKey(String atSign) => AtKey()
  ..key = pqSigningRootRecordName
  ..sharedBy = atSign
  ..metadata = (Metadata()..isPublic = true);

/// The record name of the signing root's mint interlock: `_rootlock@<atSign>`.
const String pqSigningRootMintLockRecordName = '_rootlock';

/// The at-key of the signing root's mint interlock.
///
/// A self key with **no namespace**, matching the record it guards: the root
/// is atSign-level, which is exactly what distinguishes it from an nskey. The
/// single underscore hides it from every scan, and as a server mutex it is
/// taken with no commit, which is right for a record whose only reader is the
/// atServer's own refusal — it is taken remotely, expires remotely, and must
/// never ride sync.
///
/// The metadata is contract, not tuning, for the same reason
/// [nskeyMintLockKey]'s is: the refusal of a second **immutable** create is
/// the interlock, and [ttl] is what releases it.
AtKey pqSigningRootMintLockKey(String atSign,
        {Duration ttl = signingRootMintLockTtl}) =>
    AtKey()
      ..key = pqSigningRootMintLockRecordName
      ..sharedBy = atSign
      ..metadata = (Metadata()
        ..immutable = true
        ..ttl = ttl.inMilliseconds);

/// The record-name segment of a CK conveyance, between the `ckKid` and the
/// namespace the content key lives in.
const String ckConveyanceRecordName = '__ck';

/// The `.__ck.` boundary a conveyance key string is parsed on. Derived from
/// [ckConveyanceRecordName] so the builder and the parser cannot disagree by
/// a byte.
const String ckConveyanceMarker = '.$ckConveyanceRecordName.';

/// The at-key the CK for [value] was conveyed under.
///
/// A conveyance is named for the value's level, not for the form the value
/// is addressed in: `<ckKid>.__ck.<ckNs>@<owner>` for an own value, which
/// never names a recipient, even when the value names its owner as one, and
/// `@<recipient>:<ckKid>.__ck.<ckNs>@<sender>` for a share. Naming a share's
/// recipient is what keeps the inbound case addressable, since there sender
/// and recipient are different atSigns.
/// A share's conveyance carries `ttr -1` and `ccd: true`, so its recipient's
/// atServer caches it from the notification and drops the copy when the
/// original goes.
///
/// [ckNs] is the level the CK is filed at, **not** the value's own namespace:
/// the level the nskey resolved to, or, for a writer that may not write
/// there, the namespace beneath it of a grant the writer holds. One
/// conveyance therefore serves every namespace beneath it — which is what
/// makes an AtCollection sub-collection viable, since its namespace carries a
/// per-item id and would otherwise need a conveyance record per item.
AtKey ckConveyanceKey(AtKey value, String ckKid, String ckNs) => AtKey()
  ..key = '$ckKid.$ckConveyanceRecordName'
  ..namespace = ckNs
  ..sharedBy = value.sharedBy
  ..sharedWith = _isShare(value) ? value.sharedWith : null
  ..metadata = _isShare(value)
      ? (Metadata()
        ..ttr = -1
        ..ccd = true)
      : Metadata();

/// The name at_client 4.0 to 4.2 filed the CK of an own [value] under when the
/// value named its owner as recipient, `@<owner>:<ckKid>.__ck.<ckNs>@<owner>`,
/// or null for a share or a value that names no owner.
///
/// It exists only to read and delete records those releases wrote.
AtKey? ownerAddressedCkConveyanceKey(AtKey value, String ckKid, String ckNs) =>
    !_isShare(value) && value.sharedBy != null
        ? (ckConveyanceKey(value, ckKid, ckNs)..sharedWith = value.sharedBy)
        : null;

/// The at-key of a shared CK's **sibling copy**: `<ckKid>.__ck.<ckNs>@<sender>`,
/// the sender's own record of a key it conveyed to a recipient.
///
/// Addressed like a self conveyance in the recipient's CK scope, so a reader
/// finds it from the shared value alone; the record's `appMetadata` names the
/// recipient, and the level of the sender's key that sealed it.
AtKey ckSiblingCopyKey(
        {required String sender,
        required String ckKid,
        required String ckNs}) =>
    AtKey()
      ..key = '$ckKid.$ckConveyanceRecordName'
      ..namespace = ckNs
      ..sharedBy = sender
      ..metadata = Metadata();

bool _isShare(AtKey value) {
  final sharedWith = value.sharedWith;
  return sharedWith != null &&
      sharedWith.isNotEmpty &&
      sharedWith != value.sharedBy;
}

/// Splits a conveyance key string into the CK it carries, the namespace that
/// CK lives in, and the nskey owner whose cache scope it belongs to — or
/// null if it is not a conveyance record.
///
/// Parsed by hand rather than through `AtKey.fromString`, which cuts a key
/// at its **last** dot: `abc.__ck.app_1.my_apps@alice` comes back with
/// namespace `my_apps`, and evicting under that would miss the entry and
/// leave the CK live. The `.__ck.` marker is the real boundary and a
/// multi-segment namespace survives it.
///
/// `nskeyOwner` is the recipient prefix when the key carries one, else the
/// record owner — the same `sharedWith ?? sharedBy` rule every writer of the
/// CK cache uses, so an observed deletion lands on the entry the write
/// created: a self conveyance `…@alice` and an inbound one `@alice:…@bob`
/// both scope to alice, and an outbound share `@bob:…@alice` scopes to bob.
({String nskeyOwner, String ckKid, String ckNs})? parseCkConveyanceKey(
    String key) {
  var body = key.trim();
  if (body.startsWith('cached:')) body = body.substring('cached:'.length);
  String? recipient;
  final colon = body.indexOf(':');
  if (colon >= 0) {
    recipient = body.substring(0, colon);
    body = body.substring(colon + 1);
  }
  final at = body.lastIndexOf('@');
  if (at <= 0) return null;
  final owner = body.substring(at);
  body = body.substring(0, at);

  final marker = body.indexOf(ckConveyanceMarker);
  if (marker <= 0) return null;
  final ckKid = body.substring(0, marker);
  final ckNs = body.substring(marker + ckConveyanceMarker.length);
  if (ckKid.isEmpty || ckNs.isEmpty) return null;
  return (nskeyOwner: recipient ?? owner, ckKid: ckKid, ckNs: ckNs);
}

/// The reserved substrate `Secret`-name prefix an nskey private travels
/// under: `__nskey.<nskeyKid>`, in the namespace the key belongs to.
const String nskeySecretNamePrefix = '__nskey.';

/// The prefix of every filed nskey private's `AtKeys` id.
const String nskeyKeyfileIdPrefix = 'nskey.';

/// The `AtKeys` id a filed nskey private is stored under:
/// `nskey.<namespace>.<nskeyKid>`. The namespace is part of it deliberately —
/// kids are truncated hashes and are not unique across namespaces. The kid
/// never contains a dot, so the **last** dot is the parse boundary even for a
/// multi-segment namespace.
String nskeyKeyfileIdFor(String namespace, String nskeyKid) =>
    '$nskeyKeyfileIdPrefix$namespace.$nskeyKid';

/// [value], the namespace a record names as its [field], when an atKey can
/// carry it; throws [AtDecryptionException] otherwise.
String requireRecordNamespace(String value, String field) =>
    _requireRecordField(isAtKeyNamespace, value, field, 'a namespace');

/// [value], the key id a record names as its [field], when it has a key id's
/// shape; throws [AtDecryptionException] otherwise.
String requireRecordKid(String value, String field) =>
    _requireRecordField(isIdShaped, value, field, 'a key id');

/// [value], the atSign a record names as its [field], when it is one; throws
/// [AtDecryptionException] otherwise.
String requireRecordAtSign(String value, String field) =>
    _requireRecordField(isAtKeyAtSign, value, field, 'an atSign');

String _requireRecordField(
    bool Function(String) shaped, String value, String field, String what) {
  if (shaped(value)) return value;
  throw AtDecryptionException('a record names ${quotedClaim(value)} as its '
      '$field, which is not $what an atKey can carry');
}

// ---------------------------------------------------------------------------
// Provider ids — the `appMetadata.providerId` every record is stamped with,
// and what routes a read back to the scheme that wrote it. As frozen as the
// record names above: a stored record cites its id forever.
// ---------------------------------------------------------------------------

/// Wire id of the CK-conveyance provider that seals to an X-Wing nskey.
///
/// Names the **role** (`at/nskey`) and the KEM, and no more: the KEM selects
/// the provider instance a record routes back to and is what a writer
/// negotiates on, while the AEAD comes from the `pqSeal` envelope's version
/// byte, which every reader consults anyway. Anything else a reader can
/// discover from the value — `ckKid`, `nskeyKid` — stays out too.
const String nskeyCryptoProviderId = 'at/nskey/XWING';

/// Wire id of the CK-conveyance provider for the **no-hybrid** KEM.
///
/// A second id rather than a field on [nskeyCryptoProviderId]: a record routes
/// back to its provider by this string on every read, so a conveyance sealed
/// under either KEM keeps opening for as long as its id resolves — no flag
/// day, and no reader that has to guess.
const String mlKemNskeyCryptoProviderId = 'at/nskey/MLKEM1024';

/// The role prefix every CK-conveyance scheme shares, whatever its algorithms.
const String nskeyProviderFamily = 'at/nskey';

/// Wire id of the application-data provider.
///
/// This names the *algorithm* deliberately — it is the layer that needs
/// crypto-agility. A future `at/symmetric/AES/SIV` coexists with it, and values
/// written under this id keep their tag forever.
const String symmetricAesGcmCryptoProviderId = 'at/symmetric/AES/GCM';

/// Every provider id this SDK ships for the post-quantum data path.
///
/// The set a posture with `configuresPqProviders` false is declining, so a
/// fourth scheme belongs here in the same commit as its id: a config naming an
/// id this set does not hold would pass that refusal and hand a client meant
/// to stand in for a pre-post-quantum build exactly the provider it is meant
/// not to have.
///
/// [legacyCryptoProviderId] is deliberately absent — it is the built-in
/// fallback every client resolves, whatever its posture.
const Set<String> pqCryptoProviderIds = {
  nskeyCryptoProviderId,
  mlKemNskeyCryptoProviderId,
  symmetricAesGcmCryptoProviderId,
};
