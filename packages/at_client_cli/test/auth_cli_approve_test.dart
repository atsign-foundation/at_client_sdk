import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_auth/at_auth.dart'
    show AtEnrollmentResponse, EnrollmentRequestDecision;
import 'package:at_client/at_client.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_client_cli/src/commands/auth_cli.dart' as auth_cli;
import 'package:at_client_cli/src/commands/auth_cli_args.dart';
import 'package:at_commons/at_builders.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'lifecycle_rig.dart' show aliceOnLoopback;

class _MockAtClient extends Mock implements AtClient {}

class _MockEnrollmentService extends Mock implements EnrollmentService {}

class _MockNotificationService extends Mock implements NotificationService {}

class _MockRemoteSecondary extends Mock implements RemoteSecondary {}

class _FakeVerbBuilder extends Fake implements VerbBuilder {}

class _FakeListParams extends Fake implements EnrollmentListRequestParam {}

class _FakeDecision extends Fake implements EnrollmentRequestDecision {}

/// What the client throws once the atServer has approved a request whose key
/// package does not verify.
class _ApprovedUnconveyed extends Fake
    implements EnrollmentConveyanceException {
  @override
  String get message =>
      'Enrollment a0a0a0a0-1a2e-43e4-93bd-378f1d366ea7 is approved, but the '
      'key package it advertised does not verify against its _apsk, so no '
      'secrets were shared with it and it will be unable to decrypt '
      'anything. Revoke it unless this is understood.';
}

/// Collects what `at_activate` prints.
class _CapturedStdout extends Fake implements Stdout {
  final List<String> written = [];

  String get text => written.join();

  @override
  void write(Object? object) => written.add('$object');

  @override
  void writeln([Object? object = '']) => written.add('$object\n');
}

/// Catalogue: features/enrollment/approver_sees_expiry.feature
/// Catalogue: features/at_client_cli/auto_approve_keeps_listening.feature
/// Catalogue: features/at_client_cli/auto_approve_limit.feature
/// Catalogue: features/enrollment/auto_approve_from_own_atsign.feature
/// Catalogue: features/enrollment/approver_sees_names_escaped.feature
void main() {
  const b = 'b0b0b0b0-1a2e-43e4-93bd-378f1d366ea7';
  late _MockAtClient client;
  late _MockEnrollmentService service;
  late List<String> approvals;

  setUpAll(() {
    registerFallbackValue(_FakeListParams());
    registerFallbackValue(_FakeDecision());
    registerFallbackValue(_FakeVerbBuilder());
  });

  /// Answers the client's `enroll:fetch`, for any id, with a pending request.
  void answerFetch() {
    final remote = _MockRemoteSecondary();
    when(() => client.getRemoteSecondary()).thenReturn(remote);
    when(() => remote.executeVerb(any())).thenAnswer((_) async =>
        'data:${jsonEncode({
              'appName': 'wavi',
              'deviceName': 'phone',
              'namespace': {'wavi': 'rw'},
              'status': 'pending',
            })}');
  }

  /// Serves B as pending until it is approved, then with [statusAfter] and
  /// [expiresAt], or with no expiresAt at all when that is null.
  void serveB(
      {String? expiresAt,
      String statusAfter = 'approved',
      Map<String, dynamic> request = const {}}) {
    client = _MockAtClient();
    service = _MockEnrollmentService();
    approvals = [];
    when(() => client.getCurrentAtSign()).thenReturn('@alice');
    when(() => client.enrollmentService).thenReturn(service);
    answerFetch();
    when(() => service.fetchEnrollmentRequests(
            enrollmentListParams: any(named: 'enrollmentListParams')))
        .thenAnswer((_) async => [
              Enrollment.fromJSON({
                'appName': 'wavi',
                'deviceName': 'phone',
                'namespace': {'wavi': 'rw'},
                'status': approvals.isEmpty ? 'pending' : statusAfter,
                'apkamKeysExpiryInMillis': 3600000,
                if (approvals.isNotEmpty && expiresAt != null)
                  'expiresAt': expiresAt,
                ...request,
              })
                ..enrollmentId = b
            ]);
    when(() => service.approve(any())).thenAnswer((invocation) async {
      final EnrollmentRequestDecision decision =
          invocation.positionalArguments.first;
      approvals.add(decision.enrollmentId);
      return AtEnrollmentResponse(
          decision.enrollmentId, EnrollmentStatus.approved);
    });
  }

  /// Runs `at_activate auto_approve` until it has approved B, announced as
  /// the atServer announces a new request, and hands back what it printed.
  Future<_CapturedStdout> autoApproveB(
      {String appName = 'wavi', String deviceName = 'phone'}) async {
    final notifications = _MockNotificationService();
    when(() => client.notificationService).thenReturn(notifications);
    when(() => notifications.subscribe(
            regex: any(named: 'regex'),
            shouldDecrypt: any(named: 'shouldDecrypt')))
        .thenAnswer((_) => Stream.value(AtNotification(
            'n-1',
            '$b.new.enrollments.__manage@alice',
            '@alice',
            '@alice',
            DateTime.now().millisecondsSinceEpoch,
            'key',
            false)
          ..value =
              jsonEncode({'appName': appName, 'deviceName': deviceName})));
    final args = AuthCliArgs().createAutoApproveCommandParser().parse([
      ...aliceOnLoopback,
      '--${AuthCliArgs.argNameAppNameRegex}',
      'wavi',
      '--${AuthCliArgs.argNameDeviceNameRegex}',
      'phone',
    ]);
    final out = _CapturedStdout();
    await IOOverrides.runZoned(() => auth_cli.autoApprove(args, client),
        stdout: () => out);
    return out;
  }

  /// Runs `at_activate auto_approve` with a limit of one over [arriving],
  /// and hands back what it printed to stdout and to stderr; with [untilDone]
  /// false it returns once the run has settled, whether or not it has ended.
  Future<(_CapturedStdout, _CapturedStdout)> autoApproveFrom(
      List<AtNotification> arriving,
      {bool untilDone = true}) async {
    final notifications = _MockNotificationService();
    when(() => client.notificationService).thenReturn(notifications);
    when(() => notifications.subscribe(
            regex: any(named: 'regex'),
            shouldDecrypt: any(named: 'shouldDecrypt')))
        .thenAnswer((_) => Stream.fromIterable(arriving));
    final args = AuthCliArgs().createAutoApproveCommandParser().parse([
      ...aliceOnLoopback,
      '--${AuthCliArgs.argNameAppNameRegex}',
      'wavi',
      '--${AuthCliArgs.argNameDeviceNameRegex}',
      'phone',
    ]);
    final out = _CapturedStdout();
    final err = _CapturedStdout();
    await IOOverrides.runZoned(() async {
      final run = auth_cli.autoApprove(args, client);
      if (untilDone) await run;
      await pumpEventQueue();
    }, stdout: () => out, stderr: () => err);
    return (out, err);
  }

  group('at_activate prints when an enrollment it approves expires', () {
    test('approve', () async {
      serveB(expiresAt: '2026-10-17T07:00:00.000Z');
      final args = AuthCliArgs().createApproveCommandParser().parse(
          [...aliceOnLoopback, '--${AuthCliArgs.argNameAppNameRegex}', 'wavi']);
      final out = _CapturedStdout();

      await IOOverrides.runZoned(() => auth_cli.approve(args, client),
          stdout: () => out);

      expect(approvals, [b]);
      expect(out.text,
          contains('Approved $b, which expires at 2026-10-17T07:00:00.000Z\n'));
    });

    test('auto_approve', () async {
      serveB(expiresAt: '2026-10-17T07:00:00.000Z');

      final out = await autoApproveB();

      expect(approvals, [b]);
      expect(
          out.text,
          contains(
              'Approval successful; $b expires at 2026-10-17T07:00:00.000Z\n'));
    });
  });

  test('at_activate approve, when the atServer does not say when B expires',
      () async {
    serveB();
    final args = AuthCliArgs().createApproveCommandParser().parse(
        [...aliceOnLoopback, '--${AuthCliArgs.argNameAppNameRegex}', 'wavi']);
    final out = _CapturedStdout();

    await IOOverrides.runZoned(() => auth_cli.approve(args, client),
        stdout: () => out);

    expect(approvals, [b]);
    expect(out.text, contains('Approved $b\n'));
    expect(out.text, isNot(contains('expires')));
  });

  test(
      'at_activate approve, when B is revoked before the read after the '
      'approval', () async {
    serveB(expiresAt: '2026-10-17T07:00:00.000Z', statusAfter: 'revoked');
    final args = AuthCliArgs().createApproveCommandParser().parse(
        [...aliceOnLoopback, '--${AuthCliArgs.argNameAppNameRegex}', 'wavi']);
    final out = _CapturedStdout();

    await IOOverrides.runZoned(() => auth_cli.approve(args, client),
        stdout: () => out);

    expect(approvals, [b]);
    expect(out.text, contains('Approved $b, but it has since been revoked\n'));
    expect(out.text, isNot(contains('expires')));
  });

  test(
      'at_activate approve, when B is revoked before the read after the '
      'approval, through auto_approve', () async {
    serveB(expiresAt: '2026-10-17T07:00:00.000Z', statusAfter: 'revoked');

    final out = await autoApproveB();

    expect(approvals, [b]);
    expect(out.text,
        contains('Approval successful, but $b has since been revoked\n'));
    expect(out.text, isNot(contains('expires')));
  });

  /// Runs `at_activate approve` over B, filed under [names], and hands back
  /// what it printed.
  Future<String> approvingB(Map<String, String> names) async {
    serveB(request: names);
    final args = AuthCliArgs().createApproveCommandParser().parse([
      '-a',
      '@alice',
      '-r',
      '127.0.0.1:1',
      '--${AuthCliArgs.argNameAppNameRegex}',
      '^wa'
    ]);
    final out = _CapturedStdout();
    await IOOverrides.runZoned(() => auth_cli.approve(args, client),
        stdout: () => out);
    return out.text;
  }

  /// Runs `at_activate auto` as B, filed under [names], is announced, and
  /// hands back what it printed.
  Future<String> autoApprovingB(Map<String, String> names) async {
    serveB();
    final (out, _) = await autoApproveFrom([
      AtNotification('n-1', '$b.new.enrollments.__manage@alice', '@alice',
          '@alice', DateTime.now().millisecondsSinceEpoch, 'key', false)
        ..value = jsonEncode(names)
    ], untilDone: false);
    return out.text;
  }

  const filedNames = {'appName': 'wa\u001bvi', 'deviceName': 'pho\rne'};
  final handlingB = [
    ('at_activate approve', approvingB),
    ('at_activate auto', autoApprovingB),
  ];

  for (final (command, run) in handlingB) {
    test(
        "$command names the request's app and device in double quotes, "
        'escaped', () async {
      expect(await run(filedNames),
          allOf(contains(r'"wa\u001bvi"'), contains(r'"pho\u000dne"')));
    }, timeout: const Timeout(Duration(seconds: 5)));
  }

  for (final (command, run) in handlingB) {
    test(
        '$command escapes a double quote inside the app and device names it '
        'quotes', () async {
      expect(await run({'appName': 'wa"vi', 'deviceName': 'pho"ne'}),
          allOf(contains(r'"wa\"vi"'), contains(r'"pho\"ne"')),
          reason: 'the app and device names in double quotes, the quote '
              'inside each escaped');
    }, timeout: const Timeout(Duration(seconds: 5)));
  }

  test('auto_approve matches --arx and --drx case-insensitively', () async {
    serveB();

    await autoApproveB(appName: 'Wavi', deviceName: 'PHONE');

    expect(approvals, [b]);
  }, timeout: const Timeout(Duration(seconds: 5)));

  const a = 'a0a0a0a0-1a2e-43e4-93bd-378f1d366ea7';

  AtNotification announcing(String enrollmentId, String? value) =>
      AtNotification(
          'n-$enrollmentId',
          '$enrollmentId.new.enrollments.__manage@alice',
          '@alice',
          '@alice',
          DateTime.now().millisecondsSinceEpoch,
          'key',
          false)
        ..value = value;

  final request = jsonEncode({'appName': 'wavi', 'deviceName': 'phone'});

  group('auto_approve keeps listening past what it cannot act on', () {
    test('A notification that is not an enrollment request is passed over',
        () async {
      serveB();

      final (out, err) = await autoApproveFrom(
          [announcing(b, 'not an enrollment request'), announcing(b, request)]);

      expect(approvals, [b]);
      expect(out.text, contains('Approved 1 requests - limit was 1 - done.'));
      expect(err.text, contains('$b.new.enrollments.__manage@alice'),
          reason: 'the notification it could not act on is reported');
    }, timeout: const Timeout(Duration(seconds: 5)));

    test('A request whose approval fails is passed over', () async {
      serveB();

      final (out, err) = await autoApproveFrom(
          [announcing(a, request), announcing(b, request)]);

      expect(approvals, [b],
          reason: 'a is no longer awaiting approval, so only b is approved');
      expect(out.text, contains('Approved 1 requests - limit was 1 - done.'));
      expect(err.text, contains('$a.new.enrollments.__manage@alice'),
          reason: 'the failed approval is reported');
    }, timeout: const Timeout(Duration(seconds: 5)));
  });

  group('at_activate auto keeps its limit', () {
    const c = 'c0c0c0c0-1a2e-43e4-93bd-378f1d366ea7';
    late List<String> started;

    /// Serves every request in [ids] as pending until it is approved. An
    /// approval is [started] when it is asked for, and is made once
    /// [release] completes, or at once when [release] is null. Approving a
    /// request in [unconveyed] is made and then throws.
    void servePending(List<String> ids,
        {Future<void>? release, Set<String> unconveyed = const {}}) {
      client = _MockAtClient();
      service = _MockEnrollmentService();
      approvals = [];
      started = [];
      when(() => client.getCurrentAtSign()).thenReturn('@alice');
      when(() => client.enrollmentService).thenReturn(service);
      answerFetch();
      when(() => service.fetchEnrollmentRequests(
              enrollmentListParams: any(named: 'enrollmentListParams')))
          .thenAnswer((_) async => [
                for (final id in ids)
                  Enrollment.fromJSON({
                    'appName': 'wavi',
                    'deviceName': 'phone',
                    'namespace': {'wavi': 'rw'},
                    'status': approvals.contains(id) ? 'approved' : 'pending',
                    'apkamKeysExpiryInMillis': 3600000,
                  })
                    ..enrollmentId = id
              ]);
      when(() => service.approve(any())).thenAnswer((invocation) async {
        final EnrollmentRequestDecision decision =
            invocation.positionalArguments.first;
        started.add(decision.enrollmentId);
        if (release != null) await release;
        approvals.add(decision.enrollmentId);
        if (unconveyed.contains(decision.enrollmentId)) {
          throw _ApprovedUnconveyed();
        }
        return AtEnrollmentResponse(
            decision.enrollmentId, EnrollmentStatus.approved);
      });
    }

    /// Starts `at_activate auto` with [limit] over [arriving], and hands back
    /// the run and what it prints to stdout, or to [err] when one is given.
    (Future<int>, _CapturedStdout) autoWithLimit(
        int limit, List<AtNotification> arriving,
        {_CapturedStdout? err, bool approveExisting = false}) {
      final notifications = _MockNotificationService();
      when(() => client.notificationService).thenReturn(notifications);
      when(() => notifications.subscribe(
              regex: any(named: 'regex'),
              shouldDecrypt: any(named: 'shouldDecrypt')))
          .thenAnswer((_) => Stream.fromIterable(arriving));
      final args = AuthCliArgs().createAutoApproveCommandParser().parse([
        ...aliceOnLoopback,
        '--${AuthCliArgs.argNameAppNameRegex}',
        'wavi',
        '--${AuthCliArgs.argNameDeviceNameRegex}',
        'phone',
        '--${AuthCliArgs.argNameLimit}',
        '$limit',
        if (approveExisting) '--${AuthCliArgs.argNameAutoApproveExisting}',
      ]);
      final out = _CapturedStdout();
      final run = IOOverrides.runZoned(() => auth_cli.autoApprove(args, client),
          stdout: () => out, stderr: () => err ?? _CapturedStdout());
      return (run, out);
    }

    test(
        'A second matching request arrives while the first is being approved',
        () async {
      final release = Completer<void>();
      servePending([a, b], release: release.future);

      final (run, out) =
          autoWithLimit(1, [announcing(a, request), announcing(b, request)]);
      await pumpEventQueue();

      expect(started, [a],
          reason: 'while the first approval is in flight, the second request '
              'has arrived and its approval has not been asked for');

      release.complete();
      expect(await run, 1, reason: 'the command ends having approved 1');
      await pumpEventQueue();

      expect(approvals, [a], reason: 'only the first is approved');
      expect(started, [a], reason: 'the second is left pending');
      expect(out.text, contains('Approved 1 requests - limit was 1 - done.'));
    }, timeout: const Timeout(Duration(seconds: 5)));

    test('More matching requests than the limit arrive together', () async {
      servePending([a, b, c]);

      final (run, out) = autoWithLimit(2, [
        announcing(a, request),
        announcing(b, request),
        announcing(c, request),
      ]);

      expect(await run, 2, reason: 'the command ends having approved 2');
      await pumpEventQueue();

      expect(approvals, [a, b],
          reason: 'the first two are approved in the order they arrived');
      expect(started, [a, b], reason: 'the third is left pending');
      expect(out.text, contains('Approved 2 requests - limit was 2 - done.'));
    }, timeout: const Timeout(Duration(seconds: 5)));

    test(
        'An approved request whose key package does not verify counts '
        'towards the limit', () async {
      servePending([a, b], unconveyed: {a});
      final err = _CapturedStdout();

      final (run, out) = autoWithLimit(
          1, [announcing(a, request), announcing(b, request)],
          err: err);

      expect(await run, 1, reason: 'the command ends having approved 1');
      await pumpEventQueue();

      expect(approvals, [a], reason: 'the atServer approved the first');
      expect(started, [a], reason: 'the next matching request is left pending');
      expect(
          err.text,
          allOf(contains('Approved $a, with a problem: '),
              contains('Revoke it unless this is understood.')),
          reason: 'the problem is reported on stderr, whole, naming the '
              'request');
      expect(out.text, contains('Approved 1 requests - limit was 1 - done.'));
    }, timeout: const Timeout(Duration(seconds: 5)));

    test(
        'An existing request whose key package does not verify does not end '
        'the run', () async {
      servePending([a, b], unconveyed: {a});
      final err = _CapturedStdout();

      final (run, _) = autoWithLimit(2, [], err: err, approveExisting: true);

      expect(await run, 2, reason: 'the approval with a problem counts');
      expect(approvals, [a, b],
          reason: 'the other existing request is still approved');
      expect(err.text, contains('Approved $a, with a problem: '),
          reason: 'the problem is reported on stderr');
    }, timeout: const Timeout(Duration(seconds: 5)));

    test(
        'at_activate approve still approves the rest, then fails, when a key '
        'package does not verify', () async {
      servePending([a, b], unconveyed: {a});
      final err = _CapturedStdout();
      final args = AuthCliArgs().createApproveCommandParser().parse([
        ...aliceOnLoopback,
        '--${AuthCliArgs.argNameAppNameRegex}',
        'wavi',
      ]);

      final run = IOOverrides.runZoned(() => auth_cli.approve(args, client),
          stdout: () => _CapturedStdout(), stderr: () => err);

      await expectLater(run, throwsA(isA<EnrollmentConveyanceException>()),
          reason: 'the command still fails, as it did');
      expect(approvals, [a, b],
          reason: 'the request after the problem is still approved');
      expect(err.text, contains('Approved $a, with a problem: '));
    }, timeout: const Timeout(Duration(seconds: 5)));
  });

  AtNotification sentBy(String sender, String key) => AtNotification(
      'n-$sender',
      key,
      sender,
      '@alice',
      DateTime.now().millisecondsSinceEpoch,
      'key',
      false)
    ..value = jsonEncode({'appName': 'wavi', 'deviceName': 'phone'});

  test(
      'at_activate auto_approve acts only on requests announced by its own '
      'atSign', () async {
    serveB();
    const key = '@alice:$b.new.enrollments.__manage@bob';

    final (out, err) = await autoApproveFrom([
      sentBy('@bob', key),
      sentBy('@alice', '$b.new.enrollments.__manage@alice'),
    ]);

    expect('Got enrollment request ID'.allMatches(out.text), hasLength(1),
        reason: 'auto_approve does not act on a request from another atSign');
    expect(approvals, [b],
        reason: 'the request from its own atSign is approved');
    expect(err.text.split('\n'),
        contains(allOf(contains(key), contains('from "@bob"'))),
        reason: 'a warning names the sender and the key');
  }, timeout: const Timeout(Duration(seconds: 5)));

  test(
      'at_activate auto escapes the key and sender of a notification from '
      'another atSign', () async {
    serveB();

    final (out, err) = await autoApproveFrom([
      sentBy('@bob', '@alice:b0b0\u001bb0b0.new.enrollments.__manage@bob'),
    ], untilDone: false);

    expect(
        err.text.split('\n'),
        contains(allOf(
            contains(r'@alice:b0b0\u001bb0b0.new.enrollments.__manage@bob'),
            contains('from "@bob"'))),
        reason: 'one warning line names the key, its ESC written as \\u001b, '
            'and the sender in double quotes');
    expect(err.text, isNot(contains('\u001b')),
        reason: 'nothing on stderr holds an ESC');
    expect(out.text, isNot(contains('Got enrollment request ID')),
        reason: 'auto does not act on a notification from another atSign');
    expect(approvals, isEmpty);
  }, timeout: const Timeout(Duration(seconds: 5)));

  group('Given at_activate auto_approve', () {
    test(
        'when a request arrives from @Alice for a run as @alice, then it is '
        'approved', () async {
      serveB();

      await autoApproveFrom(
          [sentBy('@Alice', '$b.new.enrollments.__manage@alice')],
          untilDone: false);

      expect(approvals, [b],
          reason: 'the sender is compared in canonical form');
    }, timeout: const Timeout(Duration(seconds: 5)));

    test(
        'when a request arrives from @alice for a run as @Alice, then it is '
        'approved', () async {
      serveB();
      when(() => client.getCurrentAtSign()).thenReturn('@Alice');

      await autoApproveFrom(
          [sentBy('@alice', '$b.new.enrollments.__manage@alice')],
          untilDone: false);

      expect(approvals, [b],
          reason: 'the atSign it runs for is compared in canonical form');
    }, timeout: const Timeout(Duration(seconds: 5)));
  });

  group('Given @alice publishes a namespace key of its own', () {
    /// [keys] are on @alice's atServer. at_activate's client never syncs, so
    /// its local store holds none of them, and a scan that does not show
    /// hidden keys omits every `public:_` one, so only a remote scan showing
    /// hidden keys finds them, and only those its regex matches.
    void publishing(List<String> Function() keys) => when(() => client.getKeys(
                regex: any(named: 'regex'),
                showHiddenKeys: any(named: 'showHiddenKeys'),
                useRemoteAtServer: any(named: 'useRemoteAtServer')))
            .thenAnswer((invocation) async {
          final named = invocation.namedArguments;
          if (named[#useRemoteAtServer] != true ||
              named[#showHiddenKeys] != true) {
            return <String>[];
          }
          final regex = named[#regex] as String?;
          return [
            for (final key in keys())
              if (regex == null || RegExp(regex).hasMatch(key)) key
          ];
        });

    /// Runs `at_activate approve` for B and hands back what it printed to
    /// stderr.
    Future<String> approveB() async {
      final args = AuthCliArgs().createApproveCommandParser().parse(
          [...aliceOnLoopback, '--${AuthCliArgs.argNameAppNameRegex}', 'wavi']);
      final out = _CapturedStdout();
      final err = _CapturedStdout();
      await IOOverrides.runZoned(() => auth_cli.approve(args, client),
          stdout: () => out, stderr: () => err);
      return err.text;
    }

    const legacyExchange = {'encryptedAPKAMSymmetricKey': 'd3JhcHBlZA=='};

    test(
        'Approving a request at the legacy key exchange on an atSign that '
        'publishes a namespace key warns', () async {
      serveB(request: legacyExchange);
      publishing(() => ['public:__nskey.wavi@alice']);

      final warned = await approveB();

      expect(warned, contains('approving it conveys none of '),
          reason: 'it says the approval conveys no namespace key');
      expect(warned,
          contains('run at pqReady or above, it re-enrolls at its first start'),
          reason: 'and what the device does at each posture');
      expect(warned, contains('request again with --posture pqReady'),
          reason: 'and how to convey them');
      final revoke = RegExp(r'revoke it with `at_activate revoke ([^`]*)`')
          .firstMatch(warned)
          ?.group(1);
      expect(revoke, isNotNull,
          reason: 'naming the step that still applies once it is approved');
      final parsed = AuthCliArgs()
          .createParserForCommand(AuthCliCommand.revoke)
          .parse(revoke!.split(' '));
      expect(parsed[AuthCliArgs.argNameAtSign], '@alice',
          reason: 'a revoke command at_activate accepts as printed');
      expect(parsed[AuthCliArgs.argNameEnrollmentId], b);
      expect(warned, isNot(contains('deny it')),
          reason: 'a deny finds nothing pending once approve has run');
      expect(warned.trimRight(), endsWith('Approving as asked.'));
      expect(approvals, [b], reason: 'and approves the request as asked');
    });

    test('a request at the pq key exchange is approved without the warning',
        () async {
      serveB(request: {
        'metadata': {'keyPackage': 'signed-envelope'}
      });
      publishing(() => ['public:__nskey.wavi@alice']);

      expect(await approveB(), isNot(contains('legacy key exchange')));
      expect(approvals, [b]);
    });

    test(
        'an atSign holding only a cached copy of another atSign\'s key '
        'approves without the warning', () async {
      serveB(request: legacyExchange);
      publishing(
          () => ['cached:public:__nskey.wavi@bob', 'public:__nskey.wavi@bob']);

      expect(await approveB(), isNot(contains('legacy key exchange')));
      expect(approvals, [b]);
    });

    test(
        'an atSign whose namespace keys cannot be read approves without the '
        'warning', () async {
      serveB(request: legacyExchange);
      publishing(() => throw AtException('the atServer cannot be reached'));

      expect(await approveB(), isNot(contains('legacy key exchange')));
      expect(approvals, [b]);
    });
  });
}
