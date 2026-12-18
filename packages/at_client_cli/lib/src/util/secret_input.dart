import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:args/args.dart';
import 'package:at_auth/at_auth.dart' show AtKeysPassphraseEnvelopeCodec;
import 'package:at_client_cli/src/commands/auth_cli_args.dart';

/// The file option that carries the enrollment passcode.
const String passcodeFileOption = 'passcode-file';

/// The file option that carries an atKeys file's pass phrase.
const String passPhraseFileOption = 'pass-phrase-file';

/// The file option that carries a semi-permanent passcode.
const String sppFileOption = 'spp-file';

/// The file option that carries a CRAM secret.
const String cramSecretFileOption = 'cramkey-file';

const Set<String> _fileOptions = {
  passcodeFileOption,
  passPhraseFileOption,
  sppFileOption,
  cramSecretFileOption,
};

/// The enrollment passcode `enroll` sends with a new request.
const SecretOption passcodeSecret = SecretOption('passcode',
    option: AuthCliArgs.argNamePasscode,
    abbr: AuthCliArgs.argAbbrPasscode,
    fileOption: passcodeFileOption);

/// The semi-permanent passcode `spp` sets.
const SecretOption sppSecret = SecretOption('semi-permanent passcode',
    option: AuthCliArgs.argNameSpp,
    abbr: AuthCliArgs.argAbbrPasscode,
    fileOption: sppFileOption);

/// The CRAM secret `onboard` authenticates with; asked for only when `-`
/// names a terminal, since without it the registrar emails a code.
const SecretOption cramSecret = SecretOption('CRAM secret',
    option: AuthCliArgs.argNameCramSecret,
    abbr: 'c',
    fileOption: cramSecretFileOption,
    prompts: false);

/// An at_activate command's atKeys file pass phrase.
const SecretOption passPhraseSecret = SecretOption('pass phrase',
    option: AuthCliArgs.argNamePassPhrase,
    abbr: 'P',
    fileOption: passPhraseFileOption);

/// A CLIBase program's atKeys file pass phrase, never asked for.
const SecretOption cliBasePassPhraseSecret = SecretOption('pass phrase',
    option: 'pass-phrase',
    abbr: 'P',
    fileOption: passPhraseFileOption,
    prompts: false);

/// The help a file option for [what] is added with.
String fileOptionHelp(String what) =>
    'A file holding the $what, or - to read it from standard input (one '
    'hidden line at a terminal), so it stays off the command line';

/// A secret a command takes on its command line through [option], from a
/// file or standard input through [fileOption], or, where [prompts], typed
/// at a hidden prompt.
class SecretOption {
  /// A secret named [what] in messages.
  const SecretOption(this.what,
      {required this.option,
      this.abbr,
      required this.fileOption,
      this.prompts = true});

  /// How messages name the secret, such as `passcode`.
  final String what;

  /// The option that takes the secret itself.
  final String option;

  /// [option]'s one-letter form, if it has one.
  final String? abbr;

  /// The option that names a file holding the secret, `-` for standard input.
  final String fileOption;

  /// Whether a terminal is asked for the secret when it was given no other
  /// way; `-` naming a terminal asks for it either way.
  final bool prompts;

  /// How messages name [option]: by its one-letter form when it has one.
  String get named => abbr == null ? '--$option' : '-$abbr';
}

final Expando<Map<String, String?>> _read = Expando('secrets read');

/// The secret [secret] names on [args], read once per [args]: its option's
/// value, else the content of the file its file option names (standard input
/// for `-`, one hidden line when that is a terminal) less one trailing
/// newline, else, when [needed] says it is needed and standard input is a
/// terminal, what is typed at a hidden prompt. Null when it was given no way
/// and is not [needed].
///
/// Throws [ArgumentError] when it was given two ways, when standard input is
/// named for two secrets, when the file cannot be read or holds nothing, and
/// when it is needed but was given no way with no terminal to ask at.
Future<String?> readSecret(ArgResults args, SecretOption secret,
    {required bool Function() needed}) async {
  final read = _read[args] ??= {};
  if (read.containsKey(secret.option)) return read[secret.option];
  _refuseStandardInputTwice(args);
  final viaOption = _given(args, secret.option);
  final viaFile = _given(args, secret.fileOption);
  if (viaOption && viaFile) {
    throw ArgumentError('The ${secret.what} was given twice, with '
        '${secret.named} and with --${secret.fileOption}. Give it one way.');
  }
  final String? value;
  if (viaFile) {
    final path = args[secret.fileOption] as String;
    value = path == '-' && stdin.hasTerminal
        ? await _prompt(secret)
        : _fromFile(path, secret);
  } else if (viaOption) {
    value = args[secret.option] as String?;
  } else if (!secret.prompts || !needed()) {
    value = null;
  } else if (stdin.hasTerminal) {
    value = await _prompt(secret);
  } else {
    throw ArgumentError('No ${secret.what} was given. Give it with '
        '${secret.named}, or with --${secret.fileOption} naming a file, or - '
        'for standard input.');
  }
  return read[secret.option] = value;
}

/// Whether [secret] was given to [args] any way, typed at its prompt
/// included.
bool secretGiven(ArgResults args, SecretOption secret) {
  final read = _read[args];
  if (read != null && read.containsKey(secret.option)) {
    return read[secret.option]?.isNotEmpty ?? false;
  }
  if (_given(args, secret.fileOption)) return true;
  final value = _given(args, secret.option) ? args[secret.option] : null;
  return (value as String?)?.isNotEmpty ?? false;
}

/// Throws [ArgumentError] when [args] name standard input for a secret,
/// which `interactive` reads its commands from.
void refuseStandardInputSecret(ArgResults args) {
  final named = _standardInputNamedIn(args);
  if (named.isNotEmpty) {
    throw ArgumentError('interactive reads its commands from standard input, '
        'so - cannot be given for --${named.first}.');
  }
}

/// Whether the file at [path] is an atKeys file encrypted with a pass
/// phrase. False when there is no such file, or it is not an atKeys file,
/// which opening it then reports.
bool keyfileNeedsPassPhrase(String? path) {
  if (path == null) return false;
  final file = File(path);
  if (!file.existsSync()) return false;
  try {
    final json = jsonDecode(file.readAsStringSync());
    return json is Map<String, dynamic> &&
        const AtKeysPassphraseEnvelopeCodec().isEnvelope(json);
  } on FormatException {
    return false;
  } on FileSystemException {
    return false;
  }
}

bool _given(ArgResults args, String name) =>
    args.options.contains(name) && args.wasParsed(name);

List<String> _standardInputNamedIn(ArgResults args) => [
      for (final name in _fileOptions)
        if (_given(args, name) && args[name] == '-') name,
    ];

void _refuseStandardInputTwice(ArgResults args) {
  final named = _standardInputNamedIn(args);
  if (named.length > 1) {
    throw ArgumentError('Standard input can carry only one secret, but - was '
        'given for ${named.map((name) => '--$name').join(' and ')}.');
  }
}

String _fromFile(String path, SecretOption secret) {
  final where = path == '-' ? 'standard input' : path;
  final String content;
  try {
    content =
        path == '-' ? _readStandardInput() : File(path).readAsStringSync();
  } on FileSystemException catch (e) {
    throw ArgumentError('Could not read the ${secret.what} from $where: '
        '${e.osError?.message ?? e.message}');
  }
  final value = content.endsWith('\r\n')
      ? content.substring(0, content.length - 2)
      : content.endsWith('\n')
          ? content.substring(0, content.length - 1)
          : content;
  if (value.isEmpty) {
    throw ArgumentError('--${secret.fileOption} $where holds no '
        '${secret.what}.');
  }
  return value;
}

String _readStandardInput() {
  final content = StringBuffer();
  for (String? line;
      (line = stdin.readLineSync(retainNewlines: true)) != null;) {
    content.write(line);
  }
  return content.toString();
}

Future<String> _prompt(SecretOption secret) async {
  final terminal = stdin;
  try {
    terminal.echoMode = false;
  } on StdinException {
    throw ArgumentError('This terminal cannot hide what is typed, so the '
        '${secret.what} was not asked for. Give it with ${secret.named}, or '
        'with --${secret.fileOption} naming a file.');
  }
  stderr.write('Enter the ${secret.what} (it will not be shown): ');
  // NOTE: a read blocked on this isolate keeps the interrupt handler from
  // running, and an interrupt would leave the terminal not echoing.
  final interrupted = ProcessSignal.sigint.watch().listen((_) {
    terminal.echoMode = true;
    stderr.writeln();
    exit(130);
  });
  try {
    // NOTE: another isolate cannot see a zone's IOOverrides, so a zone that
    // supplies stdin is read in place.
    final line = IOOverrides.current == null
        ? await Isolate.run(() => stdin.readLineSync())
        : terminal.readLineSync();
    stderr.writeln();
    if (line == null || line.isEmpty) {
      throw ArgumentError('No ${secret.what} was entered.');
    }
    return line;
  } finally {
    terminal.echoMode = true;
    await interrupted.cancel();
  }
}
