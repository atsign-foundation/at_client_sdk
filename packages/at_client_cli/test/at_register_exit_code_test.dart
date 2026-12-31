import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// at_register's exit code, observed by running it against a registrar on the
/// loopback interface.
///
/// Catalogue: features/at_client_cli/at_register_exit_codes.feature
void main() {
  late Directory home;

  setUp(() => home =
      Directory.systemTemp.createTempSync('at_register_exit_code_test_'));
  tearDown(() => home.deleteSync(recursive: true));

  /// at_register run against the loopback registrar in [mode], with four
  /// verification codes on its stdin, or only [input] when that is given,
  /// [home] as its home directory and a registrar API key set.
  Future<({int exitCode, String stdout, String stderr})> runAtRegister(
      String mode,
      {String? input}) async {
    final process = await Process.start(Platform.resolvedExecutable,
        ['test/fixtures/at_register_against_loopback.dart', mode],
        environment: {'HOME': home.path, 'AT_REGISTRAR_API_KEY': 'app-key'});
    final stdout = process.stdout.transform(utf8.decoder).join();
    final stderr = process.stderr.transform(utf8.decoder).join();
    process.stdin.write(input ?? 'ABCD\n' * 4);
    await process.stdin.close();
    final exitCode = await process.exitCode.timeout(const Duration(seconds: 90),
        onTimeout: () {
      process.kill();
      return -1;
    });
    return (exitCode: exitCode, stdout: await stdout, stderr: await stderr);
  }

  test('An activation that fails after registration exits non-zero', () async {
    File('${home.path}/.atsign/keys/@registered_key.atKeys')
      ..createSync(recursive: true)
      ..writeAsStringSync('{}');

    final run = await runAtRegister('hands-over-cram');

    expect(run.stderr, contains('Keys file already exists'),
        reason: 'the premise: the atSign was registered and the activation '
            'after it failed');
    expect(run.exitCode, 1, reason: 'at_activate exits 1 for the same failure');
    expect(run.stderr, isNot(contains('no command was given')),
        reason: 'at_register names the at_activate command it runs');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('Three refused verification codes exit 5', () async {
    final run = await runAtRegister('refuses-codes');

    expect(
        'registrar served POST /api/app/v3/validate-person'
            .allMatches(run.stderr),
        hasLength(3),
        reason: 'the premise: the registrar refused three codes');
    expect(run.stderr, contains('maximum number of verification attempts'));
    expect('Enter your verification code'.allMatches(run.stdout), hasLength(3),
        reason: 'a fourth code would never be sent');
    expect(run.exitCode, 5);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('Input that ends at the verification code prompt exits 6', () async {
    final run = await runAtRegister('hands-over-cram', input: '');

    expect(run.stdout, contains('Enter your verification code'),
        reason: 'the premise: the run reached the verification code prompt');
    expect(
        run.stderr,
        contains(
            'The input ended before the verification code was entered.'));
    expect(run.stderr, isNot(contains('went wrong on our side')),
        reason: 'the input ending is not the registrar failing');
    expect(run.stderr, isNot(contains('#0')),
        reason: 'a message, not a stack trace');
    expect(run.stderr, isNot(contains('Unhandled exception')));
    expect(run.exitCode, 6);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
