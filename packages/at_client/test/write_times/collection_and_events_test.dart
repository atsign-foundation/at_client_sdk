/// Catalogue: features/at_client/write_carries_times.feature
library;

import 'package:at_client/at_client.dart';
import 'package:at_commons/at_builders.dart';
import 'package:test/test.dart';

import '../test_utils/virtual_timers.dart';
import 'write_times_rig.dart';

void main() {
  AtSignLogger.root_level = 'shout';

  for (final preference in RemoteLocalPref.values) {
    final remote = preference == RemoteLocalPref.remoteOnly;
    group(remote ? 'remote route' : 'device write', () {
      test('An item expires at its stated time', () async {
        final rig = await Rig.open(remoteLocalPref: preference);
        addTearDown(clearFactoriesForTest);
        const itemNamespace = 'notes.wavi';
        final items = await rig.client.collection<String>(
            itemNamespace, const Duration(days: 1),
            eventSource: EventSource.data);
        final available = fromNow(hour);
        final expiry = fromNow(hour * 2);

        final item = await items.create(
            obj: 'a note', availableAt: available, expiresAt: expiry);

        final key = AtKey.fromString('${item.id}.$itemNamespace$atSign');
        final stated = remote ? rig.sent(key) : await rig.stored(key);
        expect(stated.expiresAt, expiry,
            reason: 'the record expires when the item was stated to; the '
                'write stated $stated');
        expect(stated.ttl, expiry.difference(available).inMilliseconds,
            reason: 'the lifetime counts from the item\'s start, and today\'s '
                'push sends only ttl and ttb; the write stated $stated');
      });
    });
  }

  group('device write', () {
    test('A write that states a start time ahead announces nothing until then',
        () async {
      final rig = await Rig.open();
      final announced = <String>[];
      final events = rig.client.dataEvents.listen((event) {
        if (event is DataUpdated) announced.add(event.key.toString());
      });
      addTearDown(events.cancel);
      Future<void> put(AtKey key) async {
        await rig.put(deviceWrite, key);
        await rig.client.pendingEmissions;
        await Future<void>.delayed(Duration.zero);
      }

      final visible = deviceWrite.key('visible');
      await put(visible);
      expect(announced, contains(visible.toString()),
          reason: 'the premise: the listener hears a write that is visible');

      final later = deviceWrite.key('later')
        ..metadata.availableAt = fromNow(hour);
      await put(later);

      expect(announced, isNot(contains(later.toString())),
          reason: 'no update is announced before the stated start');
    });

    test('A record whose stated start arrives is announced then', () async {
      final rig = await Rig.open();
      final announced = <String>[];
      final events = rig.client.dataEvents.listen((event) {
        if (event is DataUpdated) announced.add(event.key.toString());
      });
      addTearDown(events.cancel);
      final clock = VirtualTimers(holds: (duration) => duration > hour ~/ 2);
      final key = deviceWrite.key('soon')..metadata.availableAt = fromNow(hour);

      await clock.run(() => rig.put(deviceWrite, key));
      await pumpEventQueue();

      expect(announced, isEmpty,
          reason: 'it is not announced before its stated start');
      expect(clock.held, hasLength(1),
          reason: 'the write arms a timer for its start');

      // NOTE: the sweep reads the wall clock, which firing a held timer does
      // not move, so the stored start is moved into the past instead.
      final keyStore = rig.client.getLocalSecondary()!.keyStore!;
      final data = (await keyStore.get(key.toString()))!;
      data.metaData!.availableAt = fromNow(-hour);
      await keyStore.restore(key.toString(), data);
      clock.held.single.fire();
      await pumpEventQueue();

      expect(announced, [key.toString()],
          reason: 'the record is announced once when its stated start '
              'arrives, with no other write to prompt it');
    });

    for (final (kind, key, shouldEncrypt) in [
      (
        'a PublicKey',
        () => PublicKey()
          ..key = 'typed'
          ..namespace = namespace
          ..sharedBy = atSign,
        true
      ),
      (
        'a SelfKey',
        () => SelfKey()
          ..key = 'typed'
          ..namespace = namespace
          ..sharedBy = atSign,
        true
      ),
      (
        'a SharedKey',
        () => SharedKey()
          ..key = 'typed'
          ..namespace = namespace
          ..sharedBy = atSign
          ..sharedWith = '@bob',
        false
      ),
    ]) {
      group(kind, () {
        test('A write\'s event names the key the app passed', () async {
          final rig = await Rig.open();
          final events = <DataEvent>[];
          final subscription = rig.client.dataEvents.listen(events.add);
          addTearDown(subscription.cancel);
          final written = key();
          final options = PutRequestOptions()..shouldEncrypt = shouldEncrypt;
          Future<void> settle() async {
            await rig.client.pendingEmissions;
            await Future<void>.delayed(Duration.zero);
          }

          await rig.client
              .put(written, 'the value', putRequestOptions: options);
          await settle();
          await rig.client.putMeta(written);
          await settle();
          written.metadata.availableAt = fromNow(hour);
          await rig.client
              .put(written, 'the value', putRequestOptions: options);
          await settle();

          expect([for (final event in events) event.runtimeType],
              [DataUpdated, DataUpdated, DataDeleted],
              reason: 'the premise: a put, a putMeta and a put that takes the '
                  'record out of view');
          for (final event in events) {
            expect(event.key, written,
                reason: 'the event\'s key equals the one the app passed');
          }
        });
      });
    }

    test('A record pulled by sync is stored with the store\'s own times',
        () async {
      final rig = await Rig.open();
      final stale = fromNow(-hour * 24);
      final key = deviceWrite.key('held')
        ..metadata.updatedAt = stale
        ..metadata.expiresAt = fromNow(hour);

      await rig.client.getLocalSecondary()!.executeVerb(
          UpdateVerbBuilder()
            ..atKey = key
            ..value = 'the value',
          cameFromServer: true);

      final stored = await rig.stored(key);
      expect(stored.updatedAt!.isAfter(stale), isTrue,
          reason: 'the times on a record the atServer sends are not asserted; '
              'the device holds $stored');
      expect(stored.expiresAt, isNull,
          reason: 'the times on a record the atServer sends are not asserted; '
              'the device holds $stored');
    });

    test('A write\'s event names the key the app passed', () async {
      final rig = await Rig.open();
      final events = <DataEvent>[];
      final subscription = rig.client.dataEvents.listen(events.add);
      addTearDown(subscription.cancel);
      final key = deviceWrite.key('twice')..metadata.ttl = hour.inMilliseconds;

      await Future.wait(
          [rig.put(deviceWrite, key, 'one'), rig.put(deviceWrite, key, 'two')]);
      await rig.client.pendingEmissions;
      await Future<void>.delayed(Duration.zero);

      expect(events, hasLength(2),
          reason: 'the premise: each put of the key is announced');
      expect(
          [for (final event in events) identical(event.key, key)], [true, true],
          reason: 'two puts of one key object under way at once each name it');
      expect((
        key.metadata.ttl,
        key.metadata.expiresAt
      ), (
        hour.inMilliseconds,
        null
      ), reason: 'the caller\'s times are left as they were');
    });
  });
}
