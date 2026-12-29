/// Catalogue: features/at_client/write_carries_times.feature
library;

import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/storage/memory/memory_at_key_value_store.dart';
import 'package:at_client/src/sync/at_sync_queue.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show AtData, AtMetaData;
import 'package:test/test.dart';

import '../test_utils/memory_sync_queue.dart';
import 'write_times_rig.dart';

/// A keystore slow to read a record's metadata, which notes when each put
/// reaches it.
class _SlowStore extends MemoryAtKeyValueStore {
  _SlowStore() : super(atSign);

  final Map<String, DateTime> putAt = {};

  @override
  Future<AtMetaData?> getMeta(String key) async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    return super.getMeta(key);
  }

  @override
  Future<int?> put(String key, AtData value,
      {bool skipCommit = false, assertedTimestamps}) {
    putAt[key] = DateTime.now();
    return super.put(key, value,
        skipCommit: skipCommit, assertedTimestamps: assertedTimestamps);
  }
}

class _SlowStorage extends InMemoryAtClientStorage {
  _SlowStorage() : super(atSign: atSign, closedByClient: true);

  @override
  final _SlowStore keyStore = _SlowStore();

  @override
  final AtSyncQueue syncQueue = memorySyncQueue(atSign);

  @override
  Future<void> openBackend() async {}

  @override
  Future<void> closeBackend() async {
    await syncQueue.close();
    await keyStore.close();
  }
}

void main() {
  AtSignLogger.root_level = 'shout';

  for (final route in everyRoute) {
    group(route.name, () {
      test('A lifetime counts from the call', () async {
        final rig = await Rig.open();
        final key = route.key('lifetime')..metadata.ttl = hour.inMilliseconds;

        final call = await Call.of(() => rig.put(route, key));

        final stated = await rig.written(route, key);
        expect(stated.expiresAt, call.instant(hour),
            reason: 'a lifetime is stated as an expiry an hour after the '
                'call; the write stated $stated');
        expect(stated.ttl, hour.inMilliseconds,
            reason: 'the lifetime is stated too; the write stated $stated');
        expect(stated.availableAt, isNull,
            reason: 'a write that names no start states none; the write '
                'stated $stated');
      });

      test('A delay and a lifetime', () async {
        final rig = await Rig.open();
        final key = route.key('delayed')
          ..metadata.ttb = hour.inMilliseconds
          ..metadata.ttl = hour.inMilliseconds;

        final call = await Call.of(() => rig.put(route, key));

        final stated = await rig.written(route, key);
        expect(stated.availableAt, call.instant(hour),
            reason: 'the start is stated an hour after the call; the write '
                'stated $stated');
        expect(stated.expiresAt, call.instant(hour * 2),
            reason: 'the lifetime counts from the start the same write names; '
                'the write stated $stated');
        expect((stated.ttl, stated.ttb),
            (hour.inMilliseconds, hour.inMilliseconds),
            reason: 'the delay and the lifetime are stated too; the write '
                'stated $stated');
      });

      test('The call\'s time is stated', () async {
        final rig = await Rig.open();
        final key = route.key('stamped');

        final call = await Call.of(() => rig.put(route, key));

        final stated = await rig.written(route, key);
        expect(stated.updatedAt, call.instant(),
            reason: 'every write states updatedAt as the instant of the call; '
                'the write stated $stated');
        if (route.remote) {
          expect(stated.createdAt, isNull,
              reason: 'a write sent to the atServer states no createdAt; the '
                  'write stated $stated');
        } else {
          expect(stated.createdAt, call.instant(),
              reason: 'a record the device held none of is stored as created '
                  'at the call; it holds $stated');
        }
        expect((stated.ttl, stated.ttb, stated.expiresAt, stated.availableAt),
            (null, null, null, null),
            reason: 'a write that names no time states none; the write stated '
                '$stated');
      });
    });

    if (!route.remote) {
      group('${route.name}, over a record that has expired', () {
        test('The call\'s time is stated', () async {
          final rig = await Rig.open();
          await rig.seed(
              route,
              'lapsed',
              Held(
                  ttl: hour.inMilliseconds,
                  expiresAt: fromNow(-hour),
                  createdAt: fromNow(-hour * 48)));
          final key = route.key('lapsed');

          final call = await Call.of(() => rig.put(route, key));

          final stored = await rig.stored(key);
          expect(stored.updatedAt, call.instant(),
              reason: 'every write states updatedAt as the instant of the '
                  'call; the device holds $stored');
          expect(stored.createdAt, call.instant(),
              reason: 'a write that finds no live record for the key creates '
                  'it at the call; the device holds $stored');
        });
      });
    }

    group('${route.name}, expiresAt alone', () {
      test('A stated expiry or start is carried', () async {
        final rig = await Rig.open();
        final expiry = fromNow(hour * 3);
        final key = route.key('expiring')..metadata.expiresAt = expiry;

        final call = await Call.of(() => rig.put(route, key));

        final stated = await rig.written(route, key);
        expect(stated.expiresAt, expiry,
            reason: 'the stated expiry is carried; the write stated $stated');
        expect(stated.ttl, call.millisUntil(expiry),
            reason: 'the lifetime is worked out from the stated expiry; the '
                'write stated $stated');
        expect((stated.ttb, stated.availableAt), (null, null),
            reason: 'a write that names no start states none; the write '
                'stated $stated');
      });
    });

    group('${route.name}, availableAt alone', () {
      test('A stated expiry or start is carried', () async {
        final rig = await Rig.open();
        final start = fromNow(hour);
        final key = route.key('starting')..metadata.availableAt = start;

        final call = await Call.of(() => rig.put(route, key));

        final stated = await rig.written(route, key);
        expect(stated.availableAt, start,
            reason: 'the stated start is carried; the write stated $stated');
        expect(stated.ttb, call.millisUntil(start),
            reason: 'the delay is worked out from the stated start; the write '
                'stated $stated');
        expect((stated.ttl, stated.expiresAt), (null, null),
            reason: 'a write that names no expiry states none; the write '
                'stated $stated');
      });
    });

    group('${route.name}, ttl alone', () {
      test('The caller\'s times are not changed', () async {
        final rig = await Rig.open();
        final key = route.key('repeated')..metadata.ttl = hour.inMilliseconds;
        void unchanged() => expect((
              key.metadata.ttl,
              key.metadata.ttb,
              key.metadata.expiresAt,
              key.metadata.availableAt
            ), (
              hour.inMilliseconds,
              null,
              null,
              null
            ),
                reason: 'a put leaves the caller\'s ttl, ttb, expiresAt and '
                    'availableAt as they were');

        await rig.put(route, key, 'once');
        unchanged();
        // NOTE: keeps the two calls' instants apart, so the second write's
        // expiry cannot pass for the first's.
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final second = await Call.of(() => rig.put(route, key, 'twice'));
        unchanged();

        final stated = await rig.written(route, key);
        expect(stated.expiresAt, second.instant(hour),
            reason: 'the second put states an expiry an hour after its own '
                'call; the write stated $stated');
      });
    });

    group('${route.name}, expiresAt held', () {
      test('The caller\'s times are not changed', () async {
        final rig = await Rig.open();
        final expiry = fromNow(hour * 3);
        final key = route.key('repeated')..metadata.expiresAt = expiry;
        void unchanged() => expect((
              key.metadata.ttl,
              key.metadata.ttb,
              key.metadata.expiresAt,
              key.metadata.availableAt
            ), (
              null,
              null,
              expiry,
              null
            ),
                reason: 'a put leaves the caller\'s ttl, ttb, expiresAt and '
                    'availableAt as they were');

        await rig.put(route, key, 'once');
        unchanged();
        await rig.put(route, key, 'twice');
        unchanged();

        final stated = await rig.written(route, key);
        expect(stated.expiresAt, expiry,
            reason: 'the second put states the same expiry; the write stated '
                '$stated');
      });
    });
  }

  for (final expiryStated in [true, false]) {
    final field = expiryStated ? 'expiresAt' : 'availableAt';
    group('local: key, $field alone', () {
      test('A stated expiry or start is carried', () async {
        final rig = await Rig.open();
        final time = fromNow(hour * 3);
        final key = AtKey.local('kept', atSign, namespace: namespace).build();
        if (expiryStated) {
          key.metadata.expiresAt = time;
        } else {
          key.metadata.availableAt = time;
        }

        final call = await Call.of(() => rig.put(deviceWrite, key));

        final stored = await rig.stored(key);
        expect(expiryStated ? stored.expiresAt : stored.availableAt, time,
            reason: 'the stated $field is stored; the device holds $stored');
        expect(expiryStated ? stored.ttl : stored.ttb, call.millisUntil(time),
            reason: 'the relative time is worked out from the stated $field; '
                'the device holds $stored');
      });
    });
  }

  group('device write, on a store slow to take it', () {
    test('The call\'s time is stated', () async {
      final storage = _SlowStorage();
      final rig = await Rig.open(storage: storage);
      final key = deviceWrite.key('slow');

      await rig.put(deviceWrite, key);

      final stored = await rig.stored(key);
      final reached = storage.keyStore.putAt[key.toString()]!;
      expect(
          stored.updatedAt!
              .isBefore(reached.subtract(const Duration(milliseconds: 50))),
          isTrue,
          reason: 'updatedAt is the instant of the call, not of the store '
              'taking the record, which was $reached; the device holds '
              '$stored');
      expect(stored.createdAt, stored.updatedAt,
          reason: 'a record the write creates is created at the call; the '
              'device holds $stored');
    });
  });

  for (final (size, millis) in [
    ('10,000 years', 315360000000000),
    ('about 8.6e15 ms', 8640000000000000),
    ('the largest int', 9223372036854775807),
  ]) {
    for (final route in everyRoute.take(2)) {
      for (final field in ['ttl', 'ttb']) {
        group('${route.name}, a $field of $size', () {
          test('A lifetime or delay too long to state is refused', () async {
            final rig = await Rig.open();
            final key = route.key('endless');
            if (field == 'ttl') {
              key.metadata.ttl = millis;
            } else {
              key.metadata.ttb = millis;
            }

            await expectLater(
                rig.put(route, key),
                throwsA(isA<AtKeyException>().having(
                    (e) => e.message, 'message', contains('Invalid $field'))),
                reason: 'a $field that ends after the year 9999 is refused');
            expect(rig.updates.where((command) => command.contains('endless')),
                isEmpty,
                reason: 'a refused put sends the atServer nothing');
            final local = rig.client.getLocalSecondary()!;
            expect(await local.keyStore!.exists(key.toString()), isFalse,
                reason: 'a refused put stores nothing');
            expect(await local.peekSyncQueue(), isNot(contains(key.toString())),
                reason: 'a refused put queues nothing to push');
          });
        });
      }
    }
  }

  for (final (label, named, given) in [
    (
      'an expiresAt past the year 9999',
      'expiresAt',
      () => Metadata()..expiresAt = DateTime.utc(10000)
    ),
    (
      'an availableAt past the year 9999',
      'availableAt',
      () => Metadata()..availableAt = DateTime.utc(10000)
    ),
    (
      'a ttl beside an availableAt past the year 9999',
      'availableAt',
      () => Metadata()
        ..ttl = 1
        ..availableAt = DateTime.utc(10000)
    ),
  ]) {
    for (final route in everyRoute.take(2)) {
      group('${route.name}, $label', () {
        test('A lifetime or delay too long to state is refused', () async {
          final rig = await Rig.open();
          final key = route.key('endless');
          key.metadata
            ..ttl = given().ttl
            ..expiresAt = given().expiresAt
            ..availableAt = given().availableAt;

          await expectLater(
              rig.put(route, key),
              throwsA(isA<AtKeyException>().having(
                  (e) => e.message, 'message', contains('Invalid $named'))),
              reason: 'a $named after the year 9999 is refused, and named');
          expect(rig.updates.where((command) => command.contains('endless')),
              isEmpty,
              reason: 'a refused put sends the atServer nothing');
          final local = rig.client.getLocalSecondary()!;
          expect(await local.keyStore!.exists(key.toString()), isFalse,
              reason: 'a refused put stores nothing');
          expect(await local.peekSyncQueue(), isNot(contains(key.toString())),
              reason: 'a refused put queues nothing to push');
        });
      });
    }
  }
}
