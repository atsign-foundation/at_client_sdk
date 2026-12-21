import 'package:at_auth/src/auth/apkam_signer.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:at_auth/src/auth_constants.dart' as auth_constants;
import 'package:at_auth/src/exception/at_auth_exceptions.dart';
import 'package:at_auth/src/keys/at_keys.dart';
import 'package:at_auth/src/keys/io/at_keys_io.dart';
import 'package:at_auth/src/keys/io/default_keyfile_path.dart';
import 'package:at_auth/src/keys/io/file_lock.dart';
import 'package:at_auth/src/keys/io/owner_only_mode_stub.dart'
    if (dart.library.ffi) 'package:at_auth/src/keys/io/owner_only_mode_ffi.dart';
import 'package:at_auth/src/keys/serialization/base64_field.dart';
import 'package:at_chops/at_chops.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_utils/at_logger.dart';

final _logger = AtSignLogger('FileAtKeysIo');
final _random = Random.secure();

/// File-backed `.atKeys` storage.
class FileAtKeysIo extends WrittenAtKeysIo {
  String Function(String)? filePath;
  String? passPhrase;
  final ApkamHardware? _apkamHardware;

  @override
  ApkamHardware? get apkamHardware => _apkamHardware;

  /// Keys kept in the keyfile [filePath] names for each atSign, by default
  /// the one under the home directory; where there is no home directory,
  /// every read and write of the default throws [AtException] saying so.
  FileAtKeysIo({this.filePath, this.passPhrase, ApkamHardware? apkamHardware})
      : _apkamHardware = apkamHardware {
    filePath ??=
        (atsign) => defaultAtKeysFilePathUnder(getHomeDirectory(), atsign);
  }

  @override
  Future<AtKeys> read(String atsign) async {
    final file = File(filePath!(atsign));
    _refuseAbsent(file);
    final json = await _readAtRestDocument(file);
    final plaintextJson = await _selfDecryptLegacyFields(json);
    return AtKeys.fromJson(plaintextJson);
  }

  void _refuseAbsent(File file) {
    if (!file.existsSync()) {
      // Typed, so a caller can tell "no keyfile yet" from "a keyfile this
      // process cannot read". Both used to arrive as a bare AtException and
      // the only way to separate them was the message text.
      throw AtKeysSourceAbsentException(
          'provided keys file does not exist. Please check whether the file path ${file.path} is valid');
    }
  }

  /// The keyfile's path, or, when [filePath] cannot resolve it, such as the
  /// default path on a platform with no home directory, a description that
  /// says so.
  @override
  String describeSource(String atsign) {
    try {
      return filePath!(atsign);
    } catch (_) {
      // NOTE: a fallback name only; this must not throw.
      return 'the atKeys file at an unresolved path';
    }
  }

  /// Throws [FileSystemException] naming the keyfile's path when anything,
  /// such as a directory, is already at that path, or when a new file cannot
  /// be created beside it.
  ///
  /// It creates the keyfile's directory when missing, which the write needs
  /// and which stays, and deletes the file it creates to find out before it
  /// returns, leaving no file behind.
  @override
  Future<void> checkWritable(String atsign) async {
    final path = filePath!(atsign);
    final existing = await FileSystemEntity.type(path);
    if (existing != FileSystemEntityType.notFound) {
      throw FileSystemException(
          'Cannot write the atKeys file: a $existing is already at its path',
          path);
    }
    final probe = File(
        '$path.writable.$pid.${_random.nextInt(1 << 32).toRadixString(16)}');
    var created = false;
    try {
      await probe.parent.create(recursive: true);
      await probe.create();
      created = true;
    } on FileSystemException catch (e) {
      throw _notWritable(path, e);
    } finally {
      if (created) await _deleteProbe(probe, path);
    }
  }

  Future<void> _deleteProbe(File probe, String path) async {
    try {
      await probe.delete();
    } on FileSystemException catch (e) {
      throw _notWritable(path, e);
    }
  }

  FileSystemException _notWritable(String path, FileSystemException cause) =>
      FileSystemException('Cannot write the atKeys file: ${cause.message}',
          path, cause.osError);

  @override
  Future write(String atsign, AtKeys atKeys) async {
    final file = File(filePath!(atsign));
    await AtKeysFileLock(file.path).synchronized(() async {
      if (file.existsSync()) {
        throw AtKeysFileOverwriteException(
            'Tried writing ${file.path}, but failed since it already exists');
      }

      await _writeAtRestDocument(file, await _encodeAtRest(atKeys, atsign));
    });
  }

  @override
  Future<void> flush(Atsign atsign, AtKeys atKeys) async {
    final file = File(filePath!(atsign));
    // The whole read-validate-write under one inter-process lock. The rename
    // inside is already atomic and `validateMapUpdate` already DETECTS a
    // candidate that drops material — but two processes that both read before
    // either writes both pass validation, and the second rename silently
    // discards the first's addition. Several CLI apps sharing one keyfile is
    // the ordinary deployment, not an edge.
    await AtKeysFileLock(file.path)
        .synchronized(() => _writeValidated(file, atsign, atKeys));
  }

  /// Read, mutate and write inside **one** hold of the lock.
  ///
  /// [flush] alone cannot close the window this closes: a caller that reads
  /// outside the lock and flushes inside it has already taken its snapshot by
  /// the time the lock is acquired, so a sibling that flushed in between is
  /// missing from its candidate and assurance refuses the write. Holding the
  /// lock across the read is what makes the mutation see the state it is
  /// about to replace. The lock is a lock file, so this serialises coroutines
  /// within one process as well as separate processes — which is the case
  /// that bites, since a client fires the namespace-key seeding and the
  /// conveyed-key filing as sibling unawaited tasks.
  @override
  Future<void> update(
      Atsign atsign, FutureOr<bool> Function(AtKeys keys) mutate) async {
    final file = File(filePath!(atsign));
    await AtKeysFileLock(file.path).synchronized(() async {
      _refuseAbsent(file);
      final asRead = await _readForWrite(file);
      final json = await _decodeAtRestDocument(utf8.decode(asRead.bytes), file);
      final keys = AtKeys.fromJson(await _selfDecryptLegacyFields(json));
      if (await mutate(keys) == false) return;
      await _writeValidated(file, atsign, keys, requireExisting: true);
    });
  }

  /// The flush body, without the lock — so [update] can hold the lock across
  /// its own read as well. `AtKeysFileLock` is not reentrant: calling [flush]
  /// from inside [update] would wait on a lock this call already holds.
  /// [requireExisting] refuses instead of creating when the keyfile is gone.
  /// [update] passes it and [flush] does not: `flush` means "persist these
  /// keys", and creating the file is its first job, while `update` is a
  /// read-modify-write of material that must already be there — its own
  /// [read] throws when the file is absent at the start, so completing by
  /// writing a file that is absent at the end contradicts the call it began.
  ///
  /// What that silently undid: the keyfile is the credential, and deleting it
  /// is how a device is decommissioned. An update in flight when the owner
  /// deletes it would put it back, and nothing said so.
  ///
  /// The keyfile is read again here, even inside [update], so the candidate
  /// is validated against, and `.bak` keeps, what is on disk now, less any
  /// pending enrollment the write removes: a keyfile replaced while the
  /// mutation ran is refused or kept, never overwritten unseen. The copies
  /// and the keyfile written take the owner that read reports.
  Future<void> _writeValidated(File file, Atsign atsign, AtKeys atKeys,
      {bool requireExisting = false}) async {
    final document = await _encodeAtRest(atKeys, atsign);

    if (!file.existsSync()) {
      if (requireExisting) {
        throw AtKeysSourceAbsentException(
            'Tried updating ${file.path}, but it was deleted while the update '
            'was in flight; nothing was written');
      }
      await _writeAtRestDocument(file, document);
      return;
    }

    final previous = await _readForWrite(file);
    final existing =
        await _decodeAtRestDocument(utf8.decode(previous.bytes), file);
    assurance.validateMapUpdate(
      existing: existing,
      candidate: document,
      atsign: atsign,
    );
    await _preserveLegacyShape(file, existing, document, previous);
    // Keep the previous state recoverable as .bak. A copy, not a rename, so
    // the live keyfile exists at every instant of the flush.
    await _replaceOwnerOnly(File('${file.path}.bak'),
        await _backupOf(previous, existing, atKeys, atsign),
        owner: previous.owner);
    await _writeAtRestDocument(file, document, owner: previous.owner);
  }

  /// What `.bak` keeps of [previous]: its bytes, less every pending
  /// enrollment [atKeys] no longer holds.
  Future<List<int>> _backupOf(KeyfileRead previous,
      Map<String, dynamic> existing, AtKeys atKeys, String atsign) async {
    final kept = AtKeys.fromJson(await _selfDecryptLegacyFields(existing));
    final removed = kept.pendingEnrollmentIds
        .where((id) => !atKeys.enrollmentIds.contains(id))
        .toList();
    if (removed.isEmpty) return previous.bytes;
    for (final id in removed) {
      kept
        ..discardEnrollment(id)
        ..unfileLegacyEnrollment(id);
    }
    return utf8.encode(
        await _encodePassphraseEnvelope(await _encodeAtRest(kept, atsign)));
  }

  /// The keyfile as a write reads it under the lock: its bytes, and when
  /// this process runs as root, the owner the files the write replaces take.
  Future<KeyfileRead> _readForWrite(File file) async {
    if (!ownerOnlyWritesAvailable || !runningAsRoot) {
      return (bytes: await file.readAsBytes(), owner: null);
    }
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      throw FileSystemException(
          'Not rewriting the keyfile as root: it is a symbolic link',
          file.path);
    }
    if (type != FileSystemEntityType.file) {
      throw FileSystemException(
          'Not rewriting the keyfile as root: it is not a regular file',
          file.path);
    }
    // NOTE: the bytes and the owner come from one descriptor, opened without
    // following a symbolic link, and without blocking on a FIFO put there
    // after the check above.
    final read = readNoFollow(file.path);
    if (read.owner == null) {
      _logger.warning('Writing ${file.path} owned by root: the owner of the '
          'keyfile could not be read');
    }
    return read;
  }

  /// The suffix [_preserveLegacyShape] writes the pre-upgrade document under.
  static const legacyShapeBackupSuffix = '.pre-pq';

  /// The suffix an earlier version wrote the same copy under.
  static const _earlierLegacyShapeBackupSuffix = '.pre-v1';

  /// Copies the keyfile's [previous] bytes aside, once, at the moment its
  /// shape stops being the flat one every published build can read.
  ///
  /// Keyed on that transition and never overwritten, unlike the rolling `.bak`
  /// beside it, which the next write replaces. A keyfile that already has a
  /// copy under the earlier suffix gets no second one.
  Future<void> _preserveLegacyShape(
    File file,
    Map<String, dynamic> existing,
    Map<String, dynamic> candidate,
    KeyfileRead previous,
  ) async {
    if (existing.containsKey('version')) return;
    if (!candidate.containsKey('version')) return;
    final backup = File('${file.path}$legacyShapeBackupSuffix');
    if (backup.existsSync()) return;
    if (File('${file.path}$_earlierLegacyShapeBackupSuffix').existsSync()) {
      return;
    }
    await _replaceOwnerOnly(backup, previous.bytes, owner: previous.owner);
    _logger.shout(
        'Upgrading ${file.path} to the typed keyfile format: it now carries '
        'per-enrollment key material, which a build older than this one does '
        'not read. The previous document has been copied to ${backup.path} '
        'and will not be overwritten.');
  }

  Future<Map<String, dynamic>> _encodeAtRest(
      AtKeys atKeys, String atsign) async {
    final normalized = atsign.toAtsign();
    if (atKeys.atsign != null && atKeys.atsign != normalized) {
      throw AtKeysValidationException(
          'AtKeys belongs to ${atKeys.atsign} but is being persisted for $normalized');
    }
    atKeys.atsign ??= normalized;
    return _selfEncryptLegacyFields(atKeys.toJson());
  }

  Future<Map<String, dynamic>> _readAtRestDocument(File file) async =>
      _decodeAtRestDocument(await file.readAsString(), file);

  Future<Map<String, dynamic>> _decodeAtRestDocument(
      String text, File file) async {
    final what = 'the atKeys file ${file.path}';
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException catch (e) {
      throw AtKeysFormatException.notJson(what, e);
    }
    if (decoded is! Map<String, dynamic>) {
      throw AtKeysFormatException.notAnObject(what);
    }
    final json = decoded;
    if (!passphraseCodec.isEnvelope(json)) return json;
    return passphraseCodec.decode(json, passPhrase: passPhrase);
  }

  Future<void> _writeAtRestDocument(
    File file,
    Map<String, dynamic> document, {
    OwnerAndGroup? owner,
  }) async {
    if (!file.parent.existsSync()) {
      await file.parent.create(recursive: true);
    }
    await _replaceOwnerOnly(
        file, utf8.encode(await _encodePassphraseEnvelope(document)),
        owner: owner);
  }

  /// Replaces [file] with [bytes] through a temporary file renamed over it,
  /// so a crash mid-write leaves [file] as it was rather than truncated.
  /// Where the platform has file modes, [file] ends up readable and writable
  /// by its owner alone, and given [owner] when one is named.
  Future<void> _replaceOwnerOnly(File file, List<int> bytes,
      {OwnerAndGroup? owner}) async {
    final temp = File('${file.path}.tmp');
    await _deleteLeftover(temp.path);
    final previousMode = _platformHasFileModes ? _modeOf(file) : null;
    final ownerOnly = await _writeTemporary(temp, bytes, owner);
    await temp.rename(file.path);
    if (ownerOnly && previousMode != null && previousMode & 0x3f != 0) {
      _logger.info('${file.path} is now readable and writable by its owner '
          'alone: mode ${_octal(ownerOnlyMode)}, was ${_octal(previousMode)}');
    }
  }

  /// Writes [bytes] to [temp], owner-only where the platform has file modes,
  /// and given [owner] when one is named; says whether it is owner-only.
  Future<bool> _writeTemporary(
      File temp, List<int> bytes, OwnerAndGroup? owner) async {
    if (ownerOnlyWritesAvailable) {
      // NOTE: the temporary file is created by this write, owner-only before
      // any byte reaches it; anything already at its path fails the write.
      final written = writeNewOwnerOnly(temp.path, bytes, owner: owner);
      if (!written.ownerSet) {
        _logger.warning('Wrote ${temp.path} owned by root: it could not be '
            'given uid ${owner!.uid} and gid ${owner.gid}, which own the file '
            'it replaces');
      }
      if (written.modeSet) return true;
      _logger.warning('Wrote ${temp.path} without owner-only permissions: '
          'its file system did not take mode ${_octal(ownerOnlyMode)}');
      return false;
    }
    if (_platformHasFileModes) {
      _logger.warning('Writing ${temp.path} without owner-only permissions: '
          'the libc calls that set the mode are not available');
    }
    await temp.writeAsBytes(bytes);
    return false;
  }

  Future<String> _encodePassphraseEnvelope(
      Map<String, dynamic> document) async {
    final plaintext = jsonEncode(document);
    if (passPhrase == null || passPhrase!.isEmpty) {
      return plaintext;
    }
    return passphraseCodec.encode(plaintext, passPhrase!);
  }
}

const _selfEncryptedLegacyFields = [
  auth_constants.apkamPublicKey,
  auth_constants.apkamPrivateKey,
  auth_constants.defaultEncryptionPublicKey,
  auth_constants.defaultEncryptionPrivateKey,
];

Future<Map<String, dynamic>> _selfEncryptLegacyFields(
    Map<String, dynamic> document) {
  return _applyToLegacyFields(
      document,
      (algorithm, _, value) async => base64.encode(await algorithm.encrypt(
          Uint8List.fromList(utf8.encode(value)),
          iv: InitialisationVector.legacy())));
}

Future<Map<String, dynamic>> _selfDecryptLegacyFields(
    Map<String, dynamic> document) {
  return _applyToLegacyFields(
      document,
      (algorithm, field, value) async => utf8.decode(await algorithm.decrypt(
          decodeBase64Field(value, field),
          iv: InitialisationVector.legacy())));
}

/// Applies [transform] to whichever of the self-encrypted legacy fields the
/// document holds, under the key it carries in the clear.
///
/// The all-zero initialisation vector both transforms pass makes this an
/// at-rest format rather than a choice: every `.atKeys` file on disk was
/// written that way, and `legacy_field_self_encryption_test.dart` pins the
/// bytes against openssl.
Future<Map<String, dynamic>> _applyToLegacyFields(
  Map<String, dynamic> document,
  Future<String> Function(
          AESEncryptionAlgo algorithm, String field, String value)
      transform,
) async {
  final present = _selfEncryptedLegacyFields
      .where((field) => document[field] != null)
      .toList();
  if (present.isEmpty) {
    return document;
  }
  final selfEncryptionKey =
      document[auth_constants.defaultSelfEncryptionKey] as String?;
  if (selfEncryptionKey == null) {
    throw AtException(
        'selfEncryptionKey is required to process the self-encrypted legacy atKeys fields');
  }
  // NOTE: a malformed key fails here, by field name, not inside the cipher.
  decodeBase64Field(selfEncryptionKey, auth_constants.defaultSelfEncryptionKey);
  final algorithm = AESEncryptionAlgo(AESKey(selfEncryptionKey));
  final result = Map<String, dynamic>.from(document);
  for (final field in present) {
    result[field] =
        await transform(algorithm, field, document[field] as String);
  }
  return result;
}

/// Removes whatever an interrupted write left at [path], without following
/// a symbolic link there.
Future<void> _deleteLeftover(String path) async {
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type == FileSystemEntityType.link) {
    await Link(path).delete();
  } else if (type == FileSystemEntityType.file) {
    await File(path).delete();
  }
}

bool get _platformHasFileModes => Platform.isLinux || Platform.isMacOS;

/// The permission bits of [file], or null when it does not exist.
int? _modeOf(File file) {
  final stat = file.statSync();
  if (stat.type == FileSystemEntityType.notFound) return null;
  return stat.mode & 0x1ff;
}

String _octal(int mode) => mode.toRadixString(8).padLeft(4, '0');

// Copied from at_cli_commons to avoid a circular dependency.
String getDefaultAtKeysFilePath(String homeDirectory, String atsign) {
  return '$homeDirectory/.atsign/keys/${atsign}_key.atKeys'
      .replaceAll('/', Platform.pathSeparator);
}

String? getHomeDirectory({bool throwIfNull = false}) {
  String? homeDir;
  switch (Platform.operatingSystem) {
    case 'linux':
    case 'macos':
      homeDir = Platform.environment['HOME'];
      break;

    case 'windows':
      homeDir = Platform.environment['USERPROFILE'];
      break;

    case 'android':
      homeDir = '/storage/sdcard0';
      break;

    case 'ios':
    case 'fuchsia':
    default:
      homeDir = null;
  }
  if (throwIfNull && homeDir == null) {
    throw ('\nUnable to determine your home directory: please set environment variable\n\n');
  }
  return homeDir;
}
