import 'package:at_commons/at_commons.dart';
import 'package:test/test.dart';

/// The milliseconds to [when] from a clock read between [before] and [after].
Matcher millisUntil(DateTime when, DateTime before, DateTime after) =>
    inInclusiveRange(when.difference(after).inMilliseconds,
        when.difference(before).inMilliseconds);

/// Catalogue: features/at_commons/metadata_absolute_times.feature
void main() {
  test('`expireAt` states the expiry.', () {
    final metadata = Metadata();
    final t = DateTime.now().add(const Duration(hours: 1));

    final before = DateTime.now();
    metadata.expireAt(t);
    final after = DateTime.now();

    expect(metadata.expiresAt, t.toUtc());
    expect(metadata.ttl, millisUntil(t, before, after));
  });

  test('`expireAt` on a key that was read.', () {
    final metadata = Metadata()
      ..ttl = const Duration(days: 7).inMilliseconds
      ..expiresAt = DateTime.now().toUtc().add(const Duration(days: 3));
    final t = DateTime.now().toUtc().add(const Duration(days: 1));

    final before = DateTime.now();
    metadata.expireAt(t);
    final after = DateTime.now();

    expect(metadata.expiresAt, t);
    expect(metadata.ttl, millisUntil(t, before, after));
  });

  test('`expireAt` counts `ttl` from the start time.', () {
    final now = DateTime.now().toUtc();
    final metadata = Metadata()
      ..availableAt = now.add(const Duration(hours: 1));

    metadata.expireAt(now.add(const Duration(hours: 3)));

    expect(metadata.ttl, const Duration(hours: 2).inMilliseconds);
  });

  test('`expireAt` refuses an empty lifetime.', () {
    void expectRefused(Metadata metadata, DateTime when) {
      final unchanged = metadata.copy();
      expect(() => metadata.expireAt(when), throwsArgumentError,
          reason: 'expireAt($when) on $unchanged');
      expect(metadata, unchanged);
    }

    const underAMilli = Duration(microseconds: 999);
    final now = DateTime.now().toUtc();
    final held = Metadata()
      ..ttl = 5000
      ..expiresAt = now.add(const Duration(days: 3));

    expectRefused(held, now.subtract(const Duration(hours: 1)));
    expectRefused(held, DateTime.now());
    expectRefused(held, DateTime.now().add(underAMilli));

    held.availableAt = now.subtract(const Duration(hours: 1));
    expectRefused(held, DateTime.now().add(underAMilli));

    final start = now.add(const Duration(hours: 1));
    held.availableAt = start;
    expectRefused(held, start.subtract(const Duration(minutes: 1)));
    expectRefused(held, start);
    expectRefused(held, start.add(underAMilli));
  });

  test('`availableFrom` states the start.', () {
    final metadata = Metadata();
    final t = DateTime.now().add(const Duration(hours: 1));

    final before = DateTime.now();
    metadata.availableFrom(t);
    final after = DateTime.now();

    expect(metadata.availableAt, t.toUtc());
    expect(metadata.ttb, millisUntil(t, before, after));
  });

  test('`availableFrom` with a time not ahead means now.', () {
    for (final ago in const [Duration.zero, Duration(hours: 1)]) {
      final expiresAt = DateTime.now().toUtc().add(const Duration(hours: 3));
      final metadata = Metadata()..expiresAt = expiresAt;
      final t = DateTime.now().subtract(ago);

      final before = DateTime.now();
      metadata.availableFrom(t);
      final after = DateTime.now();

      expect(metadata.availableAt, t.toUtc());
      expect(metadata.ttb, 0);
      expect(metadata.ttl, millisUntil(expiresAt, before, after));
    }
  });

  test('`availableFrom` keeps `ttl` matching a stated expiry.', () {
    final now = DateTime.now().toUtc();
    final expiresAt = now.add(const Duration(hours: 3));
    final metadata = Metadata()..expireAt(expiresAt);

    metadata.availableFrom(now.add(const Duration(hours: 1)));

    expect(metadata.ttl, const Duration(hours: 2).inMilliseconds);
    expect(metadata.expiresAt, expiresAt);
  });

  test('`availableFrom` refuses a start that leaves no lifetime.', () {
    final expiresAt = DateTime.now().toUtc().add(const Duration(hours: 1));
    final metadata = Metadata()
      ..ttl = 5000
      ..expiresAt = expiresAt;
    final unchanged = metadata.copy();

    for (final start in [
      expiresAt,
      expiresAt.add(const Duration(hours: 1)),
    ]) {
      expect(() => metadata.availableFrom(start), throwsArgumentError,
          reason: 'availableFrom($start) on $unchanged');
      expect(metadata, unchanged);
    }
  });

  test('`neverExpire` removes the expiry.', () {
    final metadata = Metadata()
      ..ttl = 5000
      ..expiresAt = DateTime.now().toUtc().add(const Duration(hours: 1));

    metadata.neverExpire();

    expect(metadata.ttl, 0);
    expect(metadata.expiresAt, isNull);
  });

  test('`availableFrom` keeps a lifetime given as `ttl`.', () {
    const twoHours = Duration(hours: 2);
    final metadata = Metadata()..ttl = twoHours.inMilliseconds;
    final t = DateTime.now().toUtc().add(const Duration(hours: 3));

    final before = DateTime.now();
    metadata.availableFrom(t);
    final after = DateTime.now();

    expect(metadata.expiresAt, t.add(twoHours));
    expect(metadata.ttl, twoHours.inMilliseconds);
    expect(metadata.availableAt, t);
    expect(metadata.ttb, millisUntil(t, before, after));
  });

  test('`expireAt` honours a start given as `ttb`.', () {
    const twoHours = Duration(hours: 2);
    final metadata = Metadata()..ttb = twoHours.inMilliseconds;
    final t = DateTime.now().toUtc().add(const Duration(hours: 3));

    final before = DateTime.now().toUtc();
    metadata.expireAt(t);
    final after = DateTime.now().toUtc();

    final earliest = before.add(twoHours);
    final latest = after.add(twoHours);
    expect(metadata.availableAt?.isBefore(earliest), isFalse);
    expect(metadata.availableAt?.isAfter(latest), isFalse);
    expect(metadata.ttb, twoHours.inMilliseconds);
    expect(metadata.ttl, millisUntil(t, earliest, latest));
    expect(metadata.expiresAt, t);

    final refused = Metadata()..ttb = twoHours.inMilliseconds;
    final unchanged = refused.copy();
    expect(() => refused.expireAt(DateTime.now().add(const Duration(hours: 1))),
        throwsArgumentError);
    expect(refused, unchanged);
  });

  test('`expireAt` brings a stale `ttb` into line.', () {
    final now = DateTime.now().toUtc();
    final start = now.add(const Duration(hours: 1));
    final metadata = Metadata()
      ..availableAt = start
      ..ttb = const Duration(hours: 24).inMilliseconds;

    final before = DateTime.now();
    metadata.expireAt(now.add(const Duration(hours: 3)));
    final after = DateTime.now();

    expect(metadata.ttb, millisUntil(start, before, after));
    expect(metadata.ttl, const Duration(hours: 2).inMilliseconds);
    expect(metadata.availableAt, start);
  });

  test('`availableFrom` refuses a `Metadata` whose expiry has passed', () {
    final metadata = Metadata()
      ..ttl = 5000
      ..expiresAt = DateTime.now().toUtc().subtract(const Duration(hours: 1));
    final unchanged = metadata.copy();

    for (final ago in const [Duration.zero, Duration(hours: 2)]) {
      final start = DateTime.now().subtract(ago);
      expect(() => metadata.availableFrom(start), throwsArgumentError,
          reason: 'availableFrom($start) on $unchanged');
      expect(metadata, unchanged);
    }
  });

  test('A lifetime or delay too long to state is refused', () {
    final last = DateTime.utc(9999, 12, 31, 23, 59, 59, 999, 999);

    // A RangeError is an ArgumentError too, so the message is matched.
    void expectRefused(
        Metadata metadata, void Function(Metadata) call, String reason) {
      final unchanged = metadata.copy();
      expect(
          () => call(metadata),
          throwsA(isA<ArgumentError>()
              .having((e) => e.message, 'message', contains('year 9999'))),
          reason: reason);
      expect(metadata, unchanged, reason: '$reason, and changes nothing');
    }

    final ahead = DateTime.now().toUtc().add(const Duration(hours: 1));
    const tooLong = {
      'ten thousand years': 10000 * 365 * 24 * 60 * 60 * 1000,
      'more than a DateTime holds': 8640000000000000,
      'the largest int': 9223372036854775807,
    };
    for (final held in tooLong.entries) {
      expectRefused(Metadata()..ttb = held.value, (m) => m.expireAt(ahead),
          'a delay of ${held.key} is refused');
      expectRefused(Metadata()..ttl = held.value, (m) => m.availableFrom(ahead),
          'a lifetime of ${held.key} is refused');
    }

    const twoHours = Duration(hours: 2);
    final start = last.subtract(twoHours);
    final endsLast = Metadata()..ttl = twoHours.inMilliseconds;
    endsLast.availableFrom(start);
    expect(endsLast.expiresAt, last,
        reason: 'a lifetime may end at the last instant of 9999');
    expectRefused(
        Metadata()..ttl = twoHours.inMilliseconds + 1,
        (m) => m.availableFrom(start),
        'a lifetime ending a millisecond later is refused');

    expect((Metadata()..expireAt(last)).expiresAt, last,
        reason: 'the last instant of 9999 is an expiry');
    expect((Metadata()..availableFrom(last)).availableAt, last,
        reason: 'the last instant of 9999 is a start');
    final tooLate = last.add(const Duration(microseconds: 1));
    expectRefused(Metadata(), (m) => m.expireAt(tooLate),
        'an expiry in the year 10000 is refused');
    expectRefused(Metadata(), (m) => m.availableFrom(tooLate),
        'a start in the year 10000 is refused');
  });

  test('A time before the year 0 is refused', () {
    final before = DateTime.utc(-5, 1, 1);
    for (final call in <void Function(Metadata)>[
      (m) => m.availableFrom(before),
      (m) => m.expireAt(before),
    ]) {
      final metadata = Metadata()..ttl = 5000;
      final unchanged = metadata.copy();
      expect(
          () => call(metadata),
          throwsA(isA<ArgumentError>().having((e) => e.message, 'message',
              allOf(contains('$before'), contains('before the year 0')))));
      expect(metadata, unchanged);
    }

    final first = DateTime.utc(0);
    expect((Metadata()..availableFrom(first)).availableAt, first,
        reason: 'the first instant of the year 0 is a start');
    expect(
        () => Metadata()
            .availableFrom(first.subtract(const Duration(microseconds: 1))),
        throwsArgumentError,
        reason: 'a microsecond before the year 0 is refused');
  });

  test('A held time the protocol cannot state is refused', () {
    final ahead = DateTime.now().toUtc().add(const Duration(hours: 1));
    final unstatable = {
      'before the year 0': DateTime.utc(-5, 1, 1),
      'past the year 9999': DateTime.utc(10000, 1, 1),
    };
    for (final held in unstatable.entries) {
      final cases = <String, (Metadata, void Function(Metadata))>{
        'availableFrom over a held expiresAt': (
          Metadata()..expiresAt = held.value,
          (m) => m.availableFrom(ahead)
        ),
        'expireAt over a held availableAt': (
          Metadata()..availableAt = held.value,
          (m) => m.expireAt(ahead)
        ),
      };
      for (final entry in cases.entries) {
        final (metadata, call) = entry.value;
        final unchanged = metadata.copy();
        expect(
            () => call(metadata),
            throwsA(isA<ArgumentError>().having((e) => e.message, 'message',
                allOf(contains('${held.value}'), contains(held.key)))),
            reason: '${entry.key} ${held.key}');
        expect(metadata, unchanged, reason: '${entry.key} changes nothing');
      }

      expect(
          (Metadata()
                ..expiresAt = held.value
                ..expireAt(ahead))
              .expiresAt,
          ahead,
          reason: 'expireAt replaces an expiresAt ${held.key}');
      expect(
          (Metadata()
                ..availableAt = held.value
                ..availableFrom(ahead))
              .availableAt,
          ahead,
          reason: 'availableFrom replaces an availableAt ${held.key}');
    }
  });

  group('edges', () {
    test('`availableFrom` moves a start already set.', () {
      final now = DateTime.now().toUtc();
      final metadata = Metadata()
        ..availableAt = now.add(const Duration(hours: 3))
        ..ttb = const Duration(hours: 3).inMilliseconds;
      final t = now.add(const Duration(hours: 1));

      final before = DateTime.now();
      metadata.availableFrom(t);
      final after = DateTime.now();

      expect(metadata.availableAt, t);
      expect(metadata.ttb, millisUntil(t, before, after));
    });

    test('a lifetime of one millisecond is accepted.', () {
      final start = DateTime.now().toUtc().add(const Duration(hours: 1));
      final metadata = Metadata()..availableAt = start;

      metadata.expireAt(start.add(const Duration(milliseconds: 1)));

      expect(metadata.ttl, 1);
    });

    test('`neverExpire` leaves the start as it is.', () {
      final start = DateTime.now().toUtc().add(const Duration(hours: 1));
      final metadata = Metadata()
        ..availableAt = start
        ..ttb = 5000;

      metadata.neverExpire();

      expect(metadata.availableAt, start);
      expect(metadata.ttb, 5000);
    });

    test('`ttl` 0 with no `expiresAt` stays no expiry.', () {
      final metadata = Metadata()..ttl = 0;

      metadata.availableFrom(DateTime.now().add(const Duration(hours: 3)));

      expect(metadata.ttl, 0);
      expect(metadata.expiresAt, isNull);
    });

    test('no positive `ttb` and no `availableAt` states no start.', () {
      for (final ttb in [null, 0]) {
        final metadata = Metadata()..ttb = ttb;

        metadata.expireAt(DateTime.now().add(const Duration(hours: 1)));

        expect(metadata.ttb, ttb);
        expect(metadata.availableAt, isNull);
      }
    });

    test('a past `availableAt` gives `ttb` 0.', () {
      final start = DateTime.now().toUtc().subtract(const Duration(hours: 1));
      final t = DateTime.now().toUtc().add(const Duration(hours: 3));
      final metadata = Metadata()
        ..availableAt = start
        ..ttb = const Duration(hours: 24).inMilliseconds;

      final before = DateTime.now();
      metadata.expireAt(t);
      final after = DateTime.now();

      expect(metadata.ttb, 0);
      expect(metadata.availableAt, start);
      expect(metadata.ttl, millisUntil(t, before, after));
    });

    test('a lone `ttl` counts from now when the start is not ahead.', () {
      const twoHours = Duration(hours: 2);
      final metadata = Metadata()..ttl = twoHours.inMilliseconds;

      final before = DateTime.now().toUtc();
      metadata.availableFrom(DateTime.now().subtract(const Duration(hours: 1)));
      final after = DateTime.now().toUtc();

      expect(metadata.expiresAt?.isBefore(before.add(twoHours)), isFalse);
      expect(metadata.expiresAt?.isAfter(after.add(twoHours)), isFalse);
      expect(metadata.ttl, twoHours.inMilliseconds);
    });

    test('a refusal names both times in UTC.', () {
      final metadata = Metadata()
        ..expiresAt = DateTime.now().add(const Duration(hours: 1));
      const utcTime = r'\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+Z';

      expect(
          () => metadata
              .availableFrom(DateTime.now().add(const Duration(hours: 2))),
          throwsA(isA<ArgumentError>().having(
              (e) => e.message, 'message', matches('$utcTime .* $utcTime\$'))));

      metadata.expiresAt = DateTime.now().subtract(const Duration(hours: 1));
      expect(
          () => metadata
              .availableFrom(DateTime.now().subtract(const Duration(hours: 2))),
          throwsA(isA<ArgumentError>().having(
              (e) => e.message, 'message', matches('$utcTime .* $utcTime\$'))),
          reason: 'the start is now');
    });
  });
}
