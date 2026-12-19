import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_client_cli/src/commands/auth_cli.dart' show wrappedMain;
import 'package:at_client_cli/src/commands/auth_cli_args.dart'
    show ProgramDefaults;
import 'package:at_commons/at_builders.dart' show VerbBuilder;
import 'package:at_lookup/at_lookup.dart'
    show
        AtAuthenticator,
        AtLookUpException,
        AtLookupMuxable,
        FixedSecondaryAddressFinder,
        SecondaryAddress,
        SecondaryAddressFinder;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'fake_terminal.dart';
import 'from_recorder.dart';
import 'keyfile_helpers.dart';
import 'lifecycle_rig.dart';

/// What a run of at_activate did, with the streams it printed to.
typedef _Run = ({int code, CapturedOutput out, CapturedOutput err});

/// The grants an `AtActivateRun` answers.
typedef _Grants = ({bool isPrimary, Map<String, String> namespaces});

/// The `enroll:fetch` an ask for the grants of enrollment `e-1` sends.
const _fetch = 'enroll:fetch:{"enrollmentId":"e-1"}\n';

/// A host program's `AtActivateCommand.inRun` command, handed an
/// `AtActivateRun` by at_activate: the arguments every command shares, the
/// opener and `grantsHeld()`, which answers as `Atsign.grantsHeldBy` does
/// through the run's connections.
///
/// Catalogue: features/at_client_cli/at_activate_run.feature
///
/// A run is in this process, through `wrappedMain`, with the connections a
/// program gives `AtActivate.main`; the atServer is a mock that records each
/// connection it is built for and each command it is sent. The interrupt
/// scenario runs in a process of its own, in
/// `at_activate_run_interrupt_test.dart`.
void main() {
  AtSignLogger.root_level = 'SHOUT';
  late Directory dir;
  late _AtServer server;

  setUpAll(() => registerFallbackValue(_FakeVerbBuilder()));

  setUp(() {
    dir = Directory.systemTemp.createTempSync('at_activate_run_');
    server = _AtServer();
  });

  tearDown(() async {
    for (final client
        in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
      await client.stop();
    }
    AtClientImpl.atClientInstanceMap.clear();
    AtClientManager.getInstance().reset();
    AtSignLogger.root_level = 'SHOUT';
    dir.deleteSync(recursive: true);
  });

  /// A keyfile of [approvingAtSign]'s at a path under the test's directory:
  /// primary, or enrolled as [enrollmentId], recording [grants] when they are
  /// given, encrypted under [passPhrase] when one is given.
  Future<String> keyfile(
      {String name = 'key',
      String? enrollmentId,
      Map<String, String>? grants,
      String? passPhrase}) async {
    final path = '${dir.path}/$name.atKeys';
    final keys = randomLegacyKeys(enrollmentId: enrollmentId);
    if (grants != null) {
      keys.recordEnrollmentSnapshot(enrollmentId!,
          namespaces: grants, appName: 'buzz', deviceName: 'pixel');
    }
    await FileAtKeysIo(filePath: (_) => path, passPhrase: passPhrase)
        .write(approvingAtSign, keys);
    return path;
  }

  /// A command line naming `conveyor` on [keys], with [extra].
  List<String> commandArgs(String keys, [List<String> extra = const []]) => [
        'conveyor', '-a', approvingAtSign, '-k', keys, //
        '-r', '127.0.0.1:1', '--mca', '1',
        ...extra,
      ];

  /// at_activate run through `wrappedMain` on [args] as [program], with the
  /// commands and connections given, over [atLookUp] for a client the run
  /// opens, with [stdin] as its standard input.
  Future<_Run> run(List<String> args,
      {List<AtActivateCommand> commands = const [],
      String program = 'noports_test',
      String? programVersion = '6.1.0',
      bool connected = true,
      MockAtLookupImpl? atLookUp,
      FakeStdin? stdin}) async {
    final out = CapturedOutput();
    final err = CapturedOutput();
    final code = await IOOverrides.runZoned(
        () => wrappedMain(args,
            program: program,
            programVersion: programVersion,
            defaults: ProgramDefaults.none,
            commands: commands,
            connections: connected ? server.connections : null,
            atLookUp: atLookUp),
        stdin: () => stdin ?? FakeStdin(),
        stdout: () => out,
        stderr: () => err);
    return (code: code, out: out, err: err);
  }

  /// A command that asks for its grants and keeps the answer.
  AtActivateCommand asking(List<_Grants> answers, {int code = 0}) =>
      AtActivateCommand.inRun('conveyor', usage: 'Asks.', run: (r) async {
        answers.add(await r.grantsHeld());
        return code;
      });

  group('A command added with inRun', () {
    /// Catalogue: features/at_client_cli/at_activate_run.feature
    test(
        'A command added with inRun is run with its arguments, the opener and '
        'the grants ask', () async {
      final keys = await keyfile();
      final given = <ArgResults>[];
      final inRunOpened = <AtClient>[];
      final builtInOpened = <AtClient>[];
      final inRun = AtActivateCommand.inRun('conveyor', usage: 'Asks.',
          run: (r) async {
        given.add(r.args);
        inRunOpened.add(await r.open(waitForPqStartup: false));
        return 7;
      });
      final oldWay = AtActivateCommand('conveyor', usage: 'Asks.',
          run: (args, open) async {
        builtInOpened.add(await open(waitForPqStartup: false));
        return 7;
      });
      final line = commandArgs(keys, ['--kems', 'ml-kem-1024', '-v']);

      final first = await run(line,
          commands: [inRun], atLookUp: _openingServer().lookUp);
      final second = await run(line,
          commands: [oldWay], atLookUp: _openingServer().lookUp);

      expect(given, hasLength(1));
      expect(given.single.name, 'conveyor');
      expect(given.single[AuthCliArgs.argNameAtSign], approvingAtSign);
      expect(given.single[AuthCliArgs.argNameAtKeys], keys);
      expect(given.single[AuthCliArgs.argNameKems], 'ml-kem-1024');
      expect(given.single[AuthCliArgs.argNameVerbose], isTrue);
      expect(first.code, 7, reason: first.err.text);
      expect(second.code, 7, reason: second.err.text);
      expect(_describe(inRunOpened.single), _describe(builtInOpened.single),
          reason: 'the opener opens as a 1.3.0 command\'s does');
      expect(_describe(inRunOpened.single)['appName'], 'noports_test',
          reason: 'the control: the description holds the program');
      expect(inRunOpened.single.isStopped, isTrue,
          reason: 'at_activate stops the client the opener opened');
    });

    /// Catalogue: features/at_client_cli/at_activate_run.feature
    test('A command added the 1.3.0 way is unchanged', () async {
      final keys = await keyfile(passPhrase: 'a pass phrase');
      final stdin = FakeStdin(input: 'a pass phrase\n');
      ArgResults? given;
      ClientOpener? opener;
      var readsWhenCalled = -1;
      final command = AtActivateCommand('conveyor', usage: 'Asks.',
          run: (args, open) async {
        readsWhenCalled = stdin.reads;
        given = args;
        opener = open;
        return 3;
      });

      final run_ = await run(commandArgs(keys, ['--pass-phrase-file', '-']),
          commands: [command], stdin: stdin);

      expect(run_.code, 3, reason: run_.err.text);
      expect(given?.name, 'conveyor');
      expect(opener, isNotNull);
      expect(readsWhenCalled, 0,
          reason: 'no pass phrase is read before it runs, though its keyfile '
              'needs one');
    });

    /// Catalogue: features/at_client_cli/at_activate_run.feature
    test(
        'The grants ask answers as grantsHeldBy does, on the run\'s '
        'connections', () async {
      final keys = await keyfile(enrollmentId: 'e-1');
      final before = File(keys).readAsBytesSync();
      server.holds({'sshnp': 'rw'});
      final answers = <_Grants>[];

      final run_ =
          await run(commandArgs(keys), commands: [asking(answers)]);

      expect(run_.code, 0, reason: run_.err.text);
      expect(answers.single.isPrimary, isFalse);
      expect(answers.single.namespaces, {'sshnp': 'rw'});
      expect(server.built, hasLength(1),
          reason: 'one connection, through the program\'s connections');
      final built = server.built.single;
      expect(built.atSign, approvingAtSign);
      expect(built.rootDomain.rootDomain, '127.0.0.1');
      expect(built.rootDomain.rootPort, 1);
      expect(built.finder, same(server.atDirectory),
          reason: 'the atDirectory the program gave');
      verify(() => server.lookUp.pkamAuthenticate()).called(1);
      final sent = verify(() => server.lookUp
              .executeCommand(captureAny(), auth: any(named: 'auth')))
          .captured;
      expect(sent, [_fetch], reason: 'the one request is the fetch');
      verify(() => server.lookUp.close()).called(1);
      expect(File(keys).readAsBytesSync(), before,
          reason: 'the keyfile is unchanged');
      final from = await _fromOf(built.authenticator!);
      expect(from['appName'], 'noports_test',
          reason: 'the ask names the program as the opener\'s clients do');
      expect(from['appVersion'], '6.1.0');
    });

    /// Catalogue: features/at_client_cli/at_activate_run.feature
    test('Primary keys and recorded grants are answered without a connection',
        () async {
      server.holds({'other': 'rw'});
      final primary = <_Grants>[];
      final recorded = <_Grants>[];

      final first = await run(commandArgs(await keyfile()),
          commands: [asking(primary)]);
      final second = await run(
          commandArgs(await keyfile(
              name: 'recorded',
              enrollmentId: 'e-1',
              grants: {'sshrvd': 'r', 'sshnp': 'rw'})),
          commands: [asking(recorded)]);

      expect(first.code, 0, reason: first.err.text);
      expect(second.code, 0, reason: second.err.text);
      expect(primary.single.isPrimary, isTrue);
      expect(primary.single.namespaces, {'*': 'rw', '__manage': 'rw'});
      expect(recorded.single.isPrimary, isFalse);
      expect([
        for (final e in recorded.single.namespaces.entries)
          '${e.key}: ${e.value}'
      ], [
        'sshrvd: r',
        'sshnp: rw'
      ]);
      expect(server.built, isEmpty, reason: 'no connection was made');
    });

    /// Catalogue: features/at_client_cli/at_activate_run.feature
    test('Each ask reads afresh', () async {
      final keys = await keyfile(enrollmentId: 'e-1');
      final answers = <_Grants>[];
      final command =
          AtActivateCommand.inRun('conveyor', usage: 'Asks.', run: (r) async {
        server.holds({'sshnp': 'rw'});
        answers.add(await r.grantsHeld());
        server.holds({'sshrvd': 'r'});
        answers.add(await r.grantsHeld());
        return 0;
      });

      final run_ = await run(commandArgs(keys), commands: [command]);

      expect(run_.code, 0, reason: run_.err.text);
      expect([for (final a in answers) a.namespaces], [
        {'sshnp': 'rw'},
        {'sshrvd': 'r'}
      ]);
      expect(server.built, hasLength(2), reason: 'each ask made its own');
    });
  });

  group('The keyfile\'s pass phrase', () {
    /// What a test does inside the command, once it has been called.
    Future<void> Function()? beforeAsking;
    setUp(() => beforeAsking = null);

    /// A command that records how much of standard input [stdin] had been
    /// read when it was called, then asks for its grants and opens a client.
    AtActivateCommand reading(FakeStdin stdin, List<int> reads,
            List<_Grants> answers, List<String> events) =>
        AtActivateCommand.inRun('conveyor', usage: 'Asks.', run: (r) async {
          reads.add(stdin.reads);
          events.addAll(stdin.events);
          await beforeAsking?.call();
          answers.add(await r.grantsHeld());
          await r.open(waitForPqStartup: false);
          reads.add(stdin.reads);
          return 0;
        });

    /// Catalogue: features/at_client_cli/at_activate_run.feature
    test('The keyfile\'s pass phrase is read before the command runs',
        () async {
      final keys = await keyfile(passPhrase: 'a pass phrase');
      final routes = <String, ({List<String> extra, FakeStdin stdin})>{
        'standard input': (
          extra: ['--pass-phrase-file', '-'],
          stdin: FakeStdin(input: 'a pass phrase\n'),
        ),
        'a file': (
          extra: ['--pass-phrase-file', '${dir.path}/phrase'],
          stdin: FakeStdin(),
        ),
        'a prompt': (
          extra: const <String>[],
          stdin: FakeStdin(hasTerminal: true, input: 'a pass phrase\n'),
        ),
      };
      for (final MapEntry(key: route, value: (:extra, :stdin))
          in routes.entries) {
        final reads = <int>[];
        final answers = <_Grants>[];
        final events = <String>[];
        File('${dir.path}/phrase').writeAsStringSync('a pass phrase\n');
        beforeAsking = () async {
          File('${dir.path}/phrase').deleteSync();
        };

        final run_ = await run(commandArgs(keys, extra),
            commands: [reading(stdin, reads, answers, events)],
            stdin: stdin,
            atLookUp: _openingServer().lookUp);

        expect(run_.code, 0, reason: '$route: ${run_.err.text}');
        expect(answers, hasLength(1), reason: route);
        if (route == 'standard input') {
          expect(reads.first, greaterThan(0),
              reason: '$route: read before the command is called');
        }
        if (route == 'a prompt') {
          expect(events, contains('read(echo=false)'),
              reason: '$route: asked for, hidden, before the command');
        }
        expect(reads.last, reads.first,
            reason: '$route: the grants ask and the opener read nothing more');
      }
    });

    /// Catalogue: features/at_client_cli/at_activate_run.feature
    test('A keyfile that needs no pass phrase', () async {
      final plain = await keyfile();
      final lines = <String, List<String>>{
        'a keyfile that needs none, a pass phrase named':
            commandArgs(plain, ['--pass-phrase-file', '-']),
        'no keyfile': commandArgs('${dir.path}/absent.atKeys',
            ['--pass-phrase-file', '-']),
      };

      for (final MapEntry(key: name, value: line) in lines.entries) {
        final stdin = FakeStdin(hasTerminal: true, input: 'unused\n');
        final seen = <FakeStdin>[];
        final command = AtActivateCommand.inRun('conveyor', usage: 'Asks.',
            run: (r) async {
          seen.add(stdin);
          expect(stdin.events, isEmpty,
              reason: '$name: nothing was read before the command');
          return 0;
        });

        final run_ = await run(line, commands: [command], stdin: stdin);

        expect(run_.code, 0, reason: '$name: ${run_.err.text}');
        expect(seen, hasLength(1), reason: '$name: the command was called');
      }
    });
  });

  group('The pass phrase cannot be read', () {
    /// Catalogue: features/at_client_cli/at_activate_run.feature
    test('a route the command line names cannot supply it', () async {
      final keys = await keyfile(passPhrase: 'a pass phrase');
      final lines = <String, ({List<String> extra, FakeStdin stdin})>{
        'a file that is not there': (
          extra: ['--pass-phrase-file', '${dir.path}/absent'],
          stdin: FakeStdin(),
        ),
        'standard input that holds none': (
          extra: ['--pass-phrase-file', '-'],
          stdin: FakeStdin(),
        ),
        'it is given two ways': (
          extra: ['-P', 'a pass phrase', '--pass-phrase-file', '-'],
          stdin: FakeStdin(),
        ),
      };

      for (final MapEntry(key: name, value: (:extra, :stdin))
          in lines.entries) {
        var called = 0;
        final command = AtActivateCommand.inRun('conveyor', usage: 'Asks.',
            run: (r) async {
          called++;
          return 0;
        });
        final builtIn = await run(
            ['list', ...commandArgs(keys, extra).skip(1)],
            stdin: stdin,
            atLookUp: _openingServer().lookUp);

        final run_ = await run(commandArgs(keys, extra),
            commands: [command], stdin: FakeStdin(input: ''));

        expect(called, 0, reason: '$name: the command is not called');
        expect(run_.code, 1, reason: name);
        final said = _argumentErrorOf(run_.err.text, 'conveyor');
        expect(said, isNotNull, reason: '$name: ${run_.err.text}');
        expect(said, _argumentErrorOf(builtIn.err.text, 'list'),
            reason: '$name: reported as at_activate\'s own commands report it');
      }
    });

    /// Catalogue: features/at_client_cli/at_activate_run.feature
    test('the command line gives no route that could', () async {
      final keys = await keyfile(passPhrase: 'a pass phrase');
      final lines = <String, List<String>>{
        'no route is named': const [],
        'the pass phrase is empty': ['-P', ''],
      };

      for (final MapEntry(key: name, value: extra) in lines.entries) {
        var called = 0;
        final command = AtActivateCommand.inRun('conveyor', usage: 'Asks.',
            run: (r) async {
          called++;
          return 0;
        });
        final builtIn = await run(['list', ...commandArgs(keys, extra).skip(1)],
            atLookUp: _openingServer().lookUp);
        server.built.clear();

        final run_ = await run(commandArgs(keys, extra), commands: [command]);

        expect(called, 0, reason: '$name: the command is not called');
        expect(run_.code, 1, reason: '$name: ${run_.err.text}');
        expect(run_.err.text, contains('passphrase is wrong or missing'),
            reason: name);
        expect(run_.err.text, _withoutConnecting(builtIn.err.text),
            reason: '$name: reported as at_activate\'s own commands report it');
        expect(run_.out.text, isEmpty, reason: name);
        expect(server.built, isEmpty, reason: '$name: nothing connected');
      }
    });

    /// Catalogue: features/at_client_cli/at_activate_run.feature
    test('nothing is entered at a terminal', () async {
      final keys = await keyfile(passPhrase: 'a pass phrase');
      for (final input in ['', '\n']) {
        var called = 0;
        final command = AtActivateCommand.inRun('conveyor', usage: 'Asks.',
            run: (r) async {
          called++;
          return 0;
        });
        final builtIn = await run(['list', ...commandArgs(keys).skip(1)],
            stdin: FakeStdin(hasTerminal: true, input: input),
            atLookUp: _openingServer().lookUp);

        final run_ = await run(commandArgs(keys),
            commands: [command],
            stdin: FakeStdin(hasTerminal: true, input: input));

        expect(called, 0, reason: 'the command is not called');
        expect(run_.code, 1, reason: run_.err.text);
        expect(_argumentErrorOf(run_.err.text, 'conveyor'),
            'No pass phrase was entered.');
        expect(_argumentErrorOf(builtIn.err.text, 'list'),
            'No pass phrase was entered.');
      }
    });
  });

  group('Errors that escape the command', () {
    /// Catalogue: features/at_client_cli/at_activate_run.feature
    test('Keys the grants ask cannot use', () async {
      final pending = '${dir.path}/pending.atKeys';
      await fileRequest(keysPath: pending, rootPort: 1, namespace: 'conveyor');
      final other = '${dir.path}/other.atKeys';
      await FileAtKeysIo(filePath: (_) => other)
          .write(approvingAtSign, AtKeys());
      final kinds = <String, String>{
        'absent': '${dir.path}/absent.atKeys',
        'no credential for the Atsign': other,
        'only a pending enrollment': pending,
      };

      for (final MapEntry(key: kind, value: keys) in kinds.entries) {
        final builtIn = await run(['list', ...commandArgs(keys).skip(1)]);

        final run_ = await run(commandArgs(keys),
            commands: [asking([])]);

        expect(builtIn.code, 1, reason: '$kind: the control, the opener');
        expect(builtIn.err.text, isNotEmpty, reason: kind);
        expect(run_.code, 1, reason: '$kind: ${run_.err.text}');
        expect(run_.err.text, _withoutConnecting(builtIn.err.text),
            reason: '$kind: reported as the opener\'s refusal is');
        expect(run_.err.text, isNot(contains('ERROR: conveyor')),
            reason: '$kind: not reported as any other exception');
      }
    });

    /// Catalogue: features/at_client_cli/at_activate_run.feature
    test('The atServer refuses the credential', () async {
      final keys = await keyfile(enrollmentId: 'e-1');
      when(() => server.lookUp.pkamAuthenticate()).thenAnswer((_) async =>
          throw AtLookUpException('AT0027', 'enrollment e-1 is revoked'));
      final thrower = AtActivateCommand.inRun('conveyor', usage: 'Throws.',
          run: (r) async => throw StateError('the command threw'));

      final refused =
          await run(commandArgs(keys), commands: [asking([])]);
      final thrown = await run(commandArgs(keys), commands: [thrower]);

      expect(thrown.code, 1, reason: 'the control: any other exception');
      expect(thrown.err.text,
          contains('ERROR: conveyor : Bad state: the command threw'));
      expect(refused.code, 1, reason: refused.err.text);
      expect(
          refused.err.text,
          contains('ERROR: conveyor : Exception: the atServer refused '
              '$approvingAtSign'));
      expect(refused.err.text, contains('(revoked)'));
      expect(refused.err.text,
          contains('Please try again or contact support@atsign.com'));
    });

    /// Catalogue: features/at_client_cli/at_activate_run.feature
    test('A command abandons its grants ask', () async {
      final keys = await keyfile(enrollmentId: 'e-1');
      final cases = <String, Future<void> Function(Completer<bool> pkam)>{
        'fails later': (pkam) async {
          pkam.completeError(
              AtLookUpException('AT0027', 'enrollment e-1 is revoked'));
        },
        'answers later': (pkam) async {
          server.holds({'sshnp': 'rw'});
          pkam.complete(true);
        },
        'fails later, once connected': (pkam) async {
          when(() => server.lookUp.executeCommand(_fetch, auth: true))
              .thenThrow(AtTimeoutException('no answer from the atServer'));
          pkam.complete(true);
        },
      };

      for (final MapEntry(key: name, value: finish) in cases.entries) {
        server = _AtServer();
        final unhandled = <Object>[];
        final done = Completer<void>();

        // NOTE: the completers are made inside the guarded zone; a future
        // made outside it cannot carry an error into it.
        unawaited(runZonedGuarded(() async {
          try {
            final pkam = Completer<bool>();
            final reached = Completer<void>();
            when(() => server.lookUp.pkamAuthenticate()).thenAnswer((_) {
              reached.complete();
              return pkam.future;
            });
            final command = AtActivateCommand.inRun('conveyor',
                usage: 'Abandons.', run: (r) async {
              // ignore: unawaited_futures
              r.grantsHeld();
              return 4;
            });

            final run_ = await run(commandArgs(keys), commands: [command]);
            final printed = (run_.out.text, run_.err.text);
            expect(run_.code, 4, reason: '$name: ${run_.err.text}');
            await reached.future.timeout(const Duration(seconds: 5));
            verifyNever(() => server.lookUp.close());

            await finish(pkam);
            await Future<void>.delayed(const Duration(milliseconds: 100));

            expect((run_.out.text, run_.err.text), printed,
                reason: '$name: nothing more is printed');
            verify(() => server.lookUp.close()).called(1);
            done.complete();
          } catch (e, s) {
            done.completeError(e, s);
          }
        }, (e, s) => unhandled.add(e)));
        await done.future;

        expect(unhandled, isEmpty,
            reason: '$name: the dropped ask is not an unhandled error');
      }
    });
  });
}

class _FakeVerbBuilder extends Fake implements VerbBuilder {}

/// A connection the run asked to have built.
typedef _Built = ({
  String atSign,
  AtRootDomain rootDomain,
  AtAuthenticator? authenticator,
  SecondaryAddressFinder? finder,
});

/// The atServer a test's run connects to through its
/// `AtActivateConnections`: every connection is [lookUp], recorded in
/// [built], and the atDirectory is [atDirectory].
final class _AtServer {
  _AtServer() {
    lookUp = lookUpAnswering(() async => true);
    when(lookUp.stopNotifications).thenAnswer((_) async {});
  }

  late final MockAtLookupImpl lookUp;
  final built = <_Built>[];

  /// The atDirectory the program gives, which names the loopback.
  final SecondaryAddressFinder atDirectory =
      _LoopbackAtDirectory();

  late final connections = AtActivateConnections(
      lookUps: (
          {required String atSign,
          required AtRootDomain rootDomain,
          required AtAuthenticator? authenticator,
          SecondaryAddressFinder? secondaryAddressFinder}) {
        built.add((
          atSign: atSign,
          rootDomain: rootDomain,
          authenticator: authenticator,
          finder: secondaryAddressFinder,
        ));
        return lookUp as AtLookupMuxable;
      },
      atDirectory: atDirectory);

  /// Makes the atServer answer an `enroll:fetch` of `e-1` with a record
  /// granting [namespaces].
  void holds(Map<String, String> namespaces) =>
      when(() => lookUp.executeCommand(_fetch, auth: true)).thenAnswer(
          (_) async => 'data:${jsonEncode({
                'appName': 'buzz',
                'deviceName': 'pixel',
                'namespace': namespaces,
                'status': 'approved',
              })}');
}

final class _LoopbackAtDirectory implements SecondaryAddressFinder {
  final _loopback = FixedSecondaryAddressFinder('127.0.0.1', 1);

  @override
  Future<SecondaryAddress> findSecondary(String atSign, {Duration? timeout}) =>
      _loopback.findSecondary(atSign, timeout: timeout);
}

/// An atServer a client authenticates to and that refuses everything the
/// client then sends.
({MockAtLookupImpl lookUp}) _openingServer() {
  final lookUp = lookUpAnswering(() async => true);
  Future<String> refused(Invocation _) async =>
      throw StateError('refused by the mocked atServer');
  when(() => lookUp.executeCommand(any(), auth: any(named: 'auth')))
      .thenAnswer(refused);
  when(() => lookUp.executeVerb(any())).thenAnswer(refused);
  when(lookUp.stopNotifications).thenAnswer((_) async {});
  return (lookUp: lookUp);
}

/// What [client] was opened with, in the terms the opener decides.
Map<String, Object?> _describe(AtClient client) {
  final preferences = client.getPreferences()!;
  return {
    'namespace': preferences.namespace,
    'rootDomain': preferences.rootDomain,
    'rootPort': preferences.rootPort,
    'appName': preferences.atClientParticulars.appName,
    'appVersion': preferences.atClientParticulars.appVersion,
    'kems': preferences.keyEstablishmentAlgorithms,
    'keys': client.atKeysIo!.describeSource(approvingAtSign),
  };
}

/// The clientConfig [authenticator] sends on its `from:` for
/// [approvingAtSign].
Future<Map<String, dynamic>> _fromOf(AtAuthenticator authenticator) async {
  final prefix = 'from:$approvingAtSign:clientConfig:';
  final recorder = FromRecorder();
  await authenticator(recorder);
  expect(recorder.from, startsWith(prefix));
  return jsonDecode(recorder.from!.substring(prefix.length).trim())
      as Map<String, dynamic>;
}

/// [err] without the line a client's opening prints before it connects.
String _withoutConnecting(String err) =>
    err.replaceFirst('Connecting ... \n', '');

/// The `Argument error for command <name>: ...` line in [err], or null.
String? _argumentErrorOf(String err, String name) {
  final prefix = 'Argument error for command $name: ';
  for (final line in err.split('\n')) {
    if (line.startsWith(prefix)) return line.substring(prefix.length);
  }
  return null;
}
