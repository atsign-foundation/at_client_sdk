@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_auth/at_auth_io.dart' show FileAtKeysIo;
import 'package:test/test.dart';

import 'keyfile_helpers.dart';
import 'lifecycle_rig.dart';

/// A host program's `AtActivateCommand.inRun` command, run on a keyfile that
/// needs a pass phrase whose standard input is open and silent, then
/// interrupted.
///
/// Catalogue: features/at_client_cli/at_activate_run.feature
///
/// The program is `fixtures/at_activate_in_run_host.dart`, run in its own
/// process so that Ctrl-C reaches it as the user's would. The control runs it
/// again with the pass phrase on its standard input, which it reads and then
/// calls the command.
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
    final started = Completer<void>();
    program.stderr.transform(utf8.decoder).listen((text) {
      if (!started.isCompleted && text.contains('started')) {
        started.complete();
      }
    });
    unawaited(program.stdout.drain<void>());
    return (program, started.future);
  }

  test(
      'An interrupt while the pass phrase is read: the control, a pass phrase '
      'on standard input is read and the command called', () async {
    final (program, started) = await start();
    await started.timeout(const Duration(minutes: 2));
    program.stdin.writeln('a pass phrase');
    await program.stdin.close();

    final exitCode = await program.exitCode.timeout(const Duration(minutes: 2));

    expect(exitCode, 0);
    expect(marker.existsSync(), isTrue, reason: 'the command was called');
  });

  /// Catalogue: features/at_client_cli/at_activate_run.feature
  test('An interrupt while the pass phrase is read', () async {
    final (program, started) = await start();
    await started.timeout(const Duration(minutes: 2));
    var exited = false;
    unawaited(program.exitCode.then((_) => exited = true));
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(exited, isFalse,
        reason: 'it is still waiting on the silent standard input');
    expect(marker.existsSync(), isFalse, reason: 'the command is not called');

    program.kill(ProcessSignal.sigint);
    final exitCode =
        await program.exitCode.timeout(const Duration(seconds: 30));

    expect(exitCode, -ProcessSignal.sigint.signalNumber,
        reason: 'Ctrl-C ended it, and nothing else did');
    expect(marker.existsSync(), isFalse,
        reason: 'the command was never called');
  });
}
