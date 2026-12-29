/// Catalogue: features/at_client/write_carries_times.feature
library;

import 'dart:io';
import 'dart:isolate';

import 'package:at_client/src/client/stated_times.dart';
import 'package:at_commons/at_commons.dart';
import 'package:test/test.dart';

import '../test_utils/declared_fields.dart';

final _call = DateTime.utc(2030, 1, 1, 12);
const _hourMillis = 3600000;

DateTime _at(int hours) => _call.add(Duration(hours: hours));

/// The four times [given] comes to for a write asked for at [_call].
(int?, int?, DateTime?, DateTime?) _stated(Metadata given) {
  final stated = statedMetadata(given, _call);
  return (stated.ttl, stated.ttb, stated.expiresAt, stated.availableAt);
}

void main() {
  group('what a write states, at a fixed instant', () {
    for (final (row, given, expected) in [
      ('nothing named', Metadata(), (null, null, null, null)),
      (
        'a ttl alone',
        Metadata()..ttl = _hourMillis,
        (_hourMillis, null, _at(1), null)
      ),
      (
        'a ttb alone',
        Metadata()..ttb = _hourMillis,
        (null, _hourMillis, null, _at(1))
      ),
      (
        'a ttb and a ttl',
        Metadata()
          ..ttb = _hourMillis
          ..ttl = _hourMillis,
        (_hourMillis, _hourMillis, _at(2), _at(1))
      ),
      (
        'an expiry and a start, both ahead',
        Metadata()
          ..expiresAt = _at(3)
          ..availableAt = _at(1),
        (2 * _hourMillis, _hourMillis, _at(3), _at(1))
      ),
      (
        'an expiry and a start that has passed',
        Metadata()
          ..expiresAt = _at(3)
          ..availableAt = _at(-1),
        (3 * _hourMillis, 0, _at(3), _at(-1))
      ),
      (
        'an expiry and a start deciding over a ttl and a ttb',
        Metadata()
          ..ttl = 1
          ..ttb = 1
          ..expiresAt = _at(3)
          ..availableAt = _at(1),
        (2 * _hourMillis, _hourMillis, _at(3), _at(1))
      ),
      ('a ttl of 0', Metadata()..ttl = 0, (0, null, null, null)),
      ('a ttb of 0', Metadata()..ttb = 0, (null, 0, null, null)),
    ]) {
      test(row, () => expect(_stated(given), expected));
    }

    test('updatedAt is the call and createdAt is not stated', () {
      final stated = statedMetadata(
          Metadata()
            ..createdAt = _at(-48)
            ..updatedAt = _at(-24),
          _call);

      expect((stated.createdAt, stated.updatedAt), (null, _call));
    });

    test('an expiry at the call has passed', () {
      expect(() => statedMetadata(Metadata()..expiresAt = _call, _call),
          throwsA(isA<AtKeyException>()));
      expect(
          _stated(Metadata()
            ..expiresAt = _call.add(const Duration(milliseconds: 1))),
          (1, null, _call.add(const Duration(milliseconds: 1)), null));
    });

    test(
        'A put of a key whose stated expiry is not after its stated start is '
        'refused', () {
      for (final (row, given) in [
        (
          'an expiry before the start',
          Metadata()
            ..expiresAt = _at(1)
            ..availableAt = _at(2)
        ),
        (
          'an expiry at the start',
          Metadata()
            ..expiresAt = _at(2)
            ..availableAt = _at(2)
        ),
        (
          'an expiry before the start a ttb comes to',
          Metadata()
            ..expiresAt = _at(1)
            ..ttb = 2 * _hourMillis
        ),
      ]) {
        expect(
            () => statedMetadata(given, _call),
            throwsA(isA<AtKeyException>()
                .having((e) => e.message, 'message', contains('expiresAt'))),
            reason: row);
      }
      final justAfter = _at(2).add(const Duration(milliseconds: 1));
      expect(
          _stated(Metadata()
            ..expiresAt = justAfter
            ..availableAt = _at(2)),
          (1, 2 * _hourMillis, justAfter, _at(2)));
    });

    test('a ttl or ttb may end at the last instant of the year 9999', () {
      final left = DateTime.utc(9999, 12, 31, 23, 59, 59, 999)
          .difference(_call)
          .inMilliseconds;

      expect(
          statedMetadata(Metadata()..ttl = left, _call).expiresAt?.year, 9999);
      expect(() => statedMetadata(Metadata()..ttl = left + 1, _call),
          throwsA(isA<AtKeyException>()));
      expect(() => statedMetadata(Metadata()..ttb = left + 1, _call),
          throwsA(isA<AtKeyException>()));
    });
  });

  group('a stated time after the year 9999', () {
    final last = DateTime.utc(9999, 12, 31, 23, 59, 59, 999);
    final after = DateTime.utc(10000);

    test('is refused, for an expiry or a start', () {
      expect(_stated(Metadata()..expiresAt = last).$3, last);
      expect(_stated(Metadata()..availableAt = last).$4, last);
      for (final (named, given) in [
        ('expiresAt', Metadata()..expiresAt = after),
        ('availableAt', Metadata()..availableAt = after),
        (
          'availableAt',
          Metadata()
            ..ttl = 1
            ..availableAt = after
        ),
      ]) {
        expect(
            () => statedMetadata(given, _call),
            throwsA(isA<AtKeyException>().having(
                (e) => e.message, 'message', contains('Invalid $named'))),
            reason: 'the refusal names the field past the limit');
      }
    });
  });

  group('the key a write carries', () {
    /// The instance fields `class AtKey` declares in the at_commons this
    /// package resolves, read from its source.
    Future<Set<String>> declaredAtKeyFields() async {
      final library = await Isolate.resolvePackageUri(
          Uri.parse('package:at_commons/at_commons.dart'));
      final source = File.fromUri(library!.resolve('src/keystore/at_key.dart'))
          .readAsStringSync();
      final body =
          RegExp(r'^class AtKey \{\n(.*?)^\}', multiLine: true, dotAll: true)
              .firstMatch(source)!
              .group(1)!;
      return fieldsDeclaredIn(body);
    }

    test('takes every field AtKey declares, with the stated times', () async {
      expect(
          await declaredAtKeyFields(),
          {
            'key',
            '_sharedWith',
            '_sharedBy',
            '_namespace',
            'metadata',
            'isRef',
            '_isLocal',
          },
          reason: 'a field at_commons adds is one CarriedKey must copy');
      final given = AtKey()
        ..key = 'name'
        ..namespace = 'wavi'
        ..sharedBy = '@alice'
        ..sharedWith = '@bob'
        ..isRef = true
        ..metadata = (Metadata()
          ..ttr = 5
          ..ttl = 1
          ..createdAt = _at(-48));
      final stated = Metadata()
        ..ttl = 2
        ..ttb = 3
        ..expiresAt = _at(2)
        ..availableAt = _at(1)
        ..updatedAt = _call;

      final copy = CarriedKey(given, stated);

      expect((copy.key, copy.namespace, copy.sharedBy, copy.sharedWith),
          ('name', 'wavi', '@alice', '@bob'));
      expect((copy.isRef, copy.isLocal), (true, false));
      expect(copy.metadata.ttr, 5);
      expect((
        copy.metadata.ttl,
        copy.metadata.ttb,
        copy.metadata.expiresAt,
        copy.metadata.availableAt,
        copy.metadata.createdAt,
        copy.metadata.updatedAt
      ), (
        2,
        3,
        _at(2),
        _at(1),
        null,
        _call
      ));
      expect((given.metadata.ttl, given.metadata.createdAt), (1, _at(-48)),
          reason: 'the caller\'s own key is not changed');
      expect(CarriedKey(LocalKey()..key = 'here', stated).isLocal, isTrue);
    });
  });
}
