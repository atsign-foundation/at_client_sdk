import 'package:at_commons/at_commons.dart';
import 'package:at_utils/at_utils.dart';

final AtSignLogger _logger = AtSignLogger('keysSharedWith');

/// A new list of the names in [keys] of records shared with the Atsign
/// [sharedWith].
///
/// All of [keys] when [sharedWith] is null or empty and none, with a warning,
/// when it is not an Atsign; with [recipient], for names that carry none, all of
/// them when [sharedWith] is that Atsign and none otherwise.
List<String> keysSharedWith(List<String> keys, String? sharedWith,
    {Atsign? recipient}) {
  if (sharedWith == null || sharedWith.isEmpty) return List.of(keys);
  final Atsign atsign;
  try {
    atsign = sharedWith.toAtsign();
  } on InvalidAtSignException catch (e) {
    _logger.warning('Listing no keys: sharedWith "$sharedWith" is not an '
        'Atsign: ${e.message}');
    return [];
  }
  if (recipient != null) return recipient == atsign ? List.of(keys) : [];
  final prefix = '$atsign:';
  return keys.where((key) => key.toLowerCase().startsWith(prefix)).toList();
}
