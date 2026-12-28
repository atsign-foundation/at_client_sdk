import 'dart:convert';

import 'package:at_commons/at_commons.dart';

/// One entry of an atServer's reply to a `batch` command.
///
/// An atServer gives each command one entry, in the order sent. To find
/// whether a command that ran failed, test `response.isError`. In the reply
/// to a batch sent with `abortOnFailure`, every command after the first that
/// failed has a [skipped] entry; no other reply has one.
class BatchResponse {
  Response? response;
  int? id;

  /// Whether the command was not run because an earlier one failed.
  final bool skipped;

  /// The entry for command [id], which ran and was answered with [response].
  BatchResponse(this.id, this.response) : skipped = false;

  /// The entry for command [id], which was not run and so has no [response].
  BatchResponse.skipped(this.id) : skipped = true;

  /// Reads one entry, run or skipped, from its decoded [json].
  ///
  /// Throws [InvalidResponseException] for [json] that is not an object, an
  /// `id` that is not an integer or null, a `response` that is not an object or
  /// null, a response whose `data`, `error_code` or `error_message` is not
  /// text or null, and an entry that is not skipped and has no response. The
  /// exception says nothing about whether the entry's command ran.
  factory BatchResponse.fromJson(dynamic json) {
    if (json is! Map) {
      throw InvalidResponseException('batch reply entry is not an object');
    }
    final id = json['id'];
    if (id is! int?) {
      throw InvalidResponseException(
          'batch reply entry\'s id is not an integer');
    }
    final response = json['response'];
    if (response != null &&
        (response is! Map ||
            response['data'] is! String? ||
            response['error_code'] is! String? ||
            response['error_message'] is! String?)) {
      throw InvalidResponseException(
          'batch reply entry\'s response cannot be read');
    }
    if (json['skipped'] == true) {
      return BatchResponse.skipped(id);
    }
    if (response == null) {
      throw InvalidResponseException('batch reply entry $id has no response');
    }
    return BatchResponse(id, Response.fromJson(response));
  }

  /// The answer to each of the [sent] commands of a batch, read from the
  /// atServer's `data:` [reply], which holds one entry for each command, with
  /// ids 1 to [sent] in that order.
  ///
  /// A caller meets two answers:
  ///
  /// - [skipped], with no [response]: the command was not run;
  /// - a [response]: the command ran, and `isError` says whether it failed.
  ///
  /// Throws [InvalidResponseException] for a reply that is not JSON or not a
  /// list, that does not hold [sent] entries, that holds an entry
  /// [BatchResponse.fromJson] refuses, or whose ids are not 1 to [sent] in
  /// that order. A skipped entry is accepted at any position. The exception
  /// does not mean the commands were not run: the atServer may have run them.
  static List<BatchResponse> listFromReply(String reply, {required int sent}) {
    final Object? entries;
    try {
      entries = jsonDecode(reply.replaceFirst(RegExp('^data:'), ''));
    } on FormatException {
      throw _unreadable('not JSON');
    }
    if (entries is! List) {
      throw _unreadable('not a list');
    }
    if (entries.length != sent) {
      throw _unreadable('${entries.length} entries for $sent commands');
    }
    return [
      for (final (index, entry) in entries.indexed)
        _entryAt(index + 1, entry),
    ];
  }

  static BatchResponse _entryAt(int position, Object? json) {
    final BatchResponse entry;
    try {
      entry = BatchResponse.fromJson(json);
    } on InvalidResponseException catch (e) {
      throw _unreadable('entry $position: ${e.message}');
    }
    if (entry.id != position) {
      throw _unreadable('entry $position has id ${entry.id}');
    }
    return entry;
  }

  static InvalidResponseException _unreadable(String cause) =>
      InvalidResponseException('batch reply cannot be read ($cause); '
          'the atServer may have run its commands');

  /// The entry as it is written in the reply.
  Map toJson() => skipped
      ? {'id': id, 'skipped': true}
      : {'id': id, 'response': response!.toJson()};

  /// The entry's id, then its response or that it was skipped.
  @override
  String toString() {
    return skipped ? '$id, skipped' : '$id, $response';
  }
}
