import 'dart:convert';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/src/preference/at_client_preference.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_client/src/converters/encoder/at_encoder.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart';
import 'package:at_utils/at_utils.dart';

class AtClientUtil {
  static List<String> getSecondaryInfo(String? url) {
    var result = <String>[];
    if (url != null && url.contains(':')) {
      var arr = url.split(':');
      result.add(arr[0]);
      result.add(arr[1]);
    }
    return result;
  }

  /// Signs [challenge], trimmed, with the base64 PKCS#8 RSA [privateKey],
  /// SHA-256 PKCS#1 v1.5, and returns the signature as base64.
  @Deprecated('Nothing in the SDK calls this. To sign a challenge, pass its '
      'trimmed UTF-8 bytes to at_chops\' '
      'RsaSignatureAlgo.legacyAnySize().signBytesSync with '
      'secretKey: base64Decode(privateKey), and base64-encode the result. '
      'Removed in 5.0.0.')
  static String signChallenge(String challenge, String privateKey) {
    // NOTE: RsaSigningAlgo signs a key of any size and throws the types this
    // method has always thrown; neither may change before a major release.
    // ignore: deprecated_member_use
    final signer = RsaSigningAlgo(
        RsaKeyPair.create('', privateKey), HashingAlgoType.sha256);
    return base64Encode(signer.sign(utf8.encode(challenge.trim())));
  }

  static bool isAnyNotNull(
      {dynamic a1,
      dynamic a2,
      dynamic a3,
      dynamic a4,
      dynamic a5,
      dynamic a6}) {
    return ((a1 != null) ||
            (a2 != null) ||
            (a3 != null) ||
            (a4 != null) ||
            (a5 != null)) ||
        (a6 != null);
  }

  static Metadata? prepareMetadata(
      Map<String, dynamic>? metadataMap, bool isPublic,
      {bool isCached = false}) {
    if (metadataMap == null) {
      return null;
    }
    var metadata = Metadata();
    metadata.expiresAt =
        (metadataMap['expiresAt'] != null && metadataMap['expiresAt'] != 'null')
            ? DateTime.parse(metadataMap['expiresAt'])
            : null;
    metadata.availableAt = (metadataMap['availableAt'] != null &&
            metadataMap['availableAt'] != 'null')
        ? DateTime.parse(metadataMap['availableAt'])
        : null;
    metadata.refreshAt = (metadataMap[AtConstants.refreshAt] != null &&
            metadataMap[AtConstants.refreshAt] != 'null')
        ? DateTime.parse(metadataMap[AtConstants.refreshAt])
        : null;
    metadata.createdAt = (metadataMap[AtConstants.createdAt] != null &&
            metadataMap[AtConstants.createdAt] != 'null')
        ? DateTime.parse(metadataMap[AtConstants.createdAt])
        : null;
    metadata.updatedAt = (metadataMap[AtConstants.updatedAt] != null &&
            metadataMap[AtConstants.updatedAt] != 'null')
        ? DateTime.parse(metadataMap[AtConstants.updatedAt])
        : null;
    metadata.ttr = metadataMap[AtConstants.ttr];
    metadata.ttl = metadataMap[AtConstants.ttl];
    metadata.ttb = metadataMap[AtConstants.ttb];
    metadata.ccd = metadataMap[AtConstants.ccd];
    metadata.isBinary = (metadataMap[AtConstants.isBinary] == null)
        ? false
        : metadataMap[AtConstants.isBinary];
    metadata.isEncrypted = (metadataMap[AtConstants.isEncrypted] == null)
        ? false
        : metadataMap[AtConstants.isEncrypted];
    metadata.dataSignature = metadataMap[AtConstants.publicDataSignature];
    metadata.sharedKeyEnc = metadataMap[AtConstants.sharedKeyEncrypted];
    metadata.pubKeyCS = metadataMap[AtConstants.sharedWithPublicKeyCheckSum];
    metadata.encoding = metadataMap[AtConstants.encoding];
    metadata.encKeyName = metadataMap[AtConstants.encryptingKeyName];
    metadata.encAlgo = metadataMap[AtConstants.encryptingAlgo];
    metadata.ivNonce = metadataMap[AtConstants.ivOrNonce];
    metadata.skeEncKeyName =
        metadataMap[AtConstants.sharedKeyEncryptedEncryptingKeyName];
    metadata.skeEncAlgo =
        metadataMap[AtConstants.sharedKeyEncryptedEncryptingAlgo];
    metadata.isPublic = isPublic;
    metadata.isCached = isCached;
    metadata.pubKeyHash = PublicKeyHash.fromJson(
        metadataMap[AtConstants.sharedWithPublicKeyHash]);
    metadata.appMetadata =
        Metadata.decodeAppMetadata(metadataMap[AtConstants.appMetadata]);
    metadata.immutable = metadataMap[AtConstants.immutable] ?? false;

    return metadata;
  }

  /// Accepts [AtKey] and returns [AtKey.key] with namespace appended
  /// Appends namespace if [atKey.metadata.namespaceAware] is set to true,
  /// else namespace is not appended
  static String getKeyWithNameSpace(
      AtKey atKey, AtClientPreference atClientPreference) {
    // Do not append namespace for encryption keys.
    if (!(atKey.metadata.namespaceAware)) {
      return atKey.key;
    }
    // NOTE: a namespace set on the key is appended as `AtKey.toString` appends
    // it, so a read addresses the record the write made.
    if (atKey.namespace.isNotNull && atKey.namespace!.isNotEmpty) {
      return '${atKey.key}.${atKey.namespace!}';
    }
    // Do not append the preference's namespace if the key already ends in it.
    // The check wants the dot: a key NAMED like the namespace has not got it
    // yet.
    final namespace = atClientPreference.namespace;
    if (namespace == null || atKey.key.endsWith('.$namespace')) {
      return atKey.key;
    }
    return '${atKey.key}.$namespace';
  }

  // TODO Remove this once AtUtils.fixAtSign accepts and returns String?
  static String? fixAtSign(String? atSign) {
    if (atSign == null) {
      return atSign;
    } else {
      return AtUtils.fixAtSign(atSign);
    }
  }
}

class Tuple<T1, T2> {
  late T1 one;
  late T2 two;
}

/// Extending the String class to check null and empty.
extension NullCheck on String? {
  bool _isNull() => this == null || this!.isEmpty;

  bool get isNull => _isNull();

  bool get isNotNull => !_isNull();
}

/// Parse [EncodingType] to String
extension ParseEncodingTypeToString on EncodingType {
  String toShortString() {
    return toString().split('.').last;
  }
}

CommitOp convertCommitOpSymbolToEnum(String commitOpSymbol) {
  switch (commitOpSymbol) {
    case '+':
      return CommitOp.UPDATE;
    case '#':
      return CommitOp.UPDATE_META;
    case '*':
      return CommitOp.UPDATE_ALL;
    case '-':
      return CommitOp.DELETE;
    default:
      return throw IllegalArgumentException(
          '$commitOpSymbol is not a valid CommitOperation symbol');
  }
}
