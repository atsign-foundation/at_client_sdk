import 'package:at_commons/at_commons.dart';
import 'package:at_utils/at_utils.dart';

final AtSignLogger _logger = AtSignLogger('keysSharedWith');

/// The names in [keys] of records shared with the Atsign [sharedWith].
///
/// All of [keys] when [sharedWith] is null or empty; none, with a warning, when
/// it is not an Atsign.
List<String> keysSharedWith(List<String> keys, String? sharedWith) {
  if (sharedWith == null || sharedWith.isEmpty || keys.isEmpty) return keys;
  final String prefix;
  try {
    prefix = '${sharedWith.toAtsign()}:';
  } on InvalidAtSignException catch (e) {
    _logger.warning('Listing no keys: sharedWith "$sharedWith" is not an '
        'Atsign: ${e.message}');
    return [];
  }
  return keys.where((key) => key.startsWith(prefix)).toList();
}
