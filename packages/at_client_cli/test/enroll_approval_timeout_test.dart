import 'dart:async';
import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_client_cli/src/commands/auth_cli.dart'
    show
        EnrollerSettings,
        enrolDevice,
        reportRunAgain,
        runAgainExitCode,
        wrappedMain;
import 'package:at_commons/at_builders.dart' show VerbBuilder;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'held_timers.dart';
import 'lifecycle_rig.dart';

class _FakeVerbBuilder extends Fake implements VerbBuilder {}

/// `at_activate enroll --approval-timeout`, and the exit code 75 it shares
/// with an atServer that cannot be reached: enroll stops waiting, leaves the
/// request pending in the keyfile, says so and to run it again.
///
/// Catalogue: features/at_client_cli/enroll_approval_timeout.feature
///
/// The atServer is a mocked lookup answering by verb, and the limit's timer
/// is held, so it passes when the test says. A run through `wrappedMain`
/// names an atDirectory on a loopback port that counts the connections made
/// to it and closes each, so a run that sends anything is seen to. An exit
/// code from `enrolDevice` is the one `wrappedMain` gives what it threw:
/// [runAgainExitCode] where `reportRunAgain` answers it, else 1.
void main() {
  const atSign = approvingAtSign;
  const enrollmentId = approvedEnrollmentId;
  const limit = Duration(minutes: 5);
  late Directory dir;
  late String keysPath;
  late ServerSocket atDirectory;
  var connections = 0;

  setUpAll(() => registerFallbackValue(_FakeVerbBuilder()));

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('enroll_approval_timeout_');
    keysPath = '${dir.path}/${atSign}_wavi_key.atKeys';
    connections = 0;
    atDirectory = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    atDirectory.listen((socket) {
      connections++;
      socket.destroy();
    });
  });

  tearDown(() async {
    for (final client
        in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
      await client.stop();
    }
    AtClientImpl.atClientInstanceMap.clear();
    AtClientManager.getInstance().reset();
    await atDirectory.close();
    dir.deleteSync(recursive: true);
  });

  Future<AtClientPreference> preference() async =>
      AuthCliArgs.preferenceUnder(PqPosture.legacy)
        ..rootDomain = InternetAddress.loopbackIPv4.address
        ..rootPort = await refusedPort()
        ..namespace = 'at_activate';

  /// What one run of enroll did: the client it opened, or what it threw,
  /// with the exit code that gives, and what it printed.
  Future<({AtClient? client, Object? error, int exit, String out, String err})>
      run(MockAtLookupImpl lookUp,
          {Duration? approvalTimeout, int maxRetries = 5}) async {
    final out = _Captured();
    final err = _Captured();
    final pref = await preference();
    AtClient? client;
    Object? error;
    var exit = 0;
    await IOOverrides.runZoned(() async {
      try {
        client = await enrolDevice(
            atSign: atSign,
            settings: EnrollerSettings(pref,
                atKeysFilePath: keysPath, storagePath: '${dir.path}/storage'),
            app: 'wavi',
            device: 'phone',
            otp: () async => 'ABC123',
            namespaces: {'wavi': 'rw'},
            signingAlgo: SigningAlgoType.rsa2048,
            retryInterval: const Duration(milliseconds: 10),
            maxRetries: maxRetries,
            approvalTimeout: approvalTimeout,
            atLookUp: lookUp);
      } catch (e) {
        error = e;
        exit = reportRunAgain(e) ?? 1;
      }
    }, stdout: () => out, stderr: () => err);
    return (
      client: client,
      error: error,
      exit: exit,
      out: out.text,
      err: err.text
    );
  }

  Never notYetDecided() => throw AtAuthErrorReplyException(
      'Failed connecting to $atSign. error:AT0026:Apkam Auth Failed',
      errorCode: 'AT0026');

  /// Runs at_activate enroll through `wrappedMain` with [extra] arguments,
  /// on the counting atDirectory, or over [atLookUp] when given, and answers
  /// its exit code and stderr.
  Future<({int exit, String err})> command(List<String> extra,
      {MockAtLookupImpl? atLookUp}) async {
    final err = _Captured();
    final exit = await IOOverrides.runZoned(
        () => wrappedMain([
              'enroll', '-a', atSign, '-k', keysPath, //
              '-r', '127.0.0.1:${atDirectory.port}',
              '--posture', 'legacy',
              '-s', 'ABC123', '-p', 'wavi', '-d', 'phone', '-n', 'wavi:rw',
              ...extra,
            ],
                program: 'at_activate',
                programVersion: null,
                atLookUp: atLookUp),
        stdout: () => _Captured(),
        stderr: () => err);
    return (exit: exit, err: err.text);
  }

  /// Leaves the keyfile holding a pending request, as a run whose limit
  /// passed leaves it, and answers the key the request wrapped.
  Future<List<String>> ranOutOfTime() async {
    final wrapped = <String>[];
    final polled = Completer<void>();
    final server = approvingAtServer(
        decide: (_) async {
          if (!polled.isCompleted) polled.complete();
          notYetDecided();
        },
        wrapped: wrapped);
    final timers = HeldTimers(limit);
    final running =
        timers.run(() => run(server.lookUp, approvalTimeout: limit));
    await polled.future;
    timers.held.single.fire();
    final first = await running;
    expect(first.exit, runAgainExitCode,
        reason: 'the control: the first run ran out of time');
    return wrapped;
  }

  test(
      'enroll not approved within --approval-timeout exits 75 and keeps the '
      'request', () async {
    final wrapped = <String>[];
    final polled = Completer<void>();
    final server = approvingAtServer(
        decide: (_) async {
          if (!polled.isCompleted) polled.complete();
          notYetDecided();
        },
        wrapped: wrapped);
    final timers = HeldTimers(limit);
    final running = timers.run(
        () => command(['--approval-timeout', '5m'], atLookUp: server.lookUp));
    await polled.future;
    expect(timers.held, hasLength(1),
        reason:
            'the control: --approval-timeout reached the wait as its limit');

    timers.held.single.fire();
    final result = await running;

    expect(
        result.err,
        contains('No approval of enrollment $enrollmentId of $atSign was seen '
            'within 5m.\n'
            'The request is still undecided.\n'
            'The request is still pending in the keyfile $keysPath. Run the '
            'same command again to go on waiting for it.\n'
            'To give the request up instead, run at_activate cancel -a '
            '$atSign -k $keysPath, and ask the Atsign\'s manager to deny or '
            'revoke it.\n'));
    expect(result.err, isNot(contains('ERROR')));
    expect(await pendingIn(keysPath, atSign), [enrollmentId]);
    expect(result.exit, 75);
  });

  test('enroll run again after 75 resumes the request without the passcode',
      () async {
    final wrapped = await ranOutOfTime();
    final server =
        approvingAtServer(decide: (_) async => true, wrapped: wrapped);

    final again = await run(server.lookUp);

    expect(again.error, isNull);
    expect(again.exit, 0);
    expect(server.sent.where((c) => c.startsWith('enroll:')), isEmpty,
        reason: 'no enrollment request is sent');
    expect(server.sent.where((c) => c.contains('ABC123')), isEmpty,
        reason: 'the passcode is not sent');
    final keys = await FileAtKeysIo(filePath: (_) => keysPath).read(atSign);
    expect(keys.pendingEnrollmentIds, isEmpty);
    expect(keys.enrollmentToAuthenticateAs(), enrollmentId,
        reason: 'the approval is filed');
    await again.client!.stop();
  });

  test(
      'enroll refuses an --approval-timeout of zero or less, or one that does '
      'not parse', () async {
    for (final value in ['0s', '5', 'soon']) {
      final result = await command(['--approval-timeout', value]);

      expect(
          result.err,
          contains('Argument error for command enroll: --approval-timeout '
              'must be a duration above zero such as 5m or 300s'),
          reason: value);
      expect(result.err, contains('Usage: enroll'),
          reason: '$value: the usage is printed');
      expect(result.exit, 1, reason: value);
      expect(connections, 0, reason: '$value: nothing is sent');
      expect(File(keysPath).existsSync(), isFalse, reason: value);
    }

    final control = await command(['--approval-timeout', '5m']);
    expect(connections, greaterThan(0),
        reason: 'the control: a value above zero gets as far as sending');
    expect(control.err, isNot(contains('Argument error')));
  });

  test(
      'enroll that cannot reach the atServer to send its request exits 1 as '
      'before', () async {
    final result = await command([]);

    expect(connections, greaterThan(0),
        reason: 'the control: it tried to reach the atServer');
    expect(result.err, contains('ERROR: enroll'),
        reason: 'it fails as any other failure does');
    expect(result.err, contains('Please try again or contact support'));
    expect(result.err, isNot(contains('Run the same command again')));
    expect(await pendingIn(keysPath, atSign), isEmpty);
    expect(result.exit, 1);
  });

  test('enroll names a limit below a millisecond as it was given', () async {
    const short = Duration(milliseconds: 1, microseconds: 500);
    final wrapped = await ranOutOfTime();
    final polled = Completer<void>();
    final server = approvingAtServer(
        decide: (_) async {
          if (!polled.isCompleted) polled.complete();
          notYetDecided();
        },
        wrapped: wrapped);
    final timers = HeldTimers(short);
    final running =
        timers.run(() => run(server.lookUp, approvalTimeout: short));
    await polled.future;

    timers.held.single.fire();
    final result = await running;

    expect(
        result.err,
        contains('No approval of enrollment $enrollmentId of $atSign was seen '
            'within 1ms,500us.\n'));
    expect(server.sent.where((c) => c.startsWith('enroll:')), isEmpty,
        reason: 'the control: it waited on the request the keyfile holds');
    expect(result.exit, 75);
  });

  test(
      'enroll that cannot reach the atServer for more than --max-retries polls '
      'in a row exits 75 and keeps the request', () async {
    final wrapped = await ranOutOfTime();
    var polls = 0;
    final server = approvingAtServer(
        decide: (_) async {
          polls++;
          throw AtConnectException('Connection refused');
        },
        wrapped: wrapped);

    final again = await run(server.lookUp, maxRetries: 2);

    expect(polls, 3,
        reason: 'the control: 3 polls in a row failed to reach the atServer');
    expect(
        again.err,
        contains('The atServer of $atSign could not be reached while waiting '
            'for enrollment $enrollmentId: '));
    expect(
        again.err,
        contains('The request is still pending in the keyfile $keysPath. Run '
            'the same command again to go on waiting for it.'));
    expect(await pendingIn(keysPath, atSign), [enrollmentId]);
    expect(again.exit, 75);
  });

  test(
      'enroll whose last poll after --approval-timeout cannot reach the '
      'atServer says so and exits 75', () async {
    final wrapped = await ranOutOfTime();
    final polled = Completer<void>();
    var polls = 0;
    final server = approvingAtServer(
        decide: (_) async {
          polls++;
          if (!polled.isCompleted) {
            polled.complete();
            notYetDecided();
          }
          throw AtConnectException('Connection refused');
        },
        wrapped: wrapped);
    final timers = HeldTimers(limit);
    final running =
        timers.run(() => run(server.lookUp, approvalTimeout: limit));
    await polled.future;

    timers.held.single.fire();
    final result = await running;

    expect(polls, 2,
        reason: 'the control: one poll undecided, then the last poll');
    expect(
        result.err,
        contains('No approval of enrollment $enrollmentId of $atSign was seen '
            'within 5m.\n'
            'Its last poll could not reach the atServer.\n'
            'The request is still pending in the keyfile $keysPath.'));
    expect(await pendingIn(keysPath, atSign), [enrollmentId]);
    expect(result.exit, 75);
  });

  test('enroll whose request is denied while it waits exits 1, not 75',
      () async {
    final server = approvingAtServer(
        decide: (_) async => throw AtAuthErrorReplyException(
            'Failed connecting to $atSign. error:AT0025:denied',
            errorCode: 'AT0025'),
        wrapped: []);

    final result = await run(server.lookUp, approvalTimeout: limit);

    expect(result.error, isA<AtEnrollmentDeniedException>());
    expect(result.exit, 1);
    expect(await pendingIn(keysPath, atSign), isEmpty,
        reason: 'the denial cleared the request');
  });

  group('AuthCliArgs.expiryIn', () {
    Duration? parsed(String expiry, {bool zeroIsNever = false}) =>
        AuthCliArgs.expiryIn(
            AuthCliArgs()
                .createEnrollCommandParser()
                .parse(['--expiry=$expiry']),
            zeroIsNever: zeroIsNever);

    test('reads each unit, alone and combined, from 1ms to 36525d', () {
      for (final (given, expected) in const [
        (
          '2d,1h,10m,20s,999ms',
          Duration(
              days: 2, hours: 1, minutes: 10, seconds: 20, milliseconds: 999)
        ),
        ('1w', Duration(days: 7)),
        ('5min', Duration(minutes: 5)),
        ('3600s', Duration(hours: 1)),
        ('1ms', Duration(milliseconds: 1)),
        ('1000us', Duration(milliseconds: 1)),
        ('36525d', Duration(days: 36525)),
      ]) {
        expect(parsed(given), expected, reason: given);
        expect(parsed(given, zeroIsNever: true), expected, reason: given);
      }
    });

    test('reads zero only where it means no expiry', () {
      expect(parsed('0s', zeroIsNever: true), Duration.zero);
      expect(() => parsed('0s'), throwsArgumentError);
    });

    test('refuses what is not a duration, by name', () {
      for (final given in ['1h,2h', '5', '1.5h', '1h 2h']) {
        expect(
            () => parsed(given, zeroIsNever: true),
            throwsA(isA<ArgumentError>().having((e) => e.message, 'message',
                contains('"$given" is not a duration'))),
            reason: given);
      }
    });

    test('refuses a duration outside 1ms to 36525d, or not whole milliseconds',
        () {
      for (final given in [
        '-1h',
        '-1ms',
        '500us',
        '3us',
        '1500us',
        '36525d,1ms',
        '36526d',
        '200000000d',
        '-200000000d',
        '106751991d',
      ]) {
        for (final zeroIsNever in [true, false]) {
          expect(
              () => parsed(given, zeroIsNever: zeroIsNever),
              throwsA(isA<ArgumentError>().having((e) => e.message, 'message',
                  contains('"$given" must be from 1ms to 36525d'))),
              reason: given);
        }
      }
    });
  });

  group('AuthCliArgs.approvalTimeoutIn', () {
    Duration? parsed(List<String> args) => AuthCliArgs.approvalTimeoutIn(
        AuthCliArgs().createEnrollCommandParser().parse(args));

    test('reads the form --expiry takes, and null when not given', () {
      expect(parsed(['--approval-timeout', '5m']), limit);
      expect(parsed(['--approval-timeout', '1h,30s']),
          const Duration(hours: 1, seconds: 30));
      expect(parsed([]), isNull);
    });
  });
}

/// Stands in for stdout or stderr, keeping what is written to it.
class _Captured implements Stdout {
  final List<String> written = [];

  String get text => written.join();

  @override
  void write(Object? object) => written.add('$object');

  @override
  void writeln([Object? object = '']) => written.add('$object\n');

  @override
  bool get hasTerminal => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
