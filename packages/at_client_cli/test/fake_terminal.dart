import 'dart:convert';
import 'dart:io';

import 'package:test/fake.dart';

/// A standard input for `IOOverrides.runZoned(..., stdin: () => fake)`: a
/// terminal or not, holding [input], that records each change of its echo
/// mode and each line read from it in [events].
///
/// With no terminal, nothing in a test run can reach the real standard
/// input and wait for a person at it.
class FakeStdin extends Fake implements Stdin {
  /// A standard input holding [input]; [hasTerminal] says whether it is a
  /// terminal, [cannotHide] makes setting its echo mode throw as a
  /// terminal that cannot hide what is typed does, and [noEchoMode] makes
  /// reading it throw as `/dev/null`, which reports itself a terminal, does.
  FakeStdin(
      {this.hasTerminal = false,
      String input = '',
      this.cannotHide = false,
      this.noEchoMode = false})
      : _lines = RegExp(r'[^\n]*\n|[^\n]+')
            .allMatches(input)
            .map((m) => m.group(0)!)
            .toList();

  @override
  final bool hasTerminal;

  /// Whether setting the echo mode throws a [StdinException].
  final bool cannotHide;

  /// Whether reading the echo mode throws a [StdinException].
  final bool noEchoMode;

  final List<String> _lines;
  bool _echoMode = true;

  /// What happened to it in order: `echo=false`, `echo=true`, and
  /// `read(echo=false)` or `read(echo=true)` for each line asked for.
  final List<String> events = [];

  /// How many lines were asked for.
  int get reads => events.where((e) => e.startsWith('read')).length;

  @override
  bool get echoMode {
    if (noEchoMode || !hasTerminal) {
      throw const StdinException('Error getting terminal echo mode');
    }
    return _echoMode;
  }

  @override
  set echoMode(bool value) {
    if (cannotHide) throw const StdinException('cannot set the echo mode');
    events.add('echo=$value');
    _echoMode = value;
  }

  @override
  bool lineMode = true;

  @override
  String? readLineSync(
      {Encoding encoding = systemEncoding, bool retainNewlines = false}) {
    events.add('read(echo=$_echoMode)');
    if (_lines.isEmpty) return null;
    final line = _lines.removeAt(0);
    if (retainNewlines) return line;
    return line.replaceFirst(RegExp(r'\r?\n$'), '');
  }
}

/// A standard output or error that keeps what is written to it.
class CapturedOutput implements Stdout {
  final List<String> _written = [];

  /// Everything written, in order, without colour codes or line redraws.
  String get text => _written
      .join()
      .replaceAll(RegExp(r'\x1b\[[0-9;]*[A-Za-z]'), '')
      .replaceAll('\r', '\n');

  @override
  void write(Object? object) => _written.add('$object');

  @override
  void writeln([Object? object = '']) => _written.add('$object\n');

  @override
  bool get hasTerminal => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
