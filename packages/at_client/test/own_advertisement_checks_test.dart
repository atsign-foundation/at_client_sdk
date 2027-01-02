import 'dart:async';

import 'package:at_client/src/crypto/nskey/own_advertisement_checks.dart';
import 'package:at_commons/at_commons.dart';
import 'package:test/test.dart';

/// When a client asks its atServer which of its own namespace keys is current.
void main() {
  const namespace = 'app_1.my_apps';
  late List<String> asked;
  late Future<Set<String>> Function() answer;
  late OwnAdvertisementChecks checks;

  setUp(() {
    asked = [];
    answer = () async => {'k1'};
    checks = OwnAdvertisementChecks((namespace) {
      asked.add(namespace);
      return answer();
    },
        refresh: const Duration(milliseconds: 100),
        firstRetry: const Duration(milliseconds: 10),
        longestRetry: const Duration(milliseconds: 40),
        announcementLifetime: const Duration(milliseconds: 300));
    addTearDown(checks.stop);
  });

  Future<void> wait(int milliseconds) =>
      Future<void>.delayed(Duration(milliseconds: milliseconds));

  Future<void> settled() async {
    while (checks.isOwed(namespace)) {
      await wait(5);
    }
  }

  test('a sign of a change asks once, when the atServer answers', () async {
    checks.mayHaveChanged(namespace);
    expect(checks.isOwed(namespace), isTrue);
    await settled();
    await wait(60);
    expect(asked, [namespace]);
  });

  test('a namespace in use is asked about again and again', () async {
    checks
      ..inUse(namespace)
      ..inUse(namespace);
    await settled();
    expect(asked, hasLength(1), reason: 'the second use is the same one');
    await wait(250);
    expect(asked.length, inInclusiveRange(2, 3));
  });

  test('a check that gets no answer is made again until one comes', () async {
    answer = () async => throw SecondaryConnectException('unreachable');
    checks.mayHaveChanged(namespace);
    await wait(400);
    expect(asked.length, greaterThan(5),
        reason: 'it goes on past the life of an announcement: an atServer out '
            'of reach has not said there is nothing new');
    expect(checks.isOwed(namespace), isTrue);

    answer = () async => {'k1'};
    await settled();
    final answered = asked.length;
    await wait(100);
    expect(asked, hasLength(answered));
  });

  test('an announced key is looked for until the atServer names it', () async {
    checks.announced(namespace, 'k2');
    await wait(60);
    expect(asked.length, greaterThan(1));
    expect(checks.isOwed(namespace), isTrue);

    answer = () async => {'k2'};
    await settled();
    final found = asked.length;
    await wait(400);
    expect(asked, hasLength(found));
  });

  test('an announced key that is never published is given up on', () async {
    checks.announced(namespace, 'k2');
    await wait(400);
    expect(checks.isOwed(namespace), isFalse);
    final givenUp = asked.length;
    await wait(100);
    expect(asked, hasLength(givenUp));
  });

  test('a sign during a check causes one more after it', () async {
    final first = Completer<Set<String>>();
    answer = () => first.future;
    checks.mayHaveChanged(namespace);
    checks
      ..mayHaveChanged(namespace)
      ..mayHaveChanged(namespace);
    expect(asked, hasLength(1), reason: 'one at a time');

    answer = () async => {'k1'};
    first.complete({'k1'});
    await settled();
    expect(asked, hasLength(2));
  });

  test('a namespace is one however its letters are cased', () async {
    checks.announced('App_1.my_apps', 'k2');
    expect(checks.isOwed(namespace), isTrue);
  });

  test('each namespace is asked about by itself', () async {
    answer = () async => throw SecondaryConnectException('unreachable');
    checks.mayHaveChanged(namespace);
    await wait(30);
    expect(checks.isOwed('other.my_apps'), isFalse);
    expect(asked.toSet(), {namespace});
  });

  group('once stopped', () {
    test('a retry does not run, and no sign starts a check', () async {
      answer = () async => throw SecondaryConnectException('unreachable');
      checks.announced(namespace, 'k2');
      await wait(5);
      checks.stop();
      final before = asked.length;
      checks
        ..mayHaveChanged(namespace)
        ..announced(namespace, 'k3');
      await wait(100);
      expect(asked, hasLength(before));
      expect(checks.isOwed(namespace), isFalse);
    });

    test('so is a client whose read says it has stopped', () async {
      answer = () async => throw StoppedException('the client stopped');
      checks.mayHaveChanged(namespace);
      await wait(100);
      expect(asked, hasLength(1));
    });
  });
}
