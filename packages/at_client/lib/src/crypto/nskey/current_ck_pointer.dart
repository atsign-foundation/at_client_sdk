import 'dart:convert' show jsonDecode, jsonEncode;

import 'package:at_client/src/client/at_client_spec.dart' show AtClient;
import 'package:at_client/src/client/request_options.dart'
    show GetRequestOptions, PutRequestOptions;
import 'package:at_commons/at_commons.dart'
    show AtKey, AtKeyNotFoundException, KeyNotFoundException, StoppedException;
import 'package:at_client/src/crypto/nskey/nskey_records.dart';
import 'package:at_utils/at_logger.dart' show AtSignLogger;

final _logger = AtSignLogger('CurrentCkPointer');

/// Which content key a sender is currently writing under, for one destination.
///
/// Only ids, never key material, so this needs no protection at rest: the
/// `ckKid`, the destination's nskey generation it was cut for, and the
/// sender's own generation its sibling copy was sealed to (`ownNskeyKid`,
/// null when it has none). `ownRecorded` is false for a pointer with no
/// `ownNskeyKid` field, which names no generation either way.
typedef CurrentCk = ({
  String ckKid,
  String nskeyKid,
  String? ownNskeyKid,
  bool ownRecorded,
});

/// Remembers the current CK per `(owner, ckNs, sealNs)`, the level a key is
/// filed at and the level of the nskey it is sealed to, so a restart resumes
/// it instead of cutting another.
///
/// Each enrollment keeps its own, in its reserved namespace on the atServer,
/// so a sibling enrollment neither reads nor overwrites it and a rotation
/// replaces only the calling enrollment's key. A client with no enrollment id
/// has no such namespace and keeps no pointer.
///
/// The record holds `ckKid`, `nskeyKid` and `ownNskeyKid` as an unencrypted
/// JSON map. [retire] overwrites it with `{}`, which names no CK, so [read]
/// finds none there.
class CurrentCkPointer {
  const CurrentCkPointer();

  /// The record holding the pointer for `(owner, ckNs, sealNs)`, or null for
  /// a client with no enrollment id.
  AtKey? keyFor(AtClient atClient, String owner, String ckNs,
      {required String sealNs}) {
    final enrollmentId = atClient.enrollmentId;
    if (enrollmentId == null) return null;
    return currentCkPointerKey(
        sharedBy: atClient.getCurrentAtSign(),
        enrollmentId: enrollmentId,
        destination: owner,
        ckNs: ckNs,
        sealNs: sealNs);
  }

  /// The CK this enrollment last recorded for `(owner, ckNs, sealNs)`: from
  /// the atServer, falling back to local storage when that read fails.
  ///
  /// Null when nothing is recorded or the record cannot be read: forgetting the
  /// pointer costs an extra CK, never data.
  Future<CurrentCk?> read(AtClient atClient, String owner, String ckNs,
          {required String sealNs}) async =>
      (await readRecord(atClient, owner, ckNs, sealNs: sealNs)).ck;

  /// What [read] answers, whether the record is known not to exist, and why
  /// nothing could be read.
  ///
  /// `absent` is true when the atServer answered that it holds no such record
  /// and local storage gave no value for it. `failure` is what the atServer
  /// read threw when no value was read and the record is not known absent; a
  /// record that names no CK, such as a retired `{}`, has neither.
  Future<({CurrentCk? ck, bool absent, Object? failure})> readRecord(
      AtClient atClient, String owner, String ckNs,
      {required String sealNs}) async {
    final key = keyFor(atClient, owner, ckNs, sealNs: sealNs);
    if (key == null) return (ck: null, absent: false, failure: null);
    var absentRemotely = false;
    Object? remoteFailure;
    for (final remote in const [true, false]) {
      final String? value;
      try {
        value = (await atClient.get(key,
                getRequestOptions: GetRequestOptions()
                  ..useRemoteAtServer = remote))
            .value as String?;
      } on StoppedException {
        rethrow;
      } on Exception catch (e) {
        if (remote) {
          absentRemotely =
              e is AtKeyNotFoundException || e is KeyNotFoundException;
          if (!absentRemotely) remoteFailure = e;
        }
        _logger.finer('No current-CK pointer at $key for $owner:$ckNs '
            '(remote: $remote): $e');
        continue;
      }
      if (value == null) continue;
      return (ck: _decoded(value), absent: false, failure: null);
    }
    return (ck: null, absent: absentRemotely, failure: remoteFailure);
  }

  /// The pointer [value] holds, or null for one naming no CK, such as a
  /// retired `{}`, or one that does not parse.
  static CurrentCk? _decoded(String value) {
    final Object? decoded;
    try {
      decoded = jsonDecode(value);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final ckKid = decoded['ckKid'];
    final nskeyKid = decoded['nskeyKid'];
    final ownNskeyKid = decoded['ownNskeyKid'];
    if (ckKid is! String ||
        nskeyKid is! String ||
        (ownNskeyKid != null && ownNskeyKid is! String)) {
      return null;
    }
    return (
      ckKid: ckKid,
      nskeyKid: nskeyKid,
      ownNskeyKid: ownNskeyKid as String?,
      ownRecorded: decoded.containsKey('ownNskeyKid'),
    );
  }

  /// Records [ckKid] as the CK this enrollment is writing under for
  /// `(owner, ckNs, sealNs)`, on the atServer, with the destination's
  /// generation [nskeyKid] and the sender's own [ownNskeyKid].
  ///
  /// A failure is logged and swallowed; the CK has already been conveyed and
  /// promoted by the time this runs, so a restart just cuts a fresh one.
  Future<void> write(AtClient atClient, String owner, String ckNs, String ckKid,
      String nskeyKid,
      {required String sealNs, String? ownNskeyKid}) async {
    final key = keyFor(atClient, owner, ckNs, sealNs: sealNs);
    if (key == null) return;
    try {
      await atClient.put(
          key,
          jsonEncode({
            'ckKid': ckKid,
            'nskeyKid': nskeyKid,
            'ownNskeyKid': ownNskeyKid,
          }),
          putRequestOptions: PutRequestOptions()
            ..shouldEncrypt = false
            ..useRemoteAtServer = true);
    } on StoppedException {
      rethrow;
    } catch (e) {
      _logger.warning('Could not record the current CK for $owner:$ckNs '
          'sealed at $sealNs, so a restart will cut a fresh one: $e');
    }
  }

  /// Overwrites the pointer for `(owner, ckNs, sealNs)` on the atServer with
  /// one that names no CK, so [read] finds none there.
  ///
  /// Unlike [write], a failure throws.
  Future<void> retire(AtClient atClient, String owner, String ckNs,
      {required String sealNs}) async {
    final key = keyFor(atClient, owner, ckNs, sealNs: sealNs);
    if (key == null) return;
    await atClient.put(key, '{}',
        putRequestOptions: PutRequestOptions()
          ..shouldEncrypt = false
          ..useRemoteAtServer = true);
  }
}
