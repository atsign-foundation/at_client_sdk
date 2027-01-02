import 'dart:convert';
import 'dart:io';

import 'package:at_chops/at_chops.dart';
import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_client_cli/src/commands/auth_cli.dart' show autoApprove;
import 'package:at_commons/at_builders.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'at_activate_rig.dart';
import 'fake_terminal.dart';
import 'lifecycle_rig.dart';

class _MockNotificationService extends Mock implements NotificationService {}

/// An enrollment as the atServer holds it.
typedef _Enrollment = ({
  String app,
  String device,
  String status,
  Map<String, String>? namespaces
});

/// The commands that decide one enrollment: its name, the status it acts on
/// and the word it says once done.
const _commands = [
  ('deny', 'pending', 'Denied'),
  ('revoke', 'approved', 'Revoked'),
  ('unrevoke', 'revoked', 'Un-Revoked'),
  ('delete', 'denied', 'Deleted'),
];

/// Refusal texts modelled on an atServer's, one for each command's decision
/// on `e1`.
const _refusals = {
  'deny': 'Illegal state exception : Failed to deny enrollment id: e1. '
      'Cannot deny a approved enrollment. Only pending enrollments can be '
      'denied',
  'revoke': 'Illegal state exception : Failed to revoke enrollment id: e1. '
      'Cannot revoke a revoked enrollment. Only approved enrollments can be '
      'revoked',
  'unrevoke': 'Illegal state exception : Failed to unrevoke enrollment id: '
      'e1. Cannot un-revoke a approved enrollment. Only revoked enrollments '
      'can be un-revoked',
  'delete': 'Illegal state exception : Failed to delete enrollment id: e1 | '
      'Cause: Cannot delete approved enrollments. Only denied and revoked '
      'enrollments can be deleted',
};

/// `at_activate deny`, `revoke`, `unrevoke` and `delete` send the decision
/// for the enrollments they name, and report one the atServer refuses;
/// `approve` and `auto` show, and can limit, the namespaces they approve.
///
/// Catalogue: features/at_client_cli/at_activate_decisions.feature
/// Catalogue: features/at_client_cli/at_activate_namespaces.feature
///
/// A run is in this process, through `wrappedMain`, or for `auto` through
/// `autoApprove` on a client handed its notifications, over a mocked atServer
/// that records what it is sent.
void main() {
  final dir = ActivateDirectory('decisions_');
  final keyfile = dir.keyfile;

  Future<ActivateRun> run(List<String> args, ActivateServer server,
          {String input = '', bool terminal = false}) =>
      runAtActivate(args,
          atLookUp: server.lookUp,
          stdin: FakeStdin(hasTerminal: terminal, input: input));

  for (final (command, status, done) in _commands) {
    test(
        'Given an enrollment e1, when at_activate $command -i e1 runs, then '
        'the only decision sent is '
        'enroll:$command:{"enrollmentId":"e1"}, stdout says $done e1, and it '
        'exits 0', () async {
      final server = _server({'e1': _enrollment(status)});

      final run_ = await run(
          commandArgs(command, await keyfile(), ['-i', 'e1']), server);

      expect(
          _decisionsSent(server), ['enroll:$command:{"enrollmentId":"e1"}\n']);
      expect(LineSplitter.split(run_.out), contains('$done e1'));
      expect(run_.code, 0, reason: run_.err);
    });
  }

  for (final (command, status, done)
      in _commands.where((c) => c.$1 != 'delete')) {
    test(
        'Given the atServer lists wavi/phone, wavi/tablet, wavi/laptop and '
        'buzz/phone as $status, when at_activate $command --arx wavi --drx '
        "'phone|tablet' runs, then it asks for the $status enrollments, "
        'decides wavi/phone and wavi/tablet and no other, says $done for '
        'each, and exits 0', () async {
      final server = _server({
        'wavi-phone': _enrollment(status),
        'wavi-tablet': _enrollment(status, device: 'tablet'),
        'wavi-laptop': _enrollment(status, device: 'laptop'),
        'buzz-phone': _enrollment(status, app: 'buzz'),
      });

      final run_ = await run(
          commandArgs(command, await keyfile(),
              ['--arx', 'wavi', '--drx', 'phone|tablet']),
          server);

      expect(server.sent.where((c) => c.startsWith('enroll:list')),
          ['enroll:list:{"enrollmentStatusFilter":["$status"]}\n']);
      expect(
          _decisionsSent(server),
          unorderedEquals([
            'enroll:$command:{"enrollmentId":"wavi-phone"}\n',
            'enroll:$command:{"enrollmentId":"wavi-tablet"}\n',
          ]));
      expect(LineSplitter.split(run_.out),
          containsAll(['$done wavi-phone', '$done wavi-tablet']));
      expect(run_.code, 0, reason: run_.err);
    });
  }

  for (final (command, status, done) in _commands) {
    test(
        'Given an atServer that refuses the decision, when at_activate '
        '$command -i e1 runs, then stderr says ERROR: $command : with the '
        "atServer's reason, stdout does not say $done e1, and it exits 1",
        () async {
      final reason = _refusals[command]!;
      final server = _server({'e1': _enrollment(status)},
          refusal: AtLookUpException.errorReply('AT0032', reason));

      final run_ = await run(
          commandArgs(command, await keyfile(), ['-i', 'e1']), server);

      expect(
          _decisionsSent(server), ['enroll:$command:{"enrollmentId":"e1"}\n'],
          reason: 'the control: the decision was sent');
      expect(LineSplitter.split(run_.err),
          contains(stringContainsInOrder(['ERROR: $command : ', reason])));
      expect(run_.out, isNot(contains('$done e1')));
      expect(run_.code, 1, reason: run_.err);
    });
  }

  test(
      'Given an atServer that does not hold nosuch, when at_activate revoke '
      '-i nosuch runs, then stderr names nosuch, stdout does not say '
      'Revoked, and it exits 1', () async {
    final server = _server({});

    final run_ = await run(
        commandArgs('revoke', await keyfile(), ['-i', 'nosuch']), server);

    expect(
        server.sent
            .where((c) => c.startsWith('enroll:') && c.contains('"nosuch"')),
        isNotEmpty,
        reason: 'the control: the atServer was asked about it');
    expect(run_.err, contains('nosuch'));
    expect(run_.out, isNot(contains('Revoked')));
    expect(run_.code, 1, reason: run_.err);
  });

  test(
      'Given an interactive session at a terminal, when deny -i e1, revoke '
      '-i e2, unrevoke -i e3 and delete -i e4 are typed, then exactly those '
      'four decisions are sent, in that order, and the session exits 0',
      () async {
    final server = _server({
      'e1': _enrollment('pending'),
      'e2': _enrollment('approved'),
      'e3': _enrollment('revoked'),
      'e4': _enrollment('denied'),
    });

    final run_ = await run(commandArgs('interactive', await keyfile()), server,
        input: 'deny -i e1\nrevoke -i e2\nunrevoke -i e3\ndelete -i e4\nexit\n',
        terminal: true);

    expect(_decisionsSent(server), [
      'enroll:deny:{"enrollmentId":"e1"}\n',
      'enroll:revoke:{"enrollmentId":"e2"}\n',
      'enroll:unrevoke:{"enrollmentId":"e3"}\n',
      'enroll:delete:{"enrollmentId":"e4"}\n',
    ]);
    expect(run_.code, 0, reason: run_.err);
  });

  /// Runs `at_activate auto` with [options] on [keys] over [server] as it
  /// announces each of [arriving], until it ends, and hands back what it
  /// printed.
  Future<({String out, String err})> auto(
      String keys, ActivateServer server, List<String> arriving,
      [List<String> options = const []]) async {
    final notifications = _MockNotificationService();
    when(() => notifications.subscribe(
            regex: any(named: 'regex'),
            shouldDecrypt: any(named: 'shouldDecrypt')))
        .thenAnswer((_) => Stream.fromIterable(arriving.map(_announcing)));
    final args = AuthCliArgs().createAutoApproveCommandParser().parse([
      ...commandArgs('auto', keys).skip(1),
      '--arx', 'wavi', '--drx', 'phone', //
      ...options,
    ]);
    final out = CapturedOutput();
    final err = CapturedOutput();
    await IOOverrides.runZoned(() async {
      final client = await Atsign(approvingAtSign).open(
          keys: FileAtKeysIo(filePath: (_) => keys),
          preference: AtClientPreference()
            ..rootDomain = '127.0.0.1'
            ..rootPort = 1,
          storage: InMemoryAtClientStorage(
              atSign: approvingAtSign, closedByClient: true),
          atLookUp: server.lookUp,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder:
              CacheableSecondaryAddressFinder('127.0.0.1', 1),
          serviceFactory: ServiceFactoryWithNoOpSyncService());
      client.notificationService = notifications;
      await autoApprove(args, client);
      await client.stop();
    }, stdout: () => out, stderr: () => err);
    return (out: out.text, err: err.text);
  }

  group('at_activate shows, and can limit, the namespaces it approves', () {
    late String keys;
    late List<String> shownBefore;
    setUp(() async => keys = await keyfile());

    /// An atServer holding [held] as requests `e1`, `e2` and so on, which
    /// [keys] can approve, and which adds to [shownBefore] what stdout held
    /// as each approval was sent.
    Future<ActivateServer> showing(List<Map<String, String>?> held) async {
      shownBefore = [];
      final stored =
          await FileAtKeysIo(filePath: (_) => keys).read(approvingAtSign);
      return _server({
        for (final (i, namespaces) in held.indexed)
          'e${i + 1}': (
            app: 'wavi',
            device: 'phone',
            status: 'pending',
            namespaces: namespaces
          ),
      },
          wrappingTo: stored.encryptionKeyPair!.atPublicKey.publicKey,
          onApprove: () => shownBefore.add((stdout as CapturedOutput).text));
    }

    test(
        'auto_approve shows the namespaces a matching request asks for before '
        'approving it', () async {
      final server = await showing([
        {'wavi': 'rw', 'buzz': 'r'}
      ]);

      final run_ = await auto(keys, server, ['e1']);

      expect(shownBefore, [contains('Namespaces: buzz:r,wavi:rw\n')],
          reason: run_.err);
      expect(_decided(server), ['approve e1']);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
        "approve with name patterns shows each matching request's namespaces "
        'before approving it', () async {
      final server = await showing([
        {'wavi': 'rw', 'buzz': 'r'},
        {'*': 'rw', '__manage': 'r'},
      ]);

      final run_ = await run(
          commandArgs('approve', keys, ['--arx', 'wavi', '--drx', 'phone']),
          server);

      expect(
          shownBefore,
          [
            allOf(contains('Namespaces: buzz:r,wavi:rw\n'),
                isNot(contains('__manage'))),
            contains('Namespaces: *:rw,__manage:r\n'),
          ],
          reason: run_.err);
      expect(_decided(server), ['approve e1', 'approve e2']);
      expect(run_.code, 0, reason: run_.err);
    });

    test(
        'auto_approve reports a matching request the atServer no longer '
        'holds, and goes on listening', () async {
      final server = await showing([
        {'wavi': 'rw'}
      ]);

      final run_ = await auto(keys, server, ['gone', 'e1']);

      expect(LineSplitter.split(run_.err),
          contains(contains('gone.new.enrollments.__manage')));
      expect(_decided(server), ['approve e1']);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a request within the list is approved', () async {
      final server = await showing([
        {'wavi': 'r', 'buzz': 'r'}
      ]);

      final run_ = await auto(
          keys, server, ['e1'], ['--namespaces', 'wavi:rw,buzz:r']);

      expect(_decided(server), ['approve e1'], reason: run_.err);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a request asking for a namespace outside the list is passed over',
        () async {
      final server = await showing([
        {'wavi': 'rw', 'notes': 'rw'},
        {'wavi': 'rw'},
      ]);

      final run_ = await auto(
          keys, server, ['e1', 'e2'], ['--namespaces', 'wavi:rw,buzz:r']);

      expect(LineSplitter.split(run_.err),
          contains('Not approving e1: notes:rw is not in --namespaces'));
      expect(_decided(server), ['approve e2'],
          reason: 'e1 is neither approved nor denied, and with a limit of 1 '
              'the run goes on to e2');
      expect(run_.out, contains('Approved 1 requests - limit was 1 - done.'));
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a request asking for more access than listed is passed over',
        () async {
      final server = await showing([
        {'buzz': 'rw'},
        {'buzz': 'r'},
      ]);

      final run_ = await auto(
          keys, server, ['e1', 'e2'], ['--namespaces', 'wavi:rw,buzz:r']);

      expect(LineSplitter.split(run_.err),
          contains('Not approving e1: buzz:rw is more than --namespaces '
              'allows'));
      expect(_decided(server), ['approve e2']);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
        'every namespace, and managing enrollments, pass only when the list '
        'names them', () async {
      const held = [
        {'*': 'rw'},
        {'__manage': 'rw'},
        {'wavi': 'rw'},
      ];
      final narrow = await showing(held);

      final narrowRun = await auto(
          keys, narrow, ['e1', 'e2', 'e3'], ['--namespaces', 'wavi:rw']);

      expect(
          LineSplitter.split(narrowRun.err),
          containsAll([
            'Not approving e1: *:rw is not in --namespaces',
            'Not approving e2: __manage:rw is not in --namespaces',
          ]));
      expect(_decided(narrow), ['approve e3']);

      final wide = await showing(held);

      final wideRun =
          await auto(keys, wide, ['e2', 'e1'], ['--namespaces', '*:rw']);

      expect(LineSplitter.split(wideRun.err),
          contains('Not approving e2: __manage:rw is not in --namespaces'));
      expect(_decided(wide), ['approve e1']);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a list that cannot be read is refused before anything is sent',
        () async {
      final server = await showing([
        {'wavi': 'rw'}
      ]);
      Future<(int, String)> refusalOf(String command, List<String> args) async {
        final run_ = await run(
            commandArgs(command, keys, [...args, '--namespaces', 'wavi']),
            server);
        final said = 'Argument error for command $command: ';
        return (
          run_.code,
          LineSplitter.split(run_.err)
              .firstWhere((line) => line.startsWith(said), orElse: () => '')
              .replaceFirst(said, '')
        );
      }

      final enroll =
          await refusalOf('enroll', ['--app', 'wavi', '--device', 'phone']);
      expect(enroll.$2, contains('names no access'), reason: 'the control');

      for (final command in ['auto', 'approve']) {
        expect(
            await refusalOf(command, ['--arx', 'wavi', '--drx', 'phone']),
            enroll);
      }
      expect(server.sent, isEmpty);
      verifyNever(server.lookUp.pkamAuthenticate);
    });

    test(
        'without the option, a matching request is approved whatever it asks '
        'for', () async {
      final server = await showing([
        {'*': 'rw'}
      ]);

      final run_ = await auto(keys, server, ['e1']);

      expect(shownBefore, [contains('Namespaces: *:rw\n')], reason: run_.err);
      expect(_decided(server), ['approve e1']);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
        'approve -i exits 1 when --namespaces passes over the request it '
        'names, where name patterns leave the exit code 0', () async {
      for (final (held, why) in <(Map<String, String>?, String)>[
        (
          {'notes': 'r', 'wavi': 'r'},
          'notes:r is not in --namespaces'
        ),
        ({'wavi': 'rw'}, 'wavi:rw is more than --namespaces allows'),
        (null, 'it names no namespaces'),
      ]) {
        final server = await showing([
          held,
          {'wavi': 'r'},
        ]);
        Future<ActivateRun> approving(List<String> selecting) => run(
            commandArgs(
                'approve', keys, [...selecting, '--namespaces', 'wavi:r']),
            server);

        final byId = await approving(['-i', 'e1']);

        expect(
            LineSplitter.split(byId.err).where((line) => line.isNotEmpty),
            ['Connecting ... Connected', 'Not approving e1: $why']);
        expect(byId.code, 1, reason: byId.err);
        expect(_decided(server), isEmpty);

        final byPattern = await approving(['--arx', 'wavi']);

        expect(LineSplitter.split(byPattern.err),
            contains('Not approving e1: $why'));
        expect(byPattern.code, 0, reason: byPattern.err);
        expect(_decided(server), ['approve e2']);
      }
      final server = await showing([
        {'notes': 'r'}
      ]);

      final session = await run(commandArgs('interactive', keys), server,
          input: 'approve -i e1 --namespaces wavi:r\nexit\n', terminal: true);

      expect(session.err, contains('e1 was not approved'));
      expect(session.code, 1, reason: session.err);
    });

    test('auto --approve-existing keeps to the list', () async {
      final server = await showing([
        {'notes': 'rw'},
        {'wavi': 'rw'},
      ]);

      await auto(keys, server, [],
          ['--approve-existing', '--namespaces', 'wavi:rw']);

      expect(_decided(server), ['approve e2']);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a namespace is compared with the list lowercased', () async {
      final server = await showing([
        {'__MANAGE': 'r'},
        {'WAVI': 'rw'},
      ]);

      await auto(keys, server, ['e1', 'e2'], ['--namespaces', '*:r,wAvi:rw']);

      expect(_decided(server), ['approve e2']);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('any entry of the list that covers a namespace is enough', () async {
      for (final list in ['*:rw,notes:r', 'notes:r,*:rw']) {
        final server = await showing([
          {'notes': 'rw'},
          {'*': 'rw'},
          {'__manage': 'rw'},
        ]);

        final run_ = await run(
            commandArgs(
                'approve', keys, ['--arx', 'wavi', '--namespaces', list]),
            server);

        expect(_decided(server), ['approve e1', 'approve e2'],
            reason: '$list: ${run_.err}');
        expect(LineSplitter.split(run_.err),
            contains('Not approving e3: __manage:rw is not in --namespaces'));
      }
      for (final list in ['notes:rw,Notes:r', 'notes:r,Notes:rw']) {
        final server = await showing([
          {'notes': 'rw'}
        ]);

        await run(
            commandArgs('approve', keys, ['-i', 'e1', '--namespaces', list]),
            server);

        expect(_decided(server), ['approve e1'], reason: list);
      }
    });

    test('a name in the list matches that namespace exactly', () async {
      final server = await showing([
        {'data.wavi': 'rw'},
        {'data.wavi': 'r'},
        {'wavi': 'r'},
      ]);

      final run_ = await run(
          commandArgs(
              'approve', keys, ['--arx', 'wavi', '--namespaces', 'wavi:r']),
          server);

      expect(
          LineSplitter.split(run_.err),
          containsAll([
            'Not approving e1: data.wavi:rw is not in --namespaces',
            'Not approving e2: data.wavi:r is not in --namespaces',
          ]));
      expect(_decided(server), ['approve e3']);
    });

    test(
        'approve and auto refuse a list giving an access other than r or rw, '
        'before anything is sent', () async {
      final server = await showing([
        {'wavi': 'rw'}
      ]);
      for (final command in ['approve', 'auto']) {
        for (final item in ['wavi:RW', 'wavi:wr', 'wavi:w']) {
          final run_ = await run(
              commandArgs(command, keys, [
                '--arx', 'wavi', '--drx', 'phone', //
                '--namespaces', 'buzz:r,$item',
              ]),
              server);

          expect(
              run_.err,
              contains('Argument error for command $command: --namespaces item '
                  '"$item" gives an access other than r or rw'));
          expect(run_.code, isNot(0));
        }
      }
      expect(server.sent, isEmpty);
      verifyNever(server.lookUp.pkamAuthenticate);
    });

    test('enroll sends the access --namespaces gives as it is typed',
        () async {
      for (final access in ['RW', 'wr']) {
        final server =
            approvingAtServer(decide: (_) async => true, wrapped: []);

        final run_ = await runAtActivate(
            commandArgs('enroll', '${dir.path}/$access.atKeys', [
              '-s', 'ABC123', '-p', 'wavi', '-d', 'phone', //
              '-n', 'wavi:$access',
            ]),
            atLookUp: server.lookUp);

        expect(server.sent,
            contains(stringContainsInOrder(['enroll:request', '"$access"'])),
            reason: run_.err);
      }
    });

    test('a request that names no namespaces is not within any list',
        () async {
      for (final named in [null, <String, String>{}]) {
        final server = await showing([
          named,
          {'wavi': 'r'},
        ]);

        final run_ =
            await auto(keys, server, ['e1', 'e2'], ['--namespaces', '*:rw']);

        expect(LineSplitter.split(run_.err),
            contains('Not approving e1: it names no namespaces'));
        expect(_decided(server), ['approve e2']);
      }
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
        'without the option, a request that names no namespaces is sent for '
        'approval', () async {
      final server = await showing([null]);

      await auto(keys, server, ['e1']);

      expect(_decided(server), ['approve e1']);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('approve and auto take -n for --namespaces, as enroll does', () {
      final args = AuthCliArgs();
      for (final parser in [
        args.createEnrollCommandParser(),
        args.createApproveCommandParser(),
        args.createAutoApproveCommandParser(),
      ]) {
        expect(parser.findByAbbreviation('n')?.name, 'namespaces');
      }
    });

    test('a list a session line cannot read does not fail the session',
        () async {
      final server = await showing([]);

      final run_ = await run(commandArgs('interactive', keys), server,
          input: 'approve --arx wavi --namespaces wavi\nexit\n',
          terminal: true);

      expect(run_.err,
          contains('Argument error for command approve: --namespaces item'));
      expect(run_.code, 0, reason: run_.err);
    });
  });
}

_Enrollment _enrollment(String status,
        {String app = 'wavi', String device = 'phone'}) =>
    (app: app, device: device, status: status, namespaces: {app: 'rw'});

/// The notification by which [approvingAtSign]'s atServer announces the
/// request [id].
AtNotification _announcing(String id) => AtNotification(
    'n-$id',
    '$id.new.enrollments.__manage$approvingAtSign',
    approvingAtSign,
    approvingAtSign,
    DateTime.now().millisecondsSinceEpoch,
    'key',
    false)
  ..value = jsonEncode({'appName': 'wavi', 'deviceName': 'phone'});

/// Each decision [server] was sent, as `approve e1`.
List<String> _decided(ActivateServer server) => [
      for (final command in _decisionsSent(server))
        if (jsonDecode(command.substring(command.indexOf('{')))
            case {'enrollmentId': final String id})
          '${command.split(':')[1]} $id'
    ];

/// Every `enroll:` command [server] was sent other than the two that read,
/// `enroll:fetch` and `enroll:list`.
List<String> _decisionsSent(ActivateServer server) => [
      for (final command in server.sent)
        if (command.startsWith('enroll:') &&
            !command.startsWith('enroll:fetch') &&
            !command.startsWith('enroll:list'))
          command
    ];

/// A reason modelled on an atServer's for not holding the enrollment [id].
String _notHeld(String id) =>
    'key not found : $id.new.enrollments.__manage$approvingAtSign does not '
    'exist in keystore';

/// An atServer holding [held], keyed by enrollment id, that answers AT0015
/// for any other id and throws [refusal] for a decision when one is given.
/// Each request wraps a symmetric key to [wrappingTo], and [onApprove] is
/// called as an approval is sent.
ActivateServer _server(Map<String, _Enrollment> held,
    {AtLookUpException? refusal,
    String? wrappingTo,
    void Function()? onApprove}) {
  final lookUp = lookUpAnswering(() async => true);
  final sent = <String>[];
  final wrappedKey = wrappingTo == null
      ? null
      : base64Encode((RsaEncryptionAlgo()
            ..atPublicKey = AtPublicKey.fromString(wrappingTo))
          .encrypt(utf8.encode(AESKey.generate(32).key)));

  Map<String, Object> record(_Enrollment enrollment) => {
        'appName': enrollment.app,
        'deviceName': enrollment.device,
        if (enrollment.namespaces case final namespaces?)
          'namespace': namespaces,
        'status': enrollment.status,
        if (wrappedKey != null) 'encryptedAPKAMSymmetricKey': wrappedKey,
      };

  Future<String> answer(String command) async {
    sent.add(command);
    if (command.startsWith('enroll:list')) {
      return 'data:${jsonEncode({
            for (final MapEntry(:key, :value) in held.entries)
              '$key.new.enrollments.__manage$approvingAtSign': record(value),
          })}';
    }
    if (command.startsWith('scan')) return 'data:[]';
    final verb =
        RegExp(r'^enroll:(fetch|approve|deny|revoke|unrevoke|delete):(.*)$',
                multiLine: true)
            .firstMatch(command);
    if (verb == null) {
      throw StateError('the mocked atServer has no answer for: $command');
    }
    final id = jsonDecode(verb[2]!)['enrollmentId'] as String;
    final enrollment = held[id];
    if (enrollment == null) {
      throw AtLookUpException.errorReply('AT0015', _notHeld(id));
    }
    if (verb[1] == 'fetch') {
      return 'data:${jsonEncode(record(enrollment))}';
    }
    if (refusal != null) throw refusal;
    if (verb[1] == 'approve') onApprove?.call();
    final decided = const {
      'approve': 'approved',
      'deny': 'denied',
      'revoke': 'revoked',
      'unrevoke': 'approved',
      'delete': 'deleted',
    }[verb[1]];
    return 'data:${jsonEncode({'enrollmentId': id, 'status': decided})}';
  }

  when(() => lookUp.executeCommand(any(), auth: any(named: 'auth')))
      .thenAnswer((i) => answer(i.positionalArguments.first as String));
  when(() => lookUp.executeVerb(any())).thenAnswer((i) =>
      answer((i.positionalArguments.first as VerbBuilder).buildCommand()));
  return (lookUp: lookUp, sent: sent);
}
