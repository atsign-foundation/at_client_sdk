import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/service/sync_service_impl.dart';
import 'package:at_client/src/sync/at_sync_queue.dart';
import 'package:at_client/src/util/encryption_util.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart';
import 'package:at_persistence_secondary_server/hive.dart';
import 'package:test/test.dart';

import 'test_utils/fake_at_server.dart';
import 'test_utils/hive_store.dart';
import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/no_op_services.dart';
import 'test_utils/test_keypairs.dart';
import 'test_utils/transport.dart';

final _ownKeys = RsaKeyPair.generate();
final _peerKeys = RsaKeyPair.generate();
final _selfKey = EncryptionUtil.generateAESKey();

/// Catalogue: features/at_client/collection_delete_waiting_item.feature
void main() {
  const namespace = 'todos.app';
  final alice = '@alice'.toAtsign();
  final bob = '@bob'.toAtsign();
  final carol = '@carol'.toAtsign();
  final stores = <String, AtClientStorage Function(Atsign, Directory)>{
    'in-memory': (atSign, _) =>
        InMemoryAtClientStorage(atSign: '$atSign', closedByClient: true),
    'Hive': (atSign, directory) => hiveStoreAt('$atSign', directory.path),
  };

  for (final MapEntry(key: store, value: storeFor) in stores.entries) {
    group('$store:', () {
      late Directory directory;
      late AtClientStorage storage;
      AtClient? client;
      late AtCollection<String> todos;
      late List<String> deletes;
      late List<String> sent;
      String? Function(String command)? answer;
      final subscriptions = <StreamSubscription<Object?>>[];

      /// A real client, local store and collection for [atSign]. Only the
      /// socket to the atServer is faked, and sync does nothing, so the queue
      /// keeps what would be pushed.
      Future<void> openAs(Atsign atSign) async {
        final server =
            FakeAtServer(atSign: '$atSign', runsClientAuthenticator: true)
              ..answerVerb = (command) {
                sent.add(command.trim());
                final answered = answer?.call(command);
                if (answered != null) return answered;
                if (command.contains('publickey@')) {
                  return 'data:${_peerKeys.atPublicKey.publicKey}';
                }
                if (command.startsWith('llookup:')) {
                  return 'error:AT0015-key not found : ${command.trim()}';
                }
                return null;
              };
        sent = [];
        answer = null;
        storage = storeFor(atSign, directory);
        client = await buildAtClient(
            atSign: '$atSign',
            namespace: 'app',
            preference: AtClientPreference()
              ..namespace = 'app'
              ..monitorAutoStart = false,
            secondaryAddressFinder: defaultAtDirectory,
            atKeysIo: await keyfileHolding('$atSign',
                io: keysHoldingApkam(
                    '$atSign', null, pkamKeyPairFor('$atSign', null)),
                encryptionKeyPair: _ownKeys,
                selfEncryptionKey: _selfKey),
            lookUps: server.lookUps,
            syncServiceBuilder: (_) => NoOpSyncService(),
            storage: storage);
        todos = await client!
            .collection<String>(namespace, const Duration(days: 7));
        deletes = [];
        subscriptions.add(
            todos.deletes.listen((e) => deletes.add('${e.owner}:${e.id}')));
      }

      setUp(() {
        directory = Directory.systemTemp.createTempSync('delete_waiting');
      });

      tearDown(() async {
        for (final s in subscriptions) {
          await s.cancel();
        }
        subscriptions.clear();
        await client?.stop();
        client = null;
        await HiveInstances.closeAll();
        directory.deleteSync(recursive: true);
      });

      /// Every collection record the store holds, not-yet-available ones
      /// included.
      Future<List<String>> held() async => (await (await storage.keyStore
                  .scanKeys(const KeyPattern(), includeExpired: true))
              .where((key) => key.contains('.$namespace@'))
              .toList())
          .toList()
        ..sort();

      Future<bool> isWaiting(String key) async {
        final at = (await storage.keyStore.getMeta(key))?.availableAt;
        return at != null && at.isAfter(DateTime.now());
      }

      SyncQueueOp? queued(String key) => storage.syncQueue.readEntry(key)?.op;

      List<String> queueEntries() => [
            for (final key in storage.syncQueue.peek())
              '$key ${storage.syncQueue.readEntry(key)!.op} '
                  '${storage.syncQueue.readEntry(key)!.seq}'
          ];

      DateTime anHourHence() => DateTime.now().add(const Duration(hours: 1));

      String own(String id) => '$id.$namespace$alice';

      test(
          'a waiting item that is deleted is removed and never becomes '
          'readable', () async {
        await openAs(alice);
        final at = DateTime.now().add(const Duration(seconds: 2));
        final item = await todos.create(obj: 'todo', id: 't1', availableAt: at);
        expect(await isWaiting(own('t1')), isTrue,
            reason: 't1 is stored and not yet available');

        await todos.delete(item);
        await pumpEventQueue();

        expect(DateTime.now().isBefore(at), isTrue,
            reason: 't1 was deleted before its time');
        expect(await held(), isEmpty,
            reason: 'the store no longer holds a record for t1');
        expect(deletes, contains('$alice:t1'),
            reason: 'a CItemDeleted for t1 is emitted');
        await Future<void>.delayed(
            at.difference(DateTime.now()) + const Duration(milliseconds: 500));
        expect(await todos.getOrNull('t1', alice), isNull,
            reason: 't1 never becomes readable');
      });

      test(
          'deleting a waiting item removes every recipient\'s copy, whatever '
          'the item passed in names', () async {
        await openAs(alice);
        await todos.create(
            obj: 'todo',
            id: 't1',
            sharedWith: {bob, carol},
            availableAt: anHourHence());
        final records = [own('t1'), '$bob:${own('t1')}', '$carol:${own('t1')}'];
        for (final key in records) {
          expect(await isWaiting(key), isTrue,
              reason: '$key is stored and not yet available');
        }

        await todos.delete(todos.draft(obj: 'todo', id: 't1'));

        expect(await held(), isEmpty,
            reason: 'the store holds neither the owner\'s record nor any '
                'recipient\'s copy');
        for (final key in records) {
          expect(queued(key), SyncQueueOp.delete,
              reason: 'a delete of $key is queued for the atServer');
        }
      });

      test('deleting a waiting item twice changes nothing the second time',
          () async {
        await openAs(alice);
        final item = await todos.create(
            obj: 'todo',
            id: 't1',
            sharedWith: {bob},
            availableAt: anHourHence());
        await todos.delete(item);
        await pumpEventQueue();
        expect(await held(), isEmpty, reason: 't1 has been deleted');
        expect(queued(own('t1')), SyncQueueOp.delete,
            reason: 'the first delete is queued');
        final queueBefore = queueEntries();

        await todos.delete(item);
        await pumpEventQueue();

        expect(await held(), isEmpty, reason: 'no record is written');
        expect(queueEntries(), queueBefore, reason: 'nothing is queued');
      });

      test(
          'deleting a waiting item leaves another Atsign\'s item with the same '
          'id', () async {
        await openAs(bob);
        await todos.create(obj: 'mine', id: 't1', availableAt: anHourHence());
        final alicesCopy = 'cached:$bob:t1.$namespace$alice';
        final arriving = UpdateVerbBuilder()
          ..atKey = AtKey.fromString(alicesCopy)
          ..value = jsonEncode({'type': 'n/a', 'obj': 'hers'})
          ..operation = AtConstants.updateAll;
        SyncServiceImpl.setMetadataFromCommitEntry(arriving.atKey.metadata, {
          'metadata': {
            'isEncrypted': 'false',
            'ttb': '${const Duration(hours: 1).inMilliseconds}',
          }
        });
        await client!
            .getLocalSecondary()!
            .executeVerb(arriving, cameFromServer: true);
        final bobs = 't1.$namespace$bob';
        expect(await isWaiting(bobs), isTrue,
            reason: 'bob\'s t1 is stored and not yet available');
        expect(await isWaiting(alicesCopy), isTrue,
            reason: 'alice\'s t1 is stored and not yet available');

        await todos.delete(todos.draft(obj: 'mine', id: 't1'));

        expect(await held(), [alicesCopy],
            reason: 'bob\'s t1 is deleted and the copy of alice\'s is still '
                'held');
      });

      test(
          'removing a recipient from a waiting item removes that recipient\'s '
          'copy', () async {
        await openAs(alice);
        final item = await todos.create(
            obj: 'todo',
            id: 't1',
            sharedWith: {bob, carol},
            availableAt: anHourHence());
        expect(await isWaiting('$bob:${own('t1')}'), isTrue,
            reason: 'bob\'s copy is stored and not yet available');

        item.sharedWith.remove(bob);
        await todos.update(item);

        expect(await held(), ['$carol:${own('t1')}', own('t1')]..sort(),
            reason: 'bob\'s copy is gone and carol\'s is still held');
      });

      test('reads still leave a waiting item out', () async {
        await openAs(alice);
        await todos.create(obj: 'seen', id: 't0');
        await todos.create(
            obj: 'todo',
            id: 't1',
            sharedWith: {bob},
            availableAt: anHourHence());
        expect(await isWaiting(own('t1')), isTrue,
            reason: 't1 is stored and not yet available');

        expect([for (final i in await todos.getItems()) i.id], ['t0'],
            reason: 'getItems leaves t1 out');
        expect(await todos.getOrNull('t1', alice), isNull,
            reason: 'getOrNull leaves t1 out');
        expect([for (final i in await todos.query().get()) i.id], ['t0'],
            reason: 'query().get() leaves t1 out');
      });

      group('a client whose listings go to the atServer', () {
        /// Whether [command] lists the records of `t1` itself, as opposed to
        /// the sub-items under it.
        bool listsT1(String command) =>
            command.startsWith('scan') && command.contains(r'}t1\.');

        /// alice's `t1`, not yet available and held on this device, on a
        /// client whose listings then go to the atServer, which lists
        /// [listed] for the item.
        Future<CItem<String>> waitingT1(
            {required List<String> listed, bool held = true}) async {
          await openAs(alice);
          final item = held
              ? await todos.create(
                  obj: 'todo', id: 't1', availableAt: anHourHence())
              : todos.draft(obj: 'todo', id: 't1');
          client!.getPreferences()!.remoteLocalPref =
              RemoteLocalPref.remoteOnly;
          answer = (command) {
            if (command.startsWith('scan')) {
              return 'data:${jsonEncode(listsT1(command) ? listed : [])}';
            }
            if (command.startsWith('delete:')) return 'data:1';
            return null;
          };
          sent.clear();
          return item;
        }

        List<String> deletesSent() => [
              for (final c in sent)
                if (c.startsWith('delete:')) c
            ];

        test('deletes a waiting item this device holds', () async {
          final item = await waitingT1(listed: []);

          await todos.delete(item);

          expect(deletesSent(), ['delete:${own('t1')}'],
              reason: 'the atServer does not list t1, and the device holds it');
        });

        test('returns normally and removes nothing where it holds none',
            () async {
          final item = await waitingT1(listed: [], held: false);

          await todos.delete(item);

          expect(deletesSent(), isEmpty);
        });

        test('deletes once a record both listings hold', () async {
          final item = await waitingT1(listed: [own('t1')]);

          await todos.delete(item);

          expect(deletesSent(), ['delete:${own('t1')}']);
        });

        test('lists the waiting records before the client\'s listing',
            () async {
          final item = await waitingT1(listed: []);
          final scans = answer!;
          answer = (command) {
            if (listsT1(command)) {
              unawaited(storage.keyStore.remove(own('t1')));
            }
            return scans(command);
          };

          await todos.delete(item);

          expect(deletesSent(), ['delete:${own('t1')}'],
              reason: 't1 left local storage while the atServer was asked, '
                  'and had been listed by then');
        });
      });
    });
  }
}
