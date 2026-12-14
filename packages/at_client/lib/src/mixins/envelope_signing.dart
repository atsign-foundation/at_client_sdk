import 'dart:async' show FutureOr;
import 'dart:convert' show jsonEncode;

import 'package:at_client/src/client/at_client_spec.dart' show AtClient;
import 'package:at_client/src/client/request_options.dart'
    show GetRequestOptions;
import 'package:at_client/src/mixins/apkam_signing.dart' show ApkamSigning;
import 'package:at_client/src/signing/envelope_signature.dart'
    show
        apskRecordName,
        apskUri,
        quotedClaim,
        requireApskEnrollmentId,
        requireIssuer,
        EnvelopeType,
        SignedEnvelope,
        signEnvelope,
        verifyEnvelope;
import 'package:at_client/src/signing/envelope_verification.dart'
    show PublishedApsk;
import 'package:at_commons/at_commons.dart'
    show
        AtKey,
        AtKeyNotFoundException,
        AtSigningVerificationException,
        AtValue,
        EnrollmentConstants,
        IllegalStateException,
        KeyNotFoundException;
import 'package:at_commons/atsign.dart' show AtsignString;
import 'package:meta/meta.dart' show experimental, internal, visibleForTesting;

/// The `_apsk` values each AtClient's verifiers have fetched, and when each
/// expires: one cache per client, shared by every signer built on it.
final Expando<Map<String, (String, DateTime)>> _apskCaches =
    Expando('apskCaches');

/// A signature refused because the signer's `_apsk` is no longer at `.a.__e`:
/// the atServer moved it to [location] — `r.__e` when the enrollment was
/// revoked or superseded, `d.__e` when it was deleted or expired.
///
/// The moved record says why the key is refused; nothing is verified with it.
class WithdrawnSigningKeyException extends AtSigningVerificationException {
  /// `r.__e` or `d.__e`.
  final String location;

  WithdrawnSigningKeyException(super.message, {required this.location});
}

/// Where [enrollmentId]'s `_apsk` went when it is not at `.a.__e`: `r.__e`
/// when the enrollment was revoked or superseded, `d.__e` when it was deleted
/// or expired, or null when neither location holds it.
Future<String?> withdrawnApskLocation(
    AtClient atClient, String atSign, String enrollmentId) async {
  for (final location in const [
    EnrollmentConstants.perEnrollmentRevoked,
    EnrollmentConstants.perEnrollmentDeleted,
  ]) {
    try {
      final value = await atClient.get(
        AtKey.fromString(
            'public:$apskRecordName.$enrollmentId.$location$atSign'),
        getRequestOptions: GetRequestOptions()..useRemoteAtServer = true,
      );
      if (value.value != null) return location;
    } on AtKeyNotFoundException {
      continue;
    } on KeyNotFoundException {
      continue;
    }
  }
  return null;
}

/// [EnvelopeSigning.verifyEnvelopeSignature] for a reader that must tell an
/// envelope it refuses from one it could not check.
///
/// Also throws [AtSigningVerificationException] when the signer's `_apsk` is
/// at none of `.a.__e`, `.r.__e` and `.d.__e`, or is not a String, so
/// anything else it throws is a failure to read the atServer.
@internal
Future<void> verifyEnvelopeSignatureOrRefuse(
  EnvelopeSigning verifier,
  SignedEnvelope envelope, {
  required String signerAtSign,
  required EnvelopeType expecting,
}) =>
    verifier._verifyEnvelopeSignature(envelope,
        signerAtSign: signerAtSign,
        signerEnrollmentId: null,
        expecting: expecting,
        refuseUnusableApsk: true);

/// Wraps payloads in signed JSON envelopes, and verifies envelopes created by
/// other clients of the same or another atSign.
///
/// Envelopes are signed with this client's APKAM (PKAM) keypair — the keypair
/// whose public half [ApkamSigning] publishes at
/// `public:_apsk.<enrollmentId>.a.__e@atsign` — and carry the signer's
/// [ApkamSigning.enrollmentId] so that verifiers can fetch that key.
mixin EnvelopeSigning on ApkamSigning {
  /// How long a public key fetched for verification is used before it is
  /// fetched again: `cacheExpiry` from the fetch, however often it is used.
  ///
  /// Null disables caching. The cache itself is the AtClient's, shared by
  /// every signer built on it.
  abstract final ({Duration cacheExpiry})? publicKeyCacheSettings;

  /// Create a json envelope around [payload] in a format that can be verified
  /// by [verifyEnvelopeSignature].
  ///
  /// [payload] must be a String or a json-encodable object.
  /// [toEncodable] is passed directly to [jsonEncode].
  /// Read the [jsonEncode] docs to learn how to use it.
  ///
  /// [type] says what the envelope is for, and applications leave it alone.
  /// Its default, [EnvelopeType.app], is a type no verifier inside this library
  /// accepts, so an application signing data someone else influenced cannot be
  /// walked into producing a chain link, a key package or an advertisement.
  Future<SignedEnvelope> wrapAndSign(
    Object? payload, {
    Object? Function(Object? nonEncodable)? toEncodable,
    EnvelopeType type = EnvelopeType.app,
  }) async {
    // NOTE: resolved before the try — that catch reports a payload that could
    // not be encoded, and a failed keyfile read is not one.
    final keys = await signingKeys;
    try {
      // One signature per signing key this enrollment holds, whose public
      // halves are what [ApkamSigning.publishPublicSigningKey] publishes, so a
      // verifier can check against the per-enrollment `_apsk`. All of them
      // rather than the strongest, because the verifier chooses: it takes the
      // strongest algorithm the envelope and the `_apsk` share.
      //
      // NOTE: plural signatures are not a bridge across a verifier gap — an
      // attacker strips the stronger and the verifier accepts the weaker,
      // because nothing lets it insist on the stronger.
      return signEnvelope(
        payload,
        keys: keys,
        type: type,
        atSign: atClient.getCurrentAtSign()!,
        enrollmentId: enrollmentId,
        toEncodable: toEncodable,
      );
    } on Object catch (e, st) {
      logger.severe(
        "Failed to encode payload for signing (you may need to pass "
        "toEncodable to wrapAndSign): $e, $st",
      );
      rethrow;
    }
  }

  /// Same as [wrapAndSign] but we also call jsonEncode for you :)
  FutureOr<String> wrapAndSignAndJsonEncode(
    Object? payload, {
    Object? Function(Object? nonEncodable)? toEncodable,
    EnvelopeType type = EnvelopeType.app,
  }) async {
    final envelope =
        await wrapAndSign(payload, toEncodable: toEncodable, type: type);
    // NOTE: no toEncodable — the signing already encoded the payload to
    // base64url, so what is left is strings.
    return jsonEncode(envelope.toJson());
  }

  /// Verify an envelope created by [wrapAndSign] or [wrapAndSignAndJsonEncode].
  ///
  /// The signature is verified against the APKAM public signing key which the
  /// signer's enrollment (the `enrollmentId` field of the envelope) has
  /// published at `public:_apsk.<enrollmentId>.a.__e<signerAtSign>`. Only the
  /// owning enrollment may write to that location, so a valid signature proves
  /// the envelope was created by a client of that (approved) enrollment.
  ///
  /// Throws an [Exception] on failed validation. A cached key that fails is
  /// dropped and fetched once more first, since the enrollment may have
  /// rotated away from it.
  ///
  /// [signerEnrollmentId] overrides the envelope's own `enrollmentId` claim as
  /// the address to fetch `_apsk` from. Supply it whenever something outside
  /// the envelope already establishes whose it is, which is also the only way
  /// to verify an envelope that carries no claim of its own — a key package
  /// signed before its enrollment had an id, say.
  ///
  /// [expecting] is what the caller is verifying; an envelope signed for
  /// anything else is refused before its signature is checked. It defaults to
  /// [EnvelopeType.app] to pair with [wrapAndSign]'s default.
  ///
  /// Refuses an envelope whose `iss` names an Atsign other than
  /// [signerAtSign], before fetching any `_apsk`. Accepts one that names no
  /// Atsign, as at_client 4.0.0 signed them, until the release that re-signs
  /// what an enrollment publishes.
  Future<void> verifyEnvelopeSignature(
    SignedEnvelope envelope, {
    required String signerAtSign,
    String? signerEnrollmentId,
    EnvelopeType expecting = EnvelopeType.app,
  }) =>
      _verifyEnvelopeSignature(envelope,
          signerAtSign: signerAtSign,
          signerEnrollmentId: signerEnrollmentId,
          expecting: expecting,
          refuseUnusableApsk: false);

  /// [verifyEnvelopeSignature]; [refuseUnusableApsk] as
  /// [verifyEnvelopeSignatureOrRefuse] describes.
  Future<void> _verifyEnvelopeSignature(
    SignedEnvelope envelope, {
    required String signerAtSign,
    required String? signerEnrollmentId,
    required EnvelopeType expecting,
    required bool refuseUnusableApsk,
  }) async {
    final atSign = signerAtSign.toAtsign();
    requireIssuer(envelope, atSign);
    final String? id = signerEnrollmentId ?? envelope.signerEnrollmentId;
    if (id == null) {
      throw AtSigningVerificationException(
          'Cannot verify an envelope that names no enrollment and was given '
          'none: there is no _apsk to check the signature against');
    }

    final cached = lookupPubKey(atSign, id);
    if (cached != null) {
      try {
        await verifyEnvelope(envelope,
            signerPublicKey: cached,
            signerAtSign: atSign,
            expecting: expecting);
        return;
      } on AtSigningVerificationException {
        pubKeyCache.remove(_cacheKey(atSign, id));
      }
    }

    // NOTE: the public path keeps calling getApkamPublicKey, which a subclass
    // may override.
    final pk = refuseUnusableApsk
        ? await _fetchApsk(atSign, id,
            readCache: true, refuseUnusableApsk: true)
        : await getApkamPublicKey(atSign, id);
    try {
      await verifyEnvelope(envelope,
          signerPublicKey: pk, signerAtSign: atSign, expecting: expecting);
    } on AtSigningVerificationException catch (e) {
      // NOTE: pk is whatever the signer published, so it is quoted — escaped
      // and cut short — as every other claim in a refusal is.
      throw AtSigningVerificationException(
          'Signature verification failed using public key for '
          '$atSign enrollment $id : ${quotedClaim(pk)} —${e.message}');
    }
  }

  /// Fetch the APKAM public signing key which [enrollmentId] of [atSign] has
  /// published in its per-enrollment namespace. See
  /// [ApkamSigning.publicSigningKeyUri].
  Future<String> getApkamPublicKey(String atSign, String enrollmentId) =>
      _fetchApsk(atSign, enrollmentId, readCache: true);

  /// [getApkamPublicKey], reading the cache only when [readCache] is true; a
  /// value it fetches is cached either way. [refuseUnusableApsk] as
  /// [verifyEnvelopeSignatureOrRefuse] describes.
  Future<String> _fetchApsk(String atSign, String enrollmentId,
      {required bool readCache, bool refuseUnusableApsk = false}) async {
    atSign = atSign.toAtsign();
    requireApskEnrollmentId(enrollmentId);

    if (readCache) {
      final cached = lookupPubKey(atSign, enrollmentId);
      if (cached != null) return cached;
    }

    var s = apskUri(atSign, enrollmentId);
    final AtValue av;
    try {
      av = await atClient.get(
        AtKey.fromString(s),
        getRequestOptions: GetRequestOptions()..useRemoteAtServer = true,
      );
    } on AtKeyNotFoundException {
      await _refuseIfWithdrawn(atSign, enrollmentId);
      if (refuseUnusableApsk) throw _unpublished(atSign, enrollmentId);
      rethrow;
    } on KeyNotFoundException {
      await _refuseIfWithdrawn(atSign, enrollmentId);
      rethrow;
    }
    if (av.value is! String) {
      if (refuseUnusableApsk) {
        throw AtSigningVerificationException('The _apsk of $atSign enrollment '
            '$enrollmentId is not a string, so nothing it signed verifies');
      }
      throw IllegalStateException('Value of $s is not a String');
    }

    cachePubKey(atSign, enrollmentId, av.value);

    return av.value;
  }

  /// Fetches the `_apsk` [enrollmentId] of [atSign] published, with whose it
  /// is; throws [WithdrawnSigningKeyException] when the atServer has moved it.
  ///
  /// Asks the atServer every time unless [cached] is true. A cached read
  /// returns a value fetched within [publicKeyCacheSettings]' `cacheExpiry` as
  /// it was, so it can miss a key rotated, or an enrollment revoked, since.
  @experimental
  Future<PublishedApsk> fetchPublishedApsk(String atSign, String enrollmentId,
          {bool cached = false}) async =>
      PublishedApsk(
          atSign: atSign,
          enrollmentId: enrollmentId,
          value: await _fetchApsk(atSign, enrollmentId, readCache: cached));

  AtSigningVerificationException _unpublished(
          String atSign, String enrollmentId) =>
      AtSigningVerificationException('$atSign enrollment $enrollmentId has '
          'no _apsk at .a.__e, .r.__e or .d.__e, so nothing it signed '
          'verifies');

  /// Throws [WithdrawnSigningKeyException] when the atServer moved
  /// [enrollmentId]'s `_apsk` out of `.a.__e`, saying why.
  Future<void> _refuseIfWithdrawn(String atSign, String enrollmentId) async {
    final location =
        await withdrawnApskLocation(atClient, atSign, enrollmentId);
    if (location == null) return;
    final why = location == EnrollmentConstants.perEnrollmentRevoked
        ? 'revoked or superseded'
        : 'deleted or expired';
    throw WithdrawnSigningKeyException(
        'The signing key of $atSign enrollment $enrollmentId was $why: the '
        'atServer moved its _apsk to .$location, so nothing it signed '
        'verifies',
        location: location);
  }

  // In memory caching of public keys (to reduce latency)

  /// Cached public keys and when each expires. An entry is dropped when a
  /// lookup finds it expired, and on each insert, so nothing here holds a timer.
  @visibleForTesting
  Map<String, (String, DateTime)> get pubKeyCache =>
      _apskCaches[atClient] ??= {};

  String _cacheKey(String atSign, String enrollmentId) =>
      '$atSign#$enrollmentId';

  DateTime get _expiry =>
      DateTime.now().add(publicKeyCacheSettings!.cacheExpiry);

  @visibleForTesting
  void cachePubKey(String atSign, String enrollmentId, String pubKey) {
    if (publicKeyCacheSettings == null) return;
    final now = DateTime.now();
    pubKeyCache.removeWhere((_, value) => !value.$2.isAfter(now));
    pubKeyCache[_cacheKey(atSign, enrollmentId)] = (pubKey, _expiry);
  }

  @visibleForTesting
  String? lookupPubKey(String atSign, String enrollmentId) {
    if (publicKeyCacheSettings == null) return null;

    final key = _cacheKey(atSign, enrollmentId);
    final cacheValue = pubKeyCache[key];
    if (cacheValue == null) return null;
    if (!DateTime.now().isBefore(cacheValue.$2)) {
      pubKeyCache.remove(key);
      return null;
    }
    return cacheValue.$1;
  }
}
