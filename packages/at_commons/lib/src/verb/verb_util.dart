import 'dart:collection';

import 'package:at_commons/src/exception/at_exceptions.dart';
import 'package:at_commons/src/verb/update_expect.dart';

class VerbUtil {
  static const String newLineReplacePattern = '~NL~';
  static Iterable<RegExpMatch> _getMatches(RegExp regex, String command) {
    var matches = regex.allMatches(command);
    return matches;
  }

  static HashMap<String, String?> _processMatches(
      Iterable<RegExpMatch> matches) {
    var paramsMap = HashMap<String, String?>();
    for (var f in matches) {
      for (var name in f.groupNames) {
        var namedGroup = f.namedGroup(name);
        if (namedGroup != null) {
          paramsMap.putIfAbsent(name, () => f.namedGroup(name));
        }
      }
    }
    return paramsMap;
  }

  static HashMap<String, String?>? getVerbParam(String regex, String command) {
    var regExp = RegExp(regex);
    var regexMatches = _getMatches(regExp, command);
    if (regexMatches.isEmpty) {
      return null;
    }
    var verbParams = _processMatches(regexMatches);

    return verbParams;
  }

  /// Splits a `batch` [command], `batch[:abortOnFailure]:<list>`, into whether
  /// it carries the flag and the JSON text of its list.
  ///
  /// The flag is read in any letter case; `batch:` itself is not. The JSON
  /// is not decoded:
  /// `entriesJson` is whatever follows, so `batch:other:[]` gives `other:[]`,
  /// which is not a list. Throws [InvalidSyntaxException] when [command] does
  /// not start with `batch:`.
  static ({bool abortOnFailure, String entriesJson}) parseBatch(
      String command) {
    const verb = 'batch:';
    const flag = 'abortonfailure:';
    if (!command.startsWith(verb)) {
      throw InvalidSyntaxException('a batch command starts with batch:');
    }
    final abortOnFailure = _matchesAsciiFolded(command, verb.length, flag);
    final start = abortOnFailure ? verb.length + flag.length : verb.length;
    return (
      abortOnFailure: abortOnFailure,
      entriesJson: command.substring(start)
    );
  }

  /// Splits an `update` [command] into what it expects of the record, null
  /// when it carries no `expect`, and the command with that token taken out.
  ///
  /// `expect` is read only straight after `update:` or `update:nc:`, so one
  /// further on stays in the returned command, and `update:meta:` carries
  /// none. `expect`, `none` and `nc:` are read in any letter case; `update:`
  /// is not. Throws [InvalidSyntaxException] when [command] does not start
  /// with `update:`, when the token is neither `none` nor a version followed
  /// by `:`, or when `json:`, `meta:`, `nc:` or `expect:`, in any letter
  /// case, follows it.
  ///
  /// It reads the token's position and no key, so a reader that does not
  /// store a key under its own name (an atServer, for
  /// `privatekey:at_pkam_publickey`) refuses `expect` on it where it reads
  /// the key.
  static ({UpdateExpect? expect, String command}) parseUpdateExpect(
      String command) {
    const verb = 'update:';
    const noCommit = 'nc:';
    const token = 'expect:';
    if (!command.startsWith(verb)) {
      throw InvalidSyntaxException('an update command starts with update:');
    }
    final start = _matchesAsciiFolded(command, verb.length, noCommit)
        ? verb.length + noCommit.length
        : verb.length;
    if (!_matchesAsciiFolded(command, start, token)) {
      return (expect: null, command: command);
    }
    final valueStart = start + token.length;
    final valueEnd = command.indexOf(':', valueStart);
    if (valueEnd < 0) {
      throw InvalidSyntaxException('expect takes a value followed by a colon');
    }
    final expect = _readExpect(command.substring(valueStart, valueEnd));
    if (const ['json:', 'meta:', noCommit, token]
        .any((next) => _matchesAsciiFolded(command, valueEnd + 1, next))) {
      throw InvalidSyntaxException(
          'expect cannot be followed by json:, meta:, nc: or expect:');
    }
    return (
      expect: expect,
      command:
          command.substring(0, start) + command.substring(valueEnd + 1)
    );
  }

  static UpdateExpect _readExpect(String value) {
    if (value.length == 4 && _matchesAsciiFolded(value, 0, 'none')) {
      return const UpdateExpect.none();
    }
    if (value.isEmpty ||
        value.length > '${UpdateExpect.maxVersion}'.length ||
        (value.length > 1 && value.startsWith('0')) ||
        !value.codeUnits.every((unit) => unit >= 0x30 && unit <= 0x39)) {
      throw InvalidSyntaxException(
          'expect takes none, or a version from 0 to '
          '${UpdateExpect.maxVersion} with no leading zero');
    }
    return UpdateExpect.version(int.parse(value));
  }

  /// Folds only `A` to `Z`; [lowerCase] must hold no upper-case ASCII letter.
  static bool _matchesAsciiFolded(String text, int start, String lowerCase) {
    if (text.length - start < lowerCase.length) {
      return false;
    }
    for (var i = 0; i < lowerCase.length; i++) {
      var unit = text.codeUnitAt(start + i);
      if (unit >= 0x41 && unit <= 0x5A) {
        unit += 0x20;
      }
      if (unit != lowerCase.codeUnitAt(i)) {
        return false;
      }
    }
    return true;
  }

  static String? formatAtSign(String? atSign) {
    if (atSign != null && !atSign.startsWith('@')) {
      atSign = '@$atSign';
    }
    return atSign;
  }

  static String replaceNewline(String value) {
    return value.replaceAll('\n', newLineReplacePattern);
  }

  static String getFormattedValue(String value) {
    return value.replaceAll(newLineReplacePattern, '\n');
  }

  /// Formats [dt] as an ISO 8601 UTC string with exactly six fractional-second
  /// digits, e.g. `2026-05-05T11:59:44.123456Z`. The wire grammar for
  /// timestamp metadata fields (cAt/uAt/eAt/aAt/dAt) accepts this shape;
  /// `DateTime.toIso8601String()` is not used directly because it emits a
  /// variable number of fractional digits depending on whether the source
  /// value carries microseconds.
  static String formatIso8601Micros(DateTime dt) {
    final utc = dt.toUtc();
    final y = utc.year.toString().padLeft(4, '0');
    final mo = utc.month.toString().padLeft(2, '0');
    final d = utc.day.toString().padLeft(2, '0');
    final h = utc.hour.toString().padLeft(2, '0');
    final mi = utc.minute.toString().padLeft(2, '0');
    final s = utc.second.toString().padLeft(2, '0');
    final us =
        (utc.millisecond * 1000 + utc.microsecond).toString().padLeft(6, '0');
    return '$y-$mo-${d}T$h:$mi:$s.${us}Z';
  }

  /// The `ttln`, `eAtn` and `eph` fields a notification command carries, in
  /// grammar order.
  ///
  /// Throws [ArgumentError] when [ttln] and [expiresAt] are both set, since two
  /// expiries are ambiguous, or when [ephemeral] comes with a [ttr] or [ccd],
  /// which would make the recipient's atServer persist a cached record, or
  /// with [isDelete], which would remove one: an ephemeral notification is an
  /// update.
  static String notificationLifetime(
      {int? ttln,
      DateTime? expiresAt,
      bool ephemeral = false,
      int? ttr,
      bool? ccd,
      bool isDelete = false}) {
    if (ttln != null && expiresAt != null) {
      throw ArgumentError('a notification carries ttln or eAtn, not both');
    }
    if (ephemeral && (ttr != null || ccd != null)) {
      throw ArgumentError('an ephemeral notification cannot carry ttr or ccd');
    }
    if (ephemeral && isDelete) {
      throw ArgumentError('an ephemeral notification cannot be a delete');
    }
    final sb = StringBuffer();
    if (ttln != null) {
      sb.write(':ttln:$ttln');
    }
    if (expiresAt != null) {
      sb.write(':eAtn:${formatIso8601Micros(expiresAt)}');
    }
    if (ephemeral) {
      sb.write(':eph');
    }
    return sb.toString();
  }
}
