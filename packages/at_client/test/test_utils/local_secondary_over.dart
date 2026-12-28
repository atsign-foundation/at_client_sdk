import 'package:at_client/at_client.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_client/src/sync/at_sync_queue.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart';

import 'no_keys.dart';

/// A [LocalSecondary] wired to [client] by a copy, made by hand, of the wiring
/// in `AtClientImpl._init`, its functions reading [client] each time they are
/// called, except that it emits no data events and tells no timer of a write
/// whose start is ahead.
LocalSecondary localSecondaryOver(
  AtClient client, {
  required AtSyncQueue syncQueue,
  AtKeyValueStore<String, AtData, AtMetaData?>? keyStore,
}) =>
    LocalSecondary(
      atSign: client.atSign,
      atKeysIo: client.atKeysIo!,
      enrollmentId: () => client.enrollmentId,
      remoteSecondary: () => client.getRemoteSecondary(),
      requestSync: () => client.syncService.sync(),
      isStopped: () => client.isStopped,
      keyStore: keyStore,
      syncQueue: syncQueue,
    );

/// A [LocalSecondary] for [atSign] with no client behind it: each thing a
/// client would supply does nothing, or holds nothing, unless it is given.
LocalSecondary localSecondaryAlone(
  String atSign, {
  AtKeysIo? atKeysIo,
  String? Function()? enrollmentId,
  RemoteSecondary? Function()? remoteSecondary,
  void Function()? requestSync,
  bool Function()? isStopped,
  AtKeyValueStore<String, AtData, AtMetaData?>? keyStore,
  required AtSyncQueue syncQueue,
  void Function(DataEvent)? onEvent,
}) =>
    LocalSecondary(
      atSign: atSign.toAtsign(),
      atKeysIo: atKeysIo ?? noKeysFor(atSign),
      enrollmentId: enrollmentId ?? () => null,
      remoteSecondary: remoteSecondary ?? () => null,
      requestSync: requestSync ?? () {},
      isStopped: isStopped ?? () => false,
      keyStore: keyStore,
      syncQueue: syncQueue,
      onEvent: onEvent,
    );
