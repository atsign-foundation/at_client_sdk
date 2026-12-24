import 'dart:convert';

import '../exception/at_exceptions.dart';
import 'batch/batch_request.dart';
import 'verb_builder.dart';

/// Builds the `batch` command that sends several commands to an atServer in
/// one request.
///
/// Each command is written as its builder built it, less the closing newline.
/// [buildCommand] refuses a command that holds any other line feed.
class BatchVerbBuilder {
  /// The commands of the batch, sent with ids 1 onwards in this order.
  final List<VerbBuilder> commands;

  /// Whether the atServer is asked to run no command after the first that
  /// fails. It is for an atServer whose `info` lists
  /// `InfoFeature.batchAbortOnFailure`; one that does not refuses a batch that
  /// carries it.
  final bool abortOnFailure;

  /// A batch of [commands]. This builder checks only that each command is one
  /// line, in [buildCommand]; the atServer refuses anything else a batch may
  /// not carry.
  BatchVerbBuilder(this.commands, {this.abortOnFailure = false});

  /// The `batch:` command, which is sent on an authenticated connection. Its
  /// reply is read with `BatchResponse.listFromReply`, giving the number of
  /// [commands] as `sent`.
  ///
  /// Throws [IllegalArgumentException] when a command holds a line feed before
  /// its closing newline. The message gives the entry's id, the line feed's
  /// offset and the command's length, and no part of the command.
  String buildCommand() {
    final entries = [
      for (var i = 0; i < commands.length; i++)
        BatchRequest(i + 1, _oneLine(i + 1, commands[i].buildCommand()))
    ];
    final flag = abortOnFailure ? 'abortOnFailure:' : '';
    return 'batch:$flag${jsonEncode(entries)}\n';
  }

  String _oneLine(int id, String built) {
    final command =
        built.endsWith('\n') ? built.substring(0, built.length - 1) : built;
    final lineFeed = command.indexOf('\n');
    if (lineFeed >= 0) {
      throw IllegalArgumentException('a batch entry is one line, and entry $id '
          'holds a line feed at offset $lineFeed of ${command.length}');
    }
    return command;
  }
}
