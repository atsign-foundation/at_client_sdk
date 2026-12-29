/// Catalogue: features/at_client/write_carries_times.feature
library;

import 'package:at_client/at_client.dart';
import 'package:test/test.dart';

import 'write_times_rig.dart';

void main() {
  AtSignLogger.root_level = 'shout';

  final sentinelCreated = DateTime.utc(2001, 2, 3, 4, 5, 6);
  final sentinelUpdated = DateTime.utc(2002, 3, 4, 5, 6, 7);

  PutRequestOptions toAtServer() =>
      PutRequestOptions()..useRemoteAtServer = true;

  for (final route in everyRoute.take(3)) {
    group('putMeta, ${route.name}', () {
      test('Times a get left for createdAt and updatedAt are not sent',
          () async {
        final rig = await Rig.open();
        final held = Held();
        final key = await rig.readBack(route, 'stamps', held);
        key.metadata
          ..ttr = -1
          ..createdAt = sentinelCreated
          ..updatedAt = sentinelUpdated;

        final call = await Call.of(() => rig.client.putMeta(key,
            putRequestOptions: route.remote ? toAtServer() : null));

        final stated = await rig.written(route, key);
        expect(stated.updatedAt, call.instant(),
            reason: 'the SDK states updatedAt as the instant of the call, '
                'whatever the key holds; the write stated $stated');
        if (route.remote) {
          expect(stated.createdAt, isNull,
              reason: 'a write sent to the atServer states no createdAt; the '
                  'write stated $stated');
        } else {
          expect(stated.createdAt, held.createdAt,
              reason: 'a write over a record the device holds leaves its '
                  'createdAt as it was; the device holds $stated');
        }
      });
    });
  }

  test('putMeta on the remote route', () async {
    final route = everyRoute[1];
    final rig = await Rig.open();
    final held =
        Held(ttl: (hour * 24).inMilliseconds, expiresAt: fromNow(hour * 3));
    final key = await rig.readBack(route, 'public_record', held);

    final call = await Call.of(
        () => rig.client.putMeta(key, putRequestOptions: toAtServer()));

    final stated = rig.sent(key);
    expect(rig.updates.last, startsWith('update:meta:public:'),
        reason: 'the premise: the command read is the metadata update');
    expect(stated.expiresAt, held.expiresAt,
        reason: 'the record\'s expiry is stated; the command stated $stated');
    expect(stated.updatedAt, call.instant(),
        reason: 'updatedAt is the instant of the call; the command stated '
            '$stated');
    expect(stated.ttl, call.millisUntil(held.expiresAt!),
        reason: 'the lifetime is worked out from the expiry; the command '
            'stated $stated');
  });

  test('putMeta keeps an encrypted record readable', () async {
    final route = everyRoute[2];
    final rig = await Rig.open();
    final key = await rig.readBack(route, 'sealed', Held());
    expect(key.metadata.isEncrypted, isTrue,
        reason: 'the premise: the record is encrypted');
    final ivNonce = key.metadata.ivNonce;
    key.metadata.ttr = 3600;

    await rig.client.putMeta(key, putRequestOptions: toAtServer());

    expect(rig.updates.last, startsWith('update:meta:'),
        reason: 'the premise: the metadata update reached the atServer');
    final read = await rig.client.get(route.key('sealed'),
        getRequestOptions: GetRequestOptions()..useRemoteAtServer = true);
    expect(read.value, 'first value',
        reason: 'a metadata update leaves the value readable');
    // NOTE: a legacy value still opens when flagged unencrypted, so the get
    // alone would not notice the flag being lost.
    expect(
        (read.metadata?.isEncrypted, read.metadata?.ivNonce), (true, ivNonce),
        reason: 'a metadata update leaves the value described as encrypted, '
            'so every reader decrypts it');
    expect(read.metadata?.ttr, 3600, reason: 'the metadata update took effect');
  });

  group('putMeta, device write', () {
    for (final expiryStated in [true, false]) {
      final field = expiryStated ? 'expiresAt' : 'availableAt';
      group('$field alone', () {
        test('A stated expiry or start is carried', () async {
          final rig = await Rig.open();
          await rig.put(deviceWrite, deviceWrite.key('held'));
          final time = fromNow(hour * 3);
          final key = deviceWrite.key('held')..metadata.ttr = -1;
          if (expiryStated) {
            key.metadata.expiresAt = time;
          } else {
            key.metadata.availableAt = time;
          }

          await rig.client.putMeta(key);

          final stored = await rig.stored(key);
          expect(expiryStated ? stored.expiresAt : stored.availableAt, time,
              reason: 'the stated $field is stored; the device holds $stored');
        });
      });
    }

    test('Putting a key that was read does not extend its life', () async {
      final rig = await Rig.open();
      final available = fromNow(-hour * 2);
      final held = Held(
          ttb: hour.inMilliseconds,
          ttl: (hour * 24).inMilliseconds,
          availableAt: available,
          expiresAt: available.add(hour * 24));
      final key = await rig.readBack(deviceWrite, 'born', held);
      key.metadata.ttr = -1;

      await rig.client.putMeta(key);

      final stored = await rig.stored(key);
      expect((stored.availableAt, stored.expiresAt),
          (held.availableAt, held.expiresAt),
          reason: 'a key that was read keeps the start and the expiry it was '
              'read with; the device holds $stored');
    });
  });

  group('putMeta', () {
    for (final route in everyRoute.take(3)) {
      group(route.name, () {
        test('A put of a key whose stated expiry has passed is refused',
            () async {
          final rig = await Rig.open();
          final key = route.key('lapsed')
            ..metadata.expiresAt = fromNow(-const Duration(minutes: 1));

          await expectLater(
              rig.client.putMeta(key,
                  putRequestOptions: route.remote ? toAtServer() : null),
              throwsA(isA<AtKeyException>()
                  .having((e) => e.message, 'message', contains('expiresAt'))),
              reason: 'a put naming an expiry that has passed is refused');
          expect(rig.updates, isEmpty,
              reason: 'a refused write sends the atServer nothing');
          expect(
              await rig.client
                  .getLocalSecondary()!
                  .keyStore!
                  .exists(key.toString()),
              isFalse,
              reason: 'a refused write stores nothing');
        });
      });
    }
  });

  for (final remote in [true, false]) {
    group(remote ? 'putMeta, remote' : 'putMeta, device write', () {
      test(
          'A key renamed while its putMeta is under way is written under its '
          'first name', () async {
        final rig = await Rig.open();
        final key = deviceWrite.key('first');
        final written = key.toString();

        final writing = rig.client.putMeta(key,
            putRequestOptions: PutRequestOptions()..useRemoteAtServer = remote);
        key.key = 'second';
        await writing;

        if (remote) {
          expect(rig.updates.last, startsWith('update:meta:$written:'),
              reason: 'the command names the record the call was made for');
        } else {
          final held =
              await (await rig.client.getLocalSecondary()!.keyStore!.getKeys())
                  .toList();
          expect(held.where((name) => !name.startsWith('local:')), [written],
              reason: 'the device holds the record the call was made for');
        }
      });
    });
  }
}
