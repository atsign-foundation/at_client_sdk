import 'package:at_commons/at_commons.dart';

/// One entry of an atServer's reply to a `batch` command.
///
/// An atServer that lists `InfoFeature.batchAbortOnFailure` gives each
/// command one entry, in the order sent. A command failed when its
/// [response] has an error code. In the reply to a batch sent with
/// `abortOnFailure`, every command after the first that failed has a
/// [skipped] entry; no other reply has one.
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
  /// Throws [InvalidResponseException] for an entry that is not skipped and
  /// has no response, which says nothing about whether its command ran.
  factory BatchResponse.fromJson(dynamic json) {
    final id = json['id'] as int?;
    if (json['skipped'] == true) {
      return BatchResponse.skipped(id);
    }
    final response = json['response'];
    if (response == null) {
      throw InvalidResponseException('batch reply entry $id has no response');
    }
    return BatchResponse(id, Response.fromJson(response));
  }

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
