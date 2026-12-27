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

/// What a run of at_activate did: its exit code and what it printed.
typedef ActivateRun = ({int code, String out, String err});

/// An atServer a client authenticates to; it records what it is sent.
typedef ActivateServer = ({MockAtLookupImpl lookUp, List<String> sent});

/// The directory an in-process at_activate test keeps its files in, a new one
/// for each test.
class ActivateDirectory {
  /// Registers, for the enclosing `main` or group, a directory named from
  /// [prefix] for each test and, after it, the stopping of the clients a run
  /// opened.
  ActivateDirectory(String prefix) {
    AtSignLogger.root_level = 'SHOUT';
    setUpAll(() => registerFallbackValue(_FakeVerbBuilder()));
    setUp(() => _directory = Directory.systemTemp.createTempSync(prefix));
    tearDown(() async {
      for (final client
          in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
        await client.stop();
      }
      AtClientImpl.atClientInstanceMap.clear();
      AtClientManager.getInstance().reset();
      AtSignLogger.root_level = 'SHOUT';
      _directory.deleteSync(recursive: true);
    });
  }

  late Directory _directory;

  String get path => _directory.path;

  /// A keyfile of [approvingAtSign]'s at a path under this directory, holding
  /// the live keys of no enrollment.
  Future<String> keyfile({String name = 'key'}) async {
    final file = '$path/$name.atKeys';
    await FileAtKeysIo(filePath: (_) => file)
        .write(approvingAtSign, randomLegacyKeys());
    return file;
  }
}

/// A command line naming [command] on [keys] for [approvingAtSign], with
/// [extra].
List<String> commandArgs(String command, String keys,
        [List<String> extra = const []]) =>
    [
      command, '-a', approvingAtSign, '-k', keys, //
      '-r', '127.0.0.1:1', '--mca', '1',
      ...extra,
    ];

/// at_activate run with [args] through `wrappedMain` as [program], with
/// [defaults] and [commands], over [atLookUp], with [stdin] as its standard
/// input.
Future<ActivateRun> runAtActivate(List<String> args,
    {ProgramDefaults defaults = ProgramDefaults.none,
    List<AtActivateCommand> commands = const [],
    String program = 'at_activate',
    String? programVersion,
    MockAtLookupImpl? atLookUp,
    Stdin? stdin}) async {
  final out = CapturedOutput();
  final err = CapturedOutput();
  final standardInput = stdin ?? FakeStdin();
  final code = await IOOverrides.runZoned(
      () => wrappedMain(args,
          program: program,
          programVersion: programVersion,
          defaults: defaults,
          commands: commands,
          atLookUp: atLookUp),
      stdin: () => standardInput,
      stdout: () => out,
      stderr: () => err);
  return (code: code, out: out.text, err: err.text);
}
