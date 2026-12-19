import 'dart:async';

import 'package:args/args.dart';
import 'package:at_client/at_client.dart'
    show
        AtClient,
        AtCredentialRefusedException,
        AtKeysUnusableException,
        PqPosture,
        SecretSharingAlgos;
import 'package:at_client_cli/src/commands/at_activate_connections.dart';
import 'package:at_client_cli/src/commands/auth_cli.dart' as auth_cli;
import 'package:at_client_cli/src/commands/auth_cli_args.dart';

/// Opens a client on the keyfile, Atsign and atDirectory a command line
/// names, as at_activate's own commands open theirs.
///
/// The client runs at the [posture] named here, else at the posture in force:
/// `--posture`, the program's default or at_client's. `--kems` or the
/// program's default KEMs are applied to it either way. [waitForPqStartup],
/// true unless given, holds the call until the client's post-quantum startup
/// has finished, for at most 30 seconds. The client's preference namespace,
/// which its post-quantum start-up acts in, is [namespace], or none when that
/// is not given; with none, the start-up steps that act in a namespace, such
/// as offering and requesting the signing root's private key, are skipped.
///
/// The client syncs nothing and keeps an empty in-memory store, so a command
/// reads and writes with `useRemoteAtServer: true`.
///
/// at_activate stops each client it opens this way once the command has
/// returned or thrown, and one still opening then once it has opened. A
/// command stops a client itself before opening another for the same Atsign,
/// which at_client refuses while the first is live.
typedef ClientOpener = Future<AtClient> Function(
    {PqPosture? posture, bool waitForPqStartup, String? namespace});

/// What at_activate hands a command added with [AtActivateCommand.inRun]: the
/// arguments every command shares, the opener, and the grants of the keyfile
/// the command line names.
final class AtActivateRun {
  AtActivateRun._(this.args, this.open, this._grants);

  /// The arguments every command shares, as [AtActivateCommand.run] takes
  /// them.
  final ArgResults args;

  /// Opens a client as a command added the 1.3.0 way is given to.
  final ClientOpener open;

  final Future<({bool isPrimary, Map<String, String> namespaces})> Function()
      _grants;

  /// The grants of the credential in the keyfile the command line names, as
  /// `Atsign.grantsHeldBy` answers them, without opening a client: whether it
  /// is the Atsign's primary credential, and the namespaces and access it
  /// holds.
  ///
  /// Nothing is written: not the keyfile, not local storage, not the atServer.
  /// Primary keys and keys that record their grants answer with no
  /// connection; otherwise one connection, built by the run's
  /// [AtActivateConnections] when the program gave them, authenticates, reads
  /// the enrollment's own record and is closed whatever happens, even once the
  /// command has returned. Each call reads afresh and nothing is kept.
  ///
  /// A command may drop the future: a failure it then has is not reported,
  /// and does not change the exit code. Keys it cannot use throw
  /// [AtKeysUnusableException] and its subtypes, which a command that lets them
  /// escape has reported as at_activate's own commands report them, and a
  /// refusal by the atServer throws [AtCredentialRefusedException], printed as
  /// any other exception a command throws.
  ///
  /// When the keyfile is encrypted, its pass phrase has already been read, so
  /// a call asks for no input.
  Future<({bool isPrimary, Map<String, String> namespaces})> grantsHeld() {
    final answer = _grants();
    unawaited(answer.then((_) {}, onError: (_) {}));
    return answer;
  }
}

/// A command a program adds to at_activate: run as at_activate's own
/// commands are, taking the arguments every command shares.
final class AtActivateCommand {
  /// The command [name], whose `--help` prints [usage], run by [run].
  const AtActivateCommand(this.name, {required this.usage, required this.run})
      : _inRun = null;

  /// The command [name], whose `--help` prints [usage], run by [run] with an
  /// [AtActivateRun] holding the arguments, the opener and the grants ask.
  ///
  /// Before [run] is called, when the keyfile the command line names is
  /// encrypted, at_activate reads its pass phrase by the route the command
  /// line names, so the opener and the grants ask need no further input. A
  /// pass phrase it cannot read, or that the command line gives no way to
  /// read, ends the run, exit 1, without calling [run]; the failure is
  /// reported as at_activate's own commands report it. A pass phrase that is
  /// read but wrong is not found out until the keys are read.
  /// The read blocks the program: signal handlers the program subscribed
  /// before `AtActivate.main` do not run until it ends, and an interrupt
  /// ends the process as it does a program with none. A command added the
  /// 1.3.0 way reads nothing before it runs.
  ///
  /// [run]'s results and exceptions are reported as [AtActivateCommand.new]'s
  /// are. The [AtActivateCommand.run] of a command made this way throws
  /// [UnsupportedError] when called.
  const AtActivateCommand.inRun(this.name,
      {required this.usage,
      required Future<int> Function(AtActivateRun run) run})
      : _inRun = run,
        run = _notAnInRun;

  final String name;

  /// What `<name> --help` says the command does.
  final String usage;

  /// Runs the command on its arguments, opening any client it needs with
  /// the opener it is given, and answers the run's exit code. Its arguments
  /// are the ones every command shares; it can declare no option of its own.
  ///
  /// An [ArgumentError] it throws is reported with the command's usage, and
  /// keys it cannot use with the report at_activate's own commands give. Any
  /// other exception it throws is printed as `ERROR: <name> : <exception>`
  /// followed by a line asking the user to try again or contact
  /// support@atsign.com. Each exits 1.
  ///
  /// On a command made with [AtActivateCommand.inRun] this throws
  /// [UnsupportedError]; at_activate calls that command's own function.
  final Future<int> Function(ArgResults args, ClientOpener open) run;

  final Future<int> Function(AtActivateRun run)? _inRun;

  static Future<int> _notAnInRun(ArgResults args, ClientOpener open) =>
      throw UnsupportedError('A command made with AtActivateCommand.inRun is '
          'called by at_activate with an AtActivateRun, not through run.');
}

/// Runs [command] on [args]: a command added the 1.3.0 way with [args] and
/// [open], one added with [AtActivateCommand.inRun] with an [AtActivateRun]
/// that asks [grants], after [readPassPhrase] has run.
Future<int> runHostCommand(AtActivateCommand command, ArgResults args,
    ClientOpener open,
    {required Future<void> Function() readPassPhrase,
    required Future<({bool isPrimary, Map<String, String> namespaces})>
            Function()
        grants}) async {
  final inRun = command._inRun;
  if (inRun == null) return command.run(args, open);
  await readPassPhrase();
  return inRun(AtActivateRun._(args, open, grants));
}

/// The at_activate tool, for a program that runs it under its own name: the
/// program names itself and its version on every `from:` at_activate's
/// clients send to authenticate.
abstract final class AtActivate {
  /// Runs at_activate with [args] as [program] at [programVersion], and
  /// answers its exit code. With no [programVersion], every `Version:` line
  /// shows at_client_cli's version alone, and the `from:` its clients send
  /// names at_client_cli's version for at_activate and `unknown` for any other
  /// [program]; with one, every `Version:` line names it beside
  /// at_client_cli's.
  ///
  /// With `--posture` unset, every command that opens a client runs at
  /// [defaultPosture], without saying so, or at at_client's default when that
  /// is null. With `--kems` unset, the posture in force mints keys for, and
  /// seals to, [defaultKems], or its own lists when that is null. A `--kems`
  /// list must hold [requiredKem] when it is given. KEMs are named as
  /// at_client names them. [commands] are added after at_activate's own.
  ///
  /// [connections], when given, are where the run connects and keeps its
  /// stores; a test passes its own.
  ///
  /// Throws [ArgumentError], before anything runs, for a command named as
  /// one of at_activate's own or as another in [commands], for
  /// [defaultKems] empty, naming a KEM twice, naming a KEM at_client does not
  /// mint or lacking [requiredKem], and for [requiredKem] naming a KEM
  /// at_client does not mint or given without [defaultKems].
  static Future<int> main(List<String> args,
      {String program = 'at_activate',
      String? programVersion,
      PqPosture? defaultPosture,
      List<String>? defaultKems,
      String? requiredKem,
      List<AtActivateCommand> commands = const [],
      AtActivateConnections? connections}) {
    _refuseMistakes(defaultKems, requiredKem, commands);
    return auth_cli.main(args,
        program: program,
        programVersion: programVersion,
        defaults: ProgramDefaults(
            posture: defaultPosture,
            kems: defaultKems == null ? null : List.unmodifiable(defaultKems),
            requiredKem: requiredKem),
        commands: commands,
        connections: connections);
  }

  static void _refuseMistakes(List<String>? defaultKems, String? requiredKem,
      List<AtActivateCommand> commands) {
    const minted = SecretSharingAlgos.keyAlgos;
    if (requiredKem != null && !minted.contains(requiredKem)) {
      throw ArgumentError.value(requiredKem, 'requiredKem',
          'at_client mints ${minted.join(', ')}');
    }
    if (requiredKem != null && defaultKems == null) {
      throw ArgumentError.value(requiredKem, 'requiredKem',
          'needs defaultKems holding it');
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
      if (defaultKems.toSet().length != defaultKems.length) {
        throw ArgumentError.value(
            defaultKems, 'defaultKems', 'names a KEM twice');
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
