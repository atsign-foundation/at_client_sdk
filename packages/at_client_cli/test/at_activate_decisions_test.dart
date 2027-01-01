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
  Map<String, String> namespaces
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
/// `approve` and `auto` show the namespaces of the requests they approve.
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
    }, stdout: () => out, stderr: () => err);
    return (out: out.text, err: err.text);
  }

  group('at_activate shows the namespaces it approves', () {
    late String keys;
    late List<String> shownBefore;

    /// An atServer holding [held] as requests `e1`, `e2` and so on, which
    /// [keys] can approve, and which adds to [shownBefore] what stdout held
    /// as each approval was sent.
    Future<ActivateServer> showing(List<Map<String, String>> held) async {
      keys = await keyfile();
      shownBefore = [];
      final stored =
          await FileAtKeysIo(filePath: (_) => keys).read(approvingAtSign);
      return _server({
        for (final (i, namespaces) in held.indexed)
          'e${i + 1}': _enrollment('pending', namespaces: namespaces),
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
  });
}

_Enrollment _enrollment(String status,
        {String app = 'wavi',
        String device = 'phone',
        Map<String, String>? namespaces}) =>
    (
      app: app,
      device: device,
      status: status,
      namespaces: namespaces ?? {app: 'rw'}
    );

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
        'namespace': enrollment.namespaces,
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
