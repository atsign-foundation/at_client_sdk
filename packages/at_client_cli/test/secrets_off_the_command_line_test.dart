import 'dart:async';
import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_client_cli/src/commands/auth_cli.dart'
    show
        EnrollerSettings,
        enrolDevice,
        enrollerSettingsFrom,
        onboard,
        setSpp,
        wrappedMain;
import 'package:at_client_cli/src/register/onboarding_util.dart'
    show OnboardingUtil, VerificationCodeInputEndedException;
import 'package:at_client_cli/src/util/keys_problem.dart' show PassPhraseHint;
import 'package:at_client_cli/src/util/secret_input.dart'
    show readSecret, sppSecret;
import 'package:at_commons/at_builders.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'fake_terminal.dart';
import 'keyfile_helpers.dart';
import 'lifecycle_rig.dart';

/// The character an atSign starts with, so that no atSign is spelt out whole.
const at = '@';

class _FakeVerbBuilder extends Fake implements VerbBuilder {}

class _MockAtClient extends Mock implements AtClient {}

/// What the mocked client's `setSPP` throws once it has recorded the
/// passcode, since `AtResponse` is not public.
class _AskedToSet implements Exception {}

/// at_activate and CLIBase take the enrollment passcode, the semi-permanent
/// passcode, the CRAM secret and an atKeys file's pass phrase from a file,
/// standard input or a hidden prompt.
///
/// Catalogue: features/at_client_cli/secrets_off_the_command_line.feature
///
/// at_activate runs in this process. Its standard input is a [FakeStdin]
/// that is a terminal or not as the test says and records the echo mode at
/// each read, and its atDirectory is a loopback port that counts the
/// connections made to it, so a command that sends anything fails a test
/// that says it sends nothing. The atServer an enrollment request goes to is
/// a mocked lookup answering by verb.
void main() {
  const atSign = approvingAtSign;
  late Directory dir;
  late String keysPath;
  late ServerSocket atDirectory;
  var connections = 0;

  setUpAll(() => registerFallbackValue(_FakeVerbBuilder()));

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('secrets_off_command_line_');
    keysPath = '${dir.path}/keys/${atSign}_key.atKeys';
    connections = 0;
    atDirectory = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    atDirectory.listen((socket) {
      connections++;
      socket.destroy();
    });
  });

  tearDown(() async {
    for (final client
        in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
      await client.stop();
    }
    AtClientImpl.atClientInstanceMap.clear();
    AtClientManager.getInstance().reset();
    await atDirectory.close();
    dir.deleteSync(recursive: true);
  });

  /// at_activate run with [args] over [atLookUp], with [input] as its
  /// standard input: its exit code and what it wrote to stdout and stderr.
  Future<({int code, String out, String err})> atActivate(
      List<String> args, FakeStdin input,
      {MockAtLookupImpl? atLookUp}) async {
    final out = CapturedOutput();
    final err = CapturedOutput();
    final code = await IOOverrides.runZoned(
        () => wrappedMain(args,
            program: 'at_activate', programVersion: null, atLookUp: atLookUp),
        stdin: () => input,
        stdout: () => out,
        stderr: () => err);
    return (code: code, out: out.text, err: err.text);
  }

  /// The enroll command line for [atSign] on [keysPath], with [extra].
  List<String> enrollArgs([List<String> extra = const []]) => [
        'enroll', '-a', atSign, '-k', keysPath, //
        '-r', '127.0.0.1:${atDirectory.port}',
        '--posture', 'legacy',
        '-p', 'wavi', '-d', 'phone', '-n', 'wavi:rw',
        ...extra,
      ];

  /// A mocked atServer that approves the request it is sent at once.
  ({MockAtLookupImpl lookUp, List<String> sent}) approvingServer(
          {List<String>? wrapped}) =>
      approvingAtServer(decide: (_) async => true, wrapped: wrapped ?? []);

  /// The enrollment requests [server] was sent.
  List<String> enrollmentRequests(
          ({MockAtLookupImpl lookUp, List<String> sent}) server) =>
      server.sent.where((c) => c.startsWith('enroll:')).toList();

  /// A keyfile holding a request still waiting on approval, as a run that
  /// gave up waiting leaves it; the symmetric key the request wrapped.
  Future<List<String>> pendingKeyfile({String? passPhrase}) async {
    final wrapped = await fileRequest(
        keysPath: keysPath, rootPort: atDirectory.port, namespace: 'wavi');
    if (passPhrase != null) {
      final keys = FileAtKeysIo(filePath: (_) => keysPath);
      final held = await keys.read(atSign);
      File(keysPath).deleteSync();
      await FileAtKeysIo(filePath: (_) => keysPath, passPhrase: passPhrase)
          .write(atSign, held);
    }
    return wrapped;
  }

  group('Enrollment passcode', () {
    test('a passcode piped on standard input sends the request', () async {
      final server = approvingServer();
      final args = enrollArgs(['--passcode-file', '-']);
      final input = FakeStdin(input: 'ABC123\n');

      final run = await atActivate(args, input, atLookUp: server.lookUp);

      expect(run.code, 0, reason: run.err);
      final requests = enrollmentRequests(server);
      expect(requests, hasLength(1),
          reason: 'the control: one request was sent');
      expect(requests.single, contains('"otp":"ABC123"'),
          reason: 'the request carries the passcode, with no newline after');
      expect(args, isNot(contains('ABC123')),
          reason: 'the passcode is not among the command\'s arguments');
      expect(input.events, ['read(echo=true)', 'read(echo=true)'],
          reason: 'standard input was read to its end, and not prompted at');
    });

    test('a passcode in a file sends the request', () async {
      final file = File('${dir.path}/passcode')..writeAsStringSync('XYZ789\n');
      final server = approvingServer();

      final run = await atActivate(
          enrollArgs(['--passcode-file', file.path]), FakeStdin(),
          atLookUp: server.lookUp);

      expect(run.code, 0, reason: run.err);
      final requests = enrollmentRequests(server);
      expect(requests, hasLength(1));
      expect(requests.single, contains('"otp":"XYZ789"'),
          reason: 'the passcode, without the newline');
    });

    test('a resumed request needs no passcode', () async {
      final wrapped = await pendingKeyfile();
      final server = approvingServer(wrapped: wrapped);
      final input = FakeStdin(hasTerminal: true);

      final run =
          await atActivate(enrollArgs(), input, atLookUp: server.lookUp);

      expect(run.code, 0, reason: run.err);
      expect(enrollmentRequests(server), isEmpty,
          reason: 'it went on waiting for the request the keyfile holds');
      expect(server.sent.where((c) => c.startsWith('keys:get:')), isNotEmpty,
          reason: 'the control: it collected the approval of that request');
      expect(input.events, isEmpty,
          reason: 'the terminal was neither asked nor read');
      expect(run.err, isNot(contains('Enter the')));
    });

    test(
        'a new request with no passcode and no terminal is refused before '
        'anything is sent', () async {
      final server = approvingServer();
      final input = FakeStdin();

      final run =
          await atActivate(enrollArgs(), input, atLookUp: server.lookUp);

      expect(run.code, 1);
      expect(run.err, contains('-s'));
      expect(run.err, contains('--passcode-file'));
      expect(run.err, contains('No passcode was given'),
          reason: 'the control: the refusal is the passcode\'s');
      expect(enrollmentRequests(server), isEmpty);
      expect(server.sent, isEmpty, reason: 'nothing at all was sent');
      expect(connections, 0);
      expect(File(keysPath).existsSync(), isFalse);
      expect(input.events, isEmpty);
    });

    test(
        'a new request at a terminal asks for the passcode with the input '
        'hidden', () async {
      final server = approvingServer();
      final input = FakeStdin(hasTerminal: true, input: 'TYPED1\n');

      final run =
          await atActivate(enrollArgs(), input, atLookUp: server.lookUp);

      expect(run.code, 0, reason: run.err);
      expect(input.events, ['echo=false', 'read(echo=false)', 'echo=true'],
          reason: 'echo was off for the read, and is back on after it');
      expect(run.err,
          contains('Enter the passcode for $atSign (it will not be shown): '));
      expect('${run.out}${run.err}', isNot(contains('TYPED1')),
          reason: 'what was typed is not shown');
      final requests = enrollmentRequests(server);
      expect(requests, hasLength(1));
      expect(requests.single, contains('"otp":"TYPED1"'),
          reason: 'the request carries what was typed');
    });

    test('a passcode given two ways is refused', () async {
      final file = File('${dir.path}/passcode')..writeAsStringSync('XYZ789\n');
      final server = approvingServer();

      final run = await atActivate(
          enrollArgs(['-s', 'ABC123', '--passcode-file', file.path]),
          FakeStdin(),
          atLookUp: server.lookUp);

      expect(run.code, 1);
      expect(run.err, contains('The passcode was given twice'));
      expect(server.sent, isEmpty, reason: 'nothing was sent');
      expect(connections, 0);
    });

    test('an empty passcode file is refused', () async {
      for (final content in ['', '\n']) {
        final file = File('${dir.path}/passcode')..writeAsStringSync(content);
        final server = approvingServer();

        final run = await atActivate(
            enrollArgs(['--passcode-file', file.path]), FakeStdin(),
            atLookUp: server.lookUp);

        final given =
            'a file holding ${content.isEmpty ? 'nothing' : 'a newline'}';
        expect(run.code, 1, reason: given);
        expect(run.err, contains('${file.path} holds no passcode'),
            reason: given);
        expect(server.sent, isEmpty, reason: '$given: nothing was sent');
      }
    });
  });

  group('Pass phrase of an atKeys file', () {
    const phrase = 'correct horse battery';

    /// An encrypted atKeys file for [atSign] at [keysPath], and a target
    /// for `decrypt` to write.
    Future<String> encryptedKeyfile(AtKeys keys) async {
      await FileAtKeysIo(filePath: (_) => keysPath, passPhrase: phrase)
          .write(atSign, keys);
      return '${dir.path}/decrypted.atKeys';
    }

    List<String> decryptArgs(String target, [List<String> extra = const []]) =>
        [
          'decrypt', '-a', atSign, '-k', keysPath, '-t', target, //
          '-r', '127.0.0.1:${atDirectory.port}',
          ...extra,
        ];

    /// Whether the keys at [target] are [keys].
    Future<void> expectKeysAt(String target, AtKeys keys) async {
      final opened = await FileAtKeysIo(filePath: (_) => target).read(atSign);
      expect(opened.encryptionKeyPair!.atPrivateKey.privateKey,
          keys.encryptionKeyPair!.atPrivateKey.privateKey);
    }

    test('a pass phrase piped on standard input opens an encrypted keyfile',
        () async {
      final keys = randomLegacyKeys();
      final target = await encryptedKeyfile(keys);
      final input = FakeStdin(input: '$phrase\n');

      final run = await atActivate(
          decryptArgs(target, ['--pass-phrase-file', '-']), input);

      expect(run.code, 0, reason: run.err);
      await expectKeysAt(target, keys);
    });

    test('a CLIBase program takes its pass phrase from a file', () async {
      const clientAtSign = '${at}clipassphrase';
      await FileAtKeysIo(filePath: (_) => keysPath, passPhrase: phrase)
          .write(clientAtSign, randomLegacyKeys());
      final file = File('${dir.path}/phrase')..writeAsStringSync('$phrase\n');
      final port = await refusedPort();

      Future<CLIBase> open(List<String> extra) => CLIBase.fromCommandLineArgs([
            '-a', clientAtSign, //
            '-k', keysPath,
            '-s', '${dir.path}/storage',
            '-r', '127.0.0.1:$port',
            '--max-connect-attempts', '1',
            '--never-sync',
            ...extra,
          ], parser: CLIBase.createArgsParser(namespace: 'cli_test'), lookUps: (
              {required String atSign,
              required AtRootDomain rootDomain,
              required AtAuthenticator? authenticator,
              SecondaryAddressFinder? secondaryAddressFinder}) {
            final lookUp = lookUpAnswering(() async => true);
            when(() => lookUp.stopNotifications()).thenAnswer((_) async {});
            return lookUp;
          });

      await expectLater(open([]), throwsA(isA<AtKeysUnusableException>()),
          reason: 'the control: with no pass phrase the keyfile is refused');
      final cli = await open(['--pass-phrase-file', file.path]);

      expect(cli.atClient.connection.current.isOnline, isTrue,
          reason: 'the keyfile opened');
    });

    test('an encrypted keyfile with no pass phrase and no terminal is refused',
        () async {
      await encryptedKeyfile(randomLegacyKeys());
      final server = approvingServer();
      final input = FakeStdin();

      final run = await atActivate(enrollArgs(['-s', 'ABC123']), input,
          atLookUp: server.lookUp);

      expect(run.code, 1);
      expect(
          run.err,
          contains('If the keyfile has a passphrase, give it with -P or '
              '--pass-phrase-file.'));
      expect(input.events, isEmpty);
      expect(enrollmentRequests(server), isEmpty);
    });

    test(
        'an encrypted keyfile with /dev/null as standard input is refused '
        'as with no terminal', () async {
      await encryptedKeyfile(randomLegacyKeys());
      final server = approvingServer();
      final input = FakeStdin(hasTerminal: true, noEchoMode: true);

      final run = await atActivate(enrollArgs(['-s', 'ABC123']), input,
          atLookUp: server.lookUp);

      expect(run.code, 1);
      expect(
          run.err,
          contains('If the keyfile has a passphrase, give it with -P or '
              '--pass-phrase-file.'));
      expect(input.events, isEmpty);
      expect(enrollmentRequests(server), isEmpty);
    });

    test('the cancel hint takes the pass phrase as the command line gave it',
        () async {
      final file = File('${dir.path}/phrase')..writeAsStringSync('$phrase\n');
      Future<PassPhraseHint> hintFor(List<String> extra) async =>
          (await enrollerSettingsFrom(
                  AuthCliArgs().createEnrollCommandParser().parse([
                    '-a', atSign, '-k', keysPath, //
                    '-r', '127.0.0.1:${atDirectory.port}',
                    '-p', 'wavi', '-d', 'phone', '-n', 'wavi:rw',
                    ...extra,
                  ]),
                  program: 'at_activate',
                  programVersion: null,
                  connections: null))
              .passPhraseHint;

      expect(await hintFor(['--pass-phrase-file', file.path]),
          PassPhraseHint.file);
      expect(await hintFor(['-P', phrase]), PassPhraseHint.option);
      expect(await hintFor([]), PassPhraseHint.none);

      await encryptedKeyfile(randomLegacyKeys());
      final typed = await IOOverrides.runZoned(() => hintFor([]),
          stdin: () => FakeStdin(hasTerminal: true, input: '$phrase\n'),
          stderr: () => CapturedOutput());
      expect(typed, PassPhraseHint.none,
          reason: 'a pass phrase typed at the prompt is asked for again, '
              'never put back on the command line');
    });

    test(
        'an encrypted keyfile at a terminal asks for the pass phrase with the '
        'input hidden', () async {
      final keys = randomLegacyKeys();
      final target = await encryptedKeyfile(keys);
      final input = FakeStdin(hasTerminal: true, input: '$phrase\n');

      final run = await atActivate(decryptArgs(target), input);

      expect(run.code, 0, reason: run.err);
      expect(input.events, ['echo=false', 'read(echo=false)', 'echo=true'],
          reason: 'echo was off for the read, and is back on after it');
      expect(
          run.err,
          contains(
              'Enter the pass phrase for $atSign (it will not be shown): '));
      expect('${run.out}${run.err}', isNot(contains(phrase)));
      await expectKeysAt(target, keys);
    });

    test('a keyfile that is not encrypted is opened without asking', () async {
      final wrapped = await pendingKeyfile();
      final server = approvingServer(wrapped: wrapped);
      final input = FakeStdin(hasTerminal: true);

      final run =
          await atActivate(enrollArgs(), input, atLookUp: server.lookUp);

      expect(run.code, 0, reason: run.err);
      expect(input.events, isEmpty, reason: 'nothing was asked or read');
      expect(server.sent.where((c) => c.startsWith('keys:get:')), isNotEmpty,
          reason: 'the control: the keyfile opened and its request went on');
    });

    test('a pass phrase given two ways is refused', () async {
      final target = await encryptedKeyfile(randomLegacyKeys());
      final file = File('${dir.path}/phrase')..writeAsStringSync('$phrase\n');

      final run = await atActivate(
          decryptArgs(target, ['-P', phrase, '--pass-phrase-file', file.path]),
          FakeStdin());

      expect(run.code, 1);
      expect(run.err, contains('The pass phrase was given twice'));
      expect(File(target).existsSync(), isFalse, reason: 'nothing was read');
    });
  });

  test(
      'the cancel command named for a pass phrase from a file names the file '
      'option', () async {
    final err = CapturedOutput();
    String? saidWhileWaiting;
    final server = approvingAtServer(
        decide: (_) async {
          saidWhileWaiting ??= err.text;
          return true;
        },
        wrapped: []);
    final preference = AuthCliArgs.preferenceUnder(PqPosture.legacy)
      ..rootDomain = InternetAddress.loopbackIPv4.address
      ..rootPort = await refusedPort()
      ..namespace = 'at_activate';

    final client = await IOOverrides.runZoned(
        () => enrolDevice(
            atSign: atSign,
            settings: EnrollerSettings(preference,
                atKeysFilePath: keysPath,
                passPhrase: 'from a file',
                passPhraseHint: PassPhraseHint.file,
                storagePath: '${dir.path}/storage'),
            app: 'wavi',
            device: 'phone',
            otp: () async => 'ABC123',
            namespaces: {'wavi': 'rw'},
            signingAlgo: SigningAlgoType.rsa2048,
            retryInterval: const Duration(milliseconds: 10),
            atLookUp: server.lookUp),
        stdout: () => CapturedOutput(),
        stderr: () => err);

    expect(saidWhileWaiting, contains('at_activate cancel -a $atSign'),
        reason: 'the control: it named the cancel command while it waited');
    expect(saidWhileWaiting, contains('--pass-phrase-file <file>'));
    expect(saidWhileWaiting, isNot(contains('-P ')));
    expect(saidWhileWaiting, isNot(contains('from a file')));
    await client.stop();
  });

  test(
      'the cancel command named for a pass phrase typed at the prompt names '
      'no pass phrase option', () async {
    final err = CapturedOutput();
    String? saidWhileWaiting;
    final server = approvingAtServer(
        decide: (_) async {
          saidWhileWaiting ??= err.text;
          return true;
        },
        wrapped: []);
    final preference = AuthCliArgs.preferenceUnder(PqPosture.legacy)
      ..rootDomain = InternetAddress.loopbackIPv4.address
      ..rootPort = await refusedPort()
      ..namespace = 'at_activate';

    final client = await IOOverrides.runZoned(
        () => enrolDevice(
            atSign: atSign,
            settings: EnrollerSettings(preference,
                atKeysFilePath: keysPath,
                passPhrase: 'typed at the prompt',
                passPhraseHint: PassPhraseHint.none,
                storagePath: '${dir.path}/storage'),
            app: 'wavi',
            device: 'phone',
            otp: () async => 'ABC123',
            namespaces: {'wavi': 'rw'},
            signingAlgo: SigningAlgoType.rsa2048,
            retryInterval: const Duration(milliseconds: 10),
            atLookUp: server.lookUp),
        stdout: () => CapturedOutput(),
        stderr: () => err);

    expect(saidWhileWaiting, contains('at_activate cancel -a $atSign'),
        reason: 'the control: it named the cancel command while it waited');
    expect(saidWhileWaiting, isNot(contains('-P ')));
    expect(saidWhileWaiting, isNot(contains('--pass-phrase-file')));
    expect(saidWhileWaiting, isNot(contains('typed at the prompt')));
    await client.stop();
  });

  group('Semi-permanent passcode and CRAM secret', () {
    late _MockAtClient client;
    final settings = <String>[];

    setUp(() {
      settings.clear();
      client = _MockAtClient();
      when(() => client.setSPP(any(), expiry: any(named: 'expiry')))
          .thenAnswer((i) async {
        settings.add(i.positionalArguments.single as String);
        throw _AskedToSet();
      });
    });

    Future<void> sppWith(List<String> extra, FakeStdin input) =>
        IOOverrides.runZoned(
            () => expectLater(
                setSpp(
                    AuthCliArgs().createSppCommandParser().parse([
                      '-a', atSign, //
                      '-r', '127.0.0.1:${atDirectory.port}',
                      ...extra,
                    ]),
                    client,
                    expiry: null),
                throwsA(isA<_AskedToSet>())),
            stdin: () => input,
            stdout: () => CapturedOutput(),
            stderr: () => CapturedOutput());

    test('a semi-permanent passcode from standard input is set', () async {
      await sppWith(['--spp-file', '-'], FakeStdin(input: 'Spp12345\n'));

      expect(settings, ['Spp12345'],
          reason: 'the atServer was asked to set that passcode, with no '
              'newline');
    });

    test('spp at a terminal with no passcode asks with the input hidden',
        () async {
      final input = FakeStdin(hasTerminal: true, input: 'Typed123\n');

      await sppWith([], input);

      expect(input.events, ['echo=false', 'read(echo=false)', 'echo=true'],
          reason: 'echo was off for the read, and is back on after it');
      expect(settings, ['Typed123']);
    });

    test(
        'spp with no passcode and no terminal is refused before anything is '
        'sent', () async {
      final input = FakeStdin();

      final run = await atActivate(
          ['spp', '-a', atSign, '-r', '127.0.0.1:${atDirectory.port}'], input);

      expect(run.code, 1);
      expect(run.err, contains('-s'));
      expect(run.err, contains('--spp-file'));
      expect(connections, 0, reason: 'nothing was sent');
      expect(settings, isEmpty);
      expect(input.events, isEmpty);
    });

    test('a CRAM secret from a file onboards the atSign', () async {
      const newborn = '${at}newborn';
      final file = File('${dir.path}/cram')
        ..writeAsStringSync('the-one-time-secret\n');
      final activation = _activationServer();

      await IOOverrides.runZoned(
          () async => onboard(
              AuthCliArgs().createOnboardCommandParser().parse([
                '-a', newborn, '-k', '${dir.path}/${newborn}_key.atKeys', //
                '-r', '127.0.0.1:${await refusedPort()}',
                '--posture', 'legacy',
                '--cramkey-file', file.path,
              ]),
              program: 'at_activate',
              programVersion: null,
              atLookUp: activation),
          stdin: () => FakeStdin(input: 'y\n'),
          stdout: () => CapturedOutput(),
          stderr: () => CapturedOutput());

      final proofs = await _cramProofsOn(activation, newborn);
      expect(proofs, hasLength(1),
          reason: 'the control: one authenticator logged in with CRAM');
      expect(
          proofs.single,
          // sha512 of the-one-time-secret then the challenge, no newline
          'cram:a5ebe0e4f36fb5572ecc8da2d12f245db6825b0c64f5daf2ce7218d1dfa2'
          'a61d57fb3047bcdf017d7222189c6db7532592a03c3e48b7340df3afab8e9355da'
          'f7\n', reason: 'it digests the secret the file held, challenge-1');
    });

    test('onboard with no CRAM secret still uses the emailed code', () async {
      final input = FakeStdin(hasTerminal: true);

      final run = await atActivate([
        'onboard', '-a', '${at}newborn', '-k', '${dir.path}/newborn.atKeys', //
        '-r', '127.0.0.1:${atDirectory.port}',
        '--registrarUrl', '127.0.0.1:${await refusedPort()}',
        '--yes',
      ], input);

      expect('${run.out}${run.err}', contains('Requesting 127.0.0.1:'),
          reason: 'it asked the registrar, which refuses on the loopback '
              'interface, to send a verification code');
      expect(run.code, 1);
      expect(input.events, isEmpty,
          reason: 'no CRAM secret was asked for, nor anything else');
    });

    test('a CRAM secret from a file skips the key-backup question, as -c does',
        () async {
      const newborn = '${at}newborn';
      final file = File('${dir.path}/cram')
        ..writeAsStringSync('the-one-time-secret\n');
      final input = FakeStdin(input: 'y\n');
      final out = CapturedOutput();

      await IOOverrides.runZoned(
          () async => onboard(
              AuthCliArgs().createOnboardCommandParser().parse([
                '-a', newborn, '-k', '${dir.path}/${newborn}_key.atKeys', //
                '-r', '127.0.0.1:${await refusedPort()}',
                '--posture', 'legacy',
                '--cramkey-file', file.path,
              ]),
              program: 'at_activate',
              programVersion: null,
              atLookUp: _activationServer()),
          stdin: () => input,
          stdout: () => out,
          stderr: () => CapturedOutput());

      expect(out.text, isNot(contains('IMPORTANT - READ CAREFULLY')));
      expect(input.events, isEmpty, reason: 'it did not wait for Y or N');
      expect(out.text, contains('[Success] Your keyfile stored at path'),
          reason: 'the control: the onboarding went on to the end');
    });

    group('at_activate run as a program', () {
      late Directory programDir;
      late String program;
      final dart = Platform.resolvedExecutable;

      setUpAll(() async {
        programDir =
            Directory.systemTemp.createTempSync('at_activate_program_');
        program = '${programDir.path}/at_activate.dill';
        final compiled = await Process.run(
            dart, ['compile', 'kernel', 'bin/at_activate.dart', '-o', program]);
        if (compiled.exitCode != 0) {
          fail('bin/at_activate.dart did not compile: ${compiled.stderr}');
        }
      });

      tearDownAll(() => programDir.deleteSync(recursive: true));

      test('the key-backup question ends the run when standard input ends',
          () async {
        final result = await Process.run(
          'bash',
          [
            '-c',
            'timeout 20s env AT_REGISTRAR_API_KEY=app-key-3f9c71 '
                '$dart $program onboard --atsign ${at}8incanteater '
                '--keys ${dir.path}/test_keys.atKeys '
                '--root-server 127.0.0.1:${atDirectory.port} '
                '--registrarUrl 127.0.0.1:${await refusedPort()} < /dev/null'
          ],
          workingDirectory: Directory.current.path,
        );

        expect(result.stdout, contains('IMPORTANT - READ CAREFULLY'),
            reason: 'the control: the question was asked');
        expect(result.stdout,
            contains('the input ended before Y or N was entered'));
        expect(result.stdout, contains('Give -y to skip this question.'));
        expect(result.exitCode, 1, reason: '${result.stdout}${result.stderr}');
      }, timeout: const Timeout(Duration(seconds: 40)));
    }, timeout: const Timeout(Duration(minutes: 3)));
  });

  test('an invalid atSign at a hidden prompt leaves the terminal echoing',
      () async {
    final input = FakeStdin(hasTerminal: true, input: 'Spp12345\n');

    final run = await atActivate([
      'spp', '-a', 'not@an@atsign', '-r', '127.0.0.1:${atDirectory.port}', //
    ], input);

    expect(run.code, 1);
    expect(input.events, isNot(contains('echo=false')),
        reason: 'the atSign was refused before echo was turned off');
    expect(connections, 0);
  });

  group('Standard input used once', () {
    test('standard input named for two secrets is refused', () async {
      final server = approvingServer();
      final input = FakeStdin(input: 'ABC123\n');

      final run = await atActivate(
          enrollArgs(['--passcode-file', '-', '--pass-phrase-file', '-']),
          input,
          atLookUp: server.lookUp);

      expect(run.code, 1);
      expect(run.err, contains('Standard input can carry only one secret'));
      expect(input.events, isEmpty, reason: 'standard input was not read');
      expect(server.sent, isEmpty, reason: 'nothing was sent');
    });

    test('- for a secret at a terminal is read as one hidden line', () async {
      final server = approvingServer();
      final input = FakeStdin(hasTerminal: true, input: 'TYPED2\nNEXT\n');

      final run = await atActivate(enrollArgs(['--passcode-file', '-']), input,
          atLookUp: server.lookUp);

      expect(run.code, 0, reason: run.err);
      expect(input.events, ['echo=false', 'read(echo=false)', 'echo=true'],
          reason: 'one line was read with echo off, not standard input to '
              'its end');
      expect('${run.out}${run.err}', isNot(contains('TYPED2')));
      expect(enrollmentRequests(server).single, contains('"otp":"TYPED2"'));
    });

    test('onboard with no CRAM secret refuses - for a secret', () async {
      final input = FakeStdin(input: 'phrase\n');

      final run = await atActivate([
        'onboard', '-a', '${at}newborn', '-k', '${dir.path}/newborn.atKeys', //
        '-r', '127.0.0.1:${atDirectory.port}',
        '--registrarUrl', '127.0.0.1:${await refusedPort()}',
        '--pass-phrase-file', '-', '--yes',
      ], input);

      expect(run.code, 1);
      expect(
          run.err,
          contains('onboard with no CRAM secret reads the emailed '
              'verification code from standard input, so - cannot be given '
              'for --pass-phrase-file'));
      expect('${run.out}${run.err}', isNot(contains('Requesting')),
          reason: 'the registrar was not asked for a code');
      expect(input.events, isEmpty);
      expect(connections, 0);
    });

    test('interactive refuses - for a secret', () async {
      final input = FakeStdin(input: 'phrase\n');

      final run = await atActivate([
        'interactive', '-a', atSign, '--pass-phrase-file', '-', //
        '-r', '127.0.0.1:${atDirectory.port}',
      ], input);

      expect(run.code, 1);
      expect(run.err,
          contains('interactive reads its commands from standard input'));
      expect(input.events, isEmpty);
      expect(connections, 0);
    });
  });

  group('Beyond the scenarios', () {
    test('the atDirectory counts a connection, so a zero means none was made',
        () async {
      final socket =
          await Socket.connect(InternetAddress.loopbackIPv4, atDirectory.port);
      await socket.close();
      for (var i = 0; i < 50 && connections == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(connections, 1);
    });

    test('a CRAM secret given two ways is refused', () async {
      final file = File('${dir.path}/cram')..writeAsStringSync('secret\n');

      final run = await atActivate([
        'onboard', '-a', '${at}newborn', '-k', '${dir.path}/newborn.atKeys', //
        '-r', '127.0.0.1:${atDirectory.port}',
        '--registrarUrl', '127.0.0.1:${await refusedPort()}',
        '-c', 'secret', '--cramkey-file', file.path, '--yes',
      ], FakeStdin());

      expect(run.code, 1);
      expect(run.err, contains('The CRAM secret was given twice'));
      expect(connections, 0);
    });

    test('a semi-permanent passcode given two ways is refused', () async {
      final file = File('${dir.path}/spp')..writeAsStringSync('Spp12345\n');

      final run = await atActivate([
        'spp', '-a', atSign, '-r', '127.0.0.1:${atDirectory.port}', //
        '-s', 'Spp12345', '--spp-file', file.path,
      ], FakeStdin());

      expect(run.code, 1);
      expect(run.err, contains('The semi-permanent passcode was given twice'));
      expect(connections, 0);
    });

    test('a passcode file that cannot be read is refused naming it', () async {
      final missing = '${dir.path}/no-such-file';
      final server = approvingServer();

      final run = await atActivate(
          enrollArgs(['--passcode-file', missing]), FakeStdin(),
          atLookUp: server.lookUp);

      expect(run.code, 1);
      expect(run.err, contains('Could not read the passcode from $missing'));
      expect(server.sent, isEmpty);
    });

    test('empty standard input for a secret is refused', () async {
      final server = approvingServer();

      final run = await atActivate(
          enrollArgs(['--passcode-file', '-']), FakeStdin(input: '\n'),
          atLookUp: server.lookUp);

      expect(run.code, 1);
      expect(run.err, contains('Standard input holds no passcode.'));
      expect(server.sent, isEmpty);
    });

    test('the verification code reader ends the run when standard input ends',
        () async {
      IOOverrides.runZoned(
          () => expect(
              () => OnboardingUtil(null).getVerificationCodeFromUser(),
              throwsA(isA<VerificationCodeInputEndedException>().having(
                  (e) => e.message,
                  'message',
                  contains('input ended before the verification code')))),
          stdin: () => FakeStdin(),
          stdout: () => CapturedOutput(),
          stderr: () => CapturedOutput());
    });

    test(
        'a terminal that cannot hide what is typed is refused naming the '
        'options', () async {
      final server = approvingServer();
      final input = FakeStdin(hasTerminal: true, cannotHide: true);

      final run =
          await atActivate(enrollArgs(), input, atLookUp: server.lookUp);

      expect(run.code, 1);
      expect(run.err, contains('cannot hide what is typed'));
      expect(run.err, contains('-s'));
      expect(run.err, contains('--passcode-file'));
      expect(input.reads, 0, reason: 'nothing was read in the clear');
      expect(server.sent, isEmpty);
    });

    test('an empty line at the prompt is refused and the echo is restored',
        () async {
      final server = approvingServer();
      final input = FakeStdin(hasTerminal: true, input: '\n');

      final run =
          await atActivate(enrollArgs(), input, atLookUp: server.lookUp);

      expect(run.code, 1);
      expect(run.err, contains('No passcode was entered'));
      expect(input.events, ['echo=false', 'read(echo=false)', 'echo=true'],
          reason: 'echo is back on though the read ended in a refusal');
      expect(server.sent, isEmpty);
    });

    test(
        'standard input of /dev/null, which reports itself a terminal, is '
        'refused as no terminal', () async {
      final server = approvingServer();
      final input = FakeStdin(hasTerminal: true, noEchoMode: true);

      final run =
          await atActivate(enrollArgs(), input, atLookUp: server.lookUp);

      expect(run.code, 1);
      expect(run.err, contains('No passcode was given'));
      expect(run.err, isNot(contains('cannot hide')));
      expect(input.events, isEmpty);
      expect(server.sent, isEmpty);
    });

    test('a secret read for one command line is read from its source once',
        () async {
      final args = AuthCliArgs().createSppCommandParser().parse([
        '-a', atSign, '-r', '127.0.0.1:${atDirectory.port}', //
        '--spp-file', '-',
      ]);
      final input = FakeStdin(input: 'Spp12345\n');

      final both = await IOOverrides.runZoned(
          () async => [
                await readSecret(args, sppSecret, needed: () => true),
                await readSecret(args, sppSecret, needed: () => true),
              ],
          stdin: () => input);

      expect(both, ['Spp12345', 'Spp12345']);
      expect(input.reads, 2,
          reason: 'one line and then end of input, both on the first read');
    });

    test('a passcode piped with a CRLF line end is sent without it', () async {
      final server = approvingServer();

      final run = await atActivate(
          enrollArgs(['--passcode-file', '-']), FakeStdin(input: 'ABC123\r\n'),
          atLookUp: server.lookUp);

      expect(run.code, 0, reason: run.err);
      expect(enrollmentRequests(server).single, contains('"otp":"ABC123"'));
    });
  });
}

/// An atServer as the registrar leaves it: no encryption public key yet, an
/// enrollment approved as soon as it is asked for, and every update and
/// delete accepted.
MockAtLookupImpl _activationServer() {
  final lookUp = MockAtLookupImpl();
  when(() => lookUp.executeCommand(any(), auth: any(named: 'auth')))
      .thenAnswer((i) async {
    final command = i.positionalArguments.first as String;
    if (command.startsWith('lookup:publickey')) return 'data:null';
    if (command.startsWith('enroll:')) {
      return 'data:{"enrollmentId":"first-1","status":"approved"}';
    }
    throw StateError('the mocked atServer has no answer for: $command');
  });
  when(() => lookUp.executeVerb(any())).thenAnswer((i) async {
    final builder = i.positionalArguments.first as VerbBuilder;
    if (builder is UpdateVerbBuilder || builder is DeleteVerbBuilder) {
      return 'data:1';
    }
    throw StateError(
        'the mocked atServer has no answer for: ${builder.buildCommand()}');
  });
  when(() => lookUp.pkamAuthenticate()).thenAnswer((_) async => true);
  when(() => lookUp.close()).thenAnswer((_) async {});
  when(lookUp.stop).thenAnswer((_) async {});
  when(() => lookUp.dropConnection()).thenAnswer((_) async {});
  when(() => lookUp.isConnectionAvailable()).thenReturn(false);
  return lookUp;
}

/// The `cram:` commands each authenticator installed on [lookUp] sends for
/// [atSign] when its atServer's challenge is `challenge-1`.
Future<List<String>> _cramProofsOn(
    MockAtLookupImpl lookUp, String atSign) async {
  final proofs = <String>[];
  for (final authenticator in verify(() => lookUp.authenticator = captureAny())
      .captured
      .whereType<AtAuthenticator>()) {
    final executor = _ChallengingExecutor();
    try {
      await authenticator(executor);
    } catch (_) {
      // an authenticator that is not CRAM refuses the challenge
    }
    proofs.addAll(executor.sent.where((c) => c.startsWith('cram:')));
  }
  return proofs;
}

class _ChallengingExecutor implements AtCommandExecutor {
  final List<String> sent = [];

  @override
  Future<String> sendSync(String command,
      {int? maxWaitMilliSeconds, int? transientWaitTimeMillis}) async {
    sent.add(command);
    return command.startsWith('from:')
        ? 'data:challenge-1'
        : command.startsWith('cram:')
            ? 'data:success'
            : '';
  }
}
