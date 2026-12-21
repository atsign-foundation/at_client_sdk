import 'package:at_auth/at_auth_io.dart' show fileRetrofitSerializer;
import 'package:at_auth/at_auth.dart' show ApkamHardware, retrofitSerializer;
import 'package:at_client/at_client_io.dart';
import 'package:at_client/hive.dart';
import 'package:at_client_cli/src/util/utils.dart';
import 'package:at_utils/at_utils.dart' show AtUtils;

/// The keyfile and local store a command-line program keeps for an atSign,
/// where at_client_cli's own programs keep them.
abstract final class CliKeys {
  /// The id a program's store has when it names none, which is also where
  /// [CLIBase] keeps it.
  static const String defaultStoreId = 'single';

  /// The keyfile store for [atSign] at `~/.atsign/keys/<atSign>_key.atKeys`,
  /// or at [path]; encrypted under [passPhrase] when one is given.
  ///
  /// Unless the program has set its own [retrofitSerializer], this sets
  /// [fileRetrofitSerializer], so instances that share the keyfile retrofit
  /// it one at a time.
  ///
  /// SPIKE: [apkamHardware] is the key store that signs for an enrollment
  /// whose authentication key the keyfile records as held in hardware.
  static FileAtKeysIo fileFor(String atSign,
      {String? path, String? passPhrase, ApkamHardware? apkamHardware}) {
    retrofitSerializer ??= fileRetrofitSerializer;
    final file = path ??
        getDefaultAtKeysFilePath(
            getHomeDirectory(throwIfNull: true)!, AtUtils.fixAtSign(atSign));
    return FileAtKeysIo(
        filePath: (_) => file,
        passPhrase: passPhrase,
        apkamHardware: apkamHardware);
  }

  /// A Hive store for [atSign] at `~/.atsign/storage/<atSign>/<program>/<id>`,
  /// or under [path]; the client closes it when it stops.
  ///
  /// The store is the same whichever enrollment of [atSign] opens it, so a
  /// program that holds more than one enrollment over time gives each its
  /// own [id].
  static AtClientStorage storageFor(String atSign,
      {required String program, String id = defaultStoreId, String? path}) {
    final fixed = AtUtils.fixAtSign(atSign);
    return HiveAtClientStorage(
        atSign: fixed,
        storagePath: path ??
            standardAtClientStoragePath(
                baseDir: getHomeDirectory(throwIfNull: true)!,
                atSign: fixed,
                progName: program,
                uniqueID: id),
        closedByClient: true);
  }
}
