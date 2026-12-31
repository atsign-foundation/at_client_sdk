/// Catalogue: features/at_client/write_carries_times.feature
library;

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:test/test.dart';

import 'write_times_rig.dart';

void main() {
  AtSignLogger.root_level = 'shout';

  /// A record that became available two hours ago after an hour's delay, and
  /// lives a day from then.
  Held born() {
    final available = fromNow(-hour * 2);
    return Held(
        ttb: hour.inMilliseconds,
        ttl: (hour * 24).inMilliseconds,
        availableAt: available,
        expiresAt: available.add(hour * 24));
  }

  /// A record that expires in three hours.
  Held expiring() =>
      Held(ttl: (hour * 24).inMilliseconds, expiresAt: fromNow(hour * 3));

  final sentinelCreated = DateTime.utc(2001, 2, 3, 4, 5, 6);
  final sentinelUpdated = DateTime.utc(2002, 3, 4, 5, 6, 7);

  for (final route in everyRoute) {
    group(route.name, () {
      test('Putting a key that was read does not extend its life', () async {
        final rig = await Rig.open();
        final held = born();
        final key = await rig.readBack(route, 'born', held);

        final call = await Call.of(() => rig.put(route, key, 'second value'));

        final stated = await rig.written(route, key);
        expect((stated.availableAt, stated.expiresAt),
            (held.availableAt, held.expiresAt),
            reason: 'a key that was read keeps the start and the expiry it '
                'was read with; the write stated $stated');
        expect(stated.ttb, route.remote ? 0 : anyOf(isNull, 0),
            reason: 'a start that is not ahead leaves no delay; the write '
                'stated $stated');
        expect(stated.ttl, call.millisUntil(held.expiresAt!),
            reason: 'the lifetime is worked out from the expiry; the write '
                'stated $stated');
        if (!route.remote) {
          expect(await rig.client.getMeta(route.key('born')), isNotNull,
              reason: 'the record stays readable');
        }
      });

      test('expireAt after a read changes the expiry', () async {
        final rig = await Rig.open();
        final key = await rig.readBack(route, 'moved', expiring());
        final later = fromNow(hour * 48);
        key.metadata.expireAt(later);
        // NOTE: an expiry worked out from the ttl at the write, rather than
        // carried, then differs from the stated one.
        await Future<void>.delayed(const Duration(milliseconds: 20));

        final call = await Call.of(() => rig.put(route, key, 'second value'));

        final stated = await rig.written(route, key);
        expect(stated.expiresAt, later,
            reason: 'expireAt changes the expiry of a key that was read; the '
                'write stated $stated');
        expect(stated.ttl, call.millisUntil(later),
            reason: 'the lifetime is worked out from the new expiry; the '
                'write stated $stated');
      });

      test('Times a get left for createdAt and updatedAt are not sent',
          () async {
        final rig = await Rig.open();
        final held = Held();
        final key = await rig.readBack(route, 'stamps', held);
        key.metadata
          ..createdAt = sentinelCreated
          ..updatedAt = sentinelUpdated;

        final call = await Call.of(() => rig.put(route, key, 'second value'));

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

    if (!route.remote) {
      group('${route.name}, a record the device does not hold', () {
        test('Times a get left for createdAt and updatedAt are not sent',
            () async {
          final rig = await Rig.open();
          final key = route.key('elsewhere')
            ..metadata.createdAt = sentinelCreated
            ..metadata.updatedAt = sentinelUpdated;

          final call = await Call.of(() => rig.put(route, key));

          final stored = await rig.stored(key);
          expect(stored.createdAt, call.instant(),
              reason: 'the record this write creates on the device is created '
                  'at the call, whatever the key holds; the device holds '
                  '$stored');
          expect(stored.updatedAt, call.instant(),
              reason: 'updatedAt is the instant of the call, whatever the key '
                  'holds; the device holds $stored');
        });
      });
    }

    for (final (label, ttl) in [
      ('another ttl', const Duration(minutes: 1)),
      ('ttl 0', Duration.zero),
    ]) {
      group('${route.name}, $label', () {
        test('Changing only ttl after a read changes nothing', () async {
          final rig = await Rig.open();
          final held = expiring();
          final key = await rig.readBack(route, 'fixed', held);
          key.metadata.ttl = ttl.inMilliseconds;

          final call = await Call.of(() => rig.put(route, key, 'second value'));

          final stated = await rig.written(route, key);
          expect(stated.expiresAt, held.expiresAt,
              reason: 'setting ttl on a key that was read does not change its '
                  'expiry; expireAt and neverExpire do; the write stated '
                  '$stated');
          expect(stated.ttl, call.millisUntil(held.expiresAt!),
              reason: 'the lifetime sent is the one the expiry comes to, not '
                  'the changed ttl; the write stated $stated');
        });
      });
    }

    group(route.name, () {
      test(
          'A put of a key whose stated expiry is not after its stated start '
          'is refused', () async {
        final rig = await Rig.open();
        final key = route.key('empty')
          ..metadata.availableAt = fromNow(const Duration(hours: 2))
          ..metadata.expiresAt = fromNow(const Duration(hours: 1));

        await expectLater(
            rig.put(route, key),
            throwsA(isA<AtKeyException>()
                .having((e) => e.message, 'message', contains('expiresAt'))),
            reason: 'a put naming an expiry before its own start is refused');
        expect(
            rig.updates.where((command) => command.contains('empty')), isEmpty,
            reason: 'a refused put sends the atServer nothing');
        final local = rig.client.getLocalSecondary()!;
        expect(await local.keyStore!.exists(key.toString()), isFalse,
            reason: 'a refused put stores nothing');
        expect(await local.peekSyncQueue(), isNot(contains(key.toString())),
            reason: 'a refused put queues nothing to push');
      });
    });

    for (final (label, ttl) in [
      ('with the ttl a read left', hour.inMilliseconds),
      ('with no ttl', null),
    ]) {
      group('${route.name}, $label', () {
        test('A put of a key whose stated expiry has passed is refused',
            () async {
          final rig = await Rig.open();
          final key = route.key('lapsed')
            ..metadata.ttl = ttl
            ..metadata.expiresAt = fromNow(-const Duration(minutes: 1));

          await expectLater(
              rig.put(route, key),
              throwsA(isA<AtKeyException>()
                  .having((e) => e.message, 'message', contains('expiresAt'))),
              reason: 'a put naming an expiry that has passed is refused');
          expect(rig.updates.where((command) => command.contains('lapsed')),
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

  for (final route in everyRoute.take(3).where((r) => !r.public)) {
    group('${route.name}, on a client that mints a content key', () {
      test('A put of a key whose stated expiry has passed is refused',
          () async {
        final namespaceKey = await XWingKeyPair.generate();
        final ring = InMemoryNskeyKeyRing()
          ..seedKeypair(atSign, namespace,
              publicKey: namespaceKey.publicKeyBytes,
              privateKey: namespaceKey.privateKeyBytes);
        final rig = await Rig.open(
            posture: PqPosture.pqActive,
            crypto: CryptoConfig.nskey(keyRing: ring));
        Future<List<String>> contentKeyRecords() async => [
              ...rig.updates.where((command) => command.contains('.__ck.')),
              for (final key in await (await rig.client
                      .getLocalSecondary()!
                      .keyStore!
                      .getKeys())
                  .toList())
                if (key.contains('.__ck.')) key,
            ];
        final key = route.key('lapsed')
          ..metadata.expiresAt = fromNow(-const Duration(minutes: 1));

        await expectLater(rig.put(route, key), throwsA(isA<AtKeyException>()),
            reason: 'a put naming an expiry that has passed is refused');
        expect(await contentKeyRecords(), isEmpty,
            reason: 'a refused put mints and conveys no content key');

        await rig.put(route, route.key('kept'));
        expect(await contentKeyRecords(), isNotEmpty,
            reason: 'the control: a put this client accepts writes one');
      });
    });
  }
}
