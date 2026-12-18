import 'dart:io';

import 'package:at_client/at_client.dart'
    show
        AtEnrollmentPendingException,
        AtKeysPassphraseException,
        AtKeysUnusableCause,
        AtKeysUnusableException;
import 'package:at_commons/at_commons.dart' show clipForMessage;
import 'package:chalkdart/chalk.dart';

/// The line a command-line program ends every keys problem with.
const String keysProblemFooter = 'Need help? support@atsign.com. Never send '
    'anyone your .atKeys file, support included.';

/// The next steps for keys absent from this machine when whether [atSign]
/// has been activated is not known; [root] is the atDirectory to activate it
/// in, as `-r` takes it.
List<String> eitherKeysHint(String atSign, String root) => [
      '  Not activated yet?             at_activate onboard -a $atSign -r '
          '$root',
      '  Activated on another machine?  Run this command there, or enroll '
          'this machine first.',
    ];

/// [path] as a command line takes it: as it is when no character in it is
/// one a shell treats specially, else in single quotes, each single quote in
/// it written `'\''`, or, when [windows], by default on Windows, in
/// double quotes. Double quotes do not stop cmd expanding `%NAME%`, or
/// PowerShell expanding `$name`, in a path that holds one.
String shellQuoted(String path, {bool? windows}) {
  final onWindows = windows ?? Platform.isWindows;
  final plain = path.isNotEmpty &&
      !_special.hasMatch(path) &&
      (onWindows || !path.contains(r'\'));
  if (plain) return path;
  return onWindows ? '"$path"' : "'${path.replaceAll("'", r"'\''")}'";
}

/// A character a shell treats specially in a path: whitespace, a control
/// character, or ASCII punctuation it reads as syntax. A backslash is one
/// too, except on Windows, where it separates the path.
final RegExp _special =
    RegExp(r'''[\s\x00-\x1f\x7f-\x9f!"#$&'()*;<>?[\]^`{|}~]''');

/// How a command named to the user is told to take the passphrase again.
enum PassPhraseHint {
  /// Not at all: none was given, or it was typed at a prompt, which that
  /// command asks at again.
  none,

  /// With `-P <passphrase>`.
  option,

  /// With `--pass-phrase-file <file>`.
  file,
}

/// The `at_activate cancel` command that gives up the pending enrollment
/// request in [keyfile], `<keyfile>` when that is not known, for [atSign],
/// taking the passphrase as [passPhrase] says: placeholders, never the
/// passphrase.
String cancelCommand(String atSign,
        {required String? keyfile,
        required PassPhraseHint passPhrase,
        bool? windows}) =>
    'at_activate cancel -a $atSign -k '
    '${keyfile == null ? '<keyfile>' : shellQuoted(keyfile, windows: windows)}'
    '${switch (passPhrase) {
      PassPhraseHint.none => '',
      PassPhraseHint.option => ' -P <passphrase>',
      PassPhraseHint.file => ' --pass-phrase-file <file>',
    }}';

/// Writes [e] to stderr as one message, for a program whose atSign and
/// keyfile are given with -a, -k and -P: what is wrong and where, the next
/// step, and [keysProblemFooter]. [absentHint] are the lines that follow the
/// first when the keys are absent; [keyfile], the path of the keyfile the
/// program used, and [passPhrase] go into a command the report names, as
/// [cancelCommand] takes them.
void reportKeysProblem(AtKeysUnusableException e,
    {required List<String> absentHint,
    required String? keyfile,
    required PassPhraseHint passPhrase}) {
  final lines = switch (e.cause) {
    AtKeysUnusableCause.absent => [
        'No keys for ${e.atSign} at ${e.source}.',
        ...absentHint,
      ],
    // NOTE: a refused passphrase only; other refusals keep their reason.
    AtKeysUnusableCause.unreadable when e.error is AtKeysPassphraseException =>
      [
        'Could not read the keys for ${e.atSign} at ${e.source}: the '
            'passphrase is wrong or missing.',
        '  If the keyfile has a passphrase, give it with -P or '
            '--pass-phrase-file.',
      ],
    AtKeysUnusableCause.anotherAtsign => ['${e.message} Check -a and -k.'],
    AtKeysUnusableCause.pendingEnrollment
        when e is AtEnrollmentPendingException =>
      _waitForApproval(e, keyfile: keyfile, passPhrase: passPhrase),
    AtKeysUnusableCause.noCredential when e.source != null => [
        'The keyfile at ${e.source} holds no credential for ${e.atSign}: its '
            'enrollment was denied, cancelled or expired, or never completed. '
            'Enroll this machine again.',
      ],
    _ => [e.message],
  };
  stderr.writeln();
  stderr.writeln(chalk.brightRed(lines.first));
  for (final line in lines.skip(1)) {
    stderr.writeln(line);
  }
  stderr.writeln(keysProblemFooter);
}

/// The lines for keys holding only the pending enrollment requests [e]
/// names: once one is approved, the enroll command that made it finishes it,
/// and `at_activate cancel` on [keyfile] gives it up.
List<String> _waitForApproval(AtEnrollmentPendingException e,
    {required String? keyfile, required PassPhraseHint passPhrase}) {
  final ids = e.pendingEnrollmentIds;
  final holder =
      e.source == null ? 'This keyfile' : 'The keyfile at ${e.source}';
  final cancel =
      cancelCommand(e.atSign, keyfile: keyfile, passPhrase: passPhrase);
  return ids.length == 1
      ? [
          '$holder holds only a pending enrollment request for '
              '${e.atSign} (id ${clipForMessage(ids.single)}). Once it is '
              'approved, run the same at_activate enroll command again to '
              'finish it.',
          '  To give it up instead: $cancel',
        ]
      : [
          '$holder holds only pending enrollment requests for '
              '${e.atSign} (ids ${ids.map(clipForMessage).join(', ')}). Once '
              'one is approved, run the at_activate enroll command that made '
              'it again to finish it.',
          '  To give them up instead, one each time: $cancel',
        ];
}
