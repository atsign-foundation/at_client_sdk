import 'package:at_client/at_client_io.dart';
import 'package:at_functional_test/src/at_keys_initializer.dart'
    show AtEncryptionKeysLoader;
import 'package:at_functional_test/src/config_util.dart';
import 'package:at_functional_test/src/sync_service.dart';
import 'package:test/test.dart';

import 'test_utils.dart';

/// A collection item that is not yet available, deleted on a real client:
/// the atServer no longer holds its record or its recipient's copy.
///
/// Catalogue: features/at_client/collection_delete_waiting_item.feature
void main() {
  TestUtils.isolateStorage('collection_delete_waiting_item_live_test');
  final runId = DateTime.now().microsecondsSinceEpoch;
  final namespace = 'dwi$runId.demos';
  final collection = 'todos.$namespace';
  late String alice;
  late String bob;

  setUpAll(() async {
    alice = ConfigUtil.getYaml()['atSign']['firstAtSign'];
    bob = ConfigUtil.getYaml()['atSign']['secondAtSign'];
  });

  test(
      'Given an item shared with another Atsign and not yet available, on '
      'local storage and the atServer, when it is deleted and the client '
      'syncs, then the atServer holds neither record', () async {
    final loader = AtEncryptionKeysLoader.getInstance();
    final client = await Atsign(alice).open(
        keys: InMemoryAtKeysIo.holding(
            alice, loader.createAtKeysFromDemoKeys(alice)),
        preference: TestUtils.getPreference(alice, posture: PqPosture.legacy)
          ..namespace = namespace,
        lookUps: secureSocketLookUps(),
        secondaryAddressFinder: TestUtils.atDirectory,
        namespace: namespace,
        storage: TestUtils.storageForPrincipal(alice, 'owner'));
    await loader.setEncryptionKeys(client, alice);
    final own = 't1.$collection$alice';
    final records = [own, '$bob:$own'];

    /// What the atServer answers for the metadata of [key].
    Future<String> onAtServer(String key) async {
      try {
        return '${await client.getRemoteSecondary()!.executeCommand('llookup:meta:$key\n', auth: true)}';
      } on AtException catch (e) {
        return 'refused: $e';
      }
    }

    Future<void> sync(String label) => FunctionalTestSyncService.getInstance()
        .syncData(syncSvc: client.syncService, label: label);

    try {
      final todos =
          await client.collection<String>(collection, const Duration(days: 1));
      final item = await todos.create(
          obj: 'todo',
          id: 't1',
          sharedWith: {bob.toAtsign()},
          availableAt: DateTime.now().add(const Duration(hours: 1)));
      await sync('create');
      expect(await onAtServer('never.$collection$alice'),
          contains('key not found'),
          reason: 'the control: a record the atServer does not hold');
      for (final key in records) {
        expect(await onAtServer(key), isNot(contains('key not found')),
            reason: 'the control: the atServer holds $key');
      }

      await todos.delete(item);
      await sync('delete');

      for (final key in records) {
        expect(await onAtServer(key), contains('key not found'),
            reason: 'the atServer no longer holds $key');
      }
    } finally {
      await client.stop();
    }
  });
}
