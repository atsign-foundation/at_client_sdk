/// Catalogue: features/at_client/sync_pull_keeps_times.feature
library;

import 'package:at_client/at_client.dart';
import 'package:at_client/src/service/sync_service_impl.dart';
import 'package:test/test.dart';

import 'test_utils/recorded_logs.dart';
import 'test_utils/sync_device.dart';
import 'write_times/write_times_rig.dart';

void main() {
  AtSignLogger.root_level = 'shout';
  setUpAll(registerSyncDeviceFallbacks);

  for (final MapEntry(key: store, value: storageIn) in syncStores.entries) {
    group(store, () {
      late SyncDevice device;

      setUp(() async => device = await SyncDevice.open(storageIn));

      test('A pulled record keeps the atServer\'s times', () async {
        final createdAt = fromNow(-day * 2);
        final updatedAt = fromNow(-day);
        final availableAt = fromNow(-hour);
        final expiresAt = fromNow(day);
        final key = deviceWrite.key('k');
        device.server.holds(key,
            ttl: day * 7,
            ttb: const Duration(seconds: 30),
            createdAt: createdAt,
            updatedAt: updatedAt,
            availableAt: availableAt,
            expiresAt: expiresAt);

        await device.round();

        final stored = await device.rig.stored(key);
        expect((
          stored.createdAt,
          stored.updatedAt,
          stored.availableAt,
          stored.expiresAt
        ), (
          createdAt,
          updatedAt,
          availableAt,
          expiresAt
        ),
            reason: 'the device holds the times the entry states; it holds '
                '$stored');
      });

      test('A record that is already available is not hidden again', () async {
        final key = deviceWrite.key('k');
        device.server.holds(key,
            ttb: const Duration(seconds: 30),
            availableAt: fromNow(-const Duration(minutes: 30)));

        await device.round();

        expect((await device.rig.client.get(key)).value, serverValue);
      });

      test('A pulled copy expires when the atServer\'s does', () async {
        final expiresAt = fromNow(const Duration(minutes: 1));
        final key = deviceWrite.key('k');
        device.server.holds(key, ttl: hour, expiresAt: expiresAt);

        await device.round();

        expect((await device.rig.stored(key)).expiresAt, expiresAt);
      });

      test('A device\'s own write, pulled back, is not taken away', () async {
        const startDelay = Duration(milliseconds: 200);
        final client = device.rig.client;
        final deleted = <AtKey>[];
        final events = client.dataEvents.listen((event) {
          if (event is DataDeleted) deleted.add(event.key);
        });
        addTearDown(events.cancel);
        final key = deviceWrite.key('k')
          ..metadata.ttb = startDelay.inMilliseconds;
        await device.rig.put(deviceWrite, key);
        final written = await device.rig.stored(key);
        await device.round();
        expect(device.server.pushed, hasLength(1),
            reason: 'the premise: the write was pushed');
        await Future<void>.delayed(startDelay * 2);
        expect((await client.get(deviceWrite.key('k'))).value, 'the value',
            reason: 'the premise: k is available on the device');
        expect(device.pulled, isNot(contains(key.toString())),
            reason: 'the premise: k has not been pulled back yet');

        await device.round();
        await client.pendingEmissions;
        await Future<void>.delayed(Duration.zero);

        expect(device.pulled, contains(key.toString()),
            reason: 'the premise: the round pulled k back');
        expect((await device.rig.stored(key)).availableAt, written.availableAt);
        expect((await client.get(deviceWrite.key('k'))).value, 'the value');
        expect(deleted.map((deletedKey) => deletedKey.toString()),
            isNot(contains(key.toString())));
      });

      test('Editing a pulled record does not lengthen its life', () async {
        final left = day * 6;
        final key = deviceWrite.key('k');
        device.server.holds(key, ttl: day * 7, expiresAt: fromNow(left));
        await device.round();
        expect((await device.rig.client.get(key)).value, serverValue,
            reason: 'the premise: the device pulled k');

        await device.rig.put(deviceWrite, key, 'a new value');
        await device.round();

        final ttl =
            RegExp(r':ttl:(\d+)').firstMatch(device.server.pushed.single);
        expect(
            int.parse(ttl![1]!),
            inInclusiveRange((left - const Duration(minutes: 1)).inMilliseconds,
                left.inMilliseconds),
            reason: 'the push states what is left of the record\'s life');
      });

      test('Control: a pull replaces, it does not keep', () async {
        final held =
            Held(ttl: (day * 7).inMilliseconds, expiresAt: fromNow(day));
        final key = deviceWrite.key('k');
        await device.rig.seed(deviceWrite, 'k', held);
        expect((await device.rig.stored(key)).expiresAt, held.expiresAt,
            reason: 'the premise: the device\'s k expires');
        device.server.holds(key);

        await device.round();

        expect((await device.rig.client.get(key)).value, serverValue,
            reason: 'the premise: the device pulled k');
        expect((await device.rig.stored(key)).expiresAt, isNull);
      });

      test('A pulled record with no start delay is available at once',
          () async {
        final client = device.rig.client;
        final key = deviceWrite.key('k');
        final held = deviceWrite.key('held');
        await device.rig.seed(deviceWrite, 'held', Held());
        await client.pendingEmissions;
        final deleted = <AtKey>[];
        final events = client.dataEvents.listen((event) {
          if (event is DataDeleted) deleted.add(event.key);
        });
        addTearDown(events.cancel);
        final ahead = fromNow(const Duration(seconds: 2));
        for (final pulled in [key, held]) {
          device.server.holds(pulled, ttb: Duration.zero, availableAt: ahead);
        }

        await device.round();
        await client.pendingEmissions;
        await Future<void>.delayed(Duration.zero);

        for (final name in ['k', 'held']) {
          expect((await client.get(deviceWrite.key(name))).value, serverValue,
              reason: '$name is available at once');
          expect((await device.rig.stored(deviceWrite.key(name))).availableAt,
              isNull,
              reason: '$name has no start delay');
        }
        expect(deleted, isEmpty);
      });

      test('A time that does not parse is ignored', () async {
        final expiry = deviceWrite.key('expiry');
        final start = deviceWrite.key('start');
        device.server.holdsStating(expiry,
            {'ttl': '${hour.inMilliseconds}', 'expiresAt': 'not a time'});
        device.server.holdsStating(start, {'availableAt': 'null'});

        final pull = await Call.of(device.round);

        for (final name in ['expiry', 'start']) {
          expect((await device.rig.client.get(deviceWrite.key(name))).value,
              serverValue,
              reason: '$name is stored with its value');
        }
        expect((await device.rig.stored(expiry)).expiresAt, pull.instant(hour),
            reason: 'the ttl counts from the pull');
        expect((await device.rig.stored(start)).availableAt, isNull);
      });

      test('An entry with a ttl and no expiresAt counts from the pull',
          () async {
        final key = deviceWrite.key('k');
        device.server.holdsStating(key, {'ttl': '${hour.inMilliseconds}'});

        final pull = await Call.of(device.round);

        expect((await device.rig.stored(key)).expiresAt, pull.instant(hour));
      });

      test('A pulled entry that has already expired is not stored', () async {
        final key = deviceWrite.key('k');
        final events = await device.eventsOf(key);
        device.server.holds(key,
            ttl: hour, expiresAt: fromNow(-const Duration(minutes: 1)));

        final round = await device.round();

        expect(device.pulled, contains(key.toString()),
            reason: 'the premise: the round pulled k');
        expect(round.keyInfoList!.map((info) => info.key),
            contains(key.toString()),
            reason: 'the premise: applying the entry did not throw');
        final local = device.rig.client.getLocalSecondary()!;
        expect(await local.keyStore!.exists(key.toString()), isFalse);
        await expectLater(device.rig.client.get(deviceWrite.key('k')),
            throwsA(isA<AtKeyNotFoundException>()));
        expect(await device.settled(events), isEmpty);
        expect(await local.peekSyncQueue(), isEmpty);
      });

      test('A pulled entry that has already expired removes the device\'s copy',
          () async {
        final key = deviceWrite.key('k');
        await device.rig.seed(deviceWrite, 'k', Held(expiresAt: fromNow(day)));
        final events = await device.eventsOf(key);
        device.server.holds(key,
            ttl: hour, expiresAt: fromNow(-const Duration(minutes: 1)));

        await device.round();

        final local = device.rig.client.getLocalSecondary()!;
        expect(await local.keyStore!.exists(key.toString()), isFalse);
        expect(
            (await device.settled(events)).map((event) =>
                (event.runtimeType, event is DataDeleted && event.wasExpired)),
            [(DataDeleted, true)]);
        expect(await local.peekSyncQueue(), isEmpty);
      });

      test('Control: a pulled entry that has not yet expired is stored',
          () async {
        final expiresAt = fromNow(const Duration(minutes: 1));
        final key = deviceWrite.key('k');
        final events = await device.eventsOf(key);
        device.server.holds(key, ttl: hour, expiresAt: expiresAt);

        await device.round();

        expect((await device.rig.stored(key)).expiresAt, expiresAt);
        expect((await device.rig.client.get(deviceWrite.key('k'))).value,
            serverValue);
        expect((await device.settled(events)).map((event) => event.runtimeType),
            [DataUpdated]);
      });
    });
  }

  test('A time that does not parse is warned of by its field, never its value',
      () {
    final logs = RecordedLogs()..installOn(level: 'warning');

    SyncServiceImpl.setMetadataFromCommitEntry(Metadata(), {
      'atKey': 'k.wavi@alice',
      'value': 'the record value',
      'commitId': 7,
      'metadata': {'expiresAt': 'the bad value'},
    });

    expect(logs.at('WARNING'), [
      allOf(contains('expiresAt'), isNot(contains('the bad value')),
          isNot(contains('the record value')))
    ]);
  });
}
