import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart';

/// A program that runs at_activate as its own with one command, `conveyor`,
/// added with `AtActivateCommand.inRun`, which writes `called` to the file
/// the `CONVEYOR_MARKER` variable names and answers 0. It says `started` on
/// standard error before it runs at_activate, and exits with at_activate's
/// code.
Future<void> main(List<String> args) async {
  final marker = File(Platform.environment['CONVEYOR_MARKER']!);
  stderr.writeln('started');
  exit(await AtActivate.main(args, program: 'conveyor_host', commands: [
    AtActivateCommand.inRun('conveyor', usage: 'Writes a marker.',
        run: (run) async {
      marker.writeAsStringSync('called');
      return 0;
    }),
  ]));
}
