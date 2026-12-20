import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:args/args.dart';
import 'package:at_auth/at_auth.dart' show AtKeysPassphraseEnvelopeCodec;
import 'package:at_client_cli/src/commands/auth_cli_args.dart';
import 'package:at_client_cli/src/util/keys_problem.dart' show PassPhraseHint;
import 'package:at_utils/at_utils.dart' show AtUtils;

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
    fileOption: cramSecretFileOption);

/// An at_activate command's atKeys file pass phrase.
const SecretOption passPhraseSecret = SecretOption('pass phrase',
    option: AuthCliArgs.argNamePassPhrase,
    abbr: 'P',
    fileOption: passPhraseFileOption);

/// A CLIBase program's atKeys file pass phrase, asked for only when `-`
/// names a terminal.
const SecretOption cliBasePassPhraseSecret = SecretOption('pass phrase',
    option: 'pass-phrase', abbr: 'P', fileOption: passPhraseFileOption);

/// The help a file option for [what] is added with.
String fileOptionHelp(String what) =>
    'A file holding the $what, or - to read it from standard input (one '
    'hidden line at a terminal), so it stays off the command line';

/// A secret a command takes on its command line through [option], from a
/// file or standard input through [fileOption], or typed at a hidden prompt.
class SecretOption {
  /// A secret named [what] in messages.
  const SecretOption(this.what,
      {required this.option, this.abbr, required this.fileOption});

  /// How messages name the secret, such as `passcode`.
  final String what;

  /// The option that takes the secret itself.
  final String option;

  /// [option]'s one-letter form, if it has one.
  final String? abbr;

  /// The option that names a file holding the secret, `-` for standard input.
  final String fileOption;

  /// How messages name [option]: by its one-letter form when it has one.
  String get named => abbr == null ? '--$option' : '-$abbr';
}

final Expando<Map<String, Future<String?>>> _read = Expando('secrets read');

/// The secret [secret] names on [args], read once per [args]: its option's
/// value, else the content of the file its file option names (standard input
/// for `-`, one hidden line when that is a terminal) less one trailing
/// newline, else, when [needed] says it is needed and standard input is a
/// terminal, what is typed at a hidden prompt. Null when it was given no way
/// and is not [needed].
///
/// A call made while an earlier one for the same secret is still reading
/// waits for that read. A read that fails is not remembered, so a later call
/// reads again.
///
/// Throws [ArgumentError] when it was given two ways, when standard input is
/// named for two secrets, when the file cannot be read or holds nothing, and
/// when it is needed but was given no way with no terminal to ask at.
Future<String?> readSecret(ArgResults args, SecretOption secret,
    {required bool Function() needed}) {
  final read = _read[args] ??= {};
  final remembered = read[secret.option];
  if (remembered != null) return remembered;
  final reading = _readOnce(args, secret, needed: needed);
  read[secret.option] = reading;
  reading.then<void>((_) {}, onError: (Object _) {
    read.remove(secret.option);
  });
  return reading;
}

Future<String?> _readOnce(ArgResults args, SecretOption secret,
    {required bool Function() needed}) async {
  _refuseStandardInputTwice(args);
  final viaOption = _given(args, secret.option);
  final viaFile = _given(args, secret.fileOption);
  if (viaOption && viaFile) {
    throw ArgumentError('The ${secret.what} was given twice, with '
        '${secret.named} and with --${secret.fileOption}. Give it one way.');
  }
  if (viaFile) {
    final path = args[secret.fileOption] as String;
    return path == '-' && standardInputIsTerminal()
        ? await _prompt(secret, args)
        : _fromFile(path, secret);
  }
  if (viaOption) return args[secret.option] as String?;
  if (!needed()) return null;
  if (standardInputIsTerminal()) return _prompt(secret, args);
  throw ArgumentError('No ${secret.what} was given. Give it with '
      '${secret.named}, or with --${secret.fileOption} naming a file, or - '
      'for standard input.');
}

/// Whether standard input is a terminal a person can type at. `/dev/null`
/// reports itself as one, but has no echo mode.
bool standardInputIsTerminal() {
  if (!stdin.hasTerminal) return false;
  try {
    stdin.echoMode;
    return true;
  } on StdinException {
    return false;
  }
}

/// Throws [ArgumentError] when [args] name standard input for a secret,
/// which the command [reads] from itself, as in `interactive reads its
/// commands`.
void refuseStandardInputSecret(ArgResults args, {required String reads}) {
  final named = _standardInputNamedIn(args);
  if (named.isNotEmpty) {
    throw ArgumentError('$reads from standard input, so - cannot be given '
        'for --${named.first}.');
  }
}

/// How a command named to the user takes [secret] again, given how [args]
/// gave it: by its file option for a file or standard input, by its option
/// for a value on the command line, and not at all when it was typed at the
/// prompt or not given.
PassPhraseHint passPhraseHintIn(ArgResults args, SecretOption secret) {
  if (_given(args, secret.fileOption)) {
    return args[secret.fileOption] == '-' && standardInputIsTerminal()
        ? PassPhraseHint.none
        : PassPhraseHint.file;
  }
  final value = _given(args, secret.option) ? args[secret.option] : null;
  return (value as String?)?.isNotEmpty ?? false
      ? PassPhraseHint.option
      : PassPhraseHint.none;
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
  } on FormatException {
    throw ArgumentError('Could not read the ${secret.what} from $where: it '
        'is not UTF-8 text.');
  }
  final value = content.endsWith('\r\n')
      ? content.substring(0, content.length - 2)
      : content.endsWith('\n')
          ? content.substring(0, content.length - 1)
          : content;
  if (value.isEmpty) {
    throw ArgumentError(path == '-'
        ? 'Standard input holds no ${secret.what}.'
        : '--${secret.fileOption} $path holds no ${secret.what}.');
  }
  return value;
}

/// One line of standard input, read on whichever isolate calls it.
String? _readLine() => stdin.readLineSync(encoding: utf8);

String _readStandardInput() {
  final content = StringBuffer();
  for (String? line;
      (line = stdin.readLineSync(encoding: utf8, retainNewlines: true)) !=
          null;) {
    content.write(line);
  }
  return content.toString();
}

final Expando<List<Stdin>> _hidingEcho = Expando('terminals hiding a prompt');

/// Turns terminal echo back on for each hidden prompt for [args] that is
/// still waiting for a line, as when a command's run ends without awaiting a
/// read that prompted. It does not cancel the read. Does nothing when no such
/// prompt is waiting.
void restoreEchoOfPendingPrompts(ArgResults args) {
  for (final terminal in _hidingEcho[args] ?? const <Stdin>[]) {
    terminal.echoMode = true;
  }
}

Future<String> _prompt(SecretOption secret, ArgResults args) async {
  final atSign = args.options.contains(AuthCliArgs.argNameAtSign)
      ? args[AuthCliArgs.argNameAtSign] as String?
      : null;
  final asking = 'Enter the ${secret.what}'
      '${atSign == null ? '' : ' for ${AtUtils.fixAtSign(atSign)}'}'
      ' (it will not be shown): ';
  final terminal = stdin;
  // NOTE: a read blocked on this isolate keeps the interrupt handler from
  // running, and an interrupt would leave the terminal not echoing.
  final interrupted = ProcessSignal.sigint.watch().listen((_) {
    terminal.echoMode = true;
    stderr.writeln();
    exit(130);
  });
  try {
    terminal.echoMode = false;
  } on StdinException {
    await interrupted.cancel();
    throw ArgumentError('This terminal cannot hide what is typed, so the '
        '${secret.what} was not asked for. Give it with ${secret.named}, or '
        'with --${secret.fileOption} naming a file.');
  }
  stderr.write(asking);
  final hiding = _hidingEcho[args] ??= [];
  hiding.add(terminal);
  try {
    // NOTE: another isolate cannot see a zone's IOOverrides, so a zone that
    // supplies stdin is read in place, on a later turn of the event loop as
    // the isolate's read is.
    final String? line;
    try {
      line = IOOverrides.current == null
          ? await Isolate.run(_readLine)
          : await Future(() => terminal.readLineSync(encoding: utf8));
    } on FormatException {
      throw ArgumentError('The ${secret.what} typed is not UTF-8 text.');
    }
    stderr.writeln();
    if (line == null || line.isEmpty) {
      throw ArgumentError('No ${secret.what} was entered.');
    }
    return line;
  } finally {
    hiding.remove(terminal);
    terminal.echoMode = true;
    await interrupted.cancel();
  }
}
