import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart';

/// A program that runs at_activate as its own with one command, `conveyor`,
/// added with `AtActivateCommand.inRun`. The command writes `entered` to the
/// file the `CONVEYOR_MARKER` variable names, reads the keyfile's pass phrase
/// with `AuthCliArgs.passPhraseIn` before anything else, writes `read` after
/// it, and answers 0. The program says `started` on standard error before it
/// runs at_activate, and exits with at_activate's code.
Future<void> main(List<String> args) async {
  final marker = File(Platform.environment['CONVEYOR_MARKER']!);
  stderr.writeln('started');
  exit(await AtActivate.main(args, program: 'conveyor_host', commands: [
    AtActivateCommand.inRun('conveyor', usage: 'Reads a pass phrase.',
        run: (run) async {
      marker.writeAsStringSync('entered\n');
      await AuthCliArgs.passPhraseIn(run.args);
      marker.writeAsStringSync('read\n', mode: FileMode.append);
      return 0;
    }),
  ]));
}
