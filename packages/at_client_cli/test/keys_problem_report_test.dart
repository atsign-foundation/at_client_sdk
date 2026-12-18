import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_client_cli/src/util/keys_problem.dart';
import 'package:test/test.dart';

/// The one message `reportKeysProblem` writes for keys holding pending
/// enrollment requests or no credential.
void main() {
  const atSign = '@alice';

  /// The lines [report] writes to stderr, without colour or blank lines.
  List<String> stderrOf(void Function() report) {
    final err = _Captured();
    IOOverrides.runZoned(report, stderr: () => err);
    return err.text
        .replaceAll(RegExp(r'\x1b\[[0-9;]*[A-Za-z]'), '')
        .split('\n')
        .where((line) => line.isNotEmpty)
        .toList();
  }

  group('Given keys holding only pending enrollment requests', () {
    test(
        'when one is reported, then the report names its id in the singular '
        'and says to run the same enroll command again once it is approved',
        () {
      final lines = stderrOf(() => reportKeysProblem(
          AtEnrollmentPendingException(atSign, ['e-1']),
          absentHint: const [],
          keyfile: null,
          passPhrase: PassPhraseHint.none));

      expect(lines, [
        'This keyfile holds only a pending enrollment request for $atSign '
            '(id e-1). Once it is approved, run the same at_activate enroll '
            'command again to finish it.',
        '  To give it up instead: at_activate cancel -a $atSign -k <keyfile>',
        keysProblemFooter,
      ]);
    });

    test(
        'when two are reported, then the report names both ids in the plural '
        'and says to run the enroll command that made one again once it is '
        'approved', () {
      final lines = stderrOf(() => reportKeysProblem(
          AtEnrollmentPendingException(atSign, ['e-1', 'e-2']),
          absentHint: const [],
          keyfile: null,
          passPhrase: PassPhraseHint.none));

      expect(lines, [
        'This keyfile holds only pending enrollment requests for $atSign '
            '(ids e-1, e-2). Once one is approved, run the at_activate enroll '
            'command that made it again to finish it.',
        '  To give them up instead, one each time: at_activate cancel -a '
            '$atSign -k <keyfile>',
        keysProblemFooter,
      ]);
    });

    test('when two are reported with their keyfile, then the report names it',
        () {
      final lines = stderrOf(() => reportKeysProblem(
          AtEnrollmentPendingException(atSign, ['e-1', 'e-2'],
              source: '/keys/alice.atKeys'),
          absentHint: const [],
          keyfile: '/keys/alice.atKeys',
          passPhrase: PassPhraseHint.none));

      expect(lines, [
        'The keyfile at /keys/alice.atKeys holds only pending enrollment '
            'requests for $atSign (ids e-1, e-2). Once one is approved, run '
            'the at_activate enroll command that made it again to finish it.',
        '  To give them up instead, one each time: at_activate cancel -a '
            '$atSign -k /keys/alice.atKeys',
        keysProblemFooter,
      ]);
    });
  });

  group('Given the keyfile a program used, and whether it was given -P', () {
    test(
        'when a passphrase was given, then the at_activate cancel command '
        'the report names carries -P <passphrase>, never the passphrase', () {
      final lines = stderrOf(() => reportKeysProblem(
          AtEnrollmentPendingException(atSign, ['e-1'],
              source: '/keys/alice.atKeys'),
          absentHint: const [],
          keyfile: '/keys/alice.atKeys',
          passPhrase: PassPhraseHint.option));

      expect(
          lines,
          contains('  To give it up instead: at_activate cancel -a $atSign -k '
              '/keys/alice.atKeys -P <passphrase>'),
          reason: 'the command carries -P and the placeholder');
    });

    test(
        'when its path holds only characters no shell treats specially, then '
        'the command names it unquoted, on POSIX shells and on Windows', () {
      expect(
          cancelCommand(atSign,
              keyfile: '/keys/@alice_key.atKeys',
              passPhrase: PassPhraseHint.none,
              windows: false),
          'at_activate cancel -a $atSign -k /keys/@alice_key.atKeys',
          reason: 'on a POSIX shell the path is as it is');
      expect(
          cancelCommand(atSign,
              keyfile: r'C:\keys\@alice_key.atKeys',
              passPhrase: PassPhraseHint.none,
              windows: true),
          r'at_activate cancel -a @alice -k C:\keys\@alice_key.atKeys',
          reason: 'on Windows the path is as it is');
    });

    test(
        'when its path holds a space and a single quote, then a POSIX shell '
        'is given it in single quotes, the quote closed, escaped and reopened',
        () {
      expect(
          cancelCommand(atSign,
              keyfile: "/keys/it's mine/@alice_key.atKeys",
              passPhrase: PassPhraseHint.none,
              windows: false),
          "at_activate cancel -a $atSign -k "
          r"'/keys/it'\''s mine/@alice_key.atKeys'",
          reason: 'single quotes, with the quote written as a shell reads it');
    });

    test(
        'when its path holds a space, then Windows is given it in double '
        'quotes', () {
      expect(
          cancelCommand(atSign,
              keyfile: r'C:\my keys\@alice_key.atKeys',
              passPhrase: PassPhraseHint.option,
              windows: true),
          r'at_activate cancel -a @alice -k "C:\my keys\@alice_key.atKeys" '
          '-P <passphrase>',
          reason: 'double quotes, as cmd.exe takes them');
    });
  });

  group('Given keys holding no credential', () {
    test('when reported with their keyfile, then the report names it', () {
      final lines = stderrOf(() => reportKeysProblem(
          AtNoCredentialException(atSign, source: '/keys/alice.atKeys'),
          absentHint: const [],
          keyfile: '/keys/alice.atKeys',
          passPhrase: PassPhraseHint.none));

      expect(lines, [
        'The keyfile at /keys/alice.atKeys holds no credential for $atSign: '
            'its enrollment was denied, cancelled or expired, or never '
            'completed. Enroll this machine again.',
        keysProblemFooter,
      ]);
    });

    test('when reported with no keyfile, then the report gives its message',
        () {
      final noCredential = AtNoCredentialException(atSign);

      final lines = stderrOf(() => reportKeysProblem(noCredential,
          absentHint: const [], keyfile: null, passPhrase: PassPhraseHint.none));

      expect(lines, [noCredential.message, keysProblemFooter]);
    });
  });

  group('Given a passphrase-protected keyfile that could not be read', () {
    const keyfile = '/keys/alice.atKeys';

    test('when its passphrase was refused, then the report says to pass it',
        () {
      final lines = stderrOf(() => reportKeysProblem(
          AtKeysUnusableException.unreadable(atSign,
              source: keyfile,
              error: AtKeysPassphraseException(
                  'Failed to decrypt atKeys file - passphrase may be '
                  'incorrect')),
          absentHint: const [],
          keyfile: keyfile,
          passPhrase: PassPhraseHint.none));

      expect(lines, [
        'Could not read the keys for $atSign at $keyfile: the passphrase is '
            'wrong or missing.',
        '  If the keyfile has a passphrase, give it with -P or '
            '--pass-phrase-file.',
        keysProblemFooter,
      ]);
    });

    test(
        'when it declares an envelope version this build has no code for, '
        'then the report gives that reason and does not blame the passphrase',
        () {
      final unusable = AtKeysUnusableException.unreadable(atSign,
          source: keyfile,
          error: AtDecryptionException('this atKeys file declares an envelope '
              'version this build has no code for'));

      final lines = stderrOf(() => reportKeysProblem(unusable,
          absentHint: const [], keyfile: keyfile, passPhrase: PassPhraseHint.none));

      expect(lines, [unusable.message, keysProblemFooter]);
      expect(lines.first, contains('envelope version this build has no code'));
      expect(lines.join('\n'), isNot(contains('passphrase')));
    });
  });
}

/// Collects what is written to it, for a test to read.
class _Captured implements Stdout {
  final List<String> written = [];

  String get text => written.join();

  @override
  void write(Object? object) => written.add('$object');

  @override
  void writeln([Object? object = '']) => written.add('$object\n');

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
