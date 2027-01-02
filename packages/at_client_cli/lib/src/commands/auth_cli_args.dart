import 'dart:io';

import 'package:args/args.dart';
import 'package:at_client/at_client.dart'
    show
        AtClientPreference,
        EnrollmentKeyExchangeMode,
        PqPosture,
        SecretSharingAlgos;
import 'package:at_client_cli/src/util/secret_input.dart';
import 'package:at_client_cli/src/util/usage_mistake.dart';
import 'package:at_client_cli/src/util/utils.dart'
    show getDefaultAtKeysFilePath, getHomeDirectory;
import 'package:at_commons/at_commons.dart';
import 'package:at_utils/at_utils.dart' show AtUtils;
import 'package:duration/duration.dart';
import 'package:meta/meta.dart';

/// A command the at_activate tool runs, with the usage its help prints.
enum AuthCliCommand {
  help(usage: 'Show help'),
  status(
      usage: 'Check the status of an atSign - will return one of '
          '\n  4 if the atDirectory cannot be reached'
          '\n  3 if atDirectory is reachable but the atSign does not exist'
          '\n  2 if the atSign exists but the atServer cannot be reached'
          '\n  1 if the atServer is reachable but there is no public:publickey@<atsign>'
          '\n  0 if the atServer is reachable and public:publickey@<atsign> exists'),
  onboard(
      usage: '"onboard" is used when first authenticating to an atServer.'
          ' It generates "atKeys" (stored to filesystem or keychain) which'
          ' may be used for authentication thereafter.'
          '\n\n'
          'When another program'
          ' needs to be able to authenticate, it may use the atKeys file if it is'
          ' available - however when the program is on a different device, or on '
          ' the same device but in a different, sandboxed app, the recommended'
          ' approach is to use the "enroll" command.'),
  otp(
      usage: 'Generate a one-time passcode which may be used by a single'
          ' enrollment request.'
          '\n\n'
          'Note that the passcode is used only to allow the'
          ' atServer to identify that an enrollment request is not'
          ' spurious / malicious / spam - i.e. enrollment requests which have a valid'
          ' passcode will be accepted.'),
  spp(
      usage: 'Set a semi-permanent passcode which may be used by multiple'
          ' enrollment requests. This is particularly useful when programs will '
          ' need to be run on many different devices.'
          '\n\n'
          'Note that the passcode is used only to allow the'
          ' atServer to identify that an enrollment request is not'
          ' spurious / malicious / spam - i.e. enrollment requests which have a valid'
          ' passcode will be accepted.'),
  interactive(usage: 'Run in interactive mode'),
  list(usage: 'List enrollment requests'),
  fetch(usage: 'Fetch a specific enrollment request'),
  approve(usage: 'Approve a pending enrollment request'),
  auto(
      usage: 'Listen for new enrollment requests which match the parameters'
          ' supplied, and auto-approve them. Will exit after N (defaults to 1)'
          ' enrollment requests have been approved.'),
  deny(usage: 'Deny a pending enrollment request'),
  revoke(usage: 'Revoke approval of a previously-approved enrollment'),
  unrevoke(usage: 'Restores access to the previously revoked enrollment'),
  delete(
      usage: 'Deletes an enrollment. Requires an enrollmentId to be provided'
          '\nNOTE: Can ONLY delete denied and revoked enrollments'),
  enroll(
      usage: 'Enroll is used when a program needs to authenticate and'
          ' "atKeys" are not available, and "onboard" has already been run'
          ' by another program.'
          '\n\n'
          'Enrollment requests require a valid passcode in order'
          ' for them to be accepted by the atServer; accepted requests will then'
          ' be delivered to some other program(s) which have'
          ' permission to approve or deny the requests. Typically that will be'
          ' the program which first onboarded; however it can also be an enrolled'
          ' program which has "rw" access to the "__manage" namespace.'),
  cancel(
      usage: 'Give up the pending enrollment request the keyfile -k holds,'
          ' removing its keys from that keyfile. It sends nothing: the'
          ' request stays on the atServer, for the Atsign\'s manager to'
          ' deny.'),
  decrypt(
      usage: 'Decrypts a passphrase-protected atKeys file and writes it to the '
          'targetKeys file'),
  version(
    usage: 'Print version. The version printed is the at_onboarding_cli '
        'package version. It prints a format similar to "Version: x.xx.x"',
  );

  const AuthCliCommand({this.usage = ''});

  final String usage;
}

/// The arguments the at_activate tool accepts: the options every command
/// shares, and a parser for each [AuthCliCommand].
class AuthCliArgs {
  static const defaultAtDirectoryFqdn = 'root.atsign.org';
  static const defaultAtRegistrarFqdn = 'my.atsign.com';
  late final ArgParser _aap;
  late final ArgParser _sap;

  final String atDirectoryFqdn;
  final String atRegistrarFqdn;
  final ProgramDefaults _defaults;

  static const argNameHelp = 'help';
  static const argNameVerbose = 'verbose';
  static const argNameDebug = 'debug';
  static const argNameAtSign = 'atsign';
  static const argNameCramSecret = 'cramkey';
  static const argNameAtKeys = 'keys';
  static const argNameTargetAtKeys = 'target-keys';
  static const argNameRootServer = 'root-server';
  static const argNameAtDirectoryFqdn =
      'rootServer'; // alias to argNameRootServer
  static const argNameRegistrarFqdn = 'registrarUrl';
  static const argNameSpp = 'spp';
  static const argNameAppName = 'app';
  static const argNameDeviceName = 'device';
  static const argNamePasscode = 'passcode';
  static const argAbbrPasscode = 's';
  static const argNameNamespaceAccessList = 'namespaces';
  static const argNameEnrollmentId = 'enrollmentId';
  static const argNameEnrollmentStatus = 'enrollmentStatus';
  static const argNameAppNameRegex = 'arx';
  static const argAbbrAppNameRegex = 'A';
  static const argNameDeviceNameRegex = 'drx';
  static const argAbbrDeviceNameRegex = 'D';
  static const argNameLimit = 'limit';
  static const argAbbrLimit = 'L';
  static const argNameMaxConnectAttempts = 'mca';
  static const argNameExpiry = 'expiry';
  static const argAbbrExpiry = 'e';
  static const argNameAutoApproveExisting = 'approve-existing';
  static const argNamePassPhrase = 'passPhrase';
  static const argNamePosture = 'posture';
  static const argNameKeyExchange = 'key-exchange';
  static const argNameApprovalTimeout = 'approval-timeout';
  static const argNameKems = 'kems';

  /// The spellings a `--kems` argument may name a KEM by, each mapped to
  /// at_client's name for it: every KEM at_client mints by its own name, and
  /// `xwing` for `x-wing`.
  static final Map<String, String> _kemNames = Map.unmodifiable({
    for (final kem in SecretSharingAlgos.keyAlgos) kem: kem,
    'xwing': SecretSharingAlgos.xWing,
  });

  /// The KEMs `--kems` accepts as its help and refusals list them, in
  /// at_client's order of preference.
  static String get _acceptedKems => SecretSharingAlgos.keyAlgos
      .map((kem) => kem == SecretSharingAlgos.xWing ? '$kem (or xwing)' : kem)
      .join(', ');

  /// The postures a `--posture` argument may name.
  static const Map<String, PqPosture> postureNames = {
    'legacy': PqPosture.legacy,
    'pqReady': PqPosture.pqReady,
    'pqActive': PqPosture.pqActive,
  };

  /// The posture [results] names, or null when it named none.
  static PqPosture? postureIn(ArgResults results) {
    final named = results[argNamePosture];
    return named == null ? null : postureNames[named];
  }

  /// The name `--posture` spells [posture] by, or `custom` for one no stage
  /// defines.
  static String nameOf(PqPosture posture) => postureNames.entries
      .where((entry) => identical(entry.value, posture))
      .map((entry) => entry.key)
      .firstWhere((_) => true, orElse: () => 'custom');

  /// The posture `--posture` names in [results], else at_client's default.
  ///
  /// at_activate's own commands do not call this. They also apply the
  /// default posture a program gives `AtActivate.main` and the KEMs
  /// `--kems` names, which this ignores. A program running at_activate sets
  /// its default with `AtActivate.main`'s `defaultPosture`; for the value this
  /// returns, call `AuthCliArgs.postureIn(results) ??
  /// AtClientPreference().posture`.
  @Deprecated('at_activate does not call this; use AtActivate.main\'s '
      'defaultPosture, or postureIn(results) ?? AtClientPreference().posture '
      'for the same value')
  static PqPosture postureForApprover(ArgResults results) =>
      postureIn(results) ?? AtClientPreference().posture;

  /// The posture an **enroller** command — `onboard` or `enroll` — runs at:
  /// whatever `--posture` named, else at_client's default, the one
  /// `AtClientPreference()` carries.
  ///
  /// `notice` is non-null exactly when the default was taken, and is for the
  /// command to print.
  static ({PqPosture posture, String? notice}) postureForEnroller(
      ArgResults results) {
    final named = postureIn(results);
    if (named != null) return (posture: named, notice: null);
    final inherited = AtClientPreference().posture;
    return (
      posture: inherited,
      notice: 'No --posture given, so this runs at "${nameOf(inherited)}", '
          'at_client\'s default'
          '${nameOf(inherited) == 'legacy' ? ': classical keys throughout, no post-quantum key material, and a keyfile a previously published build can read' : ''}'
          '. Name --posture legacy, pqReady or pqActive to choose.',
    );
  }

  /// The tries `--mca` gives a command's connection to come online.
  static int maxConnectAttemptsIn(ArgResults results) {
    final named = results[argNameMaxConnectAttempts] as String;
    final attempts = int.tryParse(named);
    if (attempts == null || attempts < 1) {
      throw ArgumentError.value(named, '--$argNameMaxConnectAttempts',
          'must be a whole number of attempts, at least 1');
    }
    return attempts;
  }

  /// The key-exchange modes a `--key-exchange` argument may name.
  static const Map<String, EnrollmentKeyExchangeMode> keyExchangeNames = {
    'legacy': EnrollmentKeyExchangeMode.legacy,
    'pq': EnrollmentKeyExchangeMode.pq,
  };

  /// The key-exchange mode [results] names, or null when it named none, which
  /// leaves the choice to the posture.
  static EnrollmentKeyExchangeMode? keyExchangeIn(ArgResults results) {
    final named = results[argNameKeyExchange];
    return named == null ? null : keyExchangeNames[named];
  }

  /// How long `--approval-timeout` gives the wait for an enrollment's
  /// approval, or null when it was not given, which leaves the wait unbounded.
  ///
  /// Throws [ArgumentError] for a value that does not parse as `--expiry`'s
  /// do, or is not above zero.
  static Duration? approvalTimeoutIn(ArgResults results) {
    final String? named = results[argNameApprovalTimeout];
    if (named == null) return null;
    Duration? limit;
    try {
      limit = parseDuration(named);
    } on FormatException {
      limit = null;
    }
    if (limit == null || limit <= Duration.zero) {
      throw ArgumentError('--$argNameApprovalTimeout must be a duration above '
          'zero such as 5m or 300s');
    }
    return limit;
  }

  /// The keyfile a command run with [results] reads: the one -k names, else
  /// the default one for the atSign -a names, or null when there is no home
  /// directory to find that in.
  static String? keyfileIn(ArgResults results) {
    final String? named = results[argNameAtKeys];
    if (named != null) return named;
    final home = getHomeDirectory();
    return home == null
        ? null
        : getDefaultAtKeysFilePath(
            home, AtUtils.fixAtSign(results[argNameAtSign]));
  }

  /// The pass phrase of the keyfile [keyfileIn] names, from -P, from
  /// --pass-phrase-file (`-` for standard input), or, when that keyfile is
  /// encrypted and standard input is a terminal, typed at a hidden prompt;
  /// null when none was given any of those ways, which opening an encrypted
  /// keyfile then refuses. Read once for [results].
  ///
  /// Throws [ArgumentError] when it was given two ways.
  static Future<String?> passPhraseIn(ArgResults results) =>
      readSecret(results, passPhraseSecret,
          needed: () =>
              standardInputIsTerminal() &&
              keyfileNeedsPassPhrase(keyfileIn(results)));

  /// A preference under [posture], or under whatever the at_client this was
  /// built against defaults to when [posture] is null.
  ///
  /// A posture is final in `AtClientPreference`, so it can only be set at
  /// construction.
  static AtClientPreference preferenceUnder(PqPosture? posture) =>
      posture == null
          ? AtClientPreference()
          : AtClientPreference(posture: posture);
  static const argNameMaxRetries = 'max-retries';

  /// How many times, two seconds apart, `onboard` asks whether a newly
  /// registered atSign has been provisioned before giving up.
  static const int defaultActivationCheckRetries = 50;

  /// How many consecutive failures to reach the atServer `enroll` rides out
  /// while waiting for its approval.
  static const int defaultApprovalRetries = 5;
  static const argNameAllowBadRegistrarCerts = 'allow-bad-registrar-certs';
  static const argNameYes = 'yes';
  static const argNameVersion = 'version';

  ArgParser get parser {
    return _aap;
  }

  ArgParser get sharedArgsParser {
    return _sap;
  }

  AuthCliArgs(
      {this.atDirectoryFqdn = defaultAtDirectoryFqdn,
      this.atRegistrarFqdn = defaultAtRegistrarFqdn})
      : _defaults = ProgramDefaults.none {
    _aap = createMainParser();
    _sap = createSharedArgParser(hide: false);
  }

  AuthCliArgs._of(this._defaults, Iterable<String> commands)
      : atDirectoryFqdn = defaultAtDirectoryFqdn,
        atRegistrarFqdn = defaultAtRegistrarFqdn {
    _aap = createMainParser();
    for (final command in commands) {
      _aap.addCommand(command, createSharedArgParser(hide: true));
    }
    _sap = createSharedArgParser(hide: false);
  }

  /// Creates an ArgParser with commands for each of AuthCliCommand
  @visibleForTesting
  ArgParser createMainParser() {
    final p = ArgParser(
        usageLineLength: stdout.hasTerminal ? stdout.terminalColumns : null);

    p.addFlag(
      argNameHelp,
      abbr: 'h',
      negatable: false,
      hide: true,
    );

    p.addFlag(
      argNameVersion,
      negatable: false,
      hide: true,
    );

    for (final c in AuthCliCommand.values) {
      p.addCommand(c.name, createParserForCommand(c));
    }

    return p;
  }

  @visibleForTesting
  ArgParser createParserForCommand(AuthCliCommand c) {
    switch (c) {
      case AuthCliCommand.status:
        return createStatusCommandParser();

      case AuthCliCommand.help:
        return createHelpCommandParser();

      case AuthCliCommand.onboard:
        return createOnboardCommandParser();

      case AuthCliCommand.enroll:
        return createEnrollCommandParser();

      case AuthCliCommand.cancel:
        return createCancelCommandParser();

      case AuthCliCommand.interactive:
        return createInteractiveCommandParser();

      case AuthCliCommand.spp:
        return createSppCommandParser();

      case AuthCliCommand.otp:
        return createOtpCommandParser();

      case AuthCliCommand.list:
        return createListCommandParser();

      case AuthCliCommand.fetch:
        return createFetchCommandParser();

      case AuthCliCommand.approve:
        return createApproveCommandParser();

      case AuthCliCommand.auto:
        return createAutoApproveCommandParser();

      case AuthCliCommand.deny:
        return createDenyCommandParser();

      case AuthCliCommand.revoke:
        return createRevokeCommandParser();

      case AuthCliCommand.unrevoke:
        return createUnRevokeCommandParser();

      case AuthCliCommand.delete:
        return createDeleteCommandParser();

      case AuthCliCommand.decrypt:
        return createDecryptCommandParser();

      case AuthCliCommand.version:
        return createVersionCommandParser();
    }
  }

  /// Make an ArgParser with the args which are common to every command
  @visibleForTesting
  ArgParser createSharedArgParser(
      {required bool hide, bool forOnboard = false}) {
    ArgParser p = ArgParser(
        usageLineLength: stdout.hasTerminal ? stdout.terminalColumns : null);
    p.addOption(
      argNameAtSign,
      abbr: 'a',
      help: 'The atSign',
      mandatory: true,
      hide: hide,
    );
    p.addOption(
      argNameRootServer,
      aliases: const [argNameAtDirectoryFqdn],
      abbr: 'r',
      help: 'atDirectory (aka root) server domain (e.g., root.atsign.org)',
      defaultsTo: atDirectoryFqdn,
      mandatory: false,
      hide: hide,
    );
    p.addOption(
      argNameAtKeys,
      abbr: 'k',
      help:
          'Path to atKeys file to create (onboard / enroll) or use (approve / deny / etc)',
      mandatory: false,
      hide: hide,
    );
    p.addFlag(
      argNameHelp,
      abbr: 'h',
      negatable: false,
      hide: hide,
    );
    p.addFlag(
      argNameVerbose,
      abbr: 'v',
      help: 'INFO-level logging',
      negatable: false,
      hide: hide,
    );
    p.addFlag(
      argNameDebug,
      help: 'FINEST-level logging',
      negatable: false,
      hide: true,
    );
    p.addOption(
      argNameMaxConnectAttempts,
      help: 'Max # attempts to make initial connection to atServer.'
          ' Note: there is a 3-second delay between connection attempts.',
      mandatory: false,
      defaultsTo: "10",
      hide: hide,
    );
    p.addOption(
      argNameRegistrarFqdn,
      abbr: 'g',
      help: 'url to the registrar api',
      mandatory: false,
      defaultsTo: atRegistrarFqdn,
      hide: !forOnboard,
    );
    p.addOption(
      argNameCramSecret,
      aliases: const ['license-key'],
      abbr: 'c',
      help: 'CRAM secret. Without it, the registrar emails a verification '
          'code, asked with the registrar API key in AT_REGISTRAR_API_KEY '
          'when it is set, or a built-in one',
      mandatory: false,
      hide: !forOnboard,
    );
    p.addOption(cramSecretFileOption,
        help: fileOptionHelp('CRAM secret'), hide: !forOnboard);
    p.addOption(argNamePassPhrase,
        abbr: 'P',
        help:
            'Pass Phrase to encrypt/decrypt the password protected atKeys file',
        mandatory: false,
        hide: hide);
    p.addOption(passPhraseFileOption,
        help: '${fileOptionHelp('pass phrase')}. Without either, a terminal is '
            'asked for the pass phrase of an encrypted atKeys file',
        hide: hide);
    // NOTE: no defaultsTo. An unset value must stay distinguishable so that
    // postureForEnroller can announce at_client's default when it takes it.
    p.addOption(argNamePosture,
        help: 'How far into the post-quantum rollout to run. legacy drives no '
            'upgrade and configures no post-quantum providers, so it cannot '
            'read post-quantum data or approve a post-quantum enrolment; '
            'pqReady moves the credentials and keeps writes on the legacy '
            'provider; pqActive makes post-quantum writes the default. Unset, '
            'every command runs at ${_unsetPosture()}',
        mandatory: false,
        allowed: postureNames.keys,
        hide: hide);
    // NOTE: no defaultsTo, as for --posture: unset, the posture's own lists
    // apply, which a typed list would narrow.
    p.addOption(argNameKems,
        help: 'The KEMs to mint keys for and seal to, preferred first: a '
            'comma-separated list of $_acceptedKems'
            '${_requiredKem()}. Naming them narrows sealing too: a peer '
            'offering none of them is refused. At a post-quantum posture, a '
            'command\'s client adds a key for each KEM the list names that '
            'its enrollment lacks, and retires none. At the legacy posture, '
            '--kems changes nothing for a keyfile holding no post-quantum '
            'keys. Unset, every command uses ${_unsetKems()}',
        mandatory: false,
        hide: hide);
    return p;
  }

  /// What `--posture` help says an unset posture runs at.
  String _unsetPosture() => switch (_defaults.posture) {
        null => 'at_client\'s default posture',
        final PqPosture posture => nameOf(posture),
      };

  /// What `--kems` help says a list must hold, or nothing.
  String _requiredKem() => switch (_defaults.requiredKem) {
        null => '',
        final kem => ', which must hold $kem',
      };

  /// What `--kems` help says an unset list is.
  String _unsetKems() => switch (_defaults.kems) {
        null => 'the posture\'s own lists',
        final List<String> kems => kems.join(','),
      };

  @visibleForTesting
  ArgParser createHelpCommandParser() {
    ArgParser p = createSharedArgParser(hide: true, forOnboard: false);

    return p;
  }

  @visibleForTesting
  ArgParser createOnboardCommandParser() {
    ArgParser p = createSharedArgParser(hide: true, forOnboard: true);
    p.addOption(
      argNameMaxRetries,
      help:
          'Maximum number of attempts to check if atServer has been activated',
      defaultsTo: '$defaultActivationCheckRetries',
      mandatory: false,
      hide: false,
    );
    p.addFlag(
      argNameAllowBadRegistrarCerts,
      help: 'Allow invalid (expired, wrong domain name, etc) registrar certs',
      defaultsTo: false,
      negatable: false,
      hide: true,
    );
    p.addFlag(
      argNameYes,
      abbr: 'y',
      help: 'Skip the key backup warning prompt',
      defaultsTo: false,
      negatable: false,
      hide: false,
    );
    p.addFlag(
      argNameVersion,
      help: 'Print version',
      defaultsTo: false,
      negatable: false,
      hide: true,
    );

    return p;
  }

  ArgParser createInteractiveCommandParser() {
    ArgParser p = createSharedArgParser(hide: true);
    return p;
  }

  /// auth spp : require atSign, spp [, atKeys path] [, atDirectory]
  @visibleForTesting
  ArgParser createSppCommandParser() {
    ArgParser p = createSharedArgParser(hide: true);
    p.addOption(
      argNameSpp,
      abbr: argAbbrPasscode,
      help: 'The semi-permanent enrollment passcode to set for this atSign. '
          'Without it or --$sppFileOption, a terminal is asked for it',
    );
    p.addOption(sppFileOption,
        help: fileOptionHelp('semi-permanent enrollment passcode'));
    p.addOption(argNameExpiry,
        abbr: argAbbrExpiry,
        help:
            'The duration for which the SPP remains active. The time duration can be passed as "2d,1h,10m,20s,999ms" for 2 days 1 hour 10 minutes 20 seconds 999 milliseconds',
        mandatory: false);
    return p;
  }

  @visibleForTesting
  ArgParser createStatusCommandParser() {
    ArgParser p = createSharedArgParser(hide: true);
    return p;
  }

  /// auth otp : require atSign [, atKeys path] [, atDirectory]
  @visibleForTesting
  ArgParser createOtpCommandParser() {
    ArgParser p = createSharedArgParser(hide: true);
    p.addOption(argNameExpiry,
        abbr: argAbbrExpiry,
        help:
            'The duration for which the OTP remains active. The time duration can be passed as "2d,1h,10m,20s,999ms" for 2 days 1 hour 10 minutes 20 seconds 999 milliseconds',
        mandatory: false);
    return p;
  }

  /// auth enroll : require atSign, app name, device name, namespaces, otp [, atKeys path]
  ///     If atKeys file doesn't exist, then this is a new enrollment
  ///     If it does exist, then the enrollment request has been made and we need
  ///         to try to auth, and act appropriately on the atServer response
  @visibleForTesting
  ArgParser createEnrollCommandParser() {
    ArgParser p = createSharedArgParser(hide: true);
    p.addOption(
      argNamePasscode,
      abbr: argAbbrPasscode,
      help: 'The passcode to present with this enrollment request. Without '
          'it or --$passcodeFileOption, a terminal is asked for it when a new '
          'request is sent',
    );
    p.addOption(passcodeFileOption, help: fileOptionHelp('passcode'));
    p.addOption(
      argNameAppName,
      abbr: 'p',
      help: 'The name of the app being enrolled',
      mandatory: true,
    );
    p.addOption(
      argNameDeviceName,
      abbr: 'd',
      help: 'A name for the device on which this app is running',
      mandatory: true,
    );
    p.addOption(
      argNameNamespaceAccessList,
      abbr: 'n',
      help:
          'The namespace access list as comma-separated list of name:value pairs'
          ' e.g. "buzz:rw,contacts:rw,__manage:rw"',
      mandatory: true,
    );
    p.addOption(argNameExpiry,
        abbr: argAbbrExpiry,
        help: 'The duration for which the APKAM keys remains active, or 0s '
            'for no expiry. The time duration can be passed as "2d,1h,10m,20s,999ms" for 2 days 1 hour 10 minutes 20 seconds 999 milliseconds',
        mandatory: false);
    p.addOption(
      argNameMaxRetries,
      help: 'Consecutive failures to reach the atServer, or refusals that '
          'waiting cannot resolve, to ride out before giving up. Waiting for '
          'the approval itself is bounded only by --$argNameApprovalTimeout',
      defaultsTo: '$defaultApprovalRetries',
      mandatory: false,
      hide: false,
    );
    p.addOption(argNameApprovalTimeout,
        help: 'How long to wait for the approval before giving up, as '
            '"2d,1h,10m,20s". Once it passes, one more poll is made: an '
            'approval it sees is filed and at_activate exits 0, and a request '
            'it finds undecided, or an atServer it cannot reach, leaves the '
            'request in the keyfile and exits 75, so the same command run '
            'again goes on waiting. A refusal waiting cannot resolve still '
            'counts toward --$argNameMaxRetries, and a lasting one exits 1. '
            'With no value the wait is not bounded',
        mandatory: false);
    // NOTE: on `enroll` alone, not on the shared parser — a key-exchange mode
    // means something only where an enrollment request is built. No
    // defaultsTo: an unset value means the posture decides.
    p.addOption(argNameKeyExchange,
        help: 'How this enrollment\'s symmetric key travels. pq means the '
            'approver seals it to the key package this request advertises, so '
            'nothing RSA-wrapped rides the request; legacy means this app '
            'wraps it to the atSign\'s encryption public key. Defaults to '
            'whatever --posture implies. Name legacy explicitly when the '
            'approving app predates conveyance: a pq request that nothing '
            'conveys to leaves the enrollment approved and unable to decrypt',
        mandatory: false,
        allowed: keyExchangeNames.keys);
    return p;
  }

  /// The parser for `cancel`, which takes the shared options alone.
  @visibleForTesting
  ArgParser createCancelCommandParser() {
    ArgParser p = createSharedArgParser(hide: true);
    return p;
  }

  /// auth list-enroll-requests
  @visibleForTesting
  ArgParser createListCommandParser() {
    ArgParser p = createSharedArgParser(hide: true);
    p.addOption(
      argNameEnrollmentStatus,
      abbr: 's',
      help:
          'A specific status to filter by; if not supplied, all enrollments will be listed',
      allowed: EnrollmentStatus.values.map((c) => c.name).toList(),
      mandatory: false,
    );
    _addAppNameRegexOption(p, mandatory: false);
    _addDeviceNameRegexOption(p, mandatory: false);
    return p;
  }

  /// auth list-enroll-requests
  @visibleForTesting
  ArgParser createFetchCommandParser() {
    ArgParser p = createSharedArgParser(hide: true);
    _addEnrollmentIdOption(p, mandatory: true);
    return p;
  }

  void _addAppNameRegexOption(ArgParser p, {required bool mandatory}) {
    p.addOption(
      argNameAppNameRegex,
      abbr: argAbbrAppNameRegex,
      help: 'Filter requests via regular expression on app name'
          ' (case-insensitive). It matches any part of the name; ^name\$'
          ' matches only the whole name.',
      mandatory: mandatory,
    );
  }

  void _addDeviceNameRegexOption(ArgParser p, {required bool mandatory}) {
    p.addOption(
      argNameDeviceNameRegex,
      abbr: argAbbrDeviceNameRegex,
      help: 'Filter requests via regular expression on device name'
          ' (case-insensitive). It matches any part of the name; ^name\$'
          ' matches only the whole name.',
      mandatory: mandatory,
    );
  }

  void _addEnrollmentIdOption(
    ArgParser p, {
    bool mandatory = false,
    bool hide = false,
  }) {
    p.addOption(
      argNameEnrollmentId,
      abbr: 'i',
      help: 'The ID of the enrollment request',
      mandatory: mandatory,
      hide: hide,
    );
  }

  void _addAllowedNamespacesOption(ArgParser p) {
    p.addOption(
      argNameNamespaceAccessList,
      abbr: 'n',
      help: 'Approve only requests asking for nothing beyond this'
          ' comma-separated list of name:access pairs, access r or rw, e.g.'
          ' "buzz:rw,contacts:r". A name in the list matches that namespace'
          ' exactly. * covers every namespace except __manage, which the list'
          ' must name. Without it, a request is approved whatever it asks'
          ' for.',
      mandatory: false,
    );
  }

  /// auth approve
  @visibleForTesting
  ArgParser createApproveCommandParser() {
    ArgParser p = createSharedArgParser(hide: true);
    _addEnrollmentIdOption(p);
    _addAppNameRegexOption(p, mandatory: false);
    _addDeviceNameRegexOption(p, mandatory: false);
    _addAllowedNamespacesOption(p);
    return p;
  }

  /// auth approve
  @visibleForTesting
  ArgParser createAutoApproveCommandParser() {
    ArgParser p = createSharedArgParser(hide: true);
    _addEnrollmentIdOption(p, hide: true);
    _addAppNameRegexOption(p, mandatory: true);
    _addDeviceNameRegexOption(p, mandatory: true);
    _addAllowedNamespacesOption(p);
    p.addOption(
      argNameLimit,
      abbr: argAbbrLimit,
      help: 'Listen until this many requests have been approved',
      mandatory: false,
      defaultsTo: "1",
    );
    p.addFlag(
      argNameAutoApproveExisting,
      help: 'Before starting to listen, approve any matching enrollment'
          ' requests which already exist. Note: any approvals will count'
          ' towards the limit.',
      negatable: false,
      defaultsTo: false,
    );
    return p;
  }

  /// auth deny
  @visibleForTesting
  ArgParser createDenyCommandParser() {
    ArgParser p = createSharedArgParser(hide: true);
    _addEnrollmentIdOption(p);
    _addAppNameRegexOption(p, mandatory: false);
    _addDeviceNameRegexOption(p, mandatory: false);
    return p;
  }

  /// auth revoke
  @visibleForTesting
  ArgParser createRevokeCommandParser() {
    ArgParser p = createSharedArgParser(hide: true);
    _addEnrollmentIdOption(p);
    _addAppNameRegexOption(p, mandatory: false);
    _addDeviceNameRegexOption(p, mandatory: false);
    return p;
  }

  /// Restore the revoked enrollment Id.
  @visibleForTesting
  ArgParser createUnRevokeCommandParser() {
    ArgParser p = createSharedArgParser(hide: true);
    _addEnrollmentIdOption(p);
    _addAppNameRegexOption(p, mandatory: false);
    _addDeviceNameRegexOption(p, mandatory: false);
    return p;
  }

  /// auth delete denied enrollment: requires enrollmentId and atKeysFile path
  /// requires the enrollment to be denied
  @visibleForTesting
  ArgParser createDeleteCommandParser() {
    ArgParser p = createSharedArgParser(hide: true);
    _addEnrollmentIdOption(p, mandatory: true);
    return p;
  }

  @visibleForTesting
  ArgParser createDecryptCommandParser() {
    ArgParser p = createSharedArgParser(hide: true);
    p.addOption(argNameTargetAtKeys,
        abbr: 't',
        mandatory: true,
        help: 'Target atKeys file to write the decrypted keys');
    return p;
  }

  @visibleForTesting
  ArgParser createVersionCommandParser() {
    ArgParser p = createSharedArgParser(hide: true, forOnboard: false);
    return p;
  }
}

/// What a program running at_activate gives for what the command line
/// leaves unset: the posture and the KEMs its commands run at, and the KEM
/// every `--kems` list must hold.
class ProgramDefaults {
  /// The posture when `--posture` is unset, or null for at_client's default.
  final PqPosture? posture;

  /// The KEMs, as at_client names them, when `--kems` is unset, or null for
  /// the posture's own.
  final List<String>? kems;

  /// The KEM, as at_client names it, that every `--kems` list must hold, or
  /// null for none.
  final String? requiredKem;

  const ProgramDefaults({this.posture, this.kems, this.requiredKem});

  /// at_activate's own: at_client's default posture and the posture's KEMs.
  static const none = ProgramDefaults();

  /// at_activate's arguments, their usage stating these defaults, with
  /// [commands] added after its own, each taking the arguments every command
  /// shares.
  AuthCliArgs args([Iterable<String> commands = const []]) =>
      AuthCliArgs._of(this, commands);

  /// The posture a command run with [results] runs at: [given], else the one
  /// `--posture` names, else [posture], else at_client's default, with the
  /// KEMs [kemsIn] reads applied to it. `notice` is non-null exactly when
  /// at_client's default was taken, and is for an enroller command to print.
  ///
  /// Throws [ArgumentError] when `--kems` is refused.
  ({PqPosture posture, String? notice}) postureFor(ArgResults results,
      {PqPosture? given}) {
    final named = given ?? AuthCliArgs.postureIn(results) ?? posture;
    final inForce = named == null
        ? AuthCliArgs.postureForEnroller(results)
        : (posture: named, notice: null);
    return (
      posture: _withKems(inForce.posture, results),
      notice: inForce.notice
    );
  }

  /// [posture] minting keys for, and sealing to, the KEMs [kemsIn] reads from
  /// [results], or [posture] as it is when they name none.
  PqPosture _withKems(PqPosture posture, ArgResults results) {
    final named = kemsIn(results);
    return named == null
        ? posture
        : posture.copyWith(
            keyEstablishmentAlgorithms: named, sealsToKeyAlgorithms: named);
  }

  /// The KEMs `--kems` names in [results], in its order and as at_client
  /// names them, else [kems]; null when neither names any. Entries are
  /// trimmed and compared lowercased, `xwing` is read as `x-wing`, empty
  /// entries are skipped and a repeated KEM counts once.
  ///
  /// Throws [ArgumentError] naming an entry that is not a KEM at_client
  /// mints, for a list that names none, or for one lacking [requiredKem].
  List<String>? kemsIn(ArgResults results) {
    final String? typed = results[AuthCliArgs.argNameKems];
    if (typed == null) return kems;
    final named = <String>[];
    for (final entry in typed.split(',')) {
      final spelt = entry.trim();
      if (spelt.isEmpty) continue;
      final kem = AuthCliArgs._kemNames[spelt.toLowerCase()];
      if (kem == null) {
        throw ArgumentError('--${AuthCliArgs.argNameKems}: '
            '"${clipForMessage(spelt, quote: '"')}" is not a KEM at_client '
            'mints; give ${AuthCliArgs._acceptedKems}');
      }
      if (!named.contains(kem)) named.add(kem);
    }
    if (named.isEmpty) {
      throw ArgumentError('--${AuthCliArgs.argNameKems} names no KEM; give '
          'one or more of ${AuthCliArgs._acceptedKems}');
    }
    if (requiredKem != null && !named.contains(requiredKem)) {
      throw ArgumentError('--${AuthCliArgs.argNameKems} '
          '"${clipForMessage(typed, quote: '"')}": a list must hold '
          '$requiredKem');
    }
    return named;
  }
}

/// The duration `--expiry` names in [results], or null when it is not
/// given, or given empty and [emptyIsUnset].
///
/// Throws [UsageMistake] naming a value that is not a duration, an empty
/// one included unless [emptyIsUnset], or that is not a whole number of
/// milliseconds, at least 1ms. Zero is read only when [zeroIsNever], for a
/// command where it means no expiry. No upper limit is applied here; an
/// atServer may refuse a longer one.
Duration? expiryIn(ArgResults results,
    {bool emptyIsUnset = false, bool zeroIsNever = false}) {
  final String? named = results[AuthCliArgs.argNameExpiry];
  if (named == null || (emptyIsUnset && named.isEmpty)) return null;
  final typed = '--${AuthCliArgs.argNameExpiry} '
      '"${clipForMessage(named, quote: '"')}"';
  final Duration expiry;
  try {
    expiry = parseDuration(named);
  } on FormatException {
    throw UsageMistake('$typed is not a duration; give it as '
        '2d,1h,10m,20s,999ms or any part of that');
  }
  final typedNegative = named.trimLeft().startsWith('-');
  if (expiry.isNegative && !typedNegative) {
    throw UsageMistake('$typed is too long');
  }
  if (expiry == Duration.zero && zeroIsNever) return expiry;
  if (typedNegative ||
      expiry < const Duration(milliseconds: 1) ||
      expiry.inMicroseconds % Duration.microsecondsPerMillisecond != 0) {
    throw UsageMistake('$typed must be whole milliseconds, at least 1ms'
        '${zeroIsNever ? ', or 0s for no expiry' : ''}');
  }
  return expiry;
}
