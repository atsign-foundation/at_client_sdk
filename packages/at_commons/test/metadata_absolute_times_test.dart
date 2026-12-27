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
}
