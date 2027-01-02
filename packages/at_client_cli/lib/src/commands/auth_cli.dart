import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:at_auth/at_auth.dart';
import 'package:at_auth/at_auth_io.dart'
    show FileAtKeysIo, fileRetrofitSerializer;
import 'package:at_lookup/at_lookup_io.dart';
import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_client_cli/src/commands/at_activate.dart'
    show runHostCommand;
import 'package:at_client_cli/src/util/at_file_util.dart';
import 'package:at_client_cli/src/util/keys_problem.dart';
import 'package:at_client_cli/src/util/secret_input.dart';
import 'package:at_client_cli/src/util/usage_mistake.dart';
import 'package:at_client_cli/src/commands/parser_usage.dart';
import 'package:at_client_cli/src/commands/auth_cli_args.dart'
    show ProgramDefaults, expiryIn;
import 'package:at_client_cli/src/register/onboarding_util.dart';
import 'package:at_client_cli/src/register/registrar_api_constants.dart';
import 'package:at_utils/at_progress.dart';
import 'package:at_utils/at_utils.dart';
import 'package:at_utils/at_utils_io.dart'
    show ChalkFunction, StdErrLoggingHandler;
import 'package:chalkdart/chalk.dart';
import 'package:meta/meta.dart';
import 'package:at_client_cli/src/version.dart' show packageVersion;

import 'package:at_client_cli/src/commands/auth_cli_arg_validation.dart';

final AtSignLogger logger = AtSignLogger(' CLI ');

void _showPreOnboardingKeyWarning() {
  stdout.writeln();
  stdout.writeln(chalk.yellow('⚠️  IMPORTANT - READ CAREFULLY ⚠️'));
  stdout.writeln();
  stdout.writeln(chalk.bold(
      'You are about to onboard your atSign and generate a set of unique cryptographic keys.'));
  stdout.writeln(chalk.bold(
      'It is CRITICAL that you back up these keys to more than one place after onboarding.'));
  stdout.writeln();
  stdout.writeln(chalk.red('LOSING ACCESS TO THESE KEYS WILL RESULT IN:'));
  stdout.writeln(
      '• Loss of ability to authenticate into your atSign\'s atServer');
  stdout.writeln(
      '• Loss of ability to decrypt any data on your atSign\'s atServer');
  stdout.writeln(
      '• Loss of data access to any applications/devices that use these keys');
  stdout.writeln();
  stdout.writeln(chalk.bold(
      'If you lose these keys, you will NOT be able to recover your atSign or its data.'));
  stdout.writeln(
      chalk.bold('NOT EVEN ATSIGN INC. CAN RECOVER THESE KEYS FOR YOU!'));
  stdout.writeln(chalk.bold(
      'You may reset your atSign\'s atServer by contacting support@atsign.com, if a new set of keys is required, but no data can be recovered.'));
  stdout.writeln();
  stdout.writeln(chalk.blue('IMPORTANT:'));
  stdout.writeln(
      '• After onboarding, you MUST back up your .atKeys file to a secure location');
  stdout.writeln(
      '• Store it in multiple secure locations (cloud storage, external drives, etc.)');
  stdout.writeln('• Keep it safe from unauthorized access');
  stdout.writeln();

  while (true) {
    stdout.write(chalk.blue('[Action Required] ') +
        chalk.bold(
            'Do you understand that losing these keys means losing access to your atSign and all its data? (Y/N): '));
    String? response = stdin.readLineSync();
    if (response == null) {
      stdout.writeln();
      stdout.writeln(chalk.red('Onboarding cancelled: the input ended before '
          'Y or N was entered. Give -y to skip this question.'));
      exit(1);
    }
    String normalized = response.trim().toLowerCase();
    if (normalized == 'y' || normalized == 'yes') {
      stdout.writeln();
      stdout.writeln(chalk.green(
          '✓ Acknowledged. Please remember to back up your keys securely!'));
      stdout.writeln();
      break;
    } else if (normalized == 'n' || normalized == 'no') {
      stdout.writeln();
      stdout.writeln(chalk.red(
          'Onboarding cancelled. Please ensure you understand the importance of key backup before proceeding.'));
      exit(0);
    } else {
      stdout.writeln(chalk.yellow('Please enter Y (yes) or N (no).'));
      continue;
    }
  }
}

/// Runs at_activate with [arguments] as [program] at [programVersion], the
/// app its clients name on every `from:` they send to authenticate, and
/// answers its exit code. With no [programVersion], at_activate and
/// at_register name at_client_cli's version and any other program names
/// `unknown`. [defaults] are what the program gives for what the command
/// line leaves unset, and [commands] the commands it adds.
Future<int> main(List<String> arguments,
    {String program = commandNamespace,
    String? programVersion,
    ProgramDefaults defaults = ProgramDefaults.none,
    List<AtActivateCommand> commands = const [],
    AtActivateConnections? connections}) async {
  AtSignLogger.defaultLoggingHandler = StdErrLoggingHandler();
  // NOTE: a retrofit reads a keyfile and writes back what it decided from what
  // it read, so two CLIs on one keyfile can each write a different enrollment
  // into it. This serialises the whole sequence on a lock beside the keyfile.
  retrofitSerializer = fileRetrofitSerializer;
  try {
    return await wrappedMain(arguments,
        program: program,
        programVersion: programVersion,
        defaults: defaults,
        commands: commands,
        connections: connections);
  } on ArgumentError catch (e) {
    stderr.writeln('Invalid argument: ${e.message}');
    argsFor(defaults, commands).parser.printAllCommandsUsage();
    return 1;
  } catch (e) {
    stderr.writeln('Error: $e');
    argsFor(defaults, commands).parser.printAllCommandsUsage();
    return 1;
  }
}

/// at_activate's arguments, their usage stating [defaults], with [commands]
/// added after its own.
AuthCliArgs argsFor(
        ProgramDefaults defaults, List<AtActivateCommand> commands) =>
    defaults.args([for (final command in commands) command.name]);

/// The line at_activate prints its version on, naming [programVersion]
/// beside at_client_cli's when a program gives one.
String versionLine(String? programVersion) => programVersion == null
    ? 'Version: $packageVersion'
    : 'Version: $programVersion (at_client_cli $packageVersion)';

/// [arguments] as the command line to run, with `onboard` inserted when they
/// name no command, and the deprecation warning to print when it was.
///
/// A command line that starts with an option other than `-h`, `--help` or
/// `--version` names no command. The warning never repeats the arguments,
/// since they can carry a CRAM secret.
({List<String> arguments, String? warning}) withImplicitOnboard(
    List<String> arguments) {
  if (arguments.isEmpty) {
    return (arguments: arguments, warning: null);
  }
  final first = arguments.first;
  if (!first.startsWith('-') ||
      first == '-h' ||
      first == '--help' ||
      first == '--version') {
    return (arguments: arguments, warning: null);
  }
  return (
    arguments: ['onboard', ...arguments],
    warning: 'Deprecated: no command was given, so this runs "onboard". '
        'Name the command, as in "at_activate onboard -a <atSign>", because '
        'a later major of at_client_cli will refuse an invocation with no '
        'command.',
  );
}

/// Runs the command [arguments] name as [program], and answers its exit code;
/// [defaults] and [commands] are as [main] takes them.
///
/// [connections] are where a test's run connects and keeps its stores.
/// [atLookUp] is a connection for a command's client, or for `onboard` or
/// `enroll`, to use, for a test.
Future<int> wrappedMain(List<String> arguments,
    {required String program,
    required String? programVersion,
    ProgramDefaults defaults = ProgramDefaults.none,
    List<AtActivateCommand> commands = const [],
    AtActivateConnections? connections,
    @visibleForTesting AtLookupMuxable? atLookUp}) async {
  final args = argsFor(defaults, commands);
  final version = versionLine(programVersion);
  if (arguments.isEmpty) {
    stderr.writeln(version);
    stderr.writeln('You must supply a command.');
    args.parser.printAllCommandsUsage(showSubCommandParams: false);
    stderr.writeln('\n'
        'Use --help or -h flag to show full usage of all commands'
        '\n');
    return 1;
  }

  final implicit = withImplicitOnboard(arguments);
  if (implicit.warning != null) {
    stderr.writeln(implicit.warning);
  }
  arguments = implicit.arguments;

  final ArgResults topLevelResults;
  try {
    topLevelResults = args.parser.parse(arguments);
  } catch (e) {
    stderr.writeln('\n$e');
    stderr.writeln();
    args.parser.printAllCommandsUsage();
    return 1;
  }

  if (topLevelResults.wasParsed(AuthCliArgs.argNameHelp)) {
    stderr.writeln(version);
    args.sharedArgsParser
        .printAllCommandsUsage(header: 'Arguments common to all commands: ');
    args.parser.printAllCommandsUsage(showSubCommandParams: true);
    stderr.writeln();
    return 0;
  }

  if (topLevelResults.wasParsed(AuthCliArgs.argNameVersion)) {
    stdout.writeln(version);
    return 0;
  }

  final name = arguments.first;
  final hostCommand = commands.where((c) => c.name == name).firstOrNull;
  AuthCliCommand? cliCommand;
  if (hostCommand == null) {
    try {
      cliCommand = AuthCliCommand.values.byName(name);
    } catch (e) {
      throw ArgumentError('Unknown command: $name');
    }
  }

  if (topLevelResults.command == null) {
    throw ArgumentError('No command was parsed');
  }

  ArgResults commandArgResults = topLevelResults.command!;
  if (commandArgResults.name != name) {
    throw ArgumentError('detected command $name'
        ' but parsed command ${commandArgResults.name} ');
  }

  // Parse the command options
  ArgParser commandParser = args.parser.commands[name]!;

  if (commandArgResults.wasParsed(AuthCliArgs.argNameHelp)) {
    commandParser.printAllCommandsUsage(
        header: 'Usage: $name', showSubCommandParams: true);
    args.sharedArgsParser.printAllCommandsUsage();
    stderr.writeln('\n${hostCommand?.usage ?? cliCommand!.usage}\n');
    return 0;
  }

  // Parse the log levels and act accordingly
  AtSignLogger.root_level = 'shout';

  if (commandArgResults.wasParsed(AuthCliArgs.argNameVerbose)) {
    AtSignLogger.root_level = 'info';
  }
  if (commandArgResults.wasParsed(AuthCliArgs.argNameDebug)) {
    AtSignLogger.root_level = 'finest';
  }

  final List<AtClient> opened = [];
  var commandEnded = false;
  Future<AtClient> open(
      {PqPosture? posture,
      bool waitForPqStartup = true,
      String? namespace}) async {
    final client = await _commandClient(
        program: program,
        programVersion: programVersion,
        namespace: namespace,
        atSign: commandArgResults[AuthCliArgs.argNameAtSign],
        atKeysFilePath: commandArgResults[AuthCliArgs.argNameAtKeys],
        rootDomain: commandArgResults[AuthCliArgs.argNameRootServer],
        posture: defaults.postureFor(commandArgResults, given: posture).posture,
        passPhrase: await AuthCliArgs.passPhraseIn(commandArgResults),
        waitForPqStartup: waitForPqStartup,
        maxConnectAttempts: AuthCliArgs.maxConnectAttemptsIn(commandArgResults),
        connections: connections,
        atLookUp: atLookUp);
    if (commandEnded) {
      unawaited(_stopCommandClient(client, name));
    } else {
      opened.add(client);
    }
    return client;
  }

  Future<({bool isPrimary, Map<String, String> namespaces})>
      grantsHeld() async {
    final connection = _connectionTo(
        program: program,
        programVersion: programVersion,
        atSign: commandArgResults[AuthCliArgs.argNameAtSign],
        atKeysFilePath: commandArgResults[AuthCliArgs.argNameAtKeys],
        rootDomain: commandArgResults[AuthCliArgs.argNameRootServer],
        passPhrase: await AuthCliArgs.passPhraseIn(commandArgResults),
        connections: connections);
    return Atsign(connection.atSign).grantsHeldBy(
        keys: connection.keys,
        rootDomain: connection.rootDomain,
        lookUps: connection.lookUps,
        secondaryAddressFinder: connection.atDirectory,
        particulars: connection.preference.atClientParticulars);
  }

  Future<AtClient> openForCommand({bool waitForPqStartup = true}) =>
      open(waitForPqStartup: waitForPqStartup, namespace: commandNamespace);

  // Execute the command
  try {
    defaults.kemsIn(commandArgResults);
    if (hostCommand != null) {
      return await runHostCommand(hostCommand, commandArgResults, open,
          grants: grantsHeld);
    }
    switch (cliCommand!) {
      case AuthCliCommand.help:
        stderr.writeln(version);
        args.sharedArgsParser.printAllCommandsUsage(
            header: 'Arguments common to all commands: ');
        args.parser.printAllCommandsUsage(showSubCommandParams: true);
        break;

      case AuthCliCommand.status:
        return await status(commandArgResults, connections: connections);

      case AuthCliCommand.onboard:
        // First time an app is connecting to an atServer.
        // Authenticate with cram secret
        // then set PKAM keys
        // then authenticate with PKAM to verify
        // and then delete the cram secret
        // Write keys to the usual output file @atSign_keys.atKeys
        await onboard(commandArgResults,
            program: program,
            programVersion: programVersion,
            defaults: defaults,
            connections: connections,
            atLookUp: atLookUp);

      case AuthCliCommand.spp:
        // set a semi-permanent passcode for this atSign. This is a passcode
        // which enrolling apps can provide which will signal that this is a
        // real enrollment request and will be accepted by the atServer.
        // Note that enrollment requests always require approval from an
        // already-authenticated authorized atClient - the passcode on
        // enrollment requests is used solely to defend against ddos attacks
        // where users are bombarded with spurious enrollment requests.
        final expiry =
            expiryIn(commandArgResults, emptyIsUnset: true);
        await readSecret(commandArgResults, sppSecret, needed: () => true);
        await setSpp(
            commandArgResults, await openForCommand(waitForPqStartup: false),
            expiry: expiry);

      case AuthCliCommand.otp:
        // generate a one-time-passcode for this atSign. This is a passcode
        // which enrolling apps can provide which will signal that this is a
        // real enrollment request and will be accepted by the atServer.
        // Note that enrollment requests always require approval from an
        // already-authenticated authorized atClient - the passcode on
        // enrollment requests is used solely to defend against ddos attacks
        // where users are bombarded with spurious enrollment requests.
        final expiry =
            expiryIn(commandArgResults, emptyIsUnset: true);
        await outputOtp(await openForCommand(waitForPqStartup: false),
            expiry: expiry);

      case AuthCliCommand.interactive:
        // Interactive session for various enrollment management activities:
        // - listing, approving, denying and revoking enrollments
        // - setting spp, generating otp, etc
        refuseStandardInputSecret(commandArgResults,
            reads: 'interactive reads its commands');
        final sessionFailed = await interactive(
            commandArgResults, await openForCommand(),
            args: argsFor(defaults, const []), programVersion: programVersion);
        if (sessionFailed) return 1;

      case AuthCliCommand.list:
        await list(commandArgResults, await openForCommand());

      case AuthCliCommand.fetch:
        await fetch(
            commandArgResults, await openForCommand(waitForPqStartup: false));

      case AuthCliCommand.approve:
        // NOTE: a list that cannot be read is refused before connecting.
        _namespacesAllowedIn(commandArgResults);
        await approve(commandArgResults, await openForCommand());

      case AuthCliCommand.auto:
        // NOTE: a list that cannot be read is refused before connecting.
        _namespacesAllowedIn(commandArgResults);
        await autoApprove(commandArgResults, await openForCommand());

      case AuthCliCommand.deny:
        await deny(
            commandArgResults, await openForCommand(waitForPqStartup: false));

      case AuthCliCommand.revoke:
        await revoke(
            commandArgResults, await openForCommand(waitForPqStartup: false));

      case AuthCliCommand.enroll:
        // App which doesn't have auth keys and is not the first app.
        // Send an enrollment request which has to be approved by an existing
        // app which has permissions to approve enrollment requests.
        // Write keys to @atSign_keys.atKeys IFF it doesn't already exist; if
        // it does exist, then write to @atSign_appName_deviceName_keys.atKeys
        await enroll(commandArgResults,
            program: program,
            programVersion: programVersion,
            defaults: defaults,
            connections: connections,
            atLookUp: atLookUp);

      case AuthCliCommand.cancel:
        return await cancel(commandArgResults,
            program: program,
            programVersion: programVersion,
            connections: connections);

      case AuthCliCommand.unrevoke:
        await unrevoke(
            commandArgResults, await openForCommand(waitForPqStartup: false));

      case AuthCliCommand.delete:
        await deleteEnrollment(
            commandArgResults, await openForCommand(waitForPqStartup: false));
      case AuthCliCommand.decrypt:
        await passPhraseDecryptAtKeys(commandArgResults);

      case AuthCliCommand.version:
        stdout.writeln(version);
    }
  } on ArgumentError catch (e) {
    stderr.writeln('Argument error for command $name: ${e.message}');
    commandParser.printAllCommandsUsage(
      header: 'Usage: $name',
    );
    args.sharedArgsParser.printAllCommandsUsage();
    return 1;
  } on _RunAgain catch (e) {
    return reportRunAgain(e)!;
  } on _NotApproved {
    return 1;
  } on AtKeysUnusableException catch (e) {
    reportKeysProblem(e,
        absentHint: e.cause == AtKeysUnusableCause.absent
            ? await absentKeysHint(
                e.atSign, commandArgResults[AuthCliArgs.argNameRootServer],
                atDirectory: connections?.atDirectory,
                lookUps: connections?.lookUps)
            : const [],
        keyfile: AuthCliArgs.keyfileIn(commandArgResults),
        passPhrase: passPhraseHintIn(commandArgResults, passPhraseSecret));
    return 1;
  } catch (e) {
    await Future.delayed(Duration(milliseconds: 10));
    stderr.writeln();
    stderr.writeln();
    final bolded = chalk.bold(chalk.brightRed('ERROR: $name'));

    stderr.writeln('$bolded : $e');
    stderr.writeln();
    stderr.writeln('Please try again or contact support@atsign.com');
    return 1;
  } finally {
    commandEnded = true;
    for (final client in opened) {
      await _stopCommandClient(client, name);
    }
  }

  return 0;
}

Future<void> _stopCommandClient(AtClient client, String command) =>
    client.stop().catchError(
        (Object e) => logger.info('stopping the $command client failed: $e'));

/// Check the status of an atSign - returns
///  - 4 if the atDirectory cannot be reached
///  - 3 if atDirectory is reachable but the atSign does not exist
///  - 2 if the atSign exists but the atServer cannot be reached
///  - 1 if the atServer is reachable but there is no `public:publickey@<atsign>`
///  - 0 if the atServer is reachable and `public:publickey@<atsign>` exists
///
/// [atLookUp] is a connection to look the public key up over, for a test; a
/// run connects to the atServer the atDirectory names, through [connections]
/// when they are given.
Future<int> status(ArgResults ar,
    {AtLookUp? atLookUp, AtActivateConnections? connections}) async {
  String atSign = AtUtils.fixAtSign(ar[AuthCliArgs.argNameAtSign]);

  // rootServer is now an alias of root-server, ArgParser handles both automatically
  String rootServer = ar[AuthCliArgs.argNameRootServer];

  // Parse rootServer using AtRootDomain
  AtRootDomain rootDomain;
  try {
    rootDomain = AtRootDomain.parse(rootServer);
  } catch (e) {
    stderr.writeln('Error: Invalid root server domain "$rootServer": $e');
    exit(1);
  }

  final found = await _lookUpPublicKey(
      atSign,
      connections?.atDirectory ??
          CacheableSecondaryAddressFinder(
              rootDomain.rootDomain, rootDomain.rootPort),
      (atDirectory) =>
          atLookUp ??
          (connections?.lookUps ?? secureSocketLookUps())(
            atSign: atSign,
            rootDomain: rootDomain,
            authenticator: null,
            secondaryAddressFinder: atDirectory,
          ));
  stderr.writeln('returning ${found.outcome.exitCode}: ${found.detail}');
  return found.outcome.exitCode;
}

/// What looking up an atSign's public key found, with the exit code
/// [status] returns for it.
enum _PublicKey {
  found(0),
  absent(1),
  atServerUnreachable(2),
  notInAtDirectory(3),
  atDirectoryUnreachable(4);

  const _PublicKey(this.exitCode);

  final int exitCode;
}

/// Asks [atDirectory] for [atSign]'s atServer and that atServer, over the
/// connection [connect] builds on the same [atDirectory], for its public key,
/// unauthenticated; [detail] says what was found. [atDirectoryTimeout]
/// bounds the atDirectory's answer, which otherwise has its default budget.
Future<({_PublicKey outcome, String detail})> _lookUpPublicKey(
    String atSign,
    SecondaryAddressFinder atDirectory,
    AtLookUp Function(SecondaryAddressFinder atDirectory) connect,
    {Duration? atDirectoryTimeout}) async {
  try {
    await atDirectory.findSecondary(atSign, timeout: atDirectoryTimeout);
  } on SecondaryNotFoundException {
    return (
      outcome: _PublicKey.notInAtDirectory,
      detail: 'atDirectory has no record for $atSign'
    );
  } catch (e) {
    return (
      outcome: _PublicKey.atDirectoryUnreachable,
      detail: 'Caught ${e.runtimeType} : $e'
    );
  }

  // NOTE: a public key lookup needs no authentication, and no credential is
  // held here.
  final al = connect(atDirectory);
  final found = await _publicKeyFrom(al, atSign);
  try {
    await al.close();
  } catch (e) {
    logger.finer('closing the public key lookup for $atSign failed: $e');
  }
  return found;
}

/// What [al] answers for [atSign]'s public key.
Future<({_PublicKey outcome, String detail})> _publicKeyFrom(
    AtLookUp al, String atSign) async {
  ({_PublicKey outcome, String detail}) unreachable(AtException e) => (
        outcome: _PublicKey.atServerUnreachable,
        detail: 'atServer cannot be reached $atSign ($e)'
      );
  final String? pk;
  try {
    try {
      pk = await al.executeCommand('lookup:publickey$atSign\n', auth: false);
    } on AtLookUpException catch (e) {
      throw AtExceptionUtils.get(e.errorCode, e.errorMessage);
    }
  } on SecondaryServerConnectivityException catch (e) {
    return unreachable(e);
  } on SecondaryConnectException catch (e) {
    return unreachable(e);
  } on KeyNotFoundException catch (e) {
    return (outcome: _PublicKey.absent, detail: '$e');
  } catch (e) {
    return (
      outcome: _PublicKey.atServerUnreachable,
      detail: 'Caught unexpected ${e.runtimeType} : $e'
    );
  }

  if (!holdsPublicKey(pk)) {
    return (outcome: _PublicKey.absent, detail: 'response was $pk');
  }
  return (
    outcome: _PublicKey.found,
    detail: 'found public:publickey$atSign OK'
  );
}

/// Whether [response] to `lookup:publickey@<atsign>` carries a key: a
/// `data:` reply whose value is neither empty nor `null`, which an atServer
/// that is provisioned but not activated answers.
@visibleForTesting
bool holdsPublicKey(String? response) {
  if (response == null || !response.startsWith('data:')) return false;
  final value = response.substring('data:'.length).trim();
  return value.isNotEmpty && value != 'null';
}

/// How long at_activate waits for the absent keys' hint lookup before it
/// gives both hints.
const Duration _absentKeysHintBudget = Duration(seconds: 5);

/// The next step for [atSign], whose keys are not on this machine, from
/// whether the atServer the atDirectory at [rootServer] names for it holds
/// its public key, looked up as [status] looks it up, within
/// [_absentKeysHintBudget]. When the budget is spent, the lookup is stopped:
/// its connection is closed, and it opens no other.
///
/// [atDirectory] stands in for the atDirectory at [rootServer], and
/// [lookUps] builds the connection.
@visibleForTesting
Future<List<String>> absentKeysHint(String atSign, String rootServer,
    {SecondaryAddressFinder? atDirectory, AtLookUpFactory? lookUps}) async {
  final AtRootDomain rootDomain;
  try {
    rootDomain = AtRootDomain.parse(rootServer);
  } catch (_) {
    return eitherKeysHint(atSign, rootServer);
  }
  final finder = atDirectory ??
      CacheableSecondaryAddressFinder(
          rootDomain.rootDomain, rootDomain.rootPort);
  final lookUp = (lookUps ?? secureSocketLookUps())(
    atSign: atSign,
    rootDomain: rootDomain,
    authenticator: null,
    secondaryAddressFinder: finder,
  );
  final found = await _lookUpPublicKey(atSign, finder, (_) => lookUp,
          atDirectoryTimeout: _absentKeysHintBudget)
      .timeout(_absentKeysHintBudget, onTimeout: () {
    unawaited(lookUp.stop().catchError((Object e) {
      logger.finer('stopping the hint lookup for $atSign failed: $e');
    }));
    return (
      outcome: _PublicKey.atDirectoryUnreachable,
      detail: 'no answer within $_absentKeysHintBudget'
    );
  });
  return switch (found.outcome) {
    _PublicKey.absent => [
        '$atSign has not been activated yet. To activate it: at_activate '
            'onboard -a $atSign -r $rootServer'
      ],
    _PublicKey.found => [
        '$atSign is activated, but not on this machine. Run this command on '
            'the machine that activated it, or enroll this machine first.'
      ],
    _PublicKey.notInAtDirectory => [
        '$atSign is not in the atDirectory at $rootServer. Check the '
            'spelling, or -r.'
      ],
    _PublicKey.atServerUnreachable ||
    _PublicKey.atDirectoryUnreachable =>
      eitherKeysHint(atSign, rootServer),
  };
}

/// How often a client waiting for its enrollment to be approved asks again,
/// and how often an activation asks whether a newly registered atSign has
/// been provisioned.
const Duration approvalPollInterval = Duration(seconds: 10);
const Duration provisioningPollInterval = Duration(seconds: 2);

/// Activates the atSign the arguments name, writing its first keys to the
/// keyfile they name. With no `--cramkey`, the registrar sends a
/// verification code to the atSign's email and hands the CRAM secret over
/// against it.
///
/// [atLookUp] is a connection to activate over, for a test; a run finds the
/// atServer through the atDirectory.
@visibleForTesting
Future<bool> onboard(ArgResults argResults,
    {required String program,
    required String? programVersion,
    ProgramDefaults defaults = ProgramDefaults.none,
    AtActivateConnections? connections,
    AtLookupMuxable? atLookUp}) async {
  if (argResults[AuthCliArgs.argNameVersion]) {
    stdout.writeln(versionLine(programVersion));
    return false;
  }
  if (!argResults.wasParsed(AuthCliArgs.argNameCramSecret) &&
      !argResults.wasParsed(cramSecretFileOption)) {
    refuseStandardInputSecret(argResults,
        reads: 'onboard with no CRAM secret reads the emailed verification '
            'code');
  }
  final settings = await enrollerSettingsFrom(argResults,
      program: program,
      programVersion: programVersion,
      defaults: defaults,
      connections: connections);
  final atSign = AtUtils.fixAtSign(argResults[AuthCliArgs.argNameAtSign]);
  logger.info('Root server is ${argResults[AuthCliArgs.argNameRootServer]}');
  logger.info(
      'Registrar url provided is ${argResults[AuthCliArgs.argNameRegistrarFqdn]}');

  stderr.writeln(
      '${chalk.blue('[Information]')} Onboarding your atSign. This may take up to 2 minutes.');
  try {
    if (settings.allowBadRegistrarCerts) {
      logger.shout('*************');
      logger.shout('************* Will ignore bad (expired, invalid, etc)'
          ' registrar certificates');
      logger.shout('*************');
    }
    if (settings.preference.cramSecret == null) {
      OnboardingUtil.usableRegistrarApiKey(settings.registrarApiKey);
    }
    // if  -y flag is not used and --cramkey is not provided, show back up key warning message
    // --cramkey implies --yes for backwards compatibility with automation scripts
    if (!argResults[AuthCliArgs.argNameYes] &&
        !argResults.wasParsed(AuthCliArgs.argNameCramSecret) &&
        !argResults.wasParsed(cramSecretFileOption)) {
      _showPreOnboardingKeyWarning();
    }
    await activate(atSign, settings,
        maxRetries: int.parse(argResults[AuthCliArgs.argNameMaxRetries]),
        atLookUp: atLookUp);
    return true;
  } on AtKeysUnusableException {
    rethrow;
  } catch (e) {
    await Future.delayed(Duration(milliseconds: 10));
    throw ('Onboarding failed : $e');
  }
}

/// CRAM-activates [atSign] and writes its first keys to the keyfile
/// [settings] names, fetching the CRAM secret from the registrar when the
/// preference carries none. An atSign that is already activated is refused
/// before anything is minted. The client the activation opens is stopped
/// before this returns: a command's process ends with the command.
///
/// [maxRetries] bounds the wait for a newly registered atSign to be
/// provisioned: that many polls, [provisioningPollInterval] apart.
@visibleForTesting
Future<void> activate(String atSign, EnrollerSettings settings,
    {int maxRetries = 50, AtLookupMuxable? atLookUp}) async {
  final preference = settings.preference;
  final atKeysFilePath = settings.atKeysFilePath;
  AtFileUtil.ensureWritable(File(atKeysFilePath));
  preference.cramSecret ??= await _cramSecretFromRegistrar(
      atSign, settings.registrarUrl, settings.registrarApiKey,
      allowBadCertificates: settings.allowBadRegistrarCerts);
  if (await _isActivated(atSign, settings, atLookUp)) {
    throw AtClientException.message('atsign $atSign is already activated');
  }

  final client = await Atsign(atSign).activate(
      cramSecret: preference.cramSecret!,
      keys: settings.keysFor(atSign),
      preference: preference,
      storage: settings.storageFor(atSign),
      provisioningBudget: provisioningPollInterval * maxRetries,
      provisioningPollInterval: provisioningPollInterval,
      onProgress: printProgress,
      atLookUp: atLookUp,
      lookUps: settings.lookUps,
      secondaryAddressFinder: settings.secondaryAddressFinder);
  stdout.writeln('[Success] Your keyfile stored at path: $atKeysFilePath');
  await AtFileUtil.setSecureFilePermissions(atKeysFilePath);
  if (settings.passPhrase != null) {
    stdout.writeln(
        '${chalk.blue('[Information]')} Encrypted atKeys file with the given pass phrase');
  }
  await awaitStartupTail(client);
  await client.stop();
}

/// How long a command waits for the client's post-quantum startup to finish.
const Duration startupTailBound = Duration(seconds: 30);

/// Waits for [client]'s post-quantum startup, bounded by [startupTailBound].
///
/// The startup — publishing this atSign's namespace keys among it — runs
/// unawaited after the client is built, and a command's process ends with
/// the command; stopped before it finishes, an atSign could send
/// post-quantum and not receive.
///
/// A [ClientOpener] calls this before it returns unless it is told
/// `waitForPqStartup: false`; a command that opened its client that way calls
/// this itself when what it does next needs the startup finished.
Future<void> awaitStartupTail(AtClient client) async {
  if (client is! AtClientImpl) return;
  await client.pqBootstrap?.startupComplete.timeout(startupTailBound,
      onTimeout: () => stderr.writeln(
          chalk.brightYellow('The client\'s startup did not finish within '
              '${startupTailBound.inSeconds}s; continuing. What it left undone '
              'is retried at the next start.')));
}

/// The CRAM secret for [atSign] from the registrar: it emails a verification
/// code to the atSign's owner, who types it in here. The registrar is asked
/// with [registrarApiKey], or with the built-in key when that is not set, and
/// accepts a bad registrar certificate only with [allowBadCertificates].
Future<String> _cramSecretFromRegistrar(
    String atSign, String registrarUrl, String? registrarApiKey,
    {required bool allowBadCertificates}) async {
  final util = OnboardingUtil(registrarApiKey,
      allowBadCertificates: allowBadCertificates);
  await util.requestAuthenticationOtp(atSign, authority: registrarUrl);
  final otp = util.getVerificationCodeFromUser();
  return util.getCramKey(atSign, otp, authority: registrarUrl);
}

/// Whether [atSign]'s atServer already holds an encryption public key, which
/// an activation publishes and nothing else does. Asked through
/// [connection] when there is one, since a proxied atServer is not the
/// atDirectory's to report on; otherwise over a connection [settings] builds.
/// An atServer that cannot be asked is taken as not activated, and the
/// activation's own wait reports why.
Future<bool> _isActivated(
    String atSign, EnrollerSettings settings, AtLookUp? connection) async {
  if (connection != null) {
    try {
      final response = await connection
          .executeCommand('lookup:publickey$atSign\n', auth: false);
      return holdsPublicKey(response);
    } catch (e) {
      logger.info('lookup:publickey$atSign failed, so $atSign is taken as '
          'not activated: $e');
      return false;
    }
  }
  final lookUp = settings.lookUps(
      atSign: atSign,
      rootDomain: AtRootDomain(
          settings.preference.rootDomain, settings.preference.rootPort),
      authenticator: null,
      secondaryAddressFinder: settings.secondaryAddressFinder);
  try {
    final check = await checkAtSignServer(lookUp, atSign);
    if (check.cause != null) {
      logger.info('$atSign is taken as not activated: $check');
    }
    return check.state == AtSignServerState.activated;
  } finally {
    await lookUp.close();
  }
}

/// auth enroll : require atSign, app name, device name, otp, atKeys path
///     If atKeys file doesn't exist, then this is a new enrollment
///     If it holds a request waiting for approval, whatever app or device it
///         was filed under, the wait resumes from it; a request the manager
///         denies, or that expires, is cleared from it by the next run
///     If it holds live keys recorded under the app, device and namespaces
///         asked for, the atServer is asked to confirm them, and no request
///         is sent; an --expiry or --key-exchange typed with them is said to
///         be ignored
///     If it holds live keys recorded under other names, the keyfile is
///         refused, naming the names it records
///
/// [atLookUp] is a connection to enrol over, and [storagePath] the client's
/// store, for a test.
@visibleForTesting
Future<bool> enroll(ArgResults argResults,
    {required String program,
    required String? programVersion,
    ProgramDefaults defaults = ProgramDefaults.none,
    AtActivateConnections? connections,
    AtLookupMuxable? atLookUp,
    String? storagePath}) async {
  if (!argResults.wasParsed(AuthCliArgs.argNameAtKeys)) {
    throw ArgumentError('The --${AuthCliArgs.argNameAtKeys} option is'
        ' mandatory for the "enroll" command');
  }
  final approvalTimeout = AuthCliArgs.approvalTimeoutIn(argResults);
  // NOTE: no --expiry means keys that never expire, sent as 0ms.
  final apkamKeysExpiry =
      expiryIn(argResults, zeroIsNever: true) ?? Duration.zero;
  final namespaces =
      _namespacesIn(argResults[AuthCliArgs.argNameNamespaceAccessList]);
  final settings = await enrollerSettingsFrom(argResults,
      program: program,
      programVersion: programVersion,
      defaults: defaults,
      storagePath: storagePath,
      connections: connections);
  final atSign = AtUtils.fixAtSign(argResults[AuthCliArgs.argNameAtSign]);

  final client = await enrolDevice(
    atSign: atSign,
    settings: settings,
    app: argResults[AuthCliArgs.argNameAppName],
    device: argResults[AuthCliArgs.argNameDeviceName],
    otp: () async =>
        (await readSecret(argResults, passcodeSecret, needed: () => true))!,
    namespaces: namespaces,
    apkamKeysExpiry: apkamKeysExpiry,
    maxRetries: int.parse(argResults[AuthCliArgs.argNameMaxRetries]),
    approvalTimeout: approvalTimeout,
    // NOTE: the minted key's algorithm has to agree with the posture the
    // enrolment is submitted under, or at_chops is handed a key of one
    // algorithm and a declaration of another.
    signingAlgo: settings.preference.posture.authenticationKeyAlgorithm,
    // NOTE: null means the posture decides. This is asked separately from the
    // posture because a pq request carries no wrapped key, so an approver that
    // cannot convey approves an enrollment that can decrypt nothing, and only
    // the caller knows which approver will pick the request up.
    keyExchangeMode: AuthCliArgs.keyExchangeIn(argResults),
    ignoredOnLiveKeys: _typedOptionsLiveKeysIgnore(argResults),
    atLookUp: atLookUp,
  );
  await awaitStartupTail(client);
  await client.stop();
  return true;
}

/// The namespaces and access `--namespaces` names in [list], a comma-separated
/// list of `namespace:access`.
///
/// Throws [UsageMistake] naming an item that names no namespace or no
/// access, or has more than one colon, or saying one is empty; and, when
/// [checkAccess], naming one whose access is neither `r` nor `rw`.
Map<String, String> _namespacesIn(String list, {bool checkAccess = false}) {
  final namespaces = <String, String>{};
  for (final item in list.split(',')) {
    if (item.trim().isEmpty) {
      throw UsageMistake('--${AuthCliArgs.argNameNamespaceAccessList} has an '
          'empty item; give each item as namespace:access');
    }
    final parts = item.split(':');
    final shown = clipForMessage(item.trim(), quote: '"');
    if (parts.length > 2) {
      throw UsageMistake('--${AuthCliArgs.argNameNamespaceAccessList} item '
          '"$shown" has more than one colon; give each item as '
          'namespace:access');
    }
    final namespace = parts[0].replaceAll('"', '').trim();
    final access = parts.length == 2 ? parts[1].replaceAll('"', '').trim() : '';
    if (namespace.isEmpty) {
      throw UsageMistake('--${AuthCliArgs.argNameNamespaceAccessList} item '
          '"$shown" names no namespace; give each item as namespace:access');
    }
    if (access.isEmpty) {
      final named = clipForMessage(namespace, quote: '"');
      throw UsageMistake('--${AuthCliArgs.argNameNamespaceAccessList} item '
          '"$shown" names no access; give each item as namespace:access, '
          'such as $named:rw');
    }
    if (checkAccess && access != 'r' && access != 'rw') {
      throw UsageMistake('--${AuthCliArgs.argNameNamespaceAccessList} item '
          '"$shown" gives an access other than r or rw');
    }
    namespaces[namespace] = access;
  }
  return namespaces;
}

/// The options [argResults] typed that a run on live keys ignores, as `--name`,
/// in the order they are said.
List<String> _typedOptionsLiveKeysIgnore(ArgResults argResults) => [
      for (final name in [
        AuthCliArgs.argNameExpiry,
        AuthCliArgs.argNameKeyExchange
      ])
        if (argResults.wasParsed(name)) '--$name',
    ];

/// Enrols this device as [app] on [device], waits for the approval, and
/// opens a client on the keys it completes, which the caller stops.
///
/// The keyfile [settings] names is the resume record: a request waiting for
/// approval there is waited on again rather than repeated, whatever app or
/// device it was filed under. A request the manager denies, or that expires,
/// is cleared from the keyfile by the next run. Live keys the keyfile records
/// under [app], [device] and [namespaces], namespace names compared
/// lowercased, are confirmed with the atServer by one PKAM, and no request is
/// sent; the client then opened on them authenticates again, and each of
/// [ignoredOnLiveKeys], the options the caller was given that confirming live
/// keys does not use, is said on stderr to be ignored. A refusal throws
/// [AtEnrollmentException] naming its cause and changes nothing. Live keys
/// recorded under other names are refused, with the names they record, before
/// any request is sent; other live keys are refused.
///
/// [approvalTimeout] bounds the wait for the decision, as
/// `PendingEnrollment.client`'s does. When it passes, or the atServer cannot
/// be reached to confirm live keys or for more than [maxRetries] polls in a
/// row, this throws an error [reportRunAgain] answers [runAgainExitCode] for.
/// A failure to send the request is thrown as it is, since the request may
/// have reached the atServer.
@visibleForTesting
Future<AtClient> enrolDevice({
  required String atSign,
  required EnrollerSettings settings,
  required String app,
  required String device,
  required Future<String> Function() otp,
  required Map<String, String> namespaces,
  required SigningAlgoType signingAlgo,
  EnrollmentKeyExchangeMode? keyExchangeMode,
  Duration? apkamKeysExpiry,
  int maxRetries = 5,
  Duration retryInterval = approvalPollInterval,
  Duration? approvalTimeout,
  List<String> ignoredOnLiveKeys = const [],
  AtLookupMuxable? atLookUp,
}) async {
  final preference = settings.preference;
  final atKeysFilePath = settings.atKeysFilePath;
  final keys = settings.keysFor(atSign);
  var pending = await Atsign(atSign).resumeEnrollment(
      keys: keys,
      preference: preference,
      atLookUp: atLookUp,
      lookUps: settings.lookUps,
      secondaryAddressFinder: settings.secondaryAddressFinder);
  if (pending != null) {
    final filedApp = clipForMessage(pending.app);
    final filedDevice = clipForMessage(pending.device);
    final recorded = '${filedApp.isEmpty ? '' : ' as $filedApp'}'
        '${filedDevice.isEmpty ? '' : ' on $filedDevice'}';
    final otherNamespaces = pending.namespaces.isNotEmpty &&
        !_sameNamespaces(pending.namespaces, namespaces);
    final filed =
        pending.app == app && pending.device == device && !otherNamespaces
            ? ', submitted earlier from this keyfile'
            : recorded.isEmpty
                ? ''
                : ', filed$recorded';
    final filedNamespaces = otherNamespaces
        ? '. Its namespaces are ${_listNamespaces(pending.namespaces)}, not '
            '${_listNamespaces(namespaces)}.'
        : '';
    stderr.writeln('${chalk.blue('[Information]')} Resuming enrollment '
        '${clipForMessage(pending.enrollmentId)}$filed$filedNamespaces');
  } else {
    final held = await _liveEnrollmentHeld(keys, atSign);
    final live = held != null &&
            held.app == app &&
            held.device == device &&
            _sameNamespaces(held.namespaces, namespaces)
        ? held.id
        : null;
    if (live != null) {
      final confirmed = await _confirmLiveEnrollment(live,
          atSign: atSign, settings: settings, keys: keys, atLookUp: atLookUp);
      if (confirmed) {
        final client = await Atsign(atSign).open(
            keys: keys,
            preference: preference,
            storage: settings.storageFor(atSign),
            atLookUp: atLookUp,
            lookUps: settings.lookUps,
            secondaryAddressFinder: settings.secondaryAddressFinder);
        await AtFileUtil.setSecureFilePermissions(atKeysFilePath);
        stdout.writeln('Enrollment ID: $live');
        stdout.writeln('${chalk.green('[Success]')} $atSign is already '
            'enrolled as ${clipForMessage(live)}, with its keys in '
            '$atKeysFilePath\n');
        if (ignoredOnLiveKeys.isNotEmpty) {
          final many = ignoredOnLiveKeys.length > 1;
          stderr.writeln('${chalk.blue('[Information]')} Already enrolled as '
              '${clipForMessage(live)}, so ${ignoredOnLiveKeys.join(' and ')} '
              '${many ? 'were' : 'was'} ignored. To use '
              '${many ? 'them' : 'it'}, enroll with a new keyfile (-k) and '
              'device name (-d).');
        }
        return client;
      }
    } else if (held != null && held.authenticates) {
      throw AtEnrollmentException(_otherNamesRefusal(held, atSign,
          keyfile: atKeysFilePath, app: app, device: device));
    }
    pending = await Atsign(atSign).enroll(
        otp: await otp(),
        app: app,
        device: device,
        namespaces: namespaces,
        keys: keys,
        preference: preference,
        signingAlgo: signingAlgo,
        keyExchangeMode: keyExchangeMode,
        apkamKeysExpiry: apkamKeysExpiry,
        atLookUp: atLookUp,
        lookUps: settings.lookUps,
        secondaryAddressFinder: settings.secondaryAddressFinder);
  }
  final id = clipForMessage(pending.enrollmentId);
  stdout.writeln('Enrollment ID: ${pending.enrollmentId}');
  final giveUp = cancelCommand(atSign,
      keyfile: atKeysFilePath, passPhrase: settings.passPhraseHint);
  stderr.writeln('To give the request up instead, stop this program and '
      'run $giveUp');
  final narration = pending.progress.listen(printProgress);
  try {
    final client = await pending.client(preference,
        storage: settings.storageFor(atSign),
        retryInterval: retryInterval,
        maxRetries: maxRetries,
        approvalTimeout: approvalTimeout);
    await AtFileUtil.setSecureFilePermissions(atKeysFilePath);
    stdout.writeln(
        '${chalk.green('[Success]')} Your .atKeys file saved at $atKeysFilePath\n');
    return client;
  } on AtEnrollmentApprovalTimeoutException catch (e, stackTrace) {
    Error.throwWithStackTrace(
        _RunAgain([
          'No approval of enrollment $id of $atSign was seen within '
              '${_describeKeysExpiry(e.limit)}.',
          if (_lastPollFound(e.lastPoll) case final found?) found,
          'The request is still pending in the keyfile $atKeysFilePath. Run '
              'the same command again to go on waiting for it.',
          "To give the request up instead, run $giveUp, and ask the Atsign's "
              'manager to deny or revoke it.',
        ]),
        stackTrace);
  } catch (e, stackTrace) {
    if (!_unreachable(e)) rethrow;
    Error.throwWithStackTrace(
        _RunAgain([
          'The atServer of $atSign could not be reached while waiting for '
              'enrollment $id: ${_causeOf(e)}',
          'The request is still pending in the keyfile $atKeysFilePath. Run '
              'the same command again to go on waiting for it.',
        ]),
        stackTrace);
  } finally {
    await narration.cancel();
  }
}

/// The exit code of an `enroll` that stopped without failing and can be run
/// again as it was: its approval limit passed, or its atServer could not be
/// reached while it waited for the approval or confirmed live keys.
const int runAgainExitCode = 75;

/// Prints to stderr what [error], thrown by [enrolDevice], says about an
/// `enroll` to run again, and answers [runAgainExitCode]; answers null,
/// printing nothing, for any other error.
int? reportRunAgain(Object error) {
  if (error is! _RunAgain) return null;
  for (final line in error.lines) {
    stderr.writeln(line);
  }
  return runAgainExitCode;
}

/// An `enroll` that stopped without failing, saying what happened in [lines]
/// and to run it again.
class _RunAgain extends AtException {
  final List<String> lines;

  _RunAgain(this.lines) : super(lines.join(' '));
}

/// What a wait's last poll found, as a line of ours says it; null when no
/// poll was made.
String? _lastPollFound(ApprovalWaitLastPoll lastPoll) => switch (lastPoll) {
      ApprovalWaitLastPoll.none => null,
      ApprovalWaitLastPoll.undecided => 'The request is still undecided.',
      ApprovalWaitLastPoll.unreachable =>
        'Its last poll could not reach the atServer.',
    };

/// Whether [failure] is the atServer not being reached.
bool _unreachable(Object failure) =>
    classifyConnectionFailure(failure)?.cause == AtConnectionCause.unreachable;

/// The first line of [failure], clipped, as a line of ours ends with it.
String _causeOf(Object failure) =>
    clipForMessage('$failure'.split('\n').first.trim());

/// The enrollment whose live keys [keys] hold for [atSign], with the app,
/// device and namespaces the keyfile records for it, and whether the keyfile
/// holds authentication material; null when it does not record all three.
Future<_HeldEnrollment?> _liveEnrollmentHeld(
    AtKeysIo keys, String atSign) async {
  final AtKeys stored;
  try {
    stored = await keys.read(atSign);
  } on AtKeysSourceAbsentException {
    return null;
  }
  final String id;
  try {
    id = stored.enrollmentToAuthenticateAs();
  } on AtKeysEnrollmentException {
    return null;
  }
  final info = stored.enrollmentInfo(id);
  final app = info?.appName;
  final device = info?.deviceName;
  final namespaces = info?.namespaces;
  if (app == null || device == null || namespaces == null) return null;
  return (
    id: id,
    app: app,
    device: device,
    namespaces: namespaces,
    authenticates: stored.holdsAuthenticationMaterial,
  );
}

/// An enrollment a keyfile holds live keys for, and what it records for it.
typedef _HeldEnrollment = ({
  String id,
  String app,
  String device,
  Map<String, String> namespaces,
  bool authenticates
});

/// Whether [a] and [b] grant the same access to the same namespaces, names
/// compared lowercased.
bool _sameNamespaces(Map<String, String> a, Map<String, String> b) {
  Set<(String, String)> grants(Map<String, String> of) =>
      {for (final e in of.entries) (e.key.toLowerCase(), e.value)};
  final left = grants(a);
  final right = grants(b);
  return left.length == right.length && left.containsAll(right);
}

/// [namespaces] as `name:access,...`, each part escaped and clipped by
/// [clipForMessage], with [quote] escaped too when given.
String _listNamespaces(Map<String, String> namespaces, {String? quote}) =>
    namespaces.entries
        .map((e) => '${clipForMessage(e.key, quote: quote)}:'
            '${clipForMessage(e.value, quote: quote)}')
        .join(',');

/// The namespaces [request] asks for and the access to each, sorted by name.
Map<String, String> _namespacesAskedBy(Enrollment request) {
  final asked = request.namespace ?? const <String, dynamic>{};
  final names = asked.keys.toList()..sort();
  return {for (final name in names) name: '${asked[name]}'};
}

/// The list `--namespaces` gives `approve` or `auto` in [ar], its names
/// lowercased and one listed twice at its wider access, or null when it is not
/// given.
///
/// Throws [UsageMistake] for a list [_namespacesIn] refuses.
Map<String, String>? _namespacesAllowedIn(ArgResults ar) {
  final String? list = ar[AuthCliArgs.argNameNamespaceAccessList];
  if (list == null) return null;
  final allowed = <String, String>{};
  for (final item in list.split(',')) {
    for (final MapEntry(:key, :value)
        in _namespacesIn(item, checkAccess: true).entries) {
      allowed.update(key.toLowerCase(), (held) => held == 'rw' ? held : value,
          ifAbsent: () => value);
    }
  }
  return allowed;
}

/// Whether [request] names namespaces and asks for nothing beyond [allowed],
/// or [allowed] is null; if not, says on stderr why.
///
/// A name in [allowed] covers that namespace exactly, and `*` every namespace
/// but `__manage`; any entry that covers one is enough.
bool _isWithin(Map<String, String>? allowed, Enrollment request) {
  if (allowed == null) return true;
  const option = '--${AuthCliArgs.argNameNamespaceAccessList}';
  final asks = _namespacesAskedBy(request);
  final beyond = <String>[if (asks.isEmpty) 'it names no namespaces'];
  for (final MapEntry(key: name, value: access) in asks.entries) {
    final namespace = name.toLowerCase();
    final covering = [
      allowed[namespace],
      if (namespace != EnrollmentConstants.enrollManageNamespace)
        allowed[EnrollmentConstants.allNamespaces],
    ].nonNulls;
    if (covering.any((a) => access == a || (access == 'r' && a == 'rw'))) {
      continue;
    }
    final asked = _listNamespaces({name: access});
    beyond.add(covering.isEmpty
        ? '$asked is not in $option'
        : '$asked is more than $option allows');
  }
  if (beyond.isEmpty) return true;
  stderr.writeln('Not approving ${clipForMessage(request.enrollmentId!)}: '
      '${beyond.join(', ')}');
  return false;
}

/// What `enroll` says of live keys recorded under other names than it was
/// asked for: the names the keyfile records, and the two ways on. The
/// atServer refuses a new request for an app and device that are already
/// enrolled, so when [app] and [device] are the recorded ones, a new keyfile
/// needs another device name too.
String _otherNamesRefusal(_HeldEnrollment held, String atSign,
        {required String keyfile,
        required String app,
        required String device}) =>
    '${clipForMessage(keyfile)} holds ${clipForMessage(atSign)}\'s keys for '
    'app "${clipForMessage(held.app, quote: '"')}", device '
    '"${clipForMessage(held.device, quote: '"')}", namespaces '
    '"${_listNamespaces(held.namespaces, quote: '"')}". To use them, run '
    'again with those values. To enroll as asked, use a new keyfile (-k)'
    '${held.app == app && held.device == device ? ' and device name (-d)' : ''}'
    '.';

/// Asks the atServer, by one PKAM, whether it accepts the live keys of
/// enrollment [id] in [keys]: true when it does, false when the keyfile no
/// longer authenticates as [id]. A refusal throws [AtEnrollmentException]
/// naming its cause, and an atServer that cannot be reached throws an error
/// [reportRunAgain] answers for.
Future<bool> _confirmLiveEnrollment(String id,
    {required String atSign,
    required EnrollerSettings settings,
    required AtKeysIo keys,
    required AtLookupMuxable? atLookUp}) async {
  final preference = settings.preference;
  final shown = clipForMessage(id);
  final keyfile = settings.atKeysFilePath;
  final String confirmed;
  try {
    confirmed = await Atsign(atSign).authenticatesAs(
        keys: keys,
        rootDomain: AtRootDomain(preference.rootDomain, preference.rootPort),
        lookUps: atLookUp == null
            ? settings.lookUps
            : (
                    {required atSign,
                    required rootDomain,
                    required authenticator,
                    secondaryAddressFinder}) =>
                atLookUp,
        secondaryAddressFinder: settings.secondaryAddressFinder,
        particulars: preference.atClientParticulars);
  } on AtCredentialRefusedException catch (e, stackTrace) {
    final says = switch (e.state.cause) {
      AtConnectionCause.revoked =>
        "is revoked, and the Atsign's manager can unrevoke it",
      AtConnectionCause.invalidEnrollment =>
        'has expired or the atServer no longer holds it',
      AtConnectionCause.unauthenticated => 'did not authenticate',
      AtConnectionCause.enrollmentDenied => 'was denied',
      AtConnectionCause.enrollmentNotApproved => 'is not approved',
      final cause => 'was refused (${cause?.name})',
    };
    Error.throwWithStackTrace(
        AtEnrollmentException('enrollment $shown $says; nothing in the '
            'keyfile $keyfile of $atSign was changed, and a new enrollment '
            'needs a keyfile of its own'),
        stackTrace);
  } catch (e, stackTrace) {
    if (!_unreachable(e)) rethrow;
    Error.throwWithStackTrace(
        _RunAgain([
          'The atServer of $atSign could not be reached to confirm enrollment '
              '$shown, whose keys are in the keyfile $keyfile; nothing was '
              'changed: ${_causeOf(e)}',
          'Run the same command again.',
        ]),
        stackTrace);
  }
  return confirmed == id;
}

/// `at_activate cancel`: gives up the pending enrollment request the keyfile
/// `-k` names holds, as [cancelPending] does, and answers the exit code.
@visibleForTesting
Future<int> cancel(ArgResults argResults,
    {required String program,
    required String? programVersion,
    AtActivateConnections? connections}) async {
  if (!argResults.wasParsed(AuthCliArgs.argNameAtKeys)) {
    throw ArgumentError('The -k option is mandatory for the "cancel" command');
  }
  return cancelPending(
      atSign: AtUtils.fixAtSign(argResults[AuthCliArgs.argNameAtSign]),
      settings: await enrollerSettingsFrom(argResults,
          program: program,
          programVersion: programVersion,
          announcePosture: false,
          connections: connections));
}

/// Gives up the pending enrollment request the keyfile [settings] names holds
/// for [atSign], removing its keys from that keyfile, and answers the exit
/// code: 0 once the request is gone, 1 when the keyfile holds none or holds
/// live keys, which it never removes.
///
/// It sends nothing, so the request stays on the atServer for the atSign's
/// manager to deny, or to revoke if it was approved meanwhile.
@visibleForTesting
Future<int> cancelPending(
    {required String atSign, required EnrollerSettings settings}) async {
  final keys = settings.keysFor(atSign);
  final store = theAtKeysStore(keys.describeSource(atSign));

  final pending = await Atsign(atSign).resumeEnrollment(
      keys: keys,
      preference: settings.preference,
      lookUps: settings.lookUps,
      secondaryAddressFinder: settings.secondaryAddressFinder);
  if (await _holdsLiveKeys(keys, atSign)) return _refuseLiveKeys(atSign, store);
  if (pending == null) {
    stderr.writeln(chalk.brightRed('$atSign has no pending enrollment request '
        'in $store, so there is nothing to cancel.'));
    return 1;
  }
  await pending.cancel();
  // NOTE: read again: an approval another process filed after the first read
  // is kept, and cancel does not say so.
  if (await _holdsLiveKeys(keys, atSign)) return _refuseLiveKeys(atSign, store);
  stdout.writeln('${chalk.green('[Success]')} Enrollment '
      '${clipForMessage(pending.enrollmentId)} of $atSign is cancelled, and '
      'its keys are removed from $store.');
  stdout.writeln('The request is still on the atServer: the manager of '
      '$atSign can deny it, or revoke it if they approved it already.');
  return 0;
}

/// Whether [keys] hold live keys for [atSign]; an absent keyfile holds none.
Future<bool> _holdsLiveKeys(WrittenAtKeysIo keys, String atSign) async {
  try {
    return (await keys.read(atSign)).holdsAuthenticationMaterial;
  } on AtKeysSourceAbsentException {
    return false;
  }
}

/// Says that [store] holds live keys for [atSign], which `cancel` leaves as
/// they are, and answers the exit code.
int _refuseLiveKeys(String atSign, String store) {
  stderr.writeln(chalk.brightRed('${store.replaceFirst('the', 'The')} holds '
      'live keys for $atSign, '
      'which at_activate cancel never removes, so nothing is changed. The '
      "manager of $atSign can revoke this device's enrollment."));
  return 1;
}

@visibleForTesting
Future<void> setSpp(ArgResults argResults, AtClient atClient,
    {required Duration? expiry}) async {
  final spp = (await readSecret(argResults, sppSecret, needed: () => true))!;
  if (invalidSpp(spp)) {
    throw UsageMistake(invalidSppMsg);
  }

  final passcode = await atClient.enrollments.spp(spp, expiry: expiry);
  stdout.writeln('SPP set: ${passcode.value}'
      '${passcode.expiry == null ? '' : ', valid until ${passcode.expiry}'}');
}

@visibleForTesting
Future<void> outputOtp(AtClient atClient, {required Duration? expiry}) async {
  stdout.writeln((await atClient.enrollments.otp(expiry: expiry)).value);
}

/// Only usable if there are atKeys already available.
/// All commands available same as the CLI as a whole, except for those that
/// run without the session's client: 'onboard', 'enroll', 'cancel',
/// 'status', 'decrypt' and 'interactive' itself, and a host's own commands.
/// [args] parses each line, and `version` prints [programVersion] as
/// [versionLine] does.
///
/// At a terminal, a line that fails is reported and the next line runs. A
/// usage mistake (an option the parser refuses, a missing mandatory option or
/// a [UsageMistake]) is reported as an argument error and does not fail the
/// session. Anything else, an [ArgumentError] raised while a request runs
/// included, is reported as `ERROR: <command> : <cause>` and fails it, as does
/// a line that is not UTF-8 text. Answers whether the session failed.
///
/// When standard input is not a terminal, which includes a console backed by
/// a pipe, the first line that fails or cannot be run is reported and ends the
/// session as failed, naming its line number; the lines after it are not run.
Future<bool> interactive(ArgResults argResults, AtClient atClient,
    {required AuthCliArgs args, required String? programVersion}) async {
  const String exitHint =
      'Type "exit" or "quit" to end the interactive session.';
  stderr.writeln(exitHint);
  // TODO Factor out code which is shared between here and main()
  bool failed = false;
  final bool piped = !standardInputIsTerminal();
  int lineNumber = 0;
  bool stopsHere() {
    if (piped) {
      stderr.writeln(
          'Stopped at line $lineNumber; the lines after it were not run.');
    }
    return piped;
  }

  while (true) {
    stderr.write(r'$ ');
    final String? line;
    lineNumber++;
    try {
      line = stdin.readLineSync()?.trim();
    } on FormatException {
      stderr.writeln('That line is not UTF-8 text.');
      if (stopsHere()) return true;
      failed = true;
      continue;
    }
    if (line == null || line == 'exit' || line == 'quit') {
      return failed;
    }
    if (line.isEmpty) {
      continue;
    }
    final List<String> arguments = line.split(RegExp(r'\s+'));

    final AuthCliCommand cliCommand;
    try {
      cliCommand = AuthCliCommand.values.byName(arguments.first);
    } catch (e) {
      stderr.writeln('Unknown command: ${arguments.first}');
      if (stopsHere()) return true;
      continue;
    }

    final ArgParser commandParser = args.parser.commands[cliCommand.name]!;
    void reportUsageMistake(Object? message) {
      stderr.writeln('Argument error for command ${cliCommand.name}: $message');
      commandParser.printAllCommandsUsage(header: 'Usage: ${cliCommand.name}');
    }

    try {
      final ArgResults topLevelResults = args.parser.parse(arguments);

      if (topLevelResults.wasParsed(AuthCliArgs.argNameHelp)) {
        args.sharedArgsParser.printAllCommandsUsage(
            header: 'Arguments common to all commands: ');
        args.parser.printAllCommandsUsage(showSubCommandParams: true);
        stderr.writeln();
        continue;
      }

      if (topLevelResults.command == null) {
        stderr.writeln('No command was parsed');
        if (stopsHere()) return true;
        continue;
      }

      ArgResults commandArgResults = topLevelResults.command!;
      if (commandArgResults.name != cliCommand.name) {
        stderr.writeln('detected command ${cliCommand.name}'
            ' but parsed command ${commandArgResults.name} ');
        if (stopsHere()) return true;
        continue;
      }

      if (commandArgResults.wasParsed(AuthCliArgs.argNameHelp)) {
        commandParser.printAllCommandsUsage(
            header: 'Usage: ${cliCommand.name}', showSubCommandParams: true);
        stderr.writeln('\n${cliCommand.usage}\n');
        continue;
      }

      if (!_refusedInSession.contains(cliCommand)) {
        _requireMandatoryOptions(commandParser, commandArgResults,
            sessionOwned: args.sharedArgsParser);
      }
      refuseStandardInputSecret(commandArgResults,
          reads: 'interactive reads its commands');
      switch (cliCommand) {
        case AuthCliCommand.help:
          args.parser.printAllCommandsUsage(showSubCommandParams: true);
          stderr.writeln(exitHint);

        case AuthCliCommand.onboard:
        case AuthCliCommand.interactive:
        case AuthCliCommand.status:
        case AuthCliCommand.enroll:
        case AuthCliCommand.cancel:
        case AuthCliCommand.decrypt:
          stderr.writeln('The "${cliCommand.name}" command'
              ' may not be used in interactive session');
          if (stopsHere()) return true;

        case AuthCliCommand.spp:
          await setSpp(commandArgResults, atClient,
              expiry:
                  expiryIn(commandArgResults, emptyIsUnset: true));

        case AuthCliCommand.otp:
          await outputOtp(atClient,
              expiry:
                  expiryIn(commandArgResults, emptyIsUnset: true));

        case AuthCliCommand.list:
          await list(commandArgResults, atClient);

        case AuthCliCommand.fetch:
          await fetch(commandArgResults, atClient);

        case AuthCliCommand.approve:
          await approve(commandArgResults, atClient);

        case AuthCliCommand.auto:
          await autoApprove(commandArgResults, atClient);

        case AuthCliCommand.deny:
          await deny(commandArgResults, atClient);

        case AuthCliCommand.revoke:
          await revoke(commandArgResults, atClient);

        case AuthCliCommand.unrevoke:
          await unrevoke(commandArgResults, atClient);

        case AuthCliCommand.delete:
          await deleteEnrollment(commandArgResults, atClient);

        case AuthCliCommand.version:
          stdout.writeln(versionLine(programVersion));
      }
    } on UsageMistake catch (e) {
      reportUsageMistake(e.message);
      if (stopsHere()) return true;
    } on ArgParserException catch (e) {
      reportUsageMistake(e.message);
      if (stopsHere()) return true;
    } catch (e) {
      failed = true;
      stderr.writeln(
          '${chalk.bold(chalk.brightRed('ERROR: ${cliCommand.name}'))} : $e');
      if (stopsHere()) return true;
    }
  }
}

const _refusedInSession = {
  AuthCliCommand.onboard,
  AuthCliCommand.interactive,
  AuthCliCommand.status,
  AuthCliCommand.enroll,
  AuthCliCommand.cancel,
  AuthCliCommand.decrypt,
};

/// Throws [UsageMistake] naming the first mandatory option of [parser] that
/// [results] lacks, in the words reading it would give.
///
/// The options in [sessionOwned] are left out: the session already holds
/// what they name.
void _requireMandatoryOptions(ArgParser parser, ArgResults results,
    {required ArgParser sessionOwned}) {
  for (final option in parser.options.values) {
    if (option.mandatory &&
        !sessionOwned.options.containsKey(option.name) &&
        !results.wasParsed(option.name)) {
      throw UsageMistake('Option ${option.name} is mandatory.');
    }
  }
}

/// The roster narrowed to [status] when given, then to the app and device
/// name patterns.
Future<List<Enrollment>> _list(
  String? status,
  AtClient atClient, {
  String? arx,
  String? drx,
}) async {
  final ar = arx == null ? null : RegExp(arx, caseSensitive: false);
  final dr = drx == null ? null : RegExp(drx, caseSensitive: false);
  final all = await atClient.enrollments.list(
      statuses:
          status == null ? null : [EnrollmentStatus.values.byName(status)]);
  final filtered = all
      .where((e) => ar == null || ar.hasMatch(e.appName ?? ''))
      .where((e) => dr == null || dr.hasMatch(e.deviceName ?? ''))
      .toList();
  stdout.writeln("Found ${filtered.length} matching enrollment records");
  return filtered;
}

/// `at_activate list`: one row per enrollment, with the key expiry it asked
/// for, when its record expires, and whether its keys are anchored to the
/// atSign's signing root.
///
/// [anchoring] answers for one enrollment, and defaults to
/// `atClient.enrollments.anchoring`.
Future<void> list(ArgResults ar, AtClient atClient,
    {Future<ChainResult> Function(String enrollmentId)? anchoring}) async {
  String? statusFilter = ar[AuthCliArgs.argNameEnrollmentStatus];
  String? arx = ar[AuthCliArgs.argNameAppNameRegex];
  String? drx = ar[AuthCliArgs.argNameDeviceNameRegex];
  anchoring ??= atClient.enrollments.anchoring;

  final records = await _list(statusFilter, atClient, arx: arx, drx: drx);
  stdout.write('Enrollment ID'.padRight(38));
  stdout.write('Status'.padRight(10));
  stdout.write('AppName'.padRight(20));
  stdout.write('DeviceName'.padRight(38));
  stdout.write('KeysExpiry'.padRight(14));
  stdout.write('ExpiresAt'.padRight(26));
  stdout.write('Anchored'.padRight(26));
  stdout.writeln('Namespaces');
  for (final e in records) {
    stdout.writeln('${clipForMessage(e.enrollmentId ?? '').padRight(38)}'
        '${clipForMessage(e.status ?? '').padRight(10)}'
        '${clipForMessage(e.appName ?? '').padRight(20)}'
        '${clipForMessage(e.deviceName ?? '').padRight(38)}'
        '${_describeKeysExpiry(e.apkamKeysExpiryDuration).padRight(14)}'
        '${(e.expiresAt?.toIso8601String() ?? '-').padRight(26)}'
        '${clipForMessage(await _describeAnchoring(e, anchoring)).padRight(26)}'
        '${_describeNamespaces(e.namespace)}');
  }
}

/// [namespaces] as a row shows them, `{namespace: access, ...}`, each
/// namespace and access escaped and clipped by [clipForMessage].
String _describeNamespaces(Map<String, dynamic>? namespaces) {
  if (namespaces == null) return 'null';
  final shown = namespaces.entries
      .map((n) => '${clipForMessage(n.key)}: ${clipForMessage('${n.value}')}');
  return '{${shown.join(', ')}}';
}

/// Whether [e]'s keys are anchored, as a row shows it: `anchored`,
/// `unsigned`, or the verdict for a key that fails followed by its kid; `-`
/// for an enrollment that is not approved, and `?` when it could not be read.
Future<String> _describeAnchoring(Enrollment e,
    Future<ChainResult> Function(String enrollmentId) anchoring) async {
  final id = e.enrollmentId;
  if (id == null || e.enrollmentStatus != EnrollmentStatus.approved) {
    return '-';
  }
  try {
    return (await anchoring(id)).summary;
  } on Exception {
    return '?';
  }
}

/// [expiry] in the form `--expiry` takes, such as `1d,2h`; `none` when no
/// expiry was asked for, and `?` when the atServer did not say.
String _describeKeysExpiry(Duration? expiry) {
  if (expiry == null) return '?';
  if (expiry <= Duration.zero) return 'none';
  final parts = <String>[];
  var rest = expiry;
  for (final (String unit, Duration size) in [
    ('d', Duration(days: 1)),
    ('h', Duration(hours: 1)),
    ('m', Duration(minutes: 1)),
    ('s', Duration(seconds: 1)),
    ('ms', Duration(milliseconds: 1)),
    ('us', Duration(microseconds: 1)),
  ]) {
    final int count = rest.inMicroseconds ~/ size.inMicroseconds;
    if (count > 0) {
      parts.add('$count$unit');
      rest -= size * count;
    }
  }
  return parts.join(',');
}

Future<void> fetch(ArgResults argResults, AtClient atClient) async {
  String eId = argResults[AuthCliArgs.argNameEnrollmentId];
  final record = await atClient.enrollments.fetch(eId);
  if (record == null) {
    stderr.writeln('Enrollment ID $eId not found');
  } else {
    stdout.writeln('Fetched enrollment OK: ${jsonEncode(record.toJson())}');
  }
}

/// The enrollments a decision applies to: the one [eId] names, else those
/// in [status] whose app and device names match the patterns. One of the
/// three must be given.
Future<List<Enrollment>> _fetchOrListAndFilter(
  AtClient atClient,
  String status, {
  String? eId,
  String? arx,
  String? drx,
}) async {
  if (eId == null && arx == null && drx == null) {
    throw UsageMistake('At least one of'
        ' --${AuthCliArgs.argNameEnrollmentId},'
        ' --${AuthCliArgs.argNameAppNameRegex}'
        ' or --${AuthCliArgs.argNameDeviceNameRegex}'
        ' must be provided');
  }
  if (eId != null) {
    final record = await atClient.enrollments.fetch(eId);
    if (record == null) {
      stderr.writeln('Enrollment ID $eId not found');
      return const [];
    }
    return [record];
  }
  return _list(status, atClient, arx: arx, drx: drx);
}

/// `at_activate approve`: approves each pending request the arguments name
/// and returns how many the atServer approved. A request asking for more than
/// `--namespaces` allows is reported and left pending, and throws when `-i`
/// named it. A request whose key package does not verify is reported and
/// counted, the rest are still approved, and the first such problem is thrown
/// once all have been.
Future<int> approve(ArgResults ar, AtClient atClient) async {
  final (:approved, :passedOver, :problem) =
      await _approveMatching(ar, atClient);
  if (problem != null) throw problem;
  final String? eId = ar[AuthCliArgs.argNameEnrollmentId];
  if (eId != null && passedOver) {
    throw _NotApproved('${clipForMessage(eId)} was not approved');
  }
  return approved;
}

/// The request `approve -i` named was passed over.
class _NotApproved extends AtException {
  _NotApproved(super.message);

  @override
  String toString() => message;
}

/// Approves the pending requests [ar] names and its `--namespaces` allows, up
/// to [limit] of them, and returns how many the atServer approved, whether any
/// was passed over, and the first problem a client reported after one of those
/// approvals, which is counted.
Future<
        ({
          int approved,
          bool passedOver,
          EnrollmentConveyanceException? problem
        })>
    _approveMatching(ArgResults ar, AtClient atClient, {int? limit}) async {
  final allowed = _namespacesAllowedIn(ar);
  int approved = 0;
  bool passedOver = false;
  EnrollmentConveyanceException? problem;
  final toApprove = await _fetchOrListAndFilter(
    atClient,
    EnrollmentStatus.pending.name, // must be status pending
    eId: ar[AuthCliArgs.argNameEnrollmentId],
    arx: ar[AuthCliArgs.argNameAppNameRegex],
    drx: ar[AuthCliArgs.argNameDeviceNameRegex],
  );

  if (toApprove.isEmpty) {
    stderr.writeln('No matching enrollment(s) found');
    return (approved: approved, passedOver: passedOver, problem: problem);
  }
  final warnsOfLegacyExchange = toApprove.any(_atLegacyKeyExchange) &&
      await _publishesNamespaceKey(atClient);
  // Iterate through the requests, approve each one
  for (final er in toApprove) {
    if (!_isWithin(allowed, er)) {
      passedOver = true;
      continue;
    }
    final eId = er.enrollmentId!;
    final shownId = clipForMessage(eId);
    stdout.writeln('Approving enrollmentId $shownId'
        ' with appName "${clipForMessage('${er.appName}', quote: '"')}"'
        ' and deviceName "${clipForMessage('${er.deviceName}', quote: '"')}"');
    stdout.writeln('Namespaces: ${_listNamespaces(_namespacesAskedBy(er))}');
    if (warnsOfLegacyExchange && _atLegacyKeyExchange(er)) {
      stderr.writeln('Warning: $shownId asks at the legacy key exchange, so '
          'approving it conveys none of ${atClient.getCurrentAtSign()}\'s '
          'namespace keys. Run legacy, it reads none of the atSign\'s '
          'post-quantum data; run at pqReady or above, it re-enrolls at its '
          'first start and asks for them. To convey them, revoke it with '
          '`at_activate revoke -a ${atClient.getCurrentAtSign()} -i $shownId` '
          'and request again with --posture pqReady. Approving as asked.');
    }
    // NOTE: approving is also when this atSign's secrets are sealed to the new
    // device's key package, which is why it goes through the client.
    try {
      final record = await atClient.enrollments.approve(eId);
      final expiresAt = record.expiresAt;
      stdout.writeln(record.enrollmentStatus == EnrollmentStatus.revoked
          ? 'Approved $shownId, but it has since been revoked'
          : expiresAt == null
              ? 'Approved $shownId'
              : 'Approved $shownId, which expires at '
                  '${expiresAt.toIso8601String()}');
    } on EnrollmentConveyanceException catch (e) {
      // NOTE: thrown after the atServer approved the request, so it counts.
      stderr.writeln('Approved $shownId, with a problem: '
          '${clipForMessage(e.message, maxLength: 400)}');
      problem ??= e;
    }

    approved++;

    if (limit != null && approved >= limit) break;
  }
  return (approved: approved, passedOver: passedOver, problem: problem);
}

/// Whether [request] was made at the legacy key exchange: it carries a
/// wrapped symmetric key and no key package.
bool _atLegacyKeyExchange(Enrollment request) =>
    request.metadata?['keyPackage'] == null &&
    (request.encryptedAPKAMSymmetricKey?.isNotEmpty ?? false);

/// Whether [atClient]'s atSign publishes a namespace key of its own, as its
/// atServer answers; false when that cannot be read.
Future<bool> _publishesNamespaceKey(AtClient atClient) async {
  final atSign = atClient.getCurrentAtSign()?.toAtsign();
  if (atSign == null) return false;
  try {
    final keys = await atClient.getKeys(
        regex: r'__nskey\.', showHiddenKeys: true, useRemoteAtServer: true);
    return keys.any((key) =>
        key.startsWith('public:__nskey.') &&
        AtKey.fromString(key).sharedBy?.toAtsign() == atSign);
  } on Exception {
    return false;
  }
}

Future<int> autoApprove(ArgResults ar, AtClient atClient) async {
  final allowed = _namespacesAllowedIn(ar);
  int approved = 0;
  int limit = int.parse(ar[AuthCliArgs.argNameLimit]);
  String? arx = ar[AuthCliArgs.argNameAppNameRegex];
  String? drx = ar[AuthCliArgs.argNameDeviceNameRegex];
  bool approveExisting = ar[AuthCliArgs.argNameAutoApproveExisting];

  if (arx == null && drx == null) {
    throw IllegalArgumentException(
        'You must supply ${AuthCliArgs.argNameAppNameRegex}'
        ' and/or ${AuthCliArgs.argNameDeviceNameRegex}');
  }

  if (approveExisting) {
    // Start by approving any which match and are already there
    stdout.writeln('Approving any requests already there which are a match');
    approved = (await _approveMatching(ar, atClient, limit: limit)).approved;
    stdout.writeln();
  }

  // If we've already approved our limit then we're done
  if (approved >= limit) {
    return approved;
  }

  Completer completer = Completer();

  final appRegex = arx == null ? null : RegExp(arx, caseSensitive: false);
  final deviceRegex = drx == null ? null : RegExp(drx, caseSensitive: false);

  // listen for enrollment requests
  stdout.writeln('Listening for new enrollment requests');

  final stream = atClient.notificationService.subscribe(
      regex: r'.*\.new\.enrollments\.__manage', shouldDecrypt: false);
  final atSign = atClient.getCurrentAtSign()!;

  Future<void> approveIfMatching(AtNotification n) async {
    if (n.from.toAtsign() != atSign.toAtsign()) {
      stderr.writeln('Ignoring notification ${clipForMessage(n.key)} from '
          '"${clipForMessage(n.from, quote: '"')}": only $atSign announces '
          'its own enrollment requests');
      return;
    }
    String eId = n.key.substring(0, n.key.indexOf('.'));
    final shownId = clipForMessage(eId);

    final er = jsonDecode(n.value ?? '');
    if (er is! Map || er['appName'] is! String || er['deviceName'] is! String) {
      stderr.writeln('Ignoring notification ${clipForMessage(n.key)}, which '
          'is not an enrollment request naming an appName and a deviceName');
      return;
    }
    stdout.writeln('Got enrollment request ID $shownId'
        ' with appName "${clipForMessage(er['appName'], quote: '"')}"'
        ' and deviceName "${clipForMessage(er['deviceName'], quote: '"')}"');

    // check the request matches our params
    String appName = er['appName'];
    String deviceName = er['deviceName'];
    if ((appRegex?.hasMatch(appName) ?? true) &&
        (deviceRegex?.hasMatch(deviceName) ?? true)) {
      final request = await atClient.enrollments.fetch(eId);
      if (request == null) {
        stderr.writeln('Enrollment ID $shownId not found');
        return;
      }
      if (!_isWithin(allowed, request)) return;
      // request matched, let's approve it
      stdout.writeln('Approving enrollment request'
          ' which matched the regex filters'
          ' (app: "$arx" and device: "$drx" respectively)');
      stdout.writeln(
          'Namespaces: ${_listNamespaces(_namespacesAskedBy(request))}');

      // NOTE: approving is also when this atSign's secrets are sealed to the
      // new device's key package, which is why it goes through the client.
      try {
        final record = await atClient.enrollments.approve(eId);
        final expiresAt = record.expiresAt;
        stdout.writeln(record.enrollmentStatus == EnrollmentStatus.revoked
            ? 'Approval successful, but $shownId has since been revoked'
            : expiresAt == null
                ? 'Approval successful.'
                : 'Approval successful; $shownId expires at '
                    '${expiresAt.toIso8601String()}');
      } on EnrollmentConveyanceException catch (e) {
        // NOTE: thrown after the atServer approved the request, so it counts
        // towards the limit.
        stderr.writeln('Approved $shownId, with a problem: '
            '${clipForMessage(e.message, maxLength: 400)}');
      }

      // increment approved count
      approved++;

      // check approved vs limit
      if (approved >= limit && !completer.isCompleted) {
        // if reached limit, complete the future
        stdout
            .writeln('Approved $approved requests - limit was $limit - done.');
        completer.complete();
      }
    } else {
      stdout.writeln('Ignoring enrollment request'
          ' which does not match the regex filters'
          ' (app: "$arx" and device: "$drx" respectively)');
    }
    stdout.writeln();
  }

  Future<void> handle(AtNotification n) async {
    try {
      await approveIfMatching(n);
    } catch (e) {
      stderr.writeln('Could not act on enrollment request notification '
          '${clipForMessage(n.key)}: ${clipForMessage('$e')}');
    }
  }

  late final StreamSubscription<AtNotification> subscription;
  subscription = stream.listen((AtNotification n) {
    if (completer.isCompleted) {
      return; // Don't handle any more if we're already done
    }
    // NOTE: one request at a time. The limit is checked before each approval,
    // so the next notification waits until this one has been handled.
    subscription.pause(handle(n));
  }, onError: (Object e) {
    stderr.writeln('The enrollment request notifications reported an '
        'error: ${clipForMessage('$e')}');
  });

  // await future then cancel the subscription
  await completer.future;
  await subscription.cancel();

  return approved;
}

Future<void> deny(ArgResults ar, AtClient atClient) async {
  final toDeny = await _fetchOrListAndFilter(
    atClient,
    EnrollmentStatus.pending.name, // must be status pending
    eId: ar[AuthCliArgs.argNameEnrollmentId],
    arx: ar[AuthCliArgs.argNameAppNameRegex],
    drx: ar[AuthCliArgs.argNameDeviceNameRegex],
  );

  if (toDeny.isEmpty) {
    stderr.writeln('No matching enrollment(s) found');
    return;
  }

  for (final er in toDeny) {
    final eId = er.enrollmentId!;
    stdout.writeln('Denying enrollmentId $eId');
    await atClient.enrollments.deny(eId);
    stdout.writeln('Denied $eId');
  }
}

Future<void> revoke(ArgResults ar, AtClient atClient) async {
  final toRevoke = await _fetchOrListAndFilter(
    atClient,
    EnrollmentStatus.approved.name, // must be status approved
    eId: ar[AuthCliArgs.argNameEnrollmentId],
    arx: ar[AuthCliArgs.argNameAppNameRegex],
    drx: ar[AuthCliArgs.argNameDeviceNameRegex],
  );

  if (toRevoke.isEmpty) {
    stderr.writeln('No matching enrollment(s) found');
    return;
  }

  for (final er in toRevoke) {
    final eId = er.enrollmentId!;
    stdout.writeln('Revoking enrollmentId $eId');
    await atClient.enrollments.revoke(eId);
    stdout.writeln('Revoked $eId');
  }
}

Future<void> unrevoke(ArgResults ar, AtClient atClient) async {
  final toUnRevoke = await _fetchOrListAndFilter(
    atClient,
    EnrollmentStatus.revoked.name, // must be status revoked
    eId: ar[AuthCliArgs.argNameEnrollmentId],
    arx: ar[AuthCliArgs.argNameAppNameRegex],
    drx: ar[AuthCliArgs.argNameDeviceNameRegex],
  );

  if (toUnRevoke.isEmpty) {
    stderr.writeln('No matching enrollment(s) found');
    return;
  }

  for (final er in toUnRevoke) {
    final eId = er.enrollmentId!;
    stdout.writeln('Un-Revoking enrollmentId $eId');
    await atClient.enrollments.unrevoke(eId);
    stdout.writeln('Un-Revoked $eId');
  }
}

Future<void> deleteEnrollment(ArgResults ar, AtClient atClient) async {
  String eId = ar[AuthCliArgs.argNameEnrollmentId];
  stdout.writeln('Sending delete request');
  await atClient.enrollments.delete(eId);
  stdout.writeln('Deleted $eId');
}

Future<void> passPhraseDecryptAtKeys(ArgResults ar) async {
  final atSign = (ar[AuthCliArgs.argNameAtSign] as String).toAtsign();
  final passPhrase = await AuthCliArgs.passPhraseIn(ar);

  if (passPhrase == null || passPhrase.isEmpty) {
    throw ArgumentError('The "decrypt" command needs the pass phrase: give it '
        'with -P or --$passPhraseFileOption');
  }

  final String atKeysFilePath = ar[AuthCliArgs.argNameAtKeys] ??
      getDefaultAtKeysFilePath(getHomeDirectory(throwIfNull: true)!, atSign);
  if (atKeysFilePath.isEmpty) {
    throw ArgumentError(
        'The --${AuthCliArgs.argNameAtKeys} option must not be empty');
  }
  if (!File(atKeysFilePath).existsSync()) {
    throw ArgumentError('Keys file does not exist at $atKeysFilePath');
  }

  String targetKeyFilePath = ar[AuthCliArgs.argNameTargetAtKeys];
  if (!targetKeyFilePath.endsWith('.atKeys')) {
    targetKeyFilePath = '$targetKeyFilePath.atKeys';
  }

  stderr.writeln('Decrypting atKeys file with passphrase...');
  final reader =
      FileAtKeysIo(filePath: (_) => atKeysFilePath, passPhrase: passPhrase);
  final decryptedAtKeys = await reader.read(atSign);

  final writer = FileAtKeysIo(filePath: (_) => targetKeyFilePath);
  await writer.write(atSign, decryptedAtKeys);
  stdout.writeln(
      '${chalk.green('[Success]')} Decrypted atKeys file stored at $targetKeyFilePath');
}

/// What `onboard` and `enroll` are told, under the posture an enroller
/// command runs at, as [ProgramDefaults.postureFor] reads it with
/// [defaults]; the posture is final on a preference, so it is fixed at
/// construction. With [announcePosture] false, at_client's default is taken
/// without saying so, for a command no posture changes. [storagePath] is the
/// client's store, where not at_activate's own. [connections] is required so
/// that every caller says whose connections the settings carry: a host's
/// test's, or with null the real ones.
@visibleForTesting
Future<EnrollerSettings> enrollerSettingsFrom(ArgResults ar,
    {required String program,
    required String? programVersion,
    ProgramDefaults defaults = ProgramDefaults.none,
    bool announcePosture = true,
    String? storagePath,
    required AtActivateConnections? connections}) async {
  final atSign = AtUtils.fixAtSign(ar[AuthCliArgs.argNameAtSign]);

  // rootServer is now an alias of root-server, ArgParser handles both automatically
  String rootServer = ar[AuthCliArgs.argNameRootServer];

  // Parse rootServer using AtRootDomain
  AtRootDomain rootDomain;
  try {
    rootDomain = AtRootDomain.parse(rootServer);
  } catch (e) {
    stderr.writeln('Error: Invalid root server domain "$rootServer": $e');
    throw ArgumentError('Invalid root server domain: $e');
  }

  final enroller = defaults.postureFor(ar);
  if (announcePosture && enroller.notice != null) {
    stderr.writeln('${chalk.blue('[Information]')} ${enroller.notice}');
  }
  return EnrollerSettings(
      namedAs(program, programVersion,
          AuthCliArgs.preferenceUnder(enroller.posture))
        ..rootDomain = rootDomain.rootDomain
        ..rootPort = rootDomain.rootPort
        ..cramSecret = await readSecret(ar, cramSecret, needed: () => false),
      atKeysFilePath: ar[AuthCliArgs.argNameAtKeys] ??
          getDefaultAtKeysFilePath(
              getHomeDirectory(throwIfNull: true)!, atSign),
      passPhrase: await AuthCliArgs.passPhraseIn(ar),
      passPhraseHint: passPhraseHintIn(ar, passPhraseSecret),
      registrarUrl: ar[AuthCliArgs.argNameRegistrarFqdn],
      registrarApiKey: Platform.environment[registrarApiKeyVariable],
      allowBadRegistrarCerts:
          ar.options.contains(AuthCliArgs.argNameAllowBadRegistrarCerts) &&
              ar[AuthCliArgs.argNameAllowBadRegistrarCerts],
      storagePath: storagePath,
      connections: connections);
}

/// What `onboard` and `enroll` are told: the preference the client runs
/// under, the keyfile and its passphrase, the registrar to ask and the API
/// key to ask it with, and where the client's store is when not where
/// at_activate keeps it.
@visibleForTesting
class EnrollerSettings {
  final AtClientPreference preference;
  final String atKeysFilePath;
  final String? passPhrase;

  /// How a command named to the user takes [passPhrase] again: as given,
  /// or with -P when that was not said.
  PassPhraseHint get passPhraseHint =>
      _passPhraseHint ??
      ((passPhrase?.isNotEmpty ?? false)
          ? PassPhraseHint.option
          : PassPhraseHint.none);
  final PassPhraseHint? _passPhraseHint;
  final String registrarUrl;
  final String? registrarApiKey;

  /// Whether the registrar's certificate is accepted when it is expired,
  /// invalid or for another host; only `onboard` offers it.
  final bool allowBadRegistrarCerts;
  final String? storagePath;

  /// Where a test's run connects and keeps its stores, or null for the
  /// atDirectory [preference] names and at_activate's own stores.
  final AtActivateConnections? connections;

  EnrollerSettings(this.preference,
      {required this.atKeysFilePath,
      this.passPhrase,
      PassPhraseHint? passPhraseHint,
      this.registrarUrl = RegistrarApiConstants.apiHostProd,
      this.registrarApiKey,
      this.allowBadRegistrarCerts = false,
      this.storagePath,
      this.connections})
      : _passPhraseHint = passPhraseHint;

  /// The keyfile store at [atKeysFilePath].
  FileAtKeysIo keysFor(String atSign) =>
      CliKeys.fileFor(atSign, path: atKeysFilePath, passPhrase: passPhrase);

  /// The store at [storagePath], or the one at_activate keeps for [atSign].
  AtClientStorage storageFor(String atSign) =>
      connections?.storage?.call(atSign) ??
      CliKeys.storageFor(atSign, program: commandNamespace, path: storagePath);

  AtLookUpFactory get lookUps => connections?.lookUps ?? secureSocketLookUps();

  SecondaryAddressFinder get secondaryAddressFinder =>
      connections?.atDirectory ?? _atDirectoryOf(preference);
}

/// The namespace at_activate's clients run under, the program its stores are
/// kept for, and the app they name to their atServer.
const String commandNamespace = 'at_activate';

/// The program at_register runs at_activate's onboarding under.
const String registerProgram = 'at_register';

/// The programs at_client_cli ships, which name its version when given none.
const Set<String> _ownPrograms = {commandNamespace, registerProgram};

/// Changes [preference] to name [program] at [version] as the app on every
/// `from:` its clients send to authenticate, and returns it.
///
/// With no [version], at_activate and at_register name at_client_cli's
/// version, and any other program names none, so `unknown` is sent.
@visibleForTesting
AtClientPreference namedAs(
        String program, String? version, AtClientPreference preference) =>
    preference
      ..atClientParticulars.appName = program
      ..atClientParticulars.appVersion =
          version ?? (_ownPrograms.contains(program) ? packageVersion : null);

/// The atDirectory [preference] names, asked over TLS.
SecondaryAddressFinder _atDirectoryOf(AtClientPreference preference) =>
    CacheableSecondaryAddressFinder(preference.rootDomain, preference.rootPort);

/// A client for a command that reads or administers an atSign, as
/// at_activate's `otp`, `list` and `approve` do: opened from the keyfile at
/// [atKeysFilePath] (by default `~/.atsign/keys/<atSign>_key.atKeys`, opened
/// with [passPhrase] when it is encrypted), syncing nothing, and made the
/// manager's current client.
///
/// [rootDomain] is the atDirectory as `host:port`, `root.atsign.org` when
/// null; one of the form `proxy:host:port` sends every connection through
/// that proxy, and at_lookup names the atSign first on each connection to it.
/// Keys it cannot use throw [AtKeysUnusableException] before it connects. The
/// connection is given [maxConnectAttempts] tries, three seconds apart, to
/// come online; a client the atServer refuses, or that is still offline after
/// that, is stopped and an [UnAuthenticatedException] says so.
///
/// [waitForPqStartup] holds the call until the client's post-quantum startup
/// has finished, for at most 30 seconds; a command that reads what that
/// startup leaves behind needs it, one that sends a single verb and exits
/// does not. [posture] is how far into the post-quantum rollout the client
/// runs; null means at_client's default.
///
/// Each call opens a store of its own in memory, which the client closes when
/// it stops; nothing is written to disk.
///
/// [appName] and [appVersion] name the calling program on its `from:`;
/// without them it is named after its program file, at version `unknown`.
Future<AtClient> createAtClient(
        {required String atSign,
        String? atKeysFilePath,
        String? rootDomain,
        String? passPhrase,
        PqPosture? posture,
        bool waitForPqStartup = true,
        int maxConnectAttempts = 5,
        String? appName,
        String? appVersion}) =>
    _commandClient(
        program: null,
        programVersion: null,
        namespace: commandNamespace,
        appName: appName,
        appVersion: appVersion,
        atSign: atSign,
        atKeysFilePath: atKeysFilePath,
        rootDomain: rootDomain,
        passPhrase: passPhrase,
        posture: posture,
        waitForPqStartup: waitForPqStartup,
        maxConnectAttempts: maxConnectAttempts);

/// What a command's connection to its atServer is made of.
typedef _Connection = ({
  String atSign,
  AtClientPreference preference,
  AtRootDomain rootDomain,
  FileAtKeysIo keys,
  AtLookUpFactory lookUps,
  SecondaryAddressFinder atDirectory,
});

/// The values a command's client and its grants ask each connect with, both
/// taken from this one derivation: [atSign] as [AtUtils.fixAtSign] spells
/// it, the atDirectory [rootDomain] names, a preference in [namespace] that
/// names [program] as [namedAs] does, or [appName] at [appVersion] when there
/// is none, the keyfile at [atKeysFilePath] opened with [passPhrase], and the
/// connection factory and atDirectory of [connections] when a program gave
/// them.
_Connection _connectionTo(
    {required String? program,
    required String? programVersion,
    String? namespace,
    String? appName,
    String? appVersion,
    required String atSign,
    String? atKeysFilePath,
    String? rootDomain,
    String? passPhrase,
    PqPosture? posture,
    AtActivateConnections? connections}) {
  atSign = AtUtils.fixAtSign(atSign);
  final parsedRootDomain =
      AtRootDomain.parse(rootDomain ?? AuthCliArgs.defaultAtDirectoryFqdn);
  final preference = AuthCliArgs.preferenceUnder(posture)
    ..namespace = namespace
    ..rootDomain = parsedRootDomain.rootDomain
    ..rootPort = parsedRootDomain.rootPort;
  if (program != null) {
    namedAs(program, programVersion, preference);
  } else {
    preference.atClientParticulars
      ..appName = appName
      ..appVersion = appVersion;
  }
  return (
    atSign: atSign,
    preference: preference,
    rootDomain: parsedRootDomain,
    keys: CliKeys.fileFor(atSign, path: atKeysFilePath, passPhrase: passPhrase),
    lookUps: connections?.lookUps ?? secureSocketLookUps(),
    atDirectory: connections?.atDirectory ?? _atDirectoryOf(preference),
  );
}

/// [createAtClient]'s client, whose `from:` names [program] as [namedAs]
/// names it when [program] is set, and [appName] at [appVersion] when it is
/// not, in [namespace]. [atLookUp] is a connection to use instead of one
/// built, for a test.
Future<AtClient> _commandClient(
    {required String? program,
    required String? programVersion,
    required String? namespace,
    String? appName,
    String? appVersion,
    required String atSign,
    String? atKeysFilePath,
    String? rootDomain,
    String? passPhrase,
    PqPosture? posture,
    bool waitForPqStartup = true,
    int maxConnectAttempts = 5,
    AtActivateConnections? connections,
    AtLookUp? atLookUp}) async {
  const retryInterval = Duration(seconds: 3);
  final connection = _connectionTo(
      program: program,
      programVersion: programVersion,
      namespace: namespace,
      appName: appName,
      appVersion: appVersion,
      atSign: atSign,
      atKeysFilePath: atKeysFilePath,
      rootDomain: rootDomain,
      passPhrase: passPhrase,
      posture: posture,
      connections: connections);
  atSign = connection.atSign;

  stderr.write(chalk.brightBlue('\r\x1b[KConnecting ... '));
  final AtClient client;
  try {
    client = await Atsign(atSign).open(
        keys: connection.keys,
        preference: connection.preference,
        storage: connections?.storage?.call(atSign) ??
            InMemoryAtClientStorage(atSign: atSign, closedByClient: true),
        atLookUp: atLookUp,
        lookUps: connection.lookUps,
        secondaryAddressFinder: connection.atDirectory,
        serviceFactory: ServiceFactoryWithNoOpSyncService());
  } on AtOpenRefusedException catch (e) {
    stderr.writeln(chalk.brightRed(e.message));
    throw UnAuthenticatedException(e.message);
  }
  final state = await client.connection.awaitOnline(
      budget: retryInterval * maxConnectAttempts, retryInterval: retryInterval);
  if (!state.isOnline) {
    await client.stop();
    stderr.writeln();
    final msg = 'Failed to connect within $maxConnectAttempts attempts: '
        '${state.outcome.name}'
        '${state.cause == null ? '' : ' (${state.cause!.name})'}';
    stderr.writeln(chalk.brightRed(msg));
    throw UnAuthenticatedException(msg);
  }
  stderr.writeln(chalk.brightGreen('Connected'));
  AtClientManager.getInstance().use(client);
  if (waitForPqStartup) await awaitStartupTail(client);
  return client;
}

String _lastProgressGroup = '';
int _progressPad = 10;

/// One step of an activation or an enrollment as [printProgress] shows it:
/// the group padded to [pad] and coloured by the event's type, then the
/// message, on one line.
@visibleForTesting
String progressLine(ProgressEvent pe, int pad) =>
    '${pe.type.chalkFn(pe.group.padLeft(pad))} : ${pe.msg}'
        .replaceAll('\n', '\\n')
        .replaceAll('\t', ' ');

/// Narrates one step of an activation or an enrollment on stderr, the group
/// padded so the steps line up.
void printProgress(ProgressEvent pe) {
  if (pe.group.isNotEmpty && pe.group != _lastProgressGroup) {
    stderr.writeln();
  }
  if (pe.group.length > _progressPad) {
    _progressPad = pe.group.length;
  }
  _lastProgressGroup = pe.group;
  String output = progressLine(pe, _progressPad);
  int viewableLength = '${pe.group.padLeft(_progressPad)} : ${pe.msg}'
      .replaceAll('\n', '\\n')
      .replaceAll('\t', ' ')
      .length;
  int diff = output.length - viewableLength;
  if (stdout.hasTerminal && viewableLength > (stdout.terminalColumns - 3)) {
    output = '${output.substring(0, stdout.terminalColumns - 3 + diff)}...';
  }
  stderr.writeln('\r\x1b[K$output');
}
