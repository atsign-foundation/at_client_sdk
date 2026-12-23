/// What an `update` expects of the record it writes, sent as its `expect`
/// token.
class UpdateExpect {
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

  /// The token's value as it is sent: `none`, or the version's digits.
  String toWire() => version?.toString() ?? 'none';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is UpdateExpect &&
          runtimeType == other.runtimeType &&
          version == other.version;

  @override
  int get hashCode => version.hashCode;

  @override
  String toString() => 'UpdateExpect{${toWire()}}';
}
