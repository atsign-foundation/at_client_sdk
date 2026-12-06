import 'dart:async';

import 'package:at_client/src/crypto/nskey/start_up_seeding.dart';
import 'package:at_commons/at_commons.dart' show StoppedException;
import 'package:test/test.dart';

/// Whether [future] is still running after the event queue has drained.
Future<bool> _pending(Future<void> future) async {
  var done = false;
  unawaited(future.then((_) => done = true, onError: (_) => done = true));
  await Future<void>.delayed(const Duration(milliseconds: 50));
  return !done;
}

/// [future], failing the test rather than waiting past a second.
Future<T> _atOnce<T>(Future<T> future) =>
    future.timeout(const Duration(seconds: 1),
        onTimeout: () => fail('it waited, and was to answer at once'));

/// [StartUpSeeding.seedsExactly] answers whether start-up seeds exactly one
/// namespace, waiting for the seeding step only when it does.
void main() {
  tearDown(() => StartUpSeeding.wait = const Duration(seconds: 30));

  group('seedsExactly', () {
    test('is true at once after the step finishes, when it seeded exactly that',
        () async {
      final seeding = StartUpSeeding()
        ..seeding({'x.todos'})
        ..finish();

      expect(await _atOnce(seeding.seedsExactly('x.todos')), isTrue);
    });

    test(
        'is false at once when start-up has said it does not seed it, before '
        'the step finishes', () async {
      final seeding = StartUpSeeding()..seeding({'other.app'});

      expect(await _atOnce(seeding.seedsExactly('x.todos')), isFalse);
      expect(seeding.isFinished, isFalse);
    });

    test(
        'is false at once when start-up seeds only a broader namespace, before '
        'the step finishes', () async {
      final seeding = StartUpSeeding()..seeding({'todos'});

      expect(await _atOnce(seeding.seedsExactly('x.todos')), isFalse);
      expect(seeding.isFinished, isFalse);
    });

    test('is false after the step finishes when it seeded a broader namespace',
        () async {
      final seeding = StartUpSeeding()
        ..seeding({'todos'})
        ..finish();

      expect(await _atOnce(seeding.seedsExactly('x.todos')), isFalse);
    });

    test('waits for start-up to say what it seeds', () async {
      final seeding = StartUpSeeding();

      final asking = seeding.seedsExactly('x.todos');
      expect(await _pending(asking), isTrue);
      seeding.seeding({'todos'});

      expect(await _atOnce(asking), isFalse);
    });

    test('waits for the step to finish when it seeds exactly that', () async {
      final seeding = StartUpSeeding()..seeding({'x.todos'});

      final asking = seeding.seedsExactly('x.todos');
      expect(await _pending(asking), isTrue);
      seeding.finish();

      expect(await _atOnce(asking), isTrue);
    });

    test('throws TimeoutException naming the namespace when the wait runs out',
        timeout: const Timeout(Duration(seconds: 10)), () async {
      StartUpSeeding.wait = const Duration(milliseconds: 200);
      final seeding = StartUpSeeding()..seeding({'x.todos'});

      await expectLater(
          seeding.seedsExactly('x.todos'),
          throwsA(isA<TimeoutException>()
              .having((e) => e.message, 'message', 'x.todos')
              .having((e) => e.duration, 'duration',
                  const Duration(milliseconds: 200))));
    });

    test('folds case on both sides', () async {
      final seeding = StartUpSeeding()
        ..seeding({'X.Todos'})
        ..finish();

      expect(await _atOnce(seeding.seedsExactly('x.TODOS')), isTrue);
      expect(await _atOnce(seeding.seedsExactly('todos')), isFalse,
          reason: 'the control: folding does not widen the match');
    });

    test('names the folded namespace when the wait runs out',
        timeout: const Timeout(Duration(seconds: 10)), () async {
      StartUpSeeding.wait = const Duration(milliseconds: 200);
      final seeding = StartUpSeeding()..seeding({'X.Todos'});

      await expectLater(
          seeding.seedsExactly('x.TODOS'),
          throwsA(isA<TimeoutException>()
              .having((e) => e.message, 'message', 'x.todos')));
    });

    test('throws StoppedException when the client stops first', () async {
      final seeding = StartUpSeeding()..seeding({'x.todos'});

      final asking = seeding.seedsExactly('x.todos');
      expect(await _pending(asking), isTrue);
      seeding.stop();

      await expectLater(_atOnce(asking), throwsA(isA<StoppedException>()));
    });
  });
}
