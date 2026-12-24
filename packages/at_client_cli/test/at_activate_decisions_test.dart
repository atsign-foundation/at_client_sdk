import 'dart:convert';
import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_client_cli/src/commands/auth_cli.dart' show wrappedMain;
import 'package:at_client_cli/src/commands/auth_cli_args.dart'
    show ProgramDefaults;
import 'package:at_commons/at_builders.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'fake_terminal.dart';
import 'keyfile_helpers.dart';
import 'lifecycle_rig.dart';

class _FakeVerbBuilder extends Fake implements VerbBuilder {}

/// What a run of at_activate did: its exit code and what it printed.
typedef _Run = ({int code, String out, String err});

/// An atServer a client authenticates to; it records what it is sent.
typedef _Server = ({MockAtLookupImpl lookUp, List<String> sent});

/// An enrollment as the atServer holds it.
typedef _Enrollment = ({String app, String device, String status});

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
/// for the enrollments they name, and report one the atServer refuses.
///
/// Catalogue: features/at_client_cli/at_activate_decisions.feature
///
/// A run is in this process, through `wrappedMain`, over a mocked atServer
/// that records what it is sent.
void main() {
  AtSignLogger.root_level = 'SHOUT';
  late Directory dir;

  setUpAll(() => registerFallbackValue(_FakeVerbBuilder()));

  setUp(() => dir = Directory.systemTemp.createTempSync('decisions_'));

  tearDown(() async {
    for (final client
        in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
      await client.stop();
    }
    AtClientImpl.atClientInstanceMap.clear();
    AtClientManager.getInstance().reset();
    AtSignLogger.root_level = 'SHOUT';
    dir.deleteSync(recursive: true);
  });

  Future<String> keyfile() async {
    final path = '${dir.path}/key.atKeys';
    await FileAtKeysIo(filePath: (_) => path)
        .write(approvingAtSign, randomLegacyKeys());
    return path;
  }

  List<String> commandArgs(String command, String keys,
          [List<String> extra = const []]) =>
      [
        command, '-a', approvingAtSign, '-k', keys, //
        '-r', '127.0.0.1:1', '--mca', '1',
        ...extra,
      ];

  Future<_Run> run(List<String> args, _Server server,
      {String input = '', bool terminal = false}) async {
    final out = CapturedOutput();
    final err = CapturedOutput();
    final standardInput = FakeStdin(hasTerminal: terminal, input: input);
    final code = await IOOverrides.runZoned(
        () => wrappedMain(args,
            program: 'at_activate',
            programVersion: null,
            defaults: ProgramDefaults.none,
            commands: const [],
            atLookUp: server.lookUp),
        stdin: () => standardInput,
        stdout: () => out,
        stderr: () => err);
    return (code: code, out: out.text, err: err.text);
  }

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
      expect(LineSplitter.split(run_.out), isNot(contains('$done e1')));
      expect(run_.code, 1, reason: run_.err);
    });
  }

  test(
      'Given the atServer answers enroll:fetch for nosuch with AT0015, when '
      'at_activate revoke -i nosuch runs, then stderr holds the atServer\'s '
      'reason, no decision is sent, and it exits 1', () async {
    final server = _server({});

    final run_ = await run(
        commandArgs('revoke', await keyfile(), ['-i', 'nosuch']), server);

    expect(server.sent.where((c) => c.startsWith('enroll:fetch')),
        ['enroll:fetch:{"enrollmentId":"nosuch"}\n'],
        reason: 'the control: the atServer was asked for it');
    expect(run_.err, contains(_notHeld('nosuch')));
    expect(_decisionsSent(server), isEmpty);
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
}

_Enrollment _enrollment(String status,
        {String app = 'wavi', String device = 'phone'}) =>
    (app: app, device: device, status: status);

/// Every `enroll:` command [server] was sent other than the two that read,
/// `enroll:fetch` and `enroll:list`.
List<String> _decisionsSent(_Server server) => [
      for (final command in server.sent)
        if (command.startsWith('enroll:') &&
            !command.startsWith('enroll:fetch') &&
            !command.startsWith('enroll:list'))
          command
    ];

/// The reason an atServer gives for not holding the enrollment [id].
String _notHeld(String id) =>
    'key not found : $id.new.enrollments.__manage$approvingAtSign does not '
    'exist in keystore';

/// An atServer holding [held], keyed by enrollment id, that throws [refusal]
/// for a decision when one is given.
_Server _server(Map<String, _Enrollment> held, {AtLookUpException? refusal}) {
  final lookUp = lookUpAnswering(() async => true);
  final sent = <String>[];

  Map<String, Object> record(_Enrollment enrollment) => {
        'appName': enrollment.app,
        'deviceName': enrollment.device,
        'namespace': {enrollment.app: 'rw'},
        'status': enrollment.status,
      };

  Future<String> answer(String command) async {
    sent.add(command);
    if (command.startsWith('enroll:list')) {
      return 'data:${jsonEncode({
            for (final MapEntry(:key, :value) in held.entries)
              '$key.new.enrollments.__manage$approvingAtSign': record(value),
          })}';
    }
    final verb = RegExp(r'^enroll:(fetch|deny|revoke|unrevoke|delete):(.*)$',
            multiLine: true)
        .firstMatch(command);
    if (verb == null) {
      throw StateError('the mocked atServer has no answer for: $command');
    }
    final id = jsonDecode(verb[2]!)['enrollmentId'] as String;
    if (verb[1] == 'fetch') {
      final enrollment = held[id];
      if (enrollment == null) {
        throw AtLookUpException.errorReply('AT0015', _notHeld(id));
      }
      return 'data:${jsonEncode(record(enrollment))}';
    }
    if (refusal != null) throw refusal;
    final decided = const {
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
