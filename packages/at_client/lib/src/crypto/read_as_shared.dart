import 'package:at_commons/at_commons.dart';

/// [key], or, when another atSign owns it and it names no recipient, a copy
/// naming the atSign [me] returns as recipient: the record the atServer
/// serves that atSign for that read.
///
/// [me] is called only for a key that names a sharer and no recipient. The
/// copy carries [key]'s metadata, and [key] is not changed. Throws
/// [InvalidAtSignException] when such a key's sharer is not an atSign.
AtKey asReadBy(AtKey key, String Function() me) {
  final sharedBy = key.sharedBy;
  if (key.sharedWith.isNotNullOrEmpty || sharedBy.isNullOrEmpty) return key;
  final reader = me();
  if (sharedBy!.toAtsign() == reader.toAtsign()) return key;
  return AtKey()
    ..key = key.key
    ..namespace = key.namespace
    ..sharedBy = sharedBy
    ..sharedWith = reader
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
