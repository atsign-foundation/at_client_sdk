/// What an `update` expects of the record it writes, sent as its `expect`
/// token: that there is no record, or that the record is at a version.
///
/// A record's version is the atServer's count of its writes, and the
/// version to expect is the one the atServer returned for the record: a
/// copy held anywhere else, a client's own store included, counts its own
/// writes. It is 0 when the record is created, and every write of its
/// value or its metadata adds one. A record that is deleted, or that
/// expires, and is written again starts at 0, so an expected version holds
/// for whichever record is under the key at that version; a record that
/// expires, such as a lease, is taken with [UpdateExpect.none] every time.
final class UpdateExpect {
  /// The largest version that can be expected: 15 digits.
  static const int maxVersion = 999999999999999;

  /// The expected version, or null when no record is expected.
  final int? version;

  /// Expects that no record is stored under the key.
  const UpdateExpect.none() : version = null;

  /// Expects the record to be at [version].
  ///
  /// Throws [ArgumentError] when [version] is negative or above [maxVersion].
  UpdateExpect.version(int version) : version = _checked(version);

  static int _checked(int version) {
    if (version < 0 || version > maxVersion) {
      throw ArgumentError.value(
          version, 'version', 'must be from 0 to $maxVersion');
    }
    return version;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is UpdateExpect && version == other.version;

  @override
  int get hashCode => version.hashCode;

  @override
  String toString() => 'UpdateExpect{${version ?? 'none'}}';
}
