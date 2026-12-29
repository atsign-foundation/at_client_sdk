/// Catalogue: features/at_client/write_carries_times.feature
library;

import 'package:at_client/at_client.dart';
import 'package:test/test.dart';

import 'write_times_rig.dart';

void main() {
  AtSignLogger.root_level = 'shout';

  for (final route in everyRoute) {
    group(route.name, () {
      test('neverExpire removes the expiry', () async {
        final rig = await Rig.open();
        final key = await rig.readBack(
            route,
            'kept',
            Held(
                ttl: (hour * 24).inMilliseconds, expiresAt: fromNow(hour * 3)));
        key.metadata.neverExpire();

        await rig.put(route, key, 'second value');

        final stated = await rig.written(route, key);
        expect((stated.ttl, stated.expiresAt), (0, null),
            reason: 'a removed expiry is stated as a ttl of 0 and no '
                'expiresAt; the write stated $stated');
      });
    });
  }

  for (final route in remoteRoutes) {
    group(route.name, () {
      test('Available now from a device with a fast clock', () async {
        final rig = await Rig.open();
        final key = route.key('at_once')..metadata.ttb = 0;

        await rig.put(route, key);

        final stated = rig.sent(key);
        expect((stated.ttb, stated.availableAt), (0, null),
            reason: 'no delay is stated as a ttb of 0 with no availableAt, so '
                'the device\'s clock cannot hide the record; the command '
                'stated $stated');
      });
    });
  }
}
