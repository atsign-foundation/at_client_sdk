import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:at_client/at_client_io.dart' hide StringBuffer;
import 'package:at_client_cli/src/commands/auth_cli.dart' as auth_cli;
import 'package:at_demo_data/at_demo_data.dart';
import 'package:test/test.dart';

import 'utils/at_client_cache.dart';
import 'utils/lifecycle.dart';
import 'utils/test_keys_dir.dart';
import 'utils/virtualenv_ports.dart';

/// at_activate takes its secrets from a file or standard input, against a real
/// atServer: an enrolling process is handed its passcode on standard input and
/// is approved, and a command opens an encrypted keyfile with its pass phrase
/// read from a file.
///
/// ⚠️ One-shot server state: CRAM activation works once per atSign per
/// virtualenv, so `@device2` is this file's alone.
void main() {
  const atSign = '@device2';
  final masterKeysFilePath = testKeysFile(atSign);
  final passcode = _secret(6);
  final cliRoot = 'vip.ve.atsign.zone:$virtualenvRootPort';
  final children = <_Cli>[];

  setUpAll(() async {
    await activateThroughCli(
        atSign, _settings(masterKeysFilePath, cramSecret: cramKeyMap[atSign]));
    // NOTE: the static client cache is keyed on `(atSign, enrollmentId)`
    // alone; without this eviction the commands below run against the client
    // the activation left behind.
    await evictCachedAtClients();
    expect(
        await runCliCommand([
          'spp', '-s', passcode, //
          '-a', atSign, '-r', 'vip.ve.atsign.zone', //
          '-k', masterKeysFilePath,
        ]),
        0);
  });

  tearDown(() {
    for (final child in children) {
      child.kill();
    }
    children.clear();
  });

  test('enroll with the passcode on standard input is approved', () async {
    final keysFilePath = testKeysFile(atSign, suffix: 'passcode-on-stdin');
    final enroll = await _Cli.start([
      'enroll', //
      '-a', atSign, '-r', cliRoot, '-k', keysFilePath, //
      '-p', 'stdinapp', '-d', 'stdin-device', '-n', 'e2etest:rw', //
      '--passcode-file', '-',
    ]);
    children.add(enroll);
    enroll.stdin.writeln(passcode);
    await enroll.stdin.close();

    final enrollmentId =
        (await enroll.waitForLine(RegExp(r'^Enrollment ID: (\S+)'))).group(1)!;
    stdout.writeln('##CLI## enroll process is waiting on $enrollmentId');

    // The process is alive and waiting for the approval: read its command
    // line as the operating system shows it to every user of the machine.
    final shown = await _processArguments();
    final enrollLines =
        shown.where((line) => line.contains(keysFilePath)).toList();
    stdout.writeln('##CLI## ${enrollLines.length} process(es) name this '
        'enrollment\'s keyfile; the first reads: '
        '${enrollLines.isEmpty ? '(none)' : enrollLines.first}');
    expect(enrollLines, isNotEmpty,
        reason: 'positive control: the listing shows the enroll process');
    expect(enrollLines.any((line) => line.contains('--passcode-file')), true,
        reason: 'positive control: the listing shows the enroll arguments');
    expect(shown.where((line) => line.contains(passcode)), isEmpty,
        reason: 'no process on the machine has the passcode in its arguments');

    expect(
        await runCliCommand([
          'approve', //
          '-a', atSign, '-r', 'vip.ve.atsign.zone', //
          '-i', enrollmentId, '-k', masterKeysFilePath,
        ]),
        0);

    expect(await enroll.waitForExit(), 0,
        reason: 'enroll exits 0 once approved\n${enroll.output}');
    expect(enroll.stdoutText, isNot(contains(passcode)));
    expect(enroll.stderrText, isNot(contains(passcode)));

    expect(File(keysFilePath).existsSync(), true);
    await evictCachedAtClients();
    final client = await openClient(atSign, _settings(keysFilePath));
    try {
      expect(client.connection.current.isOnline, true,
          reason: 'the keyfile enroll wrote authenticates');
      expect(client.enrollmentId, enrollmentId);
    } finally {
      await client.stop();
    }
  }, timeout: Timeout(Duration(minutes: 5)));

  test('a command opens an encrypted keyfile with --pass-phrase-file',
      () async {
    final keysFilePath = testKeysFile(atSign, suffix: 'pass-phrase-file');
    final passPhrase = _secret(12);
    final settings = _settings(keysFilePath, passPhrase: passPhrase);

    // An encrypted keyfile of an activated atSign, made by an enrollment the
    // master approves; the pass phrase encrypts the file it writes.
    final pending = await Atsign(atSign).enroll(
        otp: passcode,
        app: 'ppapp',
        device: 'pass-phrase-device',
        namespaces: {'e2etest': 'rw', '__manage': 'rw'},
        keys: settings.keysFor(atSign),
        preference: settings.preference,
        lookUps: settings.lookUps,
        secondaryAddressFinder: settings.secondaryAddressFinder);
    expect(
        await runCliCommand([
          'approve', //
          '-a', atSign, '-r', 'vip.ve.atsign.zone', //
          '-i', pending.enrollmentId, '-k', masterKeysFilePath,
        ]),
        0);
    await pending.awaitApproval();
    await evictCachedAtClients();

    expect(File(keysFilePath).readAsStringSync(), isNot(contains(passPhrase)));
    final passPhraseFile = File('$testKeysDir${Platform.pathSeparator}'
        'pass-phrase-file.txt')
      ..writeAsStringSync('$passPhrase\n');

    final list = await _Cli.run([
      'list', //
      '-a', atSign, '-r', cliRoot, '-k', keysFilePath, //
      '--pass-phrase-file', passPhraseFile.path,
    ]);
    stdout.writeln('##CLI## list with --pass-phrase-file: exit '
        '${list.exitCode}\n${list.stdoutText}');
    expect(list.exitCode, 0, reason: list.output);
    expect(list.stdoutText, contains('Found '));
    expect(list.stdoutText, contains(pending.enrollmentId));
    expect(list.stdoutText, contains('ppapp'));
    expect(list.output, isNot(contains(passPhrase)));

    final control = await _Cli.run([
      'list', //
      '-a', atSign, '-r', cliRoot, '-k', keysFilePath,
    ]);
    stdout.writeln('##CLI## list with no pass phrase: exit '
        '${control.exitCode}\n${control.stderrText}');
    expect(control.exitCode, 1, reason: control.output);
    expect(control.stderrText, contains('-P'));
    expect(control.stderrText, contains('--pass-phrase-file'));
  }, timeout: Timeout(Duration(minutes: 5)));
}

/// [length] letters and digits, fresh each run, because the atServer keeps
/// what a passcode was set to.
String _secret(int length) {
  const alphabet = 'abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  final random = Random.secure();
  return String.fromCharCodes(Iterable.generate(
      length, (_) => alphabet.codeUnitAt(random.nextInt(alphabet.length))));
}

/// Every process's command line, one per line, as `ps` shows it.
Future<List<String>> _processArguments() async {
  final result = await Process.run('ps', ['-ax', '-o', 'pid=,args=']);
  expect(result.exitCode, 0, reason: '${result.stderr}');
  final lines = const LineSplitter().convert('${result.stdout}');
  expect(lines.length, greaterThan(10),
      reason: 'positive control: the process listing is not empty');
  return lines;
}

auth_cli.EnrollerSettings _settings(String atKeysFilePath,
        {String? cramSecret, String? passPhrase}) =>
    auth_cli.EnrollerSettings(
        vePreference(namespace: 'buzz', cramSecret: cramSecret),
        atKeysFilePath: atKeysFilePath,
        passPhrase: passPhrase);

/// One `at_activate` command in its own process, standard input open for the
/// test to write to.
class _Cli {
  _Cli._(this._process) {
    _subscriptions.add(_process.stdout
        .transform(utf8.decoder)
        .listen((chunk) => _take(chunk, stdoutBuffer, isStdout: true)));
    _subscriptions.add(_process.stderr
        .transform(utf8.decoder)
        .listen((chunk) => _take(chunk, stderrBuffer, isStdout: false)));
    _exit = _process.exitCode;
  }

  /// Starts at_activate with [args], named relative to this package's root.
  static Future<_Cli> start(List<String> args) async =>
      _Cli._(await Process.start(Platform.resolvedExecutable, [
        'run',
        '../../packages/at_client_cli/bin/at_activate.dart',
        ...args,
      ]));

  /// Runs at_activate with [args] and nothing on standard input, to its end.
  static Future<_Cli> run(List<String> args) async {
    final cli = await start(args);
    await cli.stdin.close();
    await cli.waitForExit();
    return cli;
  }

  final Process _process;
  late final Future<int> _exit;
  final List<StreamSubscription<String>> _subscriptions = [];
  final StringBuffer stdoutBuffer = StringBuffer();
  final StringBuffer stderrBuffer = StringBuffer();
  final List<({RegExp pattern, Completer<Match> found})> _waiting = [];
  int? _exitCode;

  IOSink get stdin => _process.stdin;

  String get stdoutText => stdoutBuffer.toString();

  String get stderrText => stderrBuffer.toString();

  String get output => 'stdout:\n$stdoutText\nstderr:\n$stderrText';

  /// The exit code, once [waitForExit] has seen it.
  int get exitCode => _exitCode!;

  void _take(String chunk, StringBuffer into, {required bool isStdout}) {
    into.write(chunk);
    (isStdout ? stdout : stderr).write(chunk);
    for (final waiter in List.of(_waiting)) {
      final match = RegExp(waiter.pattern.pattern, multiLine: true)
          .firstMatch(stdoutBuffer.toString());
      if (match != null) {
        _waiting.remove(waiter);
        waiter.found.complete(match);
      }
    }
  }

  /// The first match of [pattern] in a line this process writes to standard
  /// output, within [timeout].
  Future<Match> waitForLine(RegExp pattern,
      {Duration timeout = const Duration(minutes: 2)}) async {
    final found = Completer<Match>();
    _waiting.add((pattern: pattern, found: found));
    _take('', stdoutBuffer, isStdout: true);
    try {
      return await found.future.timeout(timeout);
    } on TimeoutException {
      kill();
      throw StateError('at_activate printed no line matching '
          '${pattern.pattern} within $timeout; it was killed.\n$output');
    }
  }

  /// Its exit code, within [timeout], after which it is killed.
  Future<int> waitForExit(
      {Duration timeout = const Duration(minutes: 2)}) async {
    try {
      return _exitCode = await _exit.timeout(timeout);
    } on TimeoutException {
      kill();
      throw StateError('at_activate did not exit within $timeout and was '
          'killed.\n$output');
    }
  }

  void kill() {
    if (_exitCode == null) _process.kill(ProcessSignal.sigkill);
  }
}
