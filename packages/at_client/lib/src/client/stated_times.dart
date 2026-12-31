import 'package:at_commons/at_commons.dart';

/// What a write of [given] states, [call] being the instant it was asked for:
/// a copy of [given] in which
///
/// - `updatedAt` is [call] and `createdAt` is null: only the write that
///   creates a record states when it was created;
/// - an `availableAt` stands, with the `ttb` it comes to (0 if not ahead), and
///   a `ttb` above 0 alone becomes an `availableAt`;
/// - an `expiresAt` stands, with the `ttl` it comes to from the later of [call]
///   and the start, and a `ttl` above 0 alone becomes an `expiresAt` counted
///   from there;
/// - a `ttl` or `ttb` of 0 alone stays, and nothing is stated for a time not
///   named.
///
/// Throws [AtKeyException] when `expiresAt` is not after [call] or not after
/// the start, when `expiresAt` or `availableAt` is after the year 9999, or when
/// a `ttl` or `ttb` it counts from would end after it.
Metadata statedMetadata(Metadata given, DateTime call) {
  final stated = given.copy()
    ..createdAt = null
    ..updatedAt = call;
  _refuseAfterLastYear(given.availableAt, 'availableAt');
  _refuseAfterLastYear(given.expiresAt, 'expiresAt');
  final ttb = given.ttb ?? 0;
  if (given.availableAt case final start?) {
    final delay = start.difference(call).inMilliseconds;
    stated.ttb = delay > 0 ? delay : 0;
  } else if (ttb > 0) {
    stated.availableAt = _after(call, ttb, 'ttb');
  }

  final start = stated.availableAt;
  final from = start != null && start.isAfter(call) ? start : call;
  final ttl = given.ttl ?? 0;
  if (given.expiresAt case final expiry?) {
    if (!expiry.isAfter(call)) {
      throw _refusal('Invalid expiresAt value: $expiry. It has passed; call '
          'expireAt with a later time, or neverExpire');
    }
    if (!expiry.isAfter(from)) {
      throw _refusal('Invalid expiresAt value: $expiry. It is not after the '
          'start, $from; call expireAt with a later time, or neverExpire');
    }
    stated.ttl = expiry.difference(from).inMilliseconds;
  } else if (ttl > 0) {
    stated.expiresAt = _after(from, ttl, 'ttl');
  }
  return stated;
}

/// The last instant a write states: an `update` holds a four-digit year.
final DateTime _lastStatable =
    DateTime.utc(9999, DateTime.december, 31, 23, 59, 59, 999);

/// [from] moved on by [millis], the [field] a caller gave.
DateTime _after(DateTime from, int millis, String field) {
  // NOTE: compared as milliseconds, before any arithmetic that could wrap.
  if (millis > _lastStatable.difference(from).inMilliseconds) {
    throw _refusal(
        'Invalid $field value: $millis. It ends after the year 9999');
  }
  return from.add(Duration(milliseconds: millis));
}

/// Refuses a [time] a caller gave as [field] that is after the year 9999.
void _refuseAfterLastYear(DateTime? time, String field) {
  if (time != null && time.toUtc().year > _lastStatable.year) {
    throw _refusal('Invalid $field value: $time. It is after the year 9999');
  }
}

AtKeyException _refusal(String message) => AtKeyException(message,
    intent: Intent.validateKey,
    exceptionScenario: ExceptionScenario.invalidMetadataProvided);

/// [asked] as a write is given it, with [stated]'s times, so that the caller's
/// own stay as they were. It is written under the name [asked] gives itself
/// when this is made, whatever its type.
class CarriedKey extends AtKey {
  CarriedKey(this.asked, Metadata stated) : _name = asked.toString() {
    key = asked.key;
    namespace = asked.namespace;
    sharedBy = asked.sharedBy;
    metadata = asked.metadata.copy()
      ..ttl = stated.ttl
      ..ttb = stated.ttb
      ..expiresAt = stated.expiresAt
      ..availableAt = stated.availableAt
      ..createdAt = stated.createdAt
      ..updatedAt = stated.updatedAt;
    sharedWith = asked.sharedWith;
    isLocal = asked.isLocal;
    isRef = asked.isRef;
  }

  /// The key the write was asked with.
  final AtKey asked;

  final String _name;

  @override
  String toString() => _name;
}
