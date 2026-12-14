// That the handshake never writes the credential ladder is asserted, so this
// file names the ladder on purpose.
// ignore_for_file: deprecated_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:at_auth/at_auth.dart';
import 'package:at_auth/src/enroll/at_enrollment_impl.dart';
import 'package:at_chops/at_chops.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_demo_data/at_demo_data.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/pkam_pin.dart';

/// `AtLookupImpl` implements `AtLookupMuxable`, so this double has the seam.
class MockAtLookUp extends Mock implements AtLookupImpl {}

/// Runs an installed [AtAuthenticator] for real and records what it sent.
class _RecordingExecutor implements AtCommandExecutor {
  final List<String> sent = [];
  final List<String> replies;

  _RecordingExecutor(this.replies);

  @override
  Future<String> sendSync(String command,
      {int? maxWaitMilliSeconds, int? transientWaitTimeMillis}) async {
    sent.add(command);
    return replies.removeAt(0);
  }
}

/// What one poll of the approval handshake runs into.
enum Poll {
  /// The atServer answered: this enrollment has not been decided yet.
  pending,

  /// The atServer could not be reached at all.
  unreachable,

  /// The atServer refused for a reason that is neither "not yet decided" nor
  /// "denied" — here, the enrollment was revoked while the wait was running.
  /// No amount of waiting turns this into an approval.
  refused,

  /// The atServer answered: the enrollment was denied.
  denied,

  /// The atServer answered: the enrollment has expired, or it holds none by
  /// this id.
  expired,

  /// The atServer answered: PKAM succeeded, so the enrollment was approved.
  approved,

  /// The connection's owner stopped it, so nothing more goes over it.
  stopped,
}

void main() {
  const atSign = '@alice🛠';

  final apkamSymmetricKey = apkamSymmetricKeyMap[atSign]!;

  /// An enrollee's keys as `submit` leaves them for the handshake: the APKAM
  /// keypair, the atSign's encryption public key, the symmetric key, and
  /// neither of the two secrets the handshake is about to fetch. This one
  /// holds the demo RSA keypair, which is the PKAM pin's key.
  AtKeys rsaKeys() => AtKeys()
    ..apkamPublicKey = AtBytes.fromString(pkamPublicKeyMap[atSign]!)
    ..apkamPrivateKey = AtBytes.fromString(pkamPrivateKeyMap[atSign]!)
    ..defaultEncryptionPublicKey =
        AtBytes.fromString(encryptionPublicKeyMap[atSign]!)
    ..apkamSymmetricKey = AtBytes.fromString(apkamSymmetricKey);

  AtEnrollmentResponse responseFor(AtKeys keys) =>
      AtEnrollmentResponse('123', EnrollmentStatus.pending,
          atSign: atSign,
          rootDomain: AtRootDomain.atsignDomain,
          atAuthKeys: keys);

  /// Stubs [lookup]'s PKAM polls to run into [script], one entry per poll,
  /// and its post-approval key fetches to succeed. Returns the polls as they
  /// happen.
  Future<List<Poll>> stubLookUp(AtLookUp lookup, List<Poll> script) async {
    // Sealed the way an approver seals them, under the legacy IV the record
    // then carries none of.
    final sealer = AESEncryptionAlgo(AESKey(apkamSymmetricKey));
    Future<String> sealed(String value) async => base64.encode(await sealer
        .encrypt(Uint8List.fromList(utf8.encode(value)),
            iv: InitialisationVector.legacy()));

    final sealedPrivateKey = await sealed(encryptionPrivateKeyMap[atSign]!);
    final sealedSelfKey = await sealed(aesKeyMap[atSign]!);

    final polled = <Poll>[];
    when(() => lookup.pkamAuthenticate())
        .thenAnswer((_) async {
      final outcome =
          polled.length < script.length ? script[polled.length] : Poll.approved;
      polled.add(outcome);
      switch (outcome) {
        // What the authenticator throws for the atServer's PKAM replies:
        // callers match on the code and show the atServer's text.
        case Poll.pending:
          throw AtAuthErrorReplyException(
              'Failed connecting to $atSign. error:AT0401-enrollment is '
              'pending',
              errorCode: 'AT0401');
        case Poll.unreachable:
          throw AtLookUpException('AT0021', 'the atServer is unreachable');
        case Poll.refused:
          throw AtAuthErrorReplyException(
              'Failed connecting to $atSign. error:AT0027:enrollment_id: 123 '
              'is revoked',
              errorCode: 'AT0027');
        case Poll.denied:
          throw AtAuthErrorReplyException(
              'Failed connecting to $atSign. error:AT0025:enrollment_id: 123 '
              'is denied',
              errorCode: 'AT0025');
        case Poll.expired:
          throw AtAuthErrorReplyException(
              'Failed connecting to $atSign. error:AT0028:enrollment_id: 123 '
              'is expired or invalid',
              errorCode: 'AT0028');
        case Poll.approved:
          return true;
        case Poll.stopped:
          throw StoppedException('the connection was stopped');
      }
    });
    when(() => lookup.executeCommand(
        any(that: startsWith('keys:get:keyName:123.default_enc_private_key')),
        auth:
            any(named: 'auth'))).thenAnswer(
        (_) async => 'data:${jsonEncode({'value': sealedPrivateKey})}');
    when(() => lookup.executeCommand(
            any(that: startsWith('keys:get:keyName:123.default_self_enc_key')),
            auth: any(named: 'auth')))
        .thenAnswer(
            (_) async => 'data:${jsonEncode({'value': sealedSelfKey})}');
    return polled;
  }

  /// A handshake rig around a lookup that has the authenticator seam, whose
  /// PKAM polls run into [script] and whose key fetches succeed — so the only
  /// thing under observation is how the handshake responds to the script.
  Future<(AtEnrollmentResponse, MockAtLookUp, List<Poll>)> rig(
      List<Poll> script,
      {AtKeys? keys}) async {
    final lookup = MockAtLookUp();
    final polled = await stubLookUp(lookup, script);
    return (responseFor(keys ?? rsaKeys()), lookup, polled);
  }

  /// Runs the authenticator [lookup] was handed against a recorded challenge
  /// and returns the `pkam:` command it sent.
  Future<String> pkamSentBy(MockAtLookUp lookup) async {
    final installed = verify(() => lookup.authenticator = captureAny())
        .captured
        .single as AtAuthenticator;
    final executor =
        _RecordingExecutor(['data:$pkamPinChallenge', 'data:success']);
    expect(await installed(executor), isTrue);
    return executor.sent.last;
  }

  Future<void> waitFor(
          AtEnrollmentResponse response, MockAtLookUp lookup, int maxRetries) =>
      AtEnrollmentImpl().waitForApproval(response,
          atLookup: lookup,
          maxRetries: maxRetries,
          retryInterval: const Duration(milliseconds: 1),
          logProgress: false);

  /// Catalogue: features/at_client/pending_enrollment_cancel.feature
  group('Given a wait for approval', () {
    test('A stopped connection ends the wait at once', () async {
      final (response, lookup, polled) =
          await rig([Poll.pending, Poll.stopped, Poll.stopped]);

      await expectLater(
          waitFor(response, lookup, 5), throwsA(isA<StoppedException>()));

      expect(polled, [Poll.pending, Poll.stopped],
          reason: 'a stopped connection spends no retry budget');
    });

    test(
        'when its cancel signal completes, then the wait ends at once, '
        'before another poll', () async {
      final (response, lookup, polled) =
          await rig(List.filled(1000, Poll.pending));
      final cancel = Completer<void>();

      final waiting = expectLater(
          AtEnrollmentImpl().waitForApproval(response,
              atLookup: lookup,
              retryInterval: const Duration(seconds: 30),
              logProgress: false,
              cancelled: cancel.future),
          throwsA(isA<StoppedException>()));
      while (polled.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      cancel.complete();
      await waiting.timeout(const Duration(seconds: 5),
          onTimeout: () => fail('the wait slept out its pause after the '
              'cancel'));

      expect(polled.length, 1,
          reason: 'no poll starts once the wait is cancelled');
    });

    test('A cancel signal that fails ends the wait', () async {
      final (response, lookup, polled) =
          await rig(List.filled(1000, Poll.pending));
      final cancel = Completer<void>();

      final waiting = expectLater(
          AtEnrollmentImpl().waitForApproval(response,
              atLookup: lookup,
              retryInterval: const Duration(seconds: 30),
              logProgress: false,
              cancelled: cancel.future),
          throwsA(isA<StoppedException>()));
      while (polled.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      cancel.completeError(StateError('the signal failed'));
      await waiting.timeout(const Duration(seconds: 5),
          onTimeout: () => fail('the wait went on after its cancel signal '
              'failed'));

      expect(polled.length, 1,
          reason: 'no poll starts once the signal has failed');
    });

    test(
        'when its cancel signal has already completed, then no poll runs and '
        'the wait ends', () async {
      final (response, lookup, polled) = await rig([Poll.approved]);

      await expectLater(
          AtEnrollmentImpl().waitForApproval(response,
              atLookup: lookup,
              retryInterval: const Duration(milliseconds: 1),
              logProgress: false,
              cancelled: Future<void>.value()),
          throwsA(isA<StoppedException>()));

      expect(polled, isEmpty);
    });

    test(
        'when it is cancelled while a poll that approves is in flight, then '
        'the wait ends with the cancel and fetches no keys', () async {
      final (response, lookup, _) = await rig([Poll.approved]);
      final answering = Completer<bool>();
      var polls = 0;
      when(() => lookup.pkamAuthenticate()).thenAnswer((_) {
        polls++;
        return answering.future;
      });
      final cancel = Completer<void>();

      final waiting = expectLater(
          AtEnrollmentImpl().waitForApproval(response,
              atLookup: lookup,
              retryInterval: const Duration(milliseconds: 1),
              logProgress: false,
              cancelled: cancel.future),
          throwsA(isA<StoppedException>()));
      while (polls == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      cancel.complete();
      await Future<void>.delayed(const Duration(milliseconds: 1));
      answering.complete(true);
      await waiting;

      expect(response.atAuthKeys!.defaultEncryptionPrivateKey, isNull,
          reason: 'the approval landed after the cancel, so nothing was '
              'fetched for it');
    });
  });

  /// Catalogue: features/at_auth/enrollment_wait_limit.feature
  group('a wait given a limit', () {
    const limit = Duration(seconds: 25);
    const pause = Duration(seconds: 10);

    /// A wait given [approvalTimeout] on a rig whose atServer approves once
    /// [approvesAt] has passed, answers each poll with [failure] once
    /// [failsFrom] has passed, whose lookup answers false once [falseFrom]
    /// has passed, and leaves the request undecided otherwise, each poll
    /// taking [pollTakes]. Answers the wait, run on [clock], and the
    /// time each poll started.
    Future<(Future<void>, List<Duration>)> limitedWait(_HeldClock clock,
        {Duration? approvesAt,
        Duration? failsFrom,
        Exception Function()? failure,
        Duration? falseFrom,
        Future<void>? cancelled,
        int maxRetries = AtEnrollment.defaultMaxRetries,
        Duration approvalTimeout = limit,
        Duration pollTakes = Duration.zero}) async {
      final (response, lookup, _) = await rig(const []);
      final polledAt = <Duration>[];
      when(() => lookup.pkamAuthenticate()).thenAnswer((_) async {
        polledAt.add(clock.now);
        if (pollTakes > Duration.zero) await Future<void>.delayed(pollTakes);
        if (approvesAt != null && clock.now >= approvesAt) return true;
        if (failsFrom != null && clock.now >= failsFrom) throw failure!();
        if (falseFrom != null && clock.now >= falseFrom) return false;
        throw AtAuthErrorReplyException(
            'Failed connecting to $atSign. error:AT0401-enrollment is pending',
            errorCode: 'AT0401');
      });
      final waiting = clock.run(() => AtEnrollmentImpl().waitForApproval(
          response,
          atLookup: lookup,
          retryInterval: pause,
          logProgress: false,
          maxRetries: maxRetries,
          cancelled: cancelled,
          approvalTimeout: approvalTimeout));
      return (waiting, polledAt);
    }

    test(
        'a wait whose limit passes with the request undecided throws the '
        'limit', () async {
      final clock = _HeldClock();
      final (waiting, polledAt) = await limitedWait(clock);
      final ended = expectLater(
          waiting,
          throwsA(isA<AtEnrollmentApprovalTimeoutException>()
              .having((e) => e.limit, 'limit', limit)
              .having((e) => e.enrollmentId, 'enrollmentId', '123')
              .having((e) => e.atSign, 'atSign', atSign)
              .having((e) => e.lastPoll, 'lastPoll',
                  ApprovalWaitLastPoll.undecided)));

      await clock.elapse(const Duration(minutes: 1));
      await ended;

      expect(polledAt, const [
        Duration.zero,
        Duration(seconds: 10),
        Duration(seconds: 20),
        Duration(seconds: 25),
      ]);
    });

    /// Runs a wait whose atServer answers every poll from 22 seconds in with
    /// [failure], and checks it ends with the limit after the poll at 25
    /// seconds, naming [found] and saying [says].
    Future<void> endsOnLimitAfter(Exception Function() failure,
        {required ApprovalWaitLastPoll found, required String says}) async {
      final clock = _HeldClock();
      final (waiting, polledAt) = await limitedWait(clock,
          failsFrom: const Duration(seconds: 22), failure: failure);
      final ended = expectLater(
          waiting,
          throwsA(isA<AtEnrollmentApprovalTimeoutException>()
              .having((e) => e.lastPoll, 'lastPoll', found)
              .having((e) => e.message, 'message', contains(says))));

      await clock.elapse(const Duration(minutes: 1));

      expect(
          polledAt,
          const [
            Duration.zero,
            Duration(seconds: 10),
            Duration(seconds: 20),
            Duration(seconds: 25),
          ],
          reason: 'no poll after the one at the limit');
      await ended;
    }

    test(
        'a wait whose poll after the limit cannot reach the atServer ends on '
        'the limit', () async {
      await endsOnLimitAfter(
          () => AtLookUpException('AT0021', 'the atServer is unreachable'),
          found: ApprovalWaitLastPoll.unreachable,
          says: 'the atServer could not be reached');
    });

    test(
        'a poll after the limit that the lookup answers false ends on the '
        'limit', () async {
      final clock = _HeldClock();
      final (waiting, polledAt) =
          await limitedWait(clock, falseFrom: const Duration(seconds: 22));
      final ended = expectLater(
          waiting,
          throwsA(isA<AtEnrollmentApprovalTimeoutException>().having(
              (e) => e.lastPoll, 'lastPoll', ApprovalWaitLastPoll.undecided)));

      await clock.elapse(const Duration(minutes: 1));

      expect(
          polledAt,
          const [
            Duration.zero,
            Duration(seconds: 10),
            Duration(seconds: 20),
            Duration(seconds: 25),
          ],
          reason: 'no poll after the one at the limit');
      await ended;
    });

    test(
        'a refusal the wait cannot resolve keeps counting after the limit and '
        'ends the wait as without one', () async {
      final clock = _HeldClock();
      final (waiting, polledAt) = await limitedWait(clock,
          failsFrom: const Duration(seconds: 22),
          failure: () => AtAuthErrorReplyException(
              'Failed connecting to $atSign. error:AT0027:enrollment_id: 123 '
              'is revoked',
              errorCode: 'AT0027'),
          maxRetries: 2);
      final ended = expectLater(
          waiting,
          throwsA(isA<AtEnrollmentException>()
              .having((e) => e, 'type',
                  isNot(isA<AtEnrollmentApprovalTimeoutException>()))
              .having((e) => e.message, 'message',
                  contains('error:AT0027:enrollment_id: 123 is revoked'))));

      await clock.elapse(const Duration(minutes: 1));

      expect(
          polledAt,
          const [
            Duration.zero,
            Duration(seconds: 10),
            Duration(seconds: 20),
            Duration(seconds: 25),
            Duration(seconds: 35),
            Duration(seconds: 45),
          ],
          reason:
              'refused at 25, 35 and 45 seconds, the third in a row ends it');
      await ended;
    });

    for (final zeroOrLess in const [Duration.zero, Duration(seconds: -1)]) {
      test(
          'a wait given a limit of $zeroOrLess polls once and ends on the '
          'limit', () async {
        final clock = _HeldClock();
        final (waiting, polledAt) =
            await limitedWait(clock, approvalTimeout: zeroOrLess);
        final ended = expectLater(
            waiting,
            throwsA(isA<AtEnrollmentApprovalTimeoutException>()
                .having((e) => e.limit, 'limit', zeroOrLess)
                .having((e) => e.lastPoll, 'lastPoll',
                    ApprovalWaitLastPoll.undecided)));

        await clock.elapse(const Duration(minutes: 1));
        await ended;

        expect(polledAt, const [Duration.zero]);
      });
    }

    test(
        'a limit that passes during a poll starts the last poll as that poll '
        'ends', () async {
      final clock = _HeldClock();
      final (waiting, polledAt) =
          await limitedWait(clock, pollTakes: const Duration(seconds: 8));
      final ended = expectLater(
          waiting,
          throwsA(isA<AtEnrollmentApprovalTimeoutException>().having(
              (e) => e.lastPoll, 'lastPoll', ApprovalWaitLastPoll.undecided)));

      await clock.elapse(const Duration(minutes: 1));
      await ended;

      expect(
          polledAt,
          const [
            Duration.zero,
            Duration(seconds: 18),
            Duration(seconds: 26),
          ],
          reason: 'the poll from 18 to 26 seconds was under way as the limit '
              'passed at 25, so the next starts at 26 with no pause');
    });

    test(
        'a last poll that uses up the budget for reaching the atServer ends '
        'on the limit', () async {
      final clock = _HeldClock();
      final (waiting, polledAt) = await limitedWait(clock,
          failsFrom: const Duration(seconds: 15),
          failure: () =>
              AtLookUpException('AT0021', 'the atServer is unreachable'),
          maxRetries: 1);
      final ended = expectLater(
          waiting,
          throwsA(isA<AtEnrollmentApprovalTimeoutException>().having(
              (e) => e.lastPoll,
              'lastPoll',
              ApprovalWaitLastPoll.unreachable)));

      await clock.elapse(const Duration(minutes: 1));
      await ended;

      expect(
          polledAt,
          const [
            Duration.zero,
            Duration(seconds: 10),
            Duration(seconds: 20),
            Duration(seconds: 25),
          ],
          reason: 'the polls at 20 and 25 seconds failed, two in a row with '
              'maxRetries 1');
    });

    test("the limit's message names its parts below a second", () {
      expect(
          AtEnrollmentApprovalTimeoutException(atSign, '123',
                  const Duration(seconds: 1, milliseconds: 2, microseconds: 3),
                  lastPoll: ApprovalWaitLastPoll.undecided)
              .message,
          'no approval of enrollment "123" of $atSign was seen within '
          '1s,2ms,3us (it is still undecided)');
    });

    test('an approval made before the limit is returned', () async {
      final clock = _HeldClock();
      final (waiting, polledAt) =
          await limitedWait(clock, approvesAt: const Duration(seconds: 22));
      var returned = false;
      final ended = waiting.then((_) => returned = true);

      await clock.elapse(const Duration(minutes: 1));
      await ended;

      expect(returned, isTrue);
      expect(polledAt.last, const Duration(seconds: 25),
          reason: 'the poll at the limit saw the approval');
      expect(polledAt, hasLength(4));
    });

    test('a cancel ends a wait given a limit at once', () async {
      final clock = _HeldClock();
      final cancel = Completer<void>();
      clock.run(() => Timer(const Duration(seconds: 5), cancel.complete));
      final (waiting, polledAt) =
          await limitedWait(clock, cancelled: cancel.future);
      Duration? endedAt;
      final ended = expectLater(waiting.whenComplete(() => endedAt = clock.now),
          throwsA(isA<StoppedException>()));

      await clock.elapse(const Duration(minutes: 1));
      await ended;

      expect(polledAt, const [Duration.zero],
          reason: 'no poll after the cancel');
      expect(endedAt, const Duration(seconds: 5));
    });
  });

  group('the retry budget', () {
    test('is never spent by an enrollment nobody has decided yet', () async {
      // Whoever approves this does so on their own schedule, so a pending
      // answer is not a failure and a wait for one is deliberately unbounded.
      final script = List.filled(20, Poll.pending);
      final (response, lookup, polled) = await rig(script);

      await waitFor(response, lookup, 2);

      expect(polled.length, 21,
          reason: 'twenty pending polls against a budget of two, and the '
              'twenty-first poll is the one that found it approved');
    });

    test('survives more unreachable polls than the budget, spread out',
        () async {
      // Two failures, an answer, two more, an answer, two more: six failures
      // against a budget of two, but never three in a row. Reaching the
      // atServer is what the budget measures, so each answer restores it.
      final (response, lookup, polled) = await rig([
        Poll.unreachable,
        Poll.unreachable,
        Poll.pending,
        Poll.unreachable,
        Poll.unreachable,
        Poll.pending,
        Poll.unreachable,
        Poll.unreachable,
        Poll.approved,
      ]);

      await waitFor(response, lookup, 2);

      expect(polled.where((p) => p == Poll.unreachable).length, 6,
          reason: 'the wait rode out every one of them');
      expect(response.atAuthKeys!.defaultEncryptionPrivateKey!.toString(),
          encryptionPrivateKeyMap[atSign]!);
    });

    test('is exhausted by consecutive unreachable polls', () async {
      // The escape hatch from an atServer that is genuinely gone: one more
      // consecutive failure than the budget allows, and the cause propagates
      // rather than being swallowed into another retry.
      final (response, lookup, polled) =
          await rig(List.filled(9, Poll.unreachable));

      await expectLater(
          waitFor(response, lookup, 2), throwsA(isA<AtLookUpException>()));

      expect(polled.length, 3,
          reason: 'two failures tolerated, the third fatal');
    });

    test('is exhausted by a refusal the wait cannot resolve', () async {
      // Neither pending nor denied: an enrollment revoked while the wait was
      // running answers `AT0027`, and no amount of waiting turns that into an
      // approval. Before this branch existed the refusal matched none of the
      // three handled codes and fell out of the catch unlogged and unthrown,
      // so the poll ran every retryInterval for the life of the process
      // saying nothing.
      final (response, lookup, polled) =
          await rig(List.filled(9, Poll.refused));

      await expectLater(
          waitFor(response, lookup, 2),
          throwsA(isA<AtEnrollmentException>()
              .having((e) => e.message, 'message', contains('AT0027'))),
          reason: 'the atServer said why; the exception must carry it');

      expect(polled.length, 3,
          reason: 'two tolerated in case it is transient, the third fatal');
    });

    test('a refusal between pending answers does not end the wait', () async {
      // Bounded, not hair-trigger: one odd refusal surrounded by ordinary
      // pending answers is transient, and an approval still lands.
      final (response, lookup, polled) = await rig([
        Poll.pending,
        Poll.refused,
        Poll.pending,
        Poll.refused,
        Poll.pending,
        Poll.approved,
      ]);

      await waitFor(response, lookup, 2);

      expect(polled.length, 6);
      expect(response.atAuthKeys!.defaultEncryptionPrivateKey!.toString(),
          encryptionPrivateKeyMap[atSign]!,
          reason: 'the wait completed and unwrapped the keys');
    });
  });

  group('an answer no amount of waiting changes', () {
    test('an expired or unknown enrollment ends the wait on its first poll',
        () async {
      final (response, lookup, polled) =
          await rig(List.filled(9, Poll.expired));

      await expectLater(
          waitFor(response, lookup, 2),
          throwsA(isA<AtEnrollmentException>().having(
              (e) => e.message,
              'message',
              allOf(
                  contains('has expired or does not exist'),
                  contains('AT0028'),
                  contains('123 is expired')))),
          reason: 'the AT0028 branch names the cause in its own words and '
              'carries the atServer\'s reply; the general refusal below '
              'carries only the reply');

      expect(polled.length, 1,
          reason: 'an expired enrollment can never be approved, so nothing '
              'is spent waiting on it');
    });

    test('a denied enrollment ends the wait on its first poll', () async {
      final (response, lookup, polled) =
          await rig(List.filled(9, Poll.denied));

      await expectLater(waitFor(response, lookup, 2),
          throwsA(isA<AtEnrollmentException>()));

      expect(polled.length, 1);
    });
  });

  group('what the handshake installs on the lookup', () {
    test('an authenticator, and not the credential ladder', () async {
      // Which wiring authenticates was covered by nothing: removing the
      // authenticator outright left every test in this file green, because
      // the lookup is mocked past the point where it would be used. This
      // asserts the wiring itself.
      final (response, lookup, _) = await rig([Poll.approved]);

      await AtEnrollmentImpl().waitForApproval(response, atLookup: lookup);

      // The setter call, not the stored value: a mock does not keep what is
      // assigned to it.
      verify(() => lookup.authenticator = any(that: isNotNull)).called(1);
    });

    test('and that authenticator signs the PKAM with the enrollment keypair',
        () async {
      final (response, lookup, _) = await rig([Poll.approved]);
      await AtEnrollmentImpl().waitForApproval(response, atLookup: lookup);

      final pkam = await pkamSentBy(lookup);

      expect(pkam, contains(':enrollmentId:123:'),
          reason: 'the handshake authenticates as the enrollment being '
              'approved, or the atServer answers for the wrong principal');
      expect(pkam, endsWith(':$expectedPkamSignature\n'),
          reason: 'the bytes openssl produces for this challenge under this '
              'key: what signs may move, the signature may not');
    });

    test('an ML-DSA enrollment signs with its typed keypair, and it verifies',
        () async {
      // The shape submit leaves for a PQ enrollee: the keypair's bytes in the
      // flat fields, which carry no algorithm, and typed material under the
      // enrollment id, which does. ML-DSA signatures are randomised, so the
      // check is the verifier's rather than a byte pin.
      final pair = await MlDsa65PureDartAlgo().generateKeyPair();
      final keys = rsaKeys()
        ..apkamPublicKey = AtBytes(pair.publicKey)
        ..apkamPrivateKey = AtBytes(pair.secretKey)
        ..fileApkamMaterial(
            enrollmentId: '123',
            algorithm: CryptographicMaterialAlgorithm.mlDsa65,
            publicKey: base64Encode(pair.publicKey),
            privateKey: base64Encode(pair.secretKey));
      final (response, lookup, _) = await rig([Poll.approved], keys: keys);
      await AtEnrollmentImpl().waitForApproval(response, atLookup: lookup);

      final pkam = await pkamSentBy(lookup);

      expect(pkam, contains(':signingAlgo:mldsa65:'),
          reason: 'the algorithm comes from the typed material; the default '
              'would sign an ML-DSA key with the RSA routine');
      final signature =
          base64Decode(pkam.substring(pkam.lastIndexOf(':') + 1).trim());
      expect(
          MlDsa65PureDartAlgo.verifyBytesSync(
              Uint8List.fromList(utf8.encode(pkamPinChallenge)),
              signature: signature,
              publicKey: pair.publicKey),
          isTrue,
          reason: 'signed over the challenge bytes directly, as the atServer '
              'verifies mldsa65');
    });
  });

  group('a pq enrollment collecting its conveyed symmetric key', () {
    /// A pq enrollee's handshake: its keys hold no symmetric key, and
    /// [candidates] is what its resolver offers, recording each one pulled.
    Future<(AtEnrollmentResponse, MockAtLookUp, List<String>)> pqRig(
        List<String> candidates) async {
      final lookup = MockAtLookUp();
      await stubLookUp(lookup, [Poll.approved]);
      final pulled = <String>[];
      Stream<String> offer(AtKeys keys, AtLookUp atLookUp) async* {
        for (final candidate in candidates) {
          pulled.add(candidate);
          yield candidate;
        }
      }

      final response = AtEnrollmentResponse('123', EnrollmentStatus.pending,
          atSign: atSign,
          rootDomain: AtRootDomain.atsignDomain,
          atAuthKeys: rsaKeys()..apkamSymmetricKey = null,
          apkamSymmetricKeyResolver: offer);
      return (response, lookup, pulled);
    }

    test('keeps the key that decrypts, not the first conveyed', () async {
      final leftOver = AESKey.generate(32).key;
      final (response, lookup, pulled) =
          await pqRig([leftOver, apkamSymmetricKey, AESKey.generate(32).key]);

      await waitFor(response, lookup, 2);

      expect(
          response.atAuthKeys!.apkamSymmetricKey.toString(), apkamSymmetricKey,
          reason: 'a retried or raced approval leaves a key conveyed ahead of '
              'the one the approval encrypted under');
      expect(response.atAuthKeys!.defaultEncryptionPrivateKey.toString(),
          encryptionPrivateKeyMap[atSign]!);
      expect(pulled, [leftOver, apkamSymmetricKey],
          reason: 'the search stops at the key that decrypts');
    });

    test('keeps none when no conveyed key decrypts', () async {
      final (response, lookup, _) =
          await pqRig([AESKey.generate(32).key, AESKey.generate(32).key]);

      await expectLater(
          waitFor(response, lookup, 2),
          throwsA(isA<AtEnrollmentException>().having((e) => e.message,
              'message', contains('No conveyed apkamSymmetricKey decrypts'))));
      expect(response.atAuthKeys!.apkamSymmetricKey, isNull,
          reason: 'a key that decrypts nothing is never kept');
      expect(response.atAuthKeys!.defaultEncryptionPrivateKey, isNull);
    });
  });

  group('the published polling regime', () {
    test('is these numbers', () {
      // Raw literals on purpose. These ARE the published defaults, so a
      // change to one has to be a deliberate edit here, and that edit is the
      // review — asserting them against the constants that declare them
      // would follow any change silently.
      expect(AtEnrollment.defaultRetryInterval, const Duration(seconds: 2));
      expect(AtEnrollment.defaultMaxRetries, 15);
      expect(AtEnrollment.defaultLogProgress, true);
    });

    test('is what a caller stating no preference actually gets', () async {
      // Observes the applied default rather than the declared one. Dart
      // resolves a default in the callee, so what a caller gets is the
      // implementation's list whichever type it holds — which is why the
      // interface declaring a different list was a documentation defect
      // rather than a behavioural one. `logProgress` is the member of the
      // list with a visible effect on a single successful poll.
      final (response, lookup, _) = await rig([Poll.approved]);
      final enrollment = AtEnrollmentImpl();
      final events = <Object>[];
      final subscription = enrollment.progressStream.listen(events.add);

      await enrollment.waitForApproval(response, atLookup: lookup);
      await subscription.cancel();

      expect(events, isNotEmpty,
          reason: 'a wait that states no preference narrates itself');
    });
  });
}

/// Holds every timer of a positive duration made inside [run], so each runs
/// only as [elapse] moves this clock past it.
///
/// The code these tests run does no I/O, so once the event queue has been
/// pumped it has nothing left to run but the timers held here.
class _HeldClock {
  Duration now = Duration.zero;
  final List<_HeldTimer> _held = [];

  T run<T>(T Function() body) =>
      runZoned(body, zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
        if (duration <= Duration.zero) {
          return parent.createTimer(zone, duration, callback);
        }
        final timer = _HeldTimer(now + duration, callback);
        _held.add(timer);
        return timer;
      }));

  /// Moves the clock on to [until], running each held timer that falls due
  /// on the way in the order they fall due, the one made first among those
  /// due at once.
  Future<void> elapse(Duration until) async {
    while (true) {
      await pumpEventQueue();
      _HeldTimer? next;
      for (final timer in _held) {
        if (!timer.isActive || timer.dueAt > until) continue;
        if (next == null || timer.dueAt < next.dueAt) next = timer;
      }
      if (next == null) break;
      now = next.dueAt;
      next.fire();
    }
    now = until;
  }
}

class _HeldTimer implements Timer {
  _HeldTimer(this.dueAt, this._callback);

  final Duration dueAt;
  final void Function() _callback;
  bool _active = true;

  @override
  bool get isActive => _active;

  @override
  int get tick => _active ? 0 : 1;

  @override
  void cancel() => _active = false;

  void fire() {
    if (!_active) return;
    _active = false;
    _callback();
  }
}
