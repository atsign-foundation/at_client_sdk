@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_auth/at_auth_io.dart' show FileAtKeysIo;
import 'package:test/test.dart';

import 'keyfile_helpers.dart';
import 'lifecycle_rig.dart';

/// A host program's `AtActivateCommand.inRun` command, which reads the
/// keyfile's pass phrase first with `AuthCliArgs.passPhraseIn`, run on a
/// keyfile that needs one with a standard input that is open and silent, then
/// interrupted.
///
/// Catalogue: features/at_client_cli/at_activate_run.feature
///
/// The program is `fixtures/at_activate_in_run_host.dart`, run in its own
/// process so that Ctrl-C reaches it as the user's would. Its command writes
/// `entered` to a marker file before the read and `read` after it. The control
/// runs it again with the pass phrase on its standard input, which it reads.
void main() {
  late Directory dir;
  late String keys;
  late File marker;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('in_run_interrupt_');
    keys = '${dir.path}/key.atKeys';
    marker = File('${dir.path}/marker');
    await FileAtKeysIo(filePath: (_) => keys, passPhrase: 'a pass phrase')
        .write(approvingAtSign, randomLegacyKeys());
  });

  tearDown(() => dir.deleteSync(recursive: true));

  /// The program, and a future that completes once it has said `started`.
  Future<(Process, Future<void>)> start() async {
    final program = await Process.start(
        Platform.resolvedExecutable,
        [
          'run',
          'test/fixtures/at_activate_in_run_host.dart',
          'conveyor', '-a', approvingAtSign, '-k', keys, //
          '-r', '127.0.0.1:1', '--pass-phrase-file', '-',
        ],
        environment: {'CONVEYOR_MARKER': marker.path});
    addTearDown(program.kill);
    final started = Completer<void>();
    program.stderr.transform(utf8.decoder).listen((text) {
      if (!started.isCompleted && text.contains('started')) {
        started.complete();
      }
    });
    unawaited(program.stdout.drain<void>());
    return (program, started.future);
  }

  /// Completes once the command has written `entered`, so it is in its read.
  Future<void> untilEntered() async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (!marker.existsSync() ||
        !marker.readAsStringSync().contains('entered')) {
      if (DateTime.now().isAfter(deadline)) fail('the command was not called');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  test(
      'An interrupt while a command reads the pass phrase first: the control, '
      'a pass phrase on standard input is read and the command goes on',
      () async {
    final (program, started) = await start();
    await started.timeout(const Duration(minutes: 2));
    await untilEntered();
    program.stdin.writeln('a pass phrase');
    await program.stdin.close();

    final exitCode = await program.exitCode.timeout(const Duration(minutes: 2));

    expect(exitCode, 0);
    expect(marker.readAsStringSync(), 'entered\nread\n',
        reason: 'the command read the pass phrase and went on');
  });

  /// Catalogue: features/at_client_cli/at_activate_run.feature
  test('An interrupt while a command reads the pass phrase first', () async {
    final (program, started) = await start();
    await started.timeout(const Duration(minutes: 2));
    await untilEntered();
    var exited = false;
    unawaited(program.exitCode.then((_) => exited = true));
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(exited, isFalse,
        reason: 'it is still waiting on the silent standard input');
    expect(marker.readAsStringSync(), 'entered\n',
        reason: 'the command is at its read');

    program.kill(ProcessSignal.sigint);
    final exitCode = await program.exitCode.timeout(
        const Duration(seconds: 10),
        onTimeout: () => fail('Ctrl-C ended it, and nothing else did'));

    expect(exitCode, -ProcessSignal.sigint.signalNumber,
        reason: 'Ctrl-C ended it, and nothing else did');
    expect(marker.readAsStringSync(), 'entered\n',
        reason: 'nothing in the command after the read ran');
  });
}
