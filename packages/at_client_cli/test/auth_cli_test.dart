import 'dart:io';

import 'package:args/args.dart' show ArgParserException;
import 'package:at_auth/at_auth.dart';
import 'package:at_auth/at_auth_io.dart';
import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart' show AtClientPreference, PqPosture;
import 'package:at_commons/at_commons.dart';
import 'package:at_client_cli/src/commands/auth_cli.dart';
import 'package:at_client_cli/src/commands/auth_cli_args.dart';

import 'package:at_client_cli/src/util/at_file_util.dart';
import 'package:test/test.dart';
import 'keyfile_helpers.dart';
import 'lifecycle_rig.dart' show aliceOnLoopback;

void main() {
  final baseDirPath = 'test/keys';

  postureArgumentTests();

  group('holdsPublicKey: what status and activate take as a published key',
      () {
    test('a key is held', () {
      expect(holdsPublicKey('data:MIIBIjANBgkqhkiG9w0BAQEFAAOC'), isTrue);
    });
    test('data:null, as a provisioned but unactivated atServer answers, is not',
        () {
      expect(holdsPublicKey('data:null'), isFalse);
      expect(holdsPublicKey('data:null\n'), isFalse);
    });
    test('an empty value, a non-data reply or no reply is not', () {
      expect(holdsPublicKey('data:'), isFalse);
      expect(holdsPublicKey('error:AT0015-key not found'), isFalse);
      expect(holdsPublicKey(null), isFalse);
    });
  });

  group('A group of tests to verify write permission of apkam file path', () {
    final dirPath = '$baseDirPath/@alice-apkam-keys.atKeys';

    test(
        'ensureWritable throws PathAccessException if directory has read-only permissions',
        () async {
      final directory = Directory(dirPath);
      // Create the directory first to ensure it exists before calling isWritable.
      await directory.create(recursive: true);
      // Set permission to read only.
      await Process.run('chmod', ['444', baseDirPath]);
      expect(() => AtFileUtil.ensureWritable(File(dirPath)),
          throwsA(isA<AtException>()));
    });

    test(
        'ensureWritable doesnt throw if directory does not have a file already',
        () {
      expect(() => AtFileUtil.ensureWritable(File(dirPath)), returnsNormally);
    });
  });

  group('decrypt command tests', () {
    late Directory tempDir;
    late String testAtSign;
    late String passPhrase;
    late AtKeys testAtKeys;
    late File encryptedAtKeysFile;
    late File decryptedTargetFile;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('decrypt_test_');
      testAtSign = '@alice_decrypt_test';
      passPhrase = 'test_passphrase_123';

      testAtKeys = randomLegacyKeys();

      encryptedAtKeysFile =
          File('${tempDir.path}/${testAtSign}_encrypted.atKeys');
      decryptedTargetFile =
          File('${tempDir.path}/${testAtSign}_decrypted.atKeys');

      // Write encrypted atKeys using FileAtKeysIo with passPhrase
      FileAtKeysIo fileAtKeysIo = FileAtKeysIo(
          filePath: (_) => encryptedAtKeysFile.path, passPhrase: passPhrase);
      await fileAtKeysIo.write(testAtSign, testAtKeys);
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('Decrypt command successfully decrypts passphrase-protected atKeys',
        () async {
      final decryptParser = AuthCliArgs().createDecryptCommandParser();

      // Build arguments
      final args = [
        '--${AuthCliArgs.argNameAtSign}',
        testAtSign,
        '--${AuthCliArgs.argNameAtKeys}',
        encryptedAtKeysFile.path,
        '--${AuthCliArgs.argNamePassPhrase}',
        passPhrase,
        '--${AuthCliArgs.argNameTargetAtKeys}',
        decryptedTargetFile.path,
      ];

      // decrypt
      final argResults = decryptParser.parse(args);
      await passPhraseDecryptAtKeys(argResults);

      expect(decryptedTargetFile.existsSync(), isTrue);

      // Read the decrypted keys
      FileAtKeysIo decryptedFileIo =
          FileAtKeysIo(filePath: (_) => decryptedTargetFile.path);
      AtKeys decryptedKeys = await decryptedFileIo.read(testAtSign);

      // Verify all keys match
      final decryptedApkam = decryptedKeys.authenticationKeyPairFor(null)!;
      final testApkam = testAtKeys.authenticationKeyPairFor(null)!;
      expect(decryptedApkam.publicKey, equals(testApkam.publicKey));
      expect(decryptedApkam.privateKey, equals(testApkam.privateKey));
      expect(decryptedKeys.encryptionKeyPair!.atPublicKey.publicKey,
          equals(testAtKeys.encryptionKeyPair!.atPublicKey.publicKey));
      expect(decryptedKeys.encryptionKeyPair!.atPrivateKey.privateKey,
          equals(testAtKeys.encryptionKeyPair!.atPrivateKey.privateKey));
      expect(decryptedKeys.selfEncryptionKey!.key,
          equals(testAtKeys.selfEncryptionKey!.key));
      expect(decryptedKeys.enrollmentSymmetricKey!.key,
          equals(testAtKeys.enrollmentSymmetricKey!.key));
    });

    test('Decrypt command appends .atKeys extension if not present', () async {
      // Target file without .atKeys
      String targetKeysWithoutExtension =
          '${tempDir.path}/${testAtSign}_output';
      File expectedFile = File('$targetKeysWithoutExtension.atKeys');

      final decryptParser = AuthCliArgs().createDecryptCommandParser();

      final args = [
        '--${AuthCliArgs.argNameAtSign}',
        testAtSign,
        '--${AuthCliArgs.argNameAtKeys}',
        encryptedAtKeysFile.path,
        '--${AuthCliArgs.argNamePassPhrase}',
        passPhrase,
        '--${AuthCliArgs.argNameTargetAtKeys}',
        targetKeysWithoutExtension,
      ];

      // decrypt
      final argResults = decryptParser.parse(args);
      await passPhraseDecryptAtKeys(argResults);

      // assert that the file has been created with a .atKeys extension
      expect(expectedFile.existsSync(), isTrue);

      await expectedFile.delete();
    });

    test('Decrypt command with incorrect passphrase throws an error', () async {
      final decryptParser = AuthCliArgs().createDecryptCommandParser();
      final File atKeysFile =
          File('${tempDir.path}/${testAtSign}_wrong_passphrase.atKeys');

      final args = [
        '--${AuthCliArgs.argNameAtSign}',
        testAtSign,
        '--${AuthCliArgs.argNameAtKeys}',
        encryptedAtKeysFile.path,
        '--${AuthCliArgs.argNamePassPhrase}',
        'wrong_passphrase',
        '--${AuthCliArgs.argNameTargetAtKeys}',
        atKeysFile.path,
      ];

      // decrypt
      final argResults = decryptParser.parse(args);
      await expectLater(
        () => passPhraseDecryptAtKeys(argResults),
        throwsA(isA<AtDecryptionException>()),
      );
    });

    test('Decrypt command fails when source file does not exist', () async {
      final decryptParser = AuthCliArgs().createDecryptCommandParser();

      final args = [
        '--${AuthCliArgs.argNameAtSign}',
        testAtSign,
        '--${AuthCliArgs.argNameAtKeys}',
        '${tempDir.path}/nonexistent.atKeys',
        '--${AuthCliArgs.argNamePassPhrase}',
        passPhrase,
        '--${AuthCliArgs.argNameTargetAtKeys}',
        decryptedTargetFile.path,
      ];

      final argResults = decryptParser.parse(args);

      expect(() async => await passPhraseDecryptAtKeys(argResults),
          throwsA(isA<ArgumentError>()));
    });

    test('Decrypt command fails when target file already exists', () async {
      final decryptParser = AuthCliArgs().createDecryptCommandParser();

      final args = [
        '--${AuthCliArgs.argNameAtSign}',
        testAtSign,
        '--${AuthCliArgs.argNameAtKeys}',
        encryptedAtKeysFile.path,
        '--${AuthCliArgs.argNamePassPhrase}',
        passPhrase,
        '--${AuthCliArgs.argNameTargetAtKeys}',
        // using the existing encrypted keys file path as the target path
        encryptedAtKeysFile.path,
      ];

      // decrypt
      final argResults = decryptParser.parse(args);
      await expectLater(() async => await passPhraseDecryptAtKeys(argResults),
          throwsA(isA<AtKeysFileOverwriteException>()));
    });
  });

  tearDown(() async {
    final absPath = '${Directory.current.path}/$baseDirPath';
    await Process.run('chmod', ['-R', '777', absPath]);
    if (Directory(absPath).existsSync()) {
      Directory(absPath).deleteSync(recursive: true);
    }
  });
}

/// Tests that `--posture` is honoured on every command, not on activation
/// alone.
///
/// A parser that accepts the argument is not a client that runs under it, so
/// both halves are asserted.
void postureArgumentTests() {
  final args = AuthCliArgs();

  group('the posture argument', () {
    test('every command parser accepts it, not activation alone', () {
      final parsers = {
        'onboard': args.createOnboardCommandParser(),
        'status': args.createStatusCommandParser(),
        'enroll': args.createEnrollCommandParser(),
        'approve': args.createApproveCommandParser(),
        'deny': args.createDenyCommandParser(),
      };
      for (final entry in parsers.entries) {
        expect(
            entry.value.options.containsKey(AuthCliArgs.argNamePosture), isTrue,
            reason: '${entry.key} does not accept --posture, so a user who '
                'passes it there is silently ignored - the exact shape #2161 '
                'was filed for');
      }
    });

    test('a named posture reaches the preference with its axes', () {
      final asked = AuthCliArgs.preferenceUnder(PqPosture.pqActive);
      expect(asked.posture, same(PqPosture.pqActive));
      expect(asked.authenticationKeyAlgorithm, SigningAlgoType.mldsa65,
          reason: 'the axes have to come with it, or naming a posture buys '
              'nothing');

      // NOTE: latent while an unset posture and legacy are the same value —
      // this cannot fail until the default moves, and the row below is what
      // discriminates until then.
      expect(AuthCliArgs.preferenceUnder(null).posture,
          same(AtClientPreference().posture));
    });

    test(
        'a posture constant is named where the roles are decided, nowhere else',
        () {
      // NOTE: a `?? PqPosture.legacy` where a preference is built makes an
      // unset --posture stop meaning "no opinion", so only the file that
      // decides the role defaults may name a posture constant.
      final byFile = <String, List<String>>{};
      for (final path in const [
        'lib/src/commands/auth_cli.dart',
        'lib/src/commands/auth_cli_args.dart',
      ]) {
        final lines = File(path).readAsLinesSync();
        expect(lines, isNotEmpty,
            reason: '$path did not read; a rail over an '
                'empty file passes for the wrong reason');
        for (final line in lines) {
          final code = line.trim();
          if (code.startsWith('//')) continue;
          if (RegExp(r'PqPosture\.(legacy|pqReady|pqActive)').hasMatch(code)) {
            (byFile[path] ??= <String>[]).add(code);
          }
        }
      }
      for (final path in const [
        'lib/src/commands/auth_cli.dart',
      ]) {
        expect(byFile[path] ?? const <String>[], isEmpty,
            reason: 'a command and a client factory take the posture they are '
                'handed; naming one here restates a default where nothing '
                'reviews it:\n${(byFile[path] ?? const []).join('\n')}');
      }
      final args =
          byFile['lib/src/commands/auth_cli_args.dart'] ?? const <String>[];
      expect(args, hasLength(3),
          reason: 'expected the three postureNames entries and nothing else: '
              'an unnamed posture is at_client\'s default, inherited through '
              'AtClientPreference(), so no line here decides one. '
              'Anything else is a default in disguise:\n${args.join('\n')}');
    });

    /// The auth_cli.dart lines whose `_commandClient(` call passes no
    /// [argument].
    List<int> commandClientCallsWithout(String argument) {
      // NOTE: read from source because driving each command needs an atServer
      // per row.
      final source = File('lib/src/commands/auth_cli.dart').readAsStringSync();
      final calls = RegExp(r'(?:await|=>)\s+_commandClient\(')
          .allMatches(source)
          .toList();
      expect(calls, isNotEmpty,
          reason: 'if this finds nothing the rest of the row proves nothing');

      final without = <int>[];
      for (final call in calls) {
        final end = source.indexOf(');', call.start);
        if (!source.substring(call.start, end).contains('$argument:')) {
          without
              .add('\n'.allMatches(source.substring(0, call.start)).length + 1);
        }
      }
      return without;
    }

    test('every command that builds a client passes the posture to it', () {
      final without = commandClientCallsWithout('posture');
      expect(without, isEmpty,
          reason: 'auth_cli.dart lines $without call _commandClient without a '
              'posture, so those commands ignore --posture');
    });

    test('every command that builds a client passes --mca to it', () {
      final without = commandClientCallsWithout('maxConnectAttempts');
      expect(without, isEmpty,
          reason: 'auth_cli.dart lines $without call _commandClient without '
              'maxConnectAttempts, so those commands ignore --mca');
    });

    test('the retired argument is gone from every one of them', () {
      for (final parser in [
        args.createOnboardCommandParser(),
        args.createStatusCommandParser(),
        args.createEnrollCommandParser(),
      ]) {
        expect(parser.options.containsKey('signingAlgoType'), isFalse,
            reason: 'it named the PKAM authentication key while reading like '
                'the data signing key, and every activation it could express '
                'is expressible as a posture');
      }
    });

    test('each name resolves to its posture, as raw strings', () {
      // NOTE: raw literals — these three strings are the CLI's published
      // vocabulary, so reading them back off their own map would follow a
      // rename silently.
      expect(AuthCliArgs.postureNames.keys.toList(),
          ['legacy', 'pqReady', 'pqActive']);
      expect(AuthCliArgs.postureNames['legacy'], same(PqPosture.legacy));
      expect(AuthCliArgs.postureNames['pqReady'], same(PqPosture.pqReady));
      expect(AuthCliArgs.postureNames['pqActive'], same(PqPosture.pqActive));
    });

    test('an unnamed posture stays null rather than resolving to a stage', () {
      // NOTE: `postureIn` keeps "the caller said nothing" distinct from any
      // stage name, so the callers below can tell an inherited default from a
      // named one and say so.
      final parsed = args.createStatusCommandParser().parse([]);
      expect(AuthCliArgs.postureIn(parsed), isNull);
    });

    test(
        'an enroller with no --posture runs at at_client\'s default, and says so',
        () {
      final parsed = args.createEnrollCommandParser().parse([]);
      final resolved = AuthCliArgs.postureForEnroller(parsed);
      final inherited = AtClientPreference().posture;
      expect(resolved.posture, same(inherited),
          reason: 'one default for the whole SDK: when at_client moves its '
              'default, every command here moves with it');
      expect(resolved.notice, isNotNull,
          reason: 'a default this consequential is announced, or a caller who '
              'wanted a post-quantum enrolment finds out when a peer cannot '
              'read something');
      expect(resolved.notice, contains(AuthCliArgs.nameOf(inherited)));
    });

    test('an enroller that names a posture gets it, with nothing announced',
        () {
      final parsed =
          args.createEnrollCommandParser().parse(['--posture', 'pqActive']);
      final resolved = AuthCliArgs.postureForEnroller(parsed);
      expect(resolved.posture, same(PqPosture.pqActive));
      expect(resolved.notice, isNull,
          reason: 'nothing was defaulted, so there is nothing to tell anyone');
    });

    test(
        'Given no --posture, when at_activate enroll runs, then it prints the '
        'notice of the posture it runs at', () async {
      final dir = Directory.systemTemp.createTempSync('enroll_posture_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final keysPath = '${dir.path}/@alice_key.atKeys';
      await FileAtKeysIo(filePath: (_) => keysPath)
          .write('@alice', randomLegacyKeys());
      final notice = AuthCliArgs.postureForEnroller(
          args.createEnrollCommandParser().parse([])).notice;
      expect(notice, isNotNull,
          reason: 'the control: with no --posture, an enroller has a notice '
              'to print');
      final err = _Captured();

      await IOOverrides.runZoned(
          () => wrappedMain([
                'enroll', '-a', '@alice', '-k', keysPath, //
                '-r', '127.0.0.1:1',
                '-s', 'ABC123', '-p', 'buzz', '-d', 'phone', '-n', 'buzz:rw',
              ], program: 'at_activate', programVersion: null),
          stdout: () => _Captured(),
          stderr: () => err);

      expect(err.plain, contains('already holds live keys'),
          reason: "the control: enroll ran, and refused its keyfile's live "
              'keys');
      expect(err.plain, contains(notice!),
          reason: 'a default this consequential is announced by the command '
              'that takes it, or a caller who wanted a post-quantum '
              'enrolment finds out when a peer cannot read something');
    });

    test('an approver with no --posture runs at at_client\'s default', () {
      final parsed = args.createStatusCommandParser().parse([]);
      expect(ProgramDefaults.none.postureFor(parsed).posture,
          same(AtClientPreference().posture),
          reason: 'the same default as an enroller: at_client decides, and a '
              'post-quantum approval under a posture with no post-quantum '
              'providers is refused by at_client when the request is read');
    });

    test('--mca gives the connection the attempts it names, 10 when unnamed',
        () {
      expect(
          AuthCliArgs.maxConnectAttemptsIn(
              args.createStatusCommandParser().parse([])),
          10);
      expect(
          AuthCliArgs.maxConnectAttemptsIn(
              args.createStatusCommandParser().parse(['--mca', '30'])),
          30);
      expect(
          () => AuthCliArgs.maxConnectAttemptsIn(
              args.createStatusCommandParser().parse(['--mca', '0'])),
          throwsArgumentError);
    });

    test('an approver may name legacy', () {
      final parsed =
          args.createStatusCommandParser().parse(['--posture', 'legacy']);
      expect(ProgramDefaults.none.postureFor(parsed).posture,
          same(PqPosture.legacy),
          reason: 'listing, passcodes and a legacy approval all run there; '
              'only a post-quantum approval is refused, by at_client');
    });

    test('the deprecated postureForApprover gives --posture, else at_client\'s '
        'default', () {
      final parser = args.createStatusCommandParser();
      expect(
          // ignore: deprecated_member_use_from_same_package
          AuthCliArgs.postureForApprover(
              parser.parse(['--posture', 'pqActive'])),
          same(PqPosture.pqActive));
      expect(
          // ignore: deprecated_member_use_from_same_package
          AuthCliArgs.postureForApprover(parser.parse([])),
          same(AtClientPreference().posture),
          reason: 'what 1.2.1 returned, kept for a caller of the published '
              'API');
    });

    test('a bare invocation runs onboard, with a warning that hides secrets',
        () {
      final implicit =
          withImplicitOnboard([...aliceOnLoopback, '-c', 'cram-s3cret']);
      expect(implicit.arguments,
          ['onboard', ...aliceOnLoopback, '-c', 'cram-s3cret'],
          reason: 'as 1.x did, so instructions that omit the command still '
              'activate the atSign');
      expect(implicit.warning, contains('Deprecated'));
      expect(implicit.warning, isNot(contains('cram-s3cret')),
          reason: 'the warning goes to stderr, and the arguments can carry '
              'the CRAM secret');

      for (final named in [
        ['onboard', '-a', '@alice', '-r', '127.0.0.1:1'],
        ['--version'],
        ['-h'],
        ['--help'],
      ]) {
        final unchanged = withImplicitOnboard(named);
        expect(unchanged.arguments, named,
            reason: '$named names a command or asks for help or the version');
        expect(unchanged.warning, isNull);
      }
    });

    test('wrappedMain inserts onboard before parsing', () async {
      // NOTE: --help stops at onboard's usage, so this needs no atServer.
      expect(
          await wrappedMain([...aliceOnLoopback, '--help'],
              program: 'at_activate', programVersion: null),
          0,
          reason: 'with no insertion, a leading -a reaches the top-level '
              'parser, which has no such option');
      expect(
          await wrappedMain(['--version'],
              program: 'at_activate', programVersion: null),
          0,
          reason: 'a leading option that is not a command must still be '
              'served');
    });

    test('an approver may still name pqActive', () {
      final parsed =
          args.createStatusCommandParser().parse(['--posture', 'pqActive']);
      expect(ProgramDefaults.none.postureFor(parsed).posture,
          same(PqPosture.pqActive),
          reason: 'a named posture wins over the inherited default');
    });

    test('a named posture is the one that comes back', () {
      final parsed =
          args.createStatusCommandParser().parse(['--posture', 'pqActive']);
      expect(AuthCliArgs.postureIn(parsed), same(PqPosture.pqActive));
    });

    test('an unknown posture is refused by the parser', () {
      expect(
          () =>
              args.createStatusCommandParser().parse(['--posture', 'rollout2']),
          throwsA(isA<ArgParserException>().having(
              (e) => e.message, 'message', contains('not an allowed value'))),
          reason: 'the old stage names are exactly what a user would try, and '
              'a silently accepted one would run the default stage');
    });
  });
}

/// Stands in for stdout or stderr, keeping what is written to it.
class _Captured implements Stdout {
  final List<String> written = [];

  /// What was written, without colour codes.
  String get plain =>
      written.join().replaceAll(RegExp(r'\x1b\[[0-9;]*[A-Za-z]'), '');

  @override
  void write(Object? object) => written.add('$object');

  @override
  void writeln([Object? object = '']) => written.add('$object\n');

  @override
  bool get hasTerminal => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
