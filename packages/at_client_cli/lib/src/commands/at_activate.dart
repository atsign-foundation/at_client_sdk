import 'package:args/args.dart';
import 'package:at_client/at_client.dart'
    show AtClient, PqPosture, SecretSharingAlgos;
import 'package:at_client_cli/src/commands/auth_cli.dart' as auth_cli;
import 'package:at_client_cli/src/commands/auth_cli_args.dart';

/// Opens a client on the keyfile, atSign and atDirectory a command line
/// names, as at_activate's own commands open theirs.
///
/// A [posture] named here is used exactly as given; with none, the client
/// runs at the posture in force, `--posture` or the program's default, with
/// `--kems` or the program's default KEMs applied to it. [waitForPqStartup]
/// holds the call until the client's post-quantum startup has finished, for
/// at most 30 seconds.
typedef ClientOpener = Future<AtClient> Function(
    {PqPosture? posture, bool waitForPqStartup});

/// A command a program adds to at_activate: run as at_activate's own
/// commands are, taking the arguments every command shares.
final class AtActivateCommand {
  /// The command [name], whose `--help` prints [usage], run by [run].
  const AtActivateCommand(this.name, {required this.usage, required this.run});

  final String name;

  /// What `<name> --help` says the command does.
  final String usage;

  /// Runs the command on its arguments, opening any client it needs with
  /// the opener it is given, and answers the run's exit code.
  ///
  /// An [ArgumentError] it throws is reported with the command's usage, and
  /// keys it cannot use with the report at_activate's own commands give;
  /// either exits 1.
  final Future<int> Function(ArgResults args, ClientOpener open) run;
}

/// The at_activate tool, for a program that runs it under its own name: the
/// program names itself and its version on every `from:` at_activate's
/// clients send to authenticate.
abstract final class AtActivate {
  /// Runs at_activate with [args] as [program] at [programVersion], and
  /// answers its exit code. With no [programVersion], at_activate names
  /// at_client_cli's version and any other [program] names `unknown`; with
  /// one, every `Version:` line names it beside at_client_cli's.
  ///
  /// With `--posture` unset, every command runs at [defaultPosture], without
  /// saying so, or at at_client's default when that is null. With `--kems`
  /// unset, the posture in force mints keys for, and seals to,
  /// [defaultKems], or its own lists when that is null; every list `--kems`
  /// names must hold [requiredKem] when it is given. KEMs are named as
  /// at_client names them. [commands] are added after at_activate's own.
  ///
  /// Throws [ArgumentError], before anything runs, for a command named as
  /// one of at_activate's own or as another in [commands], for
  /// [defaultKems] empty, naming a KEM at_client does not mint or lacking
  /// [requiredKem], and for [requiredKem] naming a KEM at_client does not
  /// mint.
  static Future<int> main(List<String> args,
      {String program = 'at_activate',
      String? programVersion,
      PqPosture? defaultPosture,
      List<String>? defaultKems,
      String? requiredKem,
      List<AtActivateCommand> commands = const []}) {
    _refuseMistakes(defaultKems, requiredKem, commands);
    return auth_cli.main(args,
        program: program,
        programVersion: programVersion,
        defaults: ProgramDefaults(
            posture: defaultPosture,
            kems: defaultKems == null ? null : List.unmodifiable(defaultKems),
            requiredKem: requiredKem),
        commands: commands);
  }

  static void _refuseMistakes(List<String>? defaultKems, String? requiredKem,
      List<AtActivateCommand> commands) {
    const minted = SecretSharingAlgos.keyAlgos;
    if (requiredKem != null && !minted.contains(requiredKem)) {
      throw ArgumentError.value(requiredKem, 'requiredKem',
          'at_client mints ${minted.join(', ')}');
    }
    if (defaultKems != null) {
      if (defaultKems.isEmpty) {
        throw ArgumentError.value(defaultKems, 'defaultKems',
            'names no KEM; give null for the posture\'s own');
      }
      for (final kem in defaultKems) {
        if (!minted.contains(kem)) {
          throw ArgumentError.value(kem, 'defaultKems',
              'at_client mints ${minted.join(', ')}');
        }
      }
      if (requiredKem != null && !defaultKems.contains(requiredKem)) {
        throw ArgumentError.value(
            defaultKems, 'defaultKems', 'must hold $requiredKem');
      }
    }
    final names = <String>{};
    for (final command in commands) {
      if (AuthCliCommand.values.any((c) => c.name == command.name)) {
        throw ArgumentError.value(command.name, 'commands',
            'is one of at_activate\'s own commands');
      }
      if (!names.add(command.name)) {
        throw ArgumentError.value(
            command.name, 'commands', 'is named twice');
      }
    }
  }
}
