import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/sync/at_sync_queue.dart';
import 'package:at_client/src/util/encryption_util.dart';
import 'package:test/test.dart';

import 'test_utils/fake_at_server.dart';
import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/no_op_services.dart';
import 'test_utils/test_keypairs.dart';
import 'test_utils/transport.dart';

final _ownKeys = RsaKeyPair.generate();
final _selfKey = EncryptionUtil.generateAESKey();

/// Catalogue: features/at_client/collection_orphan_cleanup.feature
void main() {
  const alice = '@alice';
  const namespace = 'todos.app';
  const todoKey = 't1.$namespace$alice';
  const noteKey = 'n1.notes.t1.$namespace$alice';

  late AtClient client;
  late InMemoryAtClientStorage storage;
  late FakeAtServer server;
  late AtCollection<String> todos;
  late AtCollection<String> notes;

  /// The commands the client has sent past authentication and stats since
  /// [holdAnOrphan] returned or [restart] last ran.
  late List<String> asked;

  /// Builds [client] over [storage], with no collection open.
  Future<void> buildClient() async {
    client = await buildAtClient(
        atSign: alice,
        namespace: 'app',
        preference: AtClientPreference()
          ..namespace = 'app'
          ..monitorAutoStart = false,
        secondaryAddressFinder: defaultAtDirectory,
        atKeysIo: await keyfileHolding(alice,
            io: keysHoldingApkam(alice, null, pkamKeyPairFor(alice, null)),
            encryptionKeyPair: _ownKeys,
            selfEncryptionKey: _selfKey),
        lookUps: server.lookUps,
        syncServiceBuilder: (_) => NoOpSyncService(),
        storage: storage);
  }

  /// A client whose store holds the note `n1` under an item `t1` it no longer
  /// holds, and which reads from [routing] from then on. Its atServer holds
  /// nothing.
  Future<void> holdAnOrphan(RemoteLocalPref routing) async {
    asked = [];
    server = FakeAtServer(atSign: alice, runsClientAuthenticator: true)
      ..answerVerb = (command) {
        asked.add(command.trim());
        if (command.startsWith('scan')) return 'data:[]';
        if (command.startsWith('llookup:')) {
          return 'error:AT0015-key not found : ${command.trim()}';
        }
        return null;
      };
    storage = InMemoryAtClientStorage(atSign: alice);
    await buildClient();
    todos = await client.collection<String>(namespace, const Duration(days: 7));
    final todo = await todos.create(obj: 'todo', id: 't1');
    notes = todos.subCollection<String>(
        parent: todo,
        subName: 'notes',
        defaultExpiration: const Duration(days: 7));
    await notes.create(obj: 'note', id: 'n1');
    await storage.keyStore.remove(todoKey);
    client.getPreferences()!.remoteLocalPref = routing;

    expect(await storage.keyStore.exists(noteKey), isTrue);
    expect(await storage.keyStore.exists(todoKey), isFalse);
    await pumpEventQueue();
    asked.clear();
  }

  /// Stops [client] and builds another over the same store, as an app restart
  /// does, so no collection is open on it.
  Future<void> restart() async {
    final routing = client.getPreferences()!.remoteLocalPref;
    await client.stop();
    await buildClient();
    client.getPreferences()!.remoteLocalPref = routing;
    await pumpEventQueue();
    asked.clear();
  }

  tearDown(() async {
    clearFactoriesForTest();
    await client.stop();
    await storage.close();
  });

  Future<bool> noteIsHeld() => storage.keyStore.exists(noteKey);

  for (final routing in RemoteLocalPref.values) {
    group('reading ${routing.name}', () {
      test('cleanupOrphans on a collection removes nothing', () async {
        await holdAnOrphan(routing);

        final results = await todos.cleanupOrphans();
        await pumpEventQueue();

        expect(results, isEmpty);
        expect(await noteIsHeld(), isTrue);
        expect(storage.syncQueue.readEntry(noteKey)?.op, SyncQueueOp.updateAll,
            reason: 'no delete of n1 is queued');
        expect(asked, isEmpty);
      });

      test('cleanupOrphans on a sub-collection removes nothing', () async {
        await holdAnOrphan(routing);

        final results = await notes.cleanupOrphans();
        await pumpEventQueue();

        expect(results, isEmpty);
        expect(await noteIsHeld(), isTrue);
        expect(asked, isEmpty);
      });

      test(
          'Opening a collection with cleanupOrphansOnCreation removes nothing '
          'and does not wait on the atServer', () async {
        await holdAnOrphan(routing);
        await restart();
        const unreachable = 1000000;
        server.refuseConnects = unreachable;
        await server.drop();

        final opened = await client.collection<String>(
            namespace, const Duration(days: 7),
            cleanupOrphansOnCreation: true);
        await pumpEventQueue();

        expect(opened, isNot(same(todos)),
            reason: 'this is the first open on this client');
        expect(opened.namespace, namespace);
        expect(await noteIsHeld(), isTrue);
        expect(asked, isEmpty);
        expect(server.refuseConnects, unreachable,
            reason: 'no connection to the atServer was attempted');
      });
    });
  }
}
