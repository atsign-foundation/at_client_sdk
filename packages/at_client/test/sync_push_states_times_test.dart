/// Catalogue: features/at_client/sync_push_states_times.feature
library;

import 'package:at_client/at_client.dart';
import 'package:test/test.dart';

import 'test_utils/sync_device.dart';
import 'write_times/write_times_rig.dart';

const directWrite = Route('remote encrypted', remote: true);

/// The expiry, start and updated time fields [stated] names.
Set<String> timeFields(Stated stated) => {
      if (stated.ttl != null) 'ttl',
      if (stated.ttb != null) 'ttb',
      if (stated.expiresAt != null) 'expiresAt',
      if (stated.availableAt != null) 'availableAt',
      if (stated.updatedAt != null) 'updatedAt',
    };

void main() {
  AtSignLogger.root_level = 'shout';
  setUpAll(registerSyncDeviceFallbacks);

  for (final MapEntry(key: store, value: storageIn) in syncStores.entries) {
    group(store, () {
      late SyncDevice device;

      setUp(() async => device = await SyncDevice.open(storageIn));

      test('A late push does not move the times', () async {
        final key = deviceWrite.key('k')
          ..metadata.ttl = hour.inMilliseconds
          ..metadata.ttb = 60000;
        await device.rig.put(deviceWrite, key);
        final stored = await device.rig.stored(key);
        await Future<void>.delayed(const Duration(milliseconds: 100));

        await device.round();

        final pushed = statedBy(device.server.pushed.single);
        expect((pushed.updatedAt, pushed.availableAt, pushed.expiresAt),
            (stored.updatedAt, stored.availableAt, stored.expiresAt),
            reason: 'the push states the times the device holds; it sent '
                '${device.server.pushed.single}');
        expect([pushed.updatedAt, pushed.availableAt, pushed.expiresAt],
            everyElement(isNotNull));
      });

      test('A synced write states what a direct write states', () async {
        const delay = Duration(minutes: 1);
        for (final (name, ttb) in [('both', delay), ('ttl', null)]) {
          AtKey written() => deviceWrite.key(name)
            ..metadata.ttl = hour.inMilliseconds
            ..metadata.ttb = ttb?.inMilliseconds;

          final local =
              await Call.of(() => device.rig.put(deviceWrite, written()));
          await device.round();
          final synced = statedBy(device.server.pushed.last);
          final direct =
              await Call.of(() => device.rig.put(directWrite, written()));
          final sent = device.rig.sent(written());

          expect(timeFields(synced), timeFields(sent), reason: name);
          expect((synced.ttl, synced.ttb), (sent.ttl, sent.ttb), reason: name);
          for (final (stated, call) in [(synced, local), (sent, direct)]) {
            final start = ttb ?? Duration.zero;
            expect(stated.updatedAt, call.instant(), reason: name);
            expect(
                stated.availableAt, ttb == null ? isNull : call.instant(start),
                reason: name);
            expect(stated.expiresAt, call.instant(start + hour), reason: name);
          }
        }
      });

      test('Control: a write that names no time pushes no expiry and no start',
          () async {
        await device.rig.seed(deviceWrite, 'k', Held());

        await device.rig.put(deviceWrite, deviceWrite.key('k'), 'a new value');
        await device.round();

        expect(
            timeFields(statedBy(device.server.pushed.single)), {'updatedAt'});
      });

      test('Control: removing an expiry reaches the atServer', () async {
        final key = deviceWrite.key('k');
        device.server.holds(key, ttl: day * 7, expiresAt: fromNow(day));
        await device.round();
        expect((await device.rig.stored(key)).expiresAt, isNotNull,
            reason: 'the premise: k expires on both sides');

        final never = deviceWrite.key('k')..metadata.neverExpire();
        await device.rig.put(deviceWrite, never, 'a new value');
        await device.round();

        final pushed = statedBy(device.server.pushed.single);
        expect((pushed.ttl, pushed.expiresAt), (0, null));
        expect(device.server.metadataOf(key), isNot(contains('expiresAt')));
      });

      test(
          'A device\'s own write survives its pull-back, whatever its clock '
          'says', () async {
        device.server.behind = const Duration(minutes: 2);
        final key = deviceWrite.key('k')..metadata.ttl = 60000;
        await device.rig.put(deviceWrite, key);
        final written = await device.rig.stored(key);
        await device.round();
        expect(device.pulled, isEmpty,
            reason: 'the premise: k has not been pulled back yet');
        final events = await device.eventsOf(key);

        await device.round();

        expect(device.pulled, contains(key.toString()),
            reason: 'the premise: the round pulled k back');
        expect((await device.rig.stored(key)).expiresAt, written.expiresAt);
        expect((await device.rig.client.get(deviceWrite.key('k'))).value,
            'the value');
        expect(
            (await device.settled(events)).whereType<DataDeleted>(), isEmpty);
      });

      test(
          'A device\'s own write with a start delay is not hidden by its '
          'pull-back', () async {
        const startDelay = Duration(milliseconds: 200);
        final key = deviceWrite.key('k')
          ..metadata.ttb = startDelay.inMilliseconds;
        await device.rig.put(deviceWrite, key);
        final written = await device.rig.stored(key);
        await Future<void>.delayed(startDelay * 2);
        await device.round();
        expect(device.pulled, isEmpty,
            reason: 'the premise: k has not been pulled back yet');
        expect((await device.rig.client.get(deviceWrite.key('k'))).value,
            'the value',
            reason: 'the premise: k is available on the device');
        final events = await device.eventsOf(key);

        await device.round();

        expect(device.pulled, contains(key.toString()),
            reason: 'the premise: the round pulled k back');
        expect((await device.rig.stored(key)).availableAt, written.availableAt);
        expect((await device.rig.client.get(deviceWrite.key('k'))).value,
            'the value');
        expect(
            (await device.settled(events)).whereType<DataDeleted>(), isEmpty);
      });

      test('A record created on this device is pushed with its creation time',
          () async {
        final key = deviceWrite.key('k');
        final created = await Call.of(() => device.rig.put(deviceWrite, key));
        final stored = await device.rig.stored(key);

        await device.round();

        final pushed = statedBy(device.server.pushed.single);
        expect(pushed.createdAt, stored.createdAt);
        expect(pushed.createdAt, created.instant());
      });

      test('Control: an edit of an existing record pushes no creation time',
          () async {
        final held = Held();
        await device.rig.seed(deviceWrite, 'k', held);
        final key = deviceWrite.key('k');

        await device.rig.put(deviceWrite, key, 'a new value');
        await device.round();

        expect((await device.rig.stored(key)).createdAt, held.createdAt,
            reason: 'the premise: the device kept the creation time');
        expect(statedBy(device.server.pushed.single).createdAt, isNull);
      });

      test('A putMeta push is unchanged', () async {
        final key = deviceWrite.key('k')
          ..metadata.ttl = hour.inMilliseconds
          ..metadata.ttb = 60000;
        await device.rig.put(deviceWrite, key);
        await device.round();

        // ignore: deprecated_member_use_from_same_package
        await device.rig.client.putMeta(key);
        await device.round();

        const prefix = 'update:meta:k.wavi@alice:';
        final command = device.server.pushed.last;
        expect(command, startsWith(prefix));
        final parts = command.substring(prefix.length).split(':');
        expect([for (var i = 0; i < parts.length; i += 2) parts[i]],
            ['ttl', 'ttb', 'isEncrypted', 'ivNonce', 'appMetadata']);
      });
    });
  }
}
