import 'dart:io';

import 'package:at_client/at_client.dart';
import 'package:at_client/hive.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/sqlite.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../test_utils/mocks.dart' show MockAtClient;
import '../test_utils/no_op_services.dart' show NoOpSyncService;
import 'storage_contract.dart' show FakeClient;

typedef _Store = AtKeyValueStore<String, AtData, AtMetaData?>;

const _atSign = '@putparity';
const _putKey = 'put.wavi@putparity';
const _putAllKey = 'all.wavi@putparity';

/// The fields a store stamps from its own clock; every other field is compared
/// for equality.
const _clockFields = [
  'createdAt',
  'updatedAt',
  'expiresAt',
  'availableAt',
  'refreshAt',
];

/// The metadata an update verb builder's [Metadata] becomes on its way to the
/// store, with every field a write can name set, or none.
AtMetaData _metadata({required bool full}) {
  final m = Metadata();
  if (full) {
    m
      ..ttl = 600000
      ..ttb = 60000
      ..ttr = 3600
      ..ccd = true
      ..isBinary = true
      ..isEncrypted = true
      ..dataSignature = 'signature'
      ..sharedKeyEnc = 'sharedKeyEnc'
      ..pubKeyCS = 'pubKeyCS'
      ..pubKeyHash = PublicKeyHash('hash', 'sha512')
      ..encoding = 'base64'
      ..encKeyName = 'encKeyName'
      ..encAlgo = 'encAlgo'
      ..ivNonce = 'ivNonce'
      ..skeEncKeyName = 'skeEncKeyName'
      ..skeEncAlgo = 'skeEncAlgo'
      ..immutable = true
      ..appMetadata = AppMetadata(providerId: 'new', additional: {'n': 1});
  }
  return AtMetaData.fromCommonsMetadata(m, _atSign);
}

/// A record written long ago, at version 3.
AtData _existing() {
  final then = DateTime.utc(2025, 1, 1);
  return AtData()
    ..data = 'old'
    ..metaData = (AtMetaData()
      ..createdBy = '@someoneelse'
      ..updatedBy = '@someoneelse'
      ..createdAt = then
      ..updatedAt = then
      ..expiresAt = DateTime.utc(2035, 1, 1)
      ..availableAt = then
      ..refreshAt = DateTime.utc(2035, 1, 1)
      ..status = 'active'
      ..version = 3
      ..ttl = 1234000
      ..ttb = 5000
      ..ttr = 7200
      ..isCascade = false
      ..isBinary = false
      ..isEncrypted = false
      ..dataSignature = 'oldSignature'
      ..sharedKeyEnc = 'oldSharedKeyEnc'
      ..pubKeyCS = 'oldPubKeyCS'
      ..encoding = 'oldEncoding'
      ..encKeyName = 'oldEncKeyName'
      ..encAlgo = 'oldEncAlgo'
      ..ivNonce = 'oldIvNonce'
      ..skeEncKeyName = 'oldSkeEncKeyName'
      ..skeEncAlgo = 'oldSkeEncAlgo'
      ..pubKeyHash = PublicKeyHash('oldHash', 'sha256')
      ..immutable = true
      ..appMetadata = AppMetadata(providerId: 'old', additional: {'o': 1}));
}

DateTime _nowToTheMillisecond() => DateTime.fromMillisecondsSinceEpoch(
    DateTime.timestamp().millisecondsSinceEpoch,
    isUtc: true);

/// Writes the same value and metadata through `put` and through `putAll`, and
/// expects the two calls to answer and to store the same.
Future<void> _expectSameRecord(_Store store,
    {required bool full, required bool overExisting}) async {
  if (overExisting) {
    await store.restore(_putKey, _existing());
    await store.restore(_putAllKey, _existing());
  }
  final forPut = _metadata(full: full);
  final forPutAll = _metadata(full: full);
  // NOTE: so that a time carried over from the input falls before the window.
  await Future<void>.delayed(const Duration(milliseconds: 5));

  final before = _nowToTheMillisecond();
  final putAnswer = await store.put(
      _putKey,
      AtData()
        ..data = 'new'
        ..metaData = forPut);
  final putAllAnswer =
      await store.putAll(_putAllKey, AtData()..data = 'new', forPutAll);
  final after = _nowToTheMillisecond();

  expect(putAnswer, putAllAnswer, reason: 'what each call answered');
  final byPut = (await store.get(_putKey))!;
  final byPutAll = (await store.get(_putAllKey))!;
  expect(byPut.data, byPutAll.data);

  final put = byPut.metaData!.toJson();
  final all = byPutAll.metaData!.toJson();
  expect(put.keys.toSet(), all.keys.toSet());
  for (final field in put.keys) {
    if (!_clockFields.contains(field)) {
      expect(put[field], all[field], reason: '$field');
    }
  }

  final ttl = full ? forPut.ttl! : 0;
  final ttb = full ? forPut.ttb! : 0;
  // The offset each clock field has from the moment of the write; null where
  // the field is expected to be empty or carried from the existing record.
  final offsets = <String, Duration?>{
    'createdAt': overExisting ? null : Duration.zero,
    'updatedAt': Duration.zero,
    'expiresAt': full ? Duration(milliseconds: ttl + ttb) : null,
    'availableAt': full ? Duration(milliseconds: ttb) : null,
    'refreshAt': full ? Duration(seconds: forPut.ttr!) : null,
  };
  for (final field in _clockFields) {
    final offset = offsets[field];
    if (offset == null) {
      expect(put[field], all[field], reason: field);
      continue;
    }
    for (final record in [put, all]) {
      final at = DateTime.parse(record[field] as String);
      expect(at.isBefore(before.add(offset)), isFalse,
          reason: '$field $at is before ${before.add(offset)}');
      expect(at.isAfter(after.add(offset)), isFalse,
          reason: '$field $at is after ${after.add(offset)}');
    }
  }
}

void main() {
  late Directory dir;
  final stores = <String, AtClientStorage Function()>{
    'in-memory': () => InMemoryAtClientStorage(atSign: _atSign),
    'Hive': () => HiveAtClientStorage(atSign: _atSign, storagePath: dir.path),
    'SQLite': () =>
        SqliteAtClientStorage.under(atSign: _atSign, storagePath: dir.path),
  };

  for (final MapEntry(key: name, value: make) in stores.entries) {
    group('$name client store:', () {
      late AtClientStorage storage;
      late _Store store;

      setUp(() async {
        dir = Directory.systemTemp.createTempSync('at_client_put_parity_');
        storage = make();
        await storage.attach(FakeClient(_atSign, 'e1'));
        store = storage.keyStore;
      });

      tearDown(() async {
        await storage.close();
        dir.deleteSync(recursive: true);
      });

      test('Same stored record, new key', () async {
        expect(store.commitLog, isNull, reason: 'no commit log to compare');
        await _expectSameRecord(store, full: true, overExisting: false);
        await store.remove(_putKey);
        await store.remove(_putAllKey);
        await _expectSameRecord(store, full: false, overExisting: false);
        expect(storage.syncQueue.size, 0);
      });

      test('Same stored record, existing key', () async {
        await _expectSameRecord(store, full: true, overExisting: true);
        await _expectSameRecord(store, full: false, overExisting: true);
        expect(storage.syncQueue.size, 0);
      });

      test('Same change event', () async {
        final events = <String>[];
        final listening = store.changes
            .listen((c) => events.add('${c.runtimeType} ${c.key}'));
        addTearDown(listening.cancel);

        for (final value in ['first', 'second']) {
          await store.put(
              _putKey,
              AtData()
                ..data = value
                ..metaData = _metadata(full: false));
          await store.putAll(
              _putAllKey, AtData()..data = value, _metadata(full: false));
        }
        await pumpEventQueue();

        expect(events, [
          'KeyAdded $_putKey',
          'KeyAdded $_putAllKey',
          'KeyUpdated $_putKey',
          'KeyUpdated $_putAllKey',
        ]);
      });

      test(
          'A local write of a new key over the maximum length is refused on '
          'every store', () async {
        final client = MockAtClient();
        when(() => client.getCurrentAtSign()).thenReturn(_atSign);
        when(() => client.enrollmentId).thenReturn(null);
        when(() => client.syncService).thenReturn(NoOpSyncService());
        final local = LocalSecondary(client,
            syncQueue: storage.syncQueue, keyStore: store);
        const suffix = '.wavi$_atSign';
        String keyOfLength(int length) =>
            '${'k' * (length - suffix.length)}$suffix';
        Future<String?> write(String key) =>
            local.executeVerb(UpdateVerbBuilder()
              ..atKey = AtKey.fromString(key)
              ..value = 'v');
        const max = KeyLengthValidation.maxKeyLengthWithoutCached;

        final tooLong = keyOfLength(max + 1);
        await expectLater(write(tooLong), throwsA(isA<DataStoreException>()));
        expect(await store.exists(tooLong), isFalse);
        expect(storage.syncQueue.size, 0);

        // The control: one character shorter, the same write is taken.
        await write(keyOfLength(max));
        expect(await store.exists(keyOfLength(max)), isTrue);
        expect(storage.syncQueue.size, 1);
      });
    });
  }
}
