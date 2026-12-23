import 'package:at_client/at_client.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_client/src/sync/at_sync_queue.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart';

/// A [LocalSecondary] wired to [client] as a client wires its own, its
/// functions reading [client] each time they are called.
LocalSecondary localSecondaryOver(
  AtClient client, {
  required AtSyncQueue syncQueue,
  AtKeyValueStore<String, AtData, AtMetaData?>? keyStore,
  void Function(DataEvent)? onEvent,
}) =>
    LocalSecondary(
      atSign: client.getCurrentAtSign()!,
      atKeysIo: client.atKeysIo,
      enrollmentId: () => client.enrollmentId,
      remoteSecondary: () => client.getRemoteSecondary(),
      requestSync: () => client.syncService.sync(),
      isStopped: () => client.isStopped,
      keyStore: keyStore,
      syncQueue: syncQueue,
      onEvent: onEvent,
    );
