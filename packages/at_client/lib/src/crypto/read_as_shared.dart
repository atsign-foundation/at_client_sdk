import 'package:at_commons/at_commons.dart';

/// [key], or, when another atSign owns it and it names no recipient, a copy
/// naming [me] as recipient: the record the atServer serves [me] for that
/// read. [key] itself when [me] is null.
///
/// The copy carries [key]'s metadata, and [key] is not changed. Throws
/// [InvalidAtSignException] when such a key's sharer is not an atSign.
AtKey asReadBy(AtKey key, String? me) {
  final sharedBy = key.sharedBy;
  if (me == null ||
      key.sharedWith.isNotNullOrEmpty ||
      sharedBy.isNullOrEmpty ||
      sharedBy!.toAtsign() == me.toAtsign()) {
    return key;
  }
  return AtKey()
    ..key = key.key
    ..namespace = key.namespace
    ..sharedBy = sharedBy
    ..sharedWith = me
    ..metadata = key.metadata;
}

/// Whether [a] and [b] name the same atSign; false when either is absent or
/// not an atSign.
bool isSameAtsign(String? a, String? b) {
  if (a.isNullOrEmpty || b.isNullOrEmpty) return false;
  try {
    return a!.toAtsign() == b!.toAtsign();
  } on InvalidAtSignException {
    return false;
  }
}
