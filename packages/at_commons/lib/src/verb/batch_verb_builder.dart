import 'dart:convert';

import 'batch/batch_request.dart';
import 'verb_builder.dart';

/// Builds the `batch` command that sends several commands to an atServer in
/// one request.
///
/// Each command is written as its builder built it, less the closing newline.
/// An atServer refuses an entry whose command holds a line feed.
class BatchVerbBuilder {
  /// The commands of the batch, sent with ids 1 onwards in this order.
  final List<VerbBuilder> commands;

  /// Whether the atServer is asked to run no command after the first that
  /// fails. It is for an atServer whose `info` lists
  /// `InfoFeature.batchAbortOnFailure`; one that does not refuses a batch that
  /// carries it.
  final bool abortOnFailure;

  /// A batch of [commands], which this builder does not check: the atServer
  /// refuses what a batch may not carry.
  BatchVerbBuilder(this.commands, {this.abortOnFailure = false});

  /// The `batch:` command, which is sent on an authenticated connection. Its
  /// reply is read with `BatchResponse.listFromReply`, giving the number of
  /// [commands] as `sent`.
  String buildCommand() {
    final entries = [
      for (var i = 0; i < commands.length; i++)
        BatchRequest(i + 1, _withoutClosingNewline(commands[i].buildCommand()))
    ];
    final flag = abortOnFailure ? 'abortOnFailure:' : '';
    return 'batch:$flag${jsonEncode(entries)}\n';
  }

  String _withoutClosingNewline(String command) => command.endsWith('\n')
      ? command.substring(0, command.length - 1)
      : command;
}
