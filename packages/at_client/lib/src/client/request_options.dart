import 'package:meta/meta.dart' show internal;

/// Parameters that application code can optionally provide when calling
/// `AtClient.get`, `AtClient.getMeta`, `AtClient.put`, `AtClient.putText`,
/// `AtClient.putBinary`, `AtClient.putMeta` and `AtClient.delete`
abstract class RequestOptions {
  bool? _useRemoteAtServer;
}

/// Parameters that application code can optionally provide when calling
/// `AtClient.get` or `AtClient.getMeta`
class GetRequestOptions extends RequestOptions {
  /// Whether a `get` or `getMeta` lookup of data owned by another atSign
  /// should bypass this atSign's cache of it
  ///
  /// A `get` or `getMeta` of another atSign's nskey advertisement or `_apsk`
  /// record bypasses it whatever this says.
  bool bypassCache = false;

  /// Whether to send this `get` or `getMeta` request directly to the remote
  /// atServer.
  ///
  /// Left unset, it follows `AtClientPreference.remoteLocalPref`; once set, it
  /// is enforced, except that a `local:` key is always read from local storage
  /// and an uncached key owned by another atSign is always looked up on the
  /// atServer. It reads false while unset, so copying it into another options
  /// object sets the copy explicitly.
  ///
  /// Set to false on a `get` that local storage answers, it also means the
  /// value's content key and this atSign's namespace key are not fetched from
  /// an atServer. A value under legacy encryption is outside this: its shared
  /// key is looked up as it is for any other read. A value that has to be
  /// looked up on the atServer has its keys fetched as though this were unset.
  ///
  /// A record this client wrote to local storage stays off the atServer until
  /// sync pushes it, so a remote read can fail to find what a local read would
  /// return.
  bool get useRemoteAtServer => _useRemoteAtServer ?? false;

  set useRemoteAtServer(bool value) => _useRemoteAtServer = value;
}

/// Parameters that application code can optionally provide when calling
/// `AtClient.put`, `AtClient.putText`, `AtClient.putBinary` or
/// `AtClient.putMeta`
class PutRequestOptions extends RequestOptions {
  /// Whether to send this update request directly to the remote atServer.
  ///
  /// Left unset, it follows `AtClientPreference.remoteLocalPref`; once set, it
  /// is enforced, except that a `local:` key never leaves the device. It reads
  /// false while unset, so copying it into another options object sets the
  /// copy explicitly.
  ///
  /// A put routed to local storage reaches the atServer only when sync next
  /// pushes it, so a reader that is not this client's own store — another
  /// client of this atSign, or a peer looking the key up — can miss a record
  /// this call has already reported written.
  ///
  /// An encrypted put sent to the atServer that reuses a content key whose
  /// record a local-first put left for sync writes that record there first,
  /// and when it cannot, throws an `AtClientException` without sending the
  /// value. It throws an `AtEncryptionException`, also without sending, when
  /// a rotation deleting that content key retired it, or this client no longer
  /// holds it.
  ///
  /// A post-quantum put sent to the atServer is sealed under the content key
  /// chosen when the put began, even if a rotation makes another current
  /// meanwhile. A rotation deleting that key waits for a write of the key's
  /// record to the atServer already under way.
  bool get useRemoteAtServer => _useRemoteAtServer ?? false;

  set useRemoteAtServer(bool value) => _useRemoteAtServer = value;

  /// Except public keys, shared keys and self keys are encrypted by default.
  /// If client prefers not to encrypt a shared key or self key, set this flag
  /// to false.
  ///
  /// With this false the value is stored as given, and a value encrypted
  /// outside the SDK is not supported: the put drops the encryption fields on
  /// the key's metadata, such as `isEncrypted` and `ivNonce`, so the value is
  /// stored flagged unencrypted. A get returns it as stored, unless it has
  /// legacy ciphertext's shape (base64 of a positive multiple of 16 bytes)
  /// and decrypts under this client's legacy keys.
  bool shouldEncrypt = true;

  /// Whether the value was encrypted before this put, under the metadata its
  /// key carries; read by every put the SDK does not encrypt itself — one
  /// with [shouldEncrypt] false, or of a public or `local:` key.
  ///
  /// The put then sends the key's metadata as it is, apart from its times,
  /// which every put states. Without it, such a put
  /// clears `isEncrypted` and `encoding`, and one with [shouldEncrypt] false
  /// that is not public has its metadata rebuilt as well, so what a read or an
  /// earlier put left on a reused key cannot mark a plain value encrypted.
  @internal
  bool alreadyEncrypted = false;

  /// Overrides the configured crypto provider for this put request.
  ///
  /// Leave null to use [AtClientPreference.crypto]'s default provider, or,
  /// with [sealToNamespace] set, the namespace-key provider.
  String? cryptoProviderId;

  /// The namespace of the namespace key a put is sealed to: the key of the
  /// atSign it is shared with, or of this client's own atSign for a put to
  /// it, at exactly this namespace, with no other tried. The key's name must
  /// end with it after a dot. Where none is advertised there, the put is
  /// refused, or falls back to legacy as
  /// [AtClientPreference.allowLegacyCryptoFallback] allows. A put to this
  /// client's own atSign is sealed there whether or not this client holds
  /// that key's private; it says nothing about which of the atSign's
  /// enrollments will read the value.
  /// With no [cryptoProviderId], the put uses the namespace-key provider,
  /// `symmetricAesGcmCryptoProviderId`, and is refused where this client's
  /// config does not register it, as at `PqPosture.legacy`.
  ///
  /// Null seals to the most specific namespace key the recipient advertises
  /// for the key's name, or for a put to this client's own atSign the key
  /// its walk finds. A put that is not encrypted is refused with it set.
  String? sealToNamespace;

  /// Whether the atServer should carry out this operation **without recording
  /// a commit** — an atServer honouring it also purges any commit entry the
  /// key already has, and answers `-1` in place of a commit id.
  ///
  /// ⚠️ An operation that is not routed to the atServer — by
  /// [useRemoteAtServer] set true, or left unset under a `remoteOnly`
  /// preference — is refused with an `IllegalArgumentException`, because a
  /// local write sends no command and sync would later push it with no flag.
  /// An atServer that does not honour the flag ignores it silently, so treat
  /// it as an optimisation that may not happen, never as a guarantee that a
  /// record stayed out of the commit log.
  bool noCommit = false;
}

/// Parameters that application code can optionally provide when calling
/// `AtClient.delete`
class DeleteRequestOptions extends RequestOptions {
  /// Whether to send this delete request directly to the remote atServer.
  ///
  /// Left unset, it follows `AtClientPreference.remoteLocalPref`; once set, it
  /// is enforced, except that a `local:` key never leaves the device. It reads
  /// false while unset, so copying it into another options object sets the
  /// copy explicitly.
  ///
  /// A delete routed to local storage reaches the atServer only when sync next
  /// pushes it, so another client or a peer can still read the record after
  /// this call returns.
  bool get useRemoteAtServer => _useRemoteAtServer ?? false;

  set useRemoteAtServer(bool value) => _useRemoteAtServer = value;

  /// Whether the atServer should carry out this operation **without recording
  /// a commit** — an atServer honouring it also purges any commit entry the
  /// key already has, and answers `-1` in place of a commit id.
  ///
  /// ⚠️ An operation that is not routed to the atServer — by
  /// [useRemoteAtServer] set true, or left unset under a `remoteOnly`
  /// preference — is refused with an `IllegalArgumentException`, because a
  /// local write sends no command and sync would later push it with no flag.
  /// An atServer that does not honour the flag ignores it silently, so treat
  /// it as an optimisation that may not happen, never as a guarantee that a
  /// record stayed out of the commit log.
  bool noCommit = false;
}

/// The `useRemoteAtServer` [options] carry: null where it was never set or
/// there are no options.
///
/// A subclass or another implementation of an options class may compute the
/// value, so for one of those this is its getter's value.
@internal
bool? useRemoteAtServerIfSet(RequestOptions? options) {
  final type = options?.runtimeType;
  if (type == GetRequestOptions ||
      type == PutRequestOptions ||
      type == DeleteRequestOptions) {
    return options!._useRemoteAtServer;
  }
  return switch (options) {
    GetRequestOptions o => o.useRemoteAtServer,
    PutRequestOptions o => o.useRemoteAtServer,
    DeleteRequestOptions o => o.useRemoteAtServer,
    _ => null,
  };
}
