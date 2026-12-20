import 'dart:convert';
import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_client_cli/src/commands/auth_cli.dart' show wrappedMain;
import 'package:at_client_cli/src/commands/auth_cli_args.dart'
    show ProgramDefaults;
import 'package:at_commons/at_builders.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'fake_terminal.dart';
import 'keyfile_helpers.dart';
import 'lifecycle_rig.dart';

class _FakeVerbBuilder extends Fake implements VerbBuilder {}

/// A standard input whose first line cannot be decoded.
class _UndecodableFirstLine extends FakeStdin {
  _UndecodableFirstLine({required super.input});

  bool _thrown = false;

  @override
  String? readLineSync(
      {Encoding encoding = systemEncoding, bool retainNewlines = false}) {
    if (!_thrown) {
      _thrown = true;
      throw const FormatException('Invalid UTF-8 byte');
    }
    return super
        .readLineSync(encoding: encoding, retainNewlines: retainNewlines);
  }
}

/// What a run of at_activate did: its exit code and what it printed.
typedef _Run = ({int code, String out, String err});

/// An atServer a client authenticates to; it records what it is sent.
typedef _Server = ({MockAtLookupImpl lookUp, List<String> sent});

/// A line typed in an at_activate interactive session that fails is reported
/// and the next line runs, and the session exits 1 if a request failed.
///
/// Catalogue: features/at_client_cli/at_activate_interactive.feature
///
/// A run is in this process, through `wrappedMain`, over a mocked atServer
/// that records what it is sent.
void main() {
  AtSignLogger.root_level = 'SHOUT';
  late Directory dir;

  setUpAll(() => registerFallbackValue(_FakeVerbBuilder()));

  setUp(() => dir = Directory.systemTemp.createTempSync('interactive_'));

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
      {String input = '', Stdin? stdin}) async {
    final out = CapturedOutput();
    final err = CapturedOutput();
    final standardInput = stdin ?? FakeStdin(input: input);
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

  /// A session over [server] typing [input], which ends with `exit`.
  Future<_Run> session(_Server server, String input) async =>
      run(commandArgs('interactive', await keyfile()), server,
          input: '${input}exit\n');

  test('a request the atServer refuses does not end the session', () async {
    var asked = 0;
    final server = _server(
        otp: () async => ++asked == 1
            ? 'error:AT0011-the mocked atServer refuses'
            : 'data:ABC123');

    final run_ = await session(server, 'otp\notp\n');

    expect(server.sent.where((c) => c.startsWith('otp:get')).length, 2,
        reason: 'the control: both lines sent their request');
    expect(
        run_.err,
        contains('ERROR: otp : Exception: the atServer issued no passcode '
            'for $approvingAtSign: error:AT0011-the mocked atServer refuses'));
    expect(run_.out.trim(), 'ABC123', reason: 'the next line ran');
  });

  test(
      'a line with an option that does not exist is reported and the next '
      'line runs', () async {
    final server = _server();

    final run_ = await session(server, 'list --bogus\nversion\n');

    expect(
        run_.err,
        contains('Argument error for command list: Could not find an option '
            'named "--bogus".'));
    expect(run_.err, isNot(contains('ERROR:')));
    expect(server.sent.where((c) => c.startsWith('enroll:')), isEmpty);
    expect(run_.out, contains('Version: '),
        reason: 'the control: the next line ran');
  });

  for (final command in ['enroll', 'decrypt']) {
    test('$command typed in a session is said not to be usable there',
        () async {
      final run_ = await session(_server(), '$command\n');

      expect(
          run_.err,
          contains('The "$command" command may not be used in interactive '
              'session'));
      expect(run_.err, isNot(contains('is mandatory')));
      expect(run_.code, 0);
    });
  }

  test('a line that is not UTF-8 text is reported and the next line runs',
      () async {
    final run_ = await run(
        commandArgs('interactive', await keyfile()), _server(),
        stdin: _UndecodableFirstLine(input: 'version\nexit\n'));

    expect(run_.err, contains('That line is not UTF-8 text.'));
    expect(run_.out, contains('Version: '),
        reason: 'the control: the next line ran');
    expect(run_.code, 1, reason: run_.err);
  });

  group(
      'an input mistake is a usage error, in a session and as a one-shot '
      'command', () {
    for (final (line, said) in [
      ('fetch', 'Option enrollmentId is mandatory.'),
      ('delete', 'Option enrollmentId is mandatory.'),
      ('spp -s !!!!!!', 'SPP must be alphanumeric and 6 to 16 characters long'),
      ('spp', 'No semi-permanent passcode was given. Give it with -s, or '
          'with --spp-file naming a file, or - for standard input.'),
      ('spp -s ABC123 --spp-file keys', 'The semi-permanent passcode was given '
          'twice, with -s and with --spp-file. Give it one way.'),
      ('approve', 'At least one of --enrollmentId, --arx or --drx must be '
          'provided'),
      ('otp --expiry soon', '--expiry "soon" is not a duration; give it as '
          '2d,1h,10m,20s,999ms or any part of that'),
    ]) {
      final command = line.split(' ').first;
      final extra = line.split(' ').skip(1).toList();

      test('$line as a one-shot command', () async {
        final server = _server();

        final run_ =
            await run(commandArgs(command, await keyfile(), extra), server);

        expect(run_.code, 1);
        expect(
            run_.err, contains('Argument error for command $command: $said'));
        expect(run_.err, isNot(contains('ERROR:')));
      });

      test('$line in a session', () async {
        final server = _server();

        final run_ = await session(server, '$line\nversion\n');

        expect(run_.code, 0, reason: run_.err);
        expect(
            run_.err, contains('Argument error for command $command: $said'));
        expect(run_.err, isNot(contains('ERROR:')));
        expect(run_.out, contains('Version: '),
            reason: 'the control: the next line ran');
      });
    }
  });

  test('a line that names standard input for a secret is a usage error',
      () async {
    final run_ = await session(_server(), 'spp --spp-file -\nversion\n');

    expect(
        run_.err,
        contains('Argument error for command spp: interactive reads its '
            'commands from standard input, so - cannot be given for '
            '--spp-file.'));
    expect(run_.err, isNot(contains('ERROR:')));
    expect(run_.out, contains('Version: '),
        reason: 'the control: the next line ran');
    expect(run_.code, 0, reason: run_.err);
  });

  group(
      'any other failure of a line is reported the same way and the session '
      'carries on', () {
    test('an Error thrown while the line\'s request is made', () async {
      final server = _server(
          otp: () async => throw StateError('the mocked atServer fell over'));

      final run_ = await session(server, 'otp\nversion\n');

      expect(run_.err,
          contains('ERROR: otp : Bad state: the mocked atServer fell over'));
      expect(run_.out, contains('Version: '),
          reason: 'the control: the next line ran');
    });

    test('an ArgumentError thrown while the line\'s request is made', () async {
      final server = _server(
          enrollList: () async => _enrollListReply(status: 'frozen'));

      final run_ = await session(server, 'list\nversion\n');

      expect(server.sent.where((c) => c.startsWith('enroll:list')).length, 1,
          reason: 'the control: the request was made and answered');
      expect(run_.err,
          contains('ERROR: list : Invalid argument(s): Unknown enroll status'));
      expect(run_.err, isNot(contains('Argument error for command')));
      expect(run_.out, contains('Version: '),
          reason: 'the control: the next line ran');
      expect(run_.code, 1, reason: run_.err);
    });

    test('a RangeError thrown while the line\'s request is made', () async {
      final server = _server(
          otp: () async => throw RangeError('the mocked atServer overflowed'));

      final run_ = await session(server, 'otp\nversion\n');

      expect(run_.err, contains('ERROR: otp : RangeError: '));
      expect(run_.err, isNot(contains('Argument error for command')));
      expect(run_.out, contains('Version: '),
          reason: 'the control: the next line ran');
      expect(run_.code, 1, reason: run_.err);
    });

    test(
        'a FormatException thrown by the command, not by the parse of the '
        'line', () async {
      final server = _server();

      final run_ = await session(server, 'list --arx (\nversion\n');

      expect(run_.err, contains('ERROR: list : FormatException: '));
      expect(run_.err, isNot(contains('Argument error')));
      expect(server.sent.where((c) => c.startsWith('enroll:')), isEmpty,
          reason: 'the pattern was refused before the request');
      expect(run_.out, contains('Version: '),
          reason: 'the control: the next line ran');
    });
  });

  group(
      'a session that ends normally exits 1 if any request failed, and 0 '
      'otherwise', () {
    test('a refused request, then a line that runs', () async {
      final server = _server(otp: () async => 'error:AT0011-refused');

      final run_ = await session(server, 'otp\nversion\n');

      expect(run_.code, 1);
      expect(run_.out, contains('Version: '),
          reason: 'the control: the later line ran');
    });

    test('only usage mistakes and unknown commands', () async {
      final server = _server();

      final run_ =
          await session(server, 'list --bogus\nfetch\nconveyor\nversion\n');

      expect(run_.code, 0, reason: run_.err);
      expect(run_.err, contains('Unknown command: conveyor'),
          reason: 'the control: each mistake was reported');
      expect(run_.err, contains('Argument error for command fetch'));
      expect(run_.err, contains('Argument error for command list'));
    });

    test('only lines that run', () async {
      final server = _server(otp: () async => 'data:ABC123');

      final run_ = await session(server, 'otp\nversion\n');

      expect(run_.code, 0, reason: run_.err);
      expect(run_.out, contains('ABC123'),
          reason: 'the control: the request ran');
    });
  });
}

/// The reply to an `enroll:list` that holds one enrollment with [status].
String _enrollListReply({required String status}) => 'data:${jsonEncode({
      'b0b0b0b0-1a2e-43e4-93bd-378f1d366ea7.new.enrollments.__manage'
          '$approvingAtSign': {
        'appName': 'wavi',
        'deviceName': 'phone',
        'namespace': {'wavi': 'rw'},
        'status': status,
      },
    })}';

/// An atServer that answers an `otp:get` with what [otp] returns or throws,
/// an `enroll:list` likewise with [enrollList], and refuses everything else,
/// naming it.
_Server _server(
    {Future<String> Function()? otp, Future<String> Function()? enrollList}) {
  final lookUp = lookUpAnswering(() async => true);
  final sent = <String>[];
  when(() => lookUp.executeCommand(any(), auth: any(named: 'auth')))
      .thenAnswer((i) async {
    final command = i.positionalArguments.first as String;
    sent.add(command);
    if (otp != null && command.startsWith('otp:get')) return otp();
    if (enrollList != null && command.startsWith('enroll:list')) {
      return enrollList();
    }
    throw StateError('the mocked atServer has no answer for: $command');
  });
  when(() => lookUp.executeVerb(any())).thenAnswer((i) async {
    final command = (i.positionalArguments.first as VerbBuilder).buildCommand();
    sent.add(command);
    throw StateError('the mocked atServer has no answer for: $command');
  });
  return (lookUp: lookUp, sent: sent);
}
