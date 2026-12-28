import 'package:at_commons/at_commons.dart';
import 'package:at_utils/at_utils.dart';

final AtSignLogger _logger = AtSignLogger('keysSharedWith');

/// [text] as an Atsign, or null when it is not one.
Atsign? atsignOrNull(String text) {
  try {
    return text.toAtsign();
  } on InvalidAtSignException {
    return null;
  }
}

/// [sharedWith] as an Atsign, or null, with a warning, when it is not one.
Atsign? sharedWithAtsign(String sharedWith) {
  final atsign = atsignOrNull(sharedWith);
  if (atsign == null) {
    _logger.warning('Listing no keys: sharedWith is not an Atsign');
  }
  return atsign;
}

/// The names in [keys] of records shared with the Atsign [sharedWith].
///
/// [keys] itself, not a copy, when [sharedWith] is null or empty; otherwise a
/// new list, which is empty, with a warning, when [sharedWith] is not an Atsign.
List<String> keysSharedWith(List<String> keys, String? sharedWith) {
  if (sharedWith == null || sharedWith.isEmpty) return keys;
  final atsign = sharedWithAtsign(sharedWith);
  if (atsign == null) return [];
  final prefix = '$atsign:';
  return keys.where((key) => key.toLowerCase().startsWith(prefix)).toList();
}
