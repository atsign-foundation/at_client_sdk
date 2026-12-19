import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_client_cli/src/register/onboarding_util.dart'
    show OnboardingUtil;
import 'package:at_client_cli/src/commands/auth_cli.dart'
    show EnrollerSettings, enrollerSettingsFrom, wrappedMain;
import 'package:at_client_cli/src/commands/auth_cli_args.dart'
    show ProgramDefaults;
import 'package:at_commons/at_builders.dart';
import 'package:at_demo_data/at_demo_data.dart' as demo;
import 'package:at_lookup/at_lookup.dart'
    show
        AtAuthenticator,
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

class _FakeVerbBuilder extends Fake implements VerbBuilder {}

/// What a run of at_activate did: its exit code and what it printed.
typedef _Run = ({int code, String out, String err});

/// A program runs at_activate as its own, with its own defaults, commands
/// and version, and at_activate given none of these behaves as before.
///
/// Catalogue: features/at_client_cli/at_activate_for_a_host_program.feature
///
/// A run is in this process, through `wrappedMain`, which `AtActivate.main`
/// calls with the defaults and commands it is given, where it needs a mocked
/// atServer; otherwise through `AtActivate.main` itself. The mocked atServer
/// records what it is sent. What a posture or a KEM list changed is read
/// where it lands: on the enrollment request sent, or on the preferences of
/// the client the run opened.
void main() {
  AtSignLogger.root_level = 'SHOUT';
  late Directory dir;
  final atClientCliVersion = pubspecVersion();

  setUpAll(() => registerFallbackValue(_FakeVerbBuilder()));

  setUp(() => dir = Directory.systemTemp.createTempSync('host_program_'));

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

  /// at_activate run with [args] through `wrappedMain` as [program], with
  /// [defaults] and [commands], over [atLookUp], with [stdin] as its
  /// standard input.
  Future<_Run> run(List<String> args,
      {ProgramDefaults defaults = ProgramDefaults.none,
      List<AtActivateCommand> commands = const [],
      String program = 'at_activate',
      String? programVersion,
      MockAtLookupImpl? atLookUp,
      FakeStdin? stdin}) async {
    final out = CapturedOutput();
    final err = CapturedOutput();
    final code = await IOOverrides.runZoned(
        () => wrappedMain(args,
            program: program,
            programVersion: programVersion,
            defaults: defaults,
            commands: commands,
            atLookUp: atLookUp),
        stdin: () => stdin ?? FakeStdin(),
        stdout: () => out,
        stderr: () => err);
    return (code: code, out: out.text, err: err.text);
  }

  /// `AtActivate.main` run with [args] and what it is given.
  Future<_Run> runMain(List<String> args,
      {String program = 'at_activate',
      String? programVersion,
      PqPosture? defaultPosture,
      List<String>? defaultKems,
      String? requiredKem,
      List<AtActivateCommand> commands = const [],
      AtActivateConnections? connections}) async {
    final out = CapturedOutput();
    final err = CapturedOutput();
    final code = await IOOverrides.runZoned(
        () => AtActivate.main(args,
            program: program,
            programVersion: programVersion,
            defaultPosture: defaultPosture,
            defaultKems: defaultKems,
            requiredKem: requiredKem,
            commands: commands,
            connections: connections),
        stdin: () => FakeStdin(),
        stdout: () => out,
        stderr: () => err);
    return (code: code, out: out.text, err: err.text);
  }

  /// A keyfile of [approvingAtSign]'s at a path under the test's directory,
  /// holding the live keys of no enrollment.
  Future<String> keyfile({String name = 'key'}) async {
    final path = '${dir.path}/$name.atKeys';
    await FileAtKeysIo(filePath: (_) => path)
        .write(approvingAtSign, randomLegacyKeys());
    return path;
  }

  /// The enroll command line for [approvingAtSign] on a new keyfile, with
  /// [extra].
  List<String> enrollArgs([List<String> extra = const []]) => [
        'enroll', '-a', approvingAtSign, '-k', '${dir.path}/new.atKeys', //
        '-r', '127.0.0.1:1',
        '-s', 'ABC123', '-p', 'wavi', '-d', 'phone', '-n', 'wavi:rw',
        ...extra,
      ];

  /// The onboard command line for `@newborn` on a new keyfile, its key
  /// backup question answered.
  List<String> onboardArgs() => [
        'onboard', '-a', '@newborn', '-k', '${dir.path}/new.atKeys', //
        '-r', '127.0.0.1:1', '-c', 'the-one-time-secret', '-y',
      ];

  /// A command line naming [command] on [keys] for [approvingAtSign], with
  /// [extra].
  List<String> commandArgs(String command, String keys,
          [List<String> extra = const []]) =>
      [
        command, '-a', approvingAtSign, '-k', keys, //
        '-r', '127.0.0.1:1', '--mca', '1',
        ...extra,
      ];

  group("a host's default posture applies when --posture is unset", () {
    test('onboard', () async {
      final server = _onboardingServer();

      final run_ = await run(onboardArgs(),
          defaults: const ProgramDefaults(posture: PqPosture.pqActive),
          atLookUp: server.lookUp);

      expect(run_.code, 0, reason: run_.err);
      final request = _enrollmentRequest(server.sent);
      expect(request['signingAlgo'], 'mldsa65',
          reason: 'pqActive authenticates with ML-DSA-65; at_client\'s '
              'default posture, legacy, with rsa2048');
      expect(_dataSigningAlgorithms(request), ['mldsa65'],
          reason: 'pqActive signs data with ML-DSA-65');
    });

    test('enroll', () async {
      final server = _enrollmentServer();

      final run_ = await run(enrollArgs(),
          defaults: const ProgramDefaults(posture: PqPosture.pqActive),
          atLookUp: server.lookUp);

      expect(run_.err, contains('refused by the mocked atServer'),
          reason: 'the control: the request was sent');
      final request = _enrollmentRequest(server.sent);
      expect(request['signingAlgo'], 'mldsa65');
      expect(_dataSigningAlgorithms(request), ['mldsa65']);
    });

    test('approve', () async {
      final keys = await keyfile();

      final server = _heldServer();

      final running = run(commandArgs('approve', keys, ['-i', 'e-1']),
          defaults: const ProgramDefaults(posture: PqPosture.pqActive),
          atLookUp: server.lookUp);
      final client = await _clientWhileRunning();
      final posture = _postureOf(client);
      server.release();
      await running;

      expect(posture, _postureOf(PqPosture.pqActive));
    });
  });

  test("a host's default posture applies to the onboard a command line implies",
      () async {
    final server = _onboardingServer();

    final run_ = await run(onboardArgs().skip(1).toList(),
        defaults: const ProgramDefaults(posture: PqPosture.pqActive),
        atLookUp: server.lookUp);

    expect(run_.code, 0, reason: run_.err);
    expect(run_.err, contains('no command was given, so this runs "onboard"'),
        reason: 'the control: the onboard was implied');
    final request = _enrollmentRequest(server.sent);
    expect(request['signingAlgo'], 'mldsa65');
    expect(_dataSigningAlgorithms(request), ['mldsa65']);
  });

  test("--posture overrides a host's default posture", () async {
    final server = _enrollmentServer();

    await run(enrollArgs(['--posture', 'legacy']),
        defaults: const ProgramDefaults(posture: PqPosture.pqActive),
        atLookUp: server.lookUp);

    final request = _enrollmentRequest(server.sent);
    expect(request['signingAlgo'], 'rsa2048');
    expect(request, contains('encryptedAPKAMSymmetricKey'),
        reason: 'legacy wraps the enrollment\'s key to the atSign\'s '
            'encryption key');
    expect(_advertisedKems(request), isEmpty);
  });

  test("a command that takes a host's default posture says nothing about it",
      () async {
    final notice = AuthCliArgs.postureForEnroller(
        AuthCliArgs().createEnrollCommandParser().parse([])).notice!;

    final run_ = await run(enrollArgs(),
        defaults: const ProgramDefaults(posture: PqPosture.pqActive),
        atLookUp: _enrollmentServer().lookUp);

    expect(run_.err, contains('refused by the mocked atServer'),
        reason: 'the control: enroll ran as far as sending its request');
    expect(run_.err, isNot(contains(notice)));
    expect(run_.err, isNot(contains('--posture')));
  });

  test('the --posture help states the default in force', () async {
    final run_ = await runMain(['--help'], defaultPosture: PqPosture.pqActive);

    expect(run_.code, 0);
    expect(_flat(run_.err), contains('Unset, every command runs at pqActive'));
    expect(run_.err, isNot(contains("at_client's default posture")));
  });

  test("at_activate with no host default keeps at_client's default", () async {
    final server = _enrollmentServer();
    final inherited = AtClientPreference().posture;
    final notice = AuthCliArgs.postureForEnroller(
        AuthCliArgs().createEnrollCommandParser().parse([])).notice!;

    final run_ = await run(enrollArgs(), atLookUp: server.lookUp);

    expect(_enrollmentRequest(server.sent)['signingAlgo'],
        inherited.authenticationKeyAlgorithm.name);
    expect(run_.err, contains(notice));
    expect(_flat(run_.err),
        isNot(contains('Unset, every command runs at pqActive')));
  });

  test('--kems sets the KEMs an enrollment mints', () async {
    final server = _enrollmentServer();

    await run(enrollArgs(['--posture', 'pqActive', '--kems', 'ml-kem-1024']),
        atLookUp: server.lookUp);

    expect(_advertisedKems(_enrollmentRequest(server.sent)), ['ml-kem-1024']);
  });

  test('--kems sets the KEMs an approving command seals to', () async {
    final keys = await keyfile();

    final server = _heldServer();

    final running = run(
        commandArgs('approve', keys,
            ['-i', 'e-1', '--posture', 'pqActive', '--kems', 'ml-kem-1024']),
        atLookUp: server.lookUp);
    final client = await _clientWhileRunning();
    final sealsTo = client.getPreferences()!.sealsToKeyAlgorithms;
    server.release();
    await running;

    expect(sealsTo, ['ml-kem-1024']);
  });

  test("a host's default KEMs apply when --kems is unset", () async {
    final server = _enrollmentServer();

    await run(enrollArgs(),
        defaults: const ProgramDefaults(
            posture: PqPosture.pqActive,
            kems: [SecretSharingAlgos.mlKem1024, SecretSharingAlgos.xWing]),
        atLookUp: server.lookUp);

    expect(_advertisedKems(_enrollmentRequest(server.sent)), ['ml-kem-1024'],
        reason: 'an enrollment request advertises a key for the first KEM '
            'its client mints');
    final preference = (await enrollerSettingsFrom(
            AuthCliArgs()
                .createEnrollCommandParser()
                .parse(enrollArgs().skip(1).toList()),
            program: 'at_activate',
            programVersion: null,
            connections: null,
            defaults: const ProgramDefaults(
                posture: PqPosture.pqActive,
                kems: [SecretSharingAlgos.mlKem1024, SecretSharingAlgos.xWing]),
            announcePosture: false))
        .preference;
    expect(preference.keyEstablishmentAlgorithms, ['ml-kem-1024', 'x-wing']);
    expect(preference.sealsToKeyAlgorithms, ['ml-kem-1024', 'x-wing']);
  });

  test("--kems overrides a host's default KEMs", () async {
    final server = _enrollmentServer();

    await run(enrollArgs(['--kems', 'ml-kem-1024']),
        defaults: const ProgramDefaults(
            posture: PqPosture.pqActive,
            kems: [SecretSharingAlgos.mlKem1024, SecretSharingAlgos.xWing]),
        atLookUp: server.lookUp);

    expect(_advertisedKems(_enrollmentRequest(server.sent)), ['ml-kem-1024']);
  });

  test("with no --kems and no host default, the posture's own KEMs apply",
      () async {
    final server = _enrollmentServer();

    await run(enrollArgs(['--posture', 'pqActive']), atLookUp: server.lookUp);

    final advertised = _advertisedKems(_enrollmentRequest(server.sent));
    expect(advertised, PqPosture.pqActive.keyEstablishmentAlgorithms);
    expect(advertised, ['x-wing'],
        reason: 'what pqActive mints');
  });

  test('--kems reads xwing as x-wing', () async {
    final server = _enrollmentServer();

    await run(
        enrollArgs(['--posture', 'pqActive', '--kems', 'ml-kem-1024,xwing']),
        atLookUp: server.lookUp);

    expect(_advertisedKems(_enrollmentRequest(server.sent)), ['ml-kem-1024'],
        reason: 'an enrollment request advertises a key for the first KEM '
            'its client mints');
    final preference = (await enrollerSettingsFrom(
            AuthCliArgs().createEnrollCommandParser().parse(enrollArgs(
                    ['--posture', 'pqActive', '--kems', 'ml-kem-1024,xwing'])
                .skip(1)
                .toList()),
            program: 'at_activate',
            programVersion: null,
            connections: null,
            announcePosture: false))
        .preference;
    expect(preference.keyEstablishmentAlgorithms, ['ml-kem-1024', 'x-wing']);
    expect(preference.sealsToKeyAlgorithms, ['ml-kem-1024', 'x-wing']);
  });

  test('--kems changes nothing in a legacy enrollment', () async {
    final withKems = _enrollmentServer();
    final without = _enrollmentServer();

    await run(enrollArgs(['--posture', 'legacy', '--kems', 'ml-kem-1024']),
        atLookUp: withKems.lookUp);
    expect(File('${dir.path}/new.atKeys').existsSync(), isFalse,
        reason: 'the second run starts from the same nothing');
    await run(enrollArgs(['--posture', 'legacy']), atLookUp: without.lookUp);

    final typed = _enrollmentRequest(withKems.sent);
    final plain = _enrollmentRequest(without.sent);
    expect(typed.keys.toList(), plain.keys.toList(),
        reason: 'the same fields, whose keys differ only as freshly minted '
            'keys do');
    for (final field in [
      'appName',
      'deviceName',
      'namespaces',
      'signingAlgo',
      'apkamKeysExpiryInMillis'
    ]) {
      expect(typed[field], plain[field], reason: field);
    }
    expect(typed, isNot(contains('metadata')),
        reason: 'no key package, so no KEM key is advertised');
    expect(_advertisedKems(typed), isEmpty);
  });

  test('--kems naming a KEM at_client does not mint is refused', () async {
    final server = _enrollmentServer();

    final run_ = await run(enrollArgs(['--kems', 'ml-kem-768']),
        atLookUp: server.lookUp);

    expect(run_.code, 1);
    expect(
        run_.err,
        contains('Argument error for command enroll: --kems: '
            '"ml-kem-768" is not a KEM at_client mints; give x-wing (or '
            'xwing), ml-kem-1024'));
    expect(server.sent, isEmpty);
    expect(File('${dir.path}/new.atKeys').existsSync(), isFalse);
  });

  test('--kems naming no KEM is refused', () async {
    final server = _enrollmentServer();

    final run_ =
        await run(enrollArgs(['--kems', ',']), atLookUp: server.lookUp);

    expect(run_.code, 1);
    expect(run_.err, contains('--kems names no KEM'));
    expect(server.sent, isEmpty);
    expect(File('${dir.path}/new.atKeys').existsSync(), isFalse);
  });

  test("a host's required KEM is enforced", () async {
    final server = _enrollmentServer();

    final run_ = await run(enrollArgs(['--kems', 'x-wing']),
        defaults: const ProgramDefaults(
            posture: PqPosture.pqActive,
            kems: [SecretSharingAlgos.mlKem1024],
            requiredKem: SecretSharingAlgos.mlKem1024),
        atLookUp: server.lookUp);

    expect(run_.code, 1);
    expect(run_.err, contains('--kems "x-wing": a list must hold ml-kem-1024'));
    expect(server.sent, isEmpty);
    expect(File('${dir.path}/new.atKeys').existsSync(), isFalse);
  });

  test("a host's command is run with the arguments it was given", () async {
    final keys = await keyfile();
    final calls = <ArgResults>[];

    final run_ = await run(
        commandArgs('conveyor', keys, ['--kems', 'ml-kem-1024', '-v']),
        commands: [
          _conveyor((args, open) async {
            calls.add(args);
            return 7;
          })
        ]);

    expect(calls, hasLength(1));
    final args = calls.single;
    expect(args.name, 'conveyor');
    expect(args[AuthCliArgs.argNameAtSign], approvingAtSign);
    expect(args[AuthCliArgs.argNameAtKeys], keys);
    expect(args[AuthCliArgs.argNameRootServer], '127.0.0.1:1');
    expect(args[AuthCliArgs.argNameMaxConnectAttempts], '1');
    expect(args[AuthCliArgs.argNameKems], 'ml-kem-1024');
    expect(args[AuthCliArgs.argNameVerbose], isTrue);
    expect(run_.code, 7);
  });

  test("a host's command opens a client at the posture and KEMs in force",
      () async {
    final keys = await keyfile();
    final server = _openingServer();
    AtClient? opened;

    final run_ = await run(
        commandArgs('conveyor', keys, ['--kems', 'ml-kem-1024']),
        program: 'noports_test',
        programVersion: '6.1.0',
        defaults: const ProgramDefaults(
            posture: PqPosture.pqActive,
            kems: [SecretSharingAlgos.mlKem1024, SecretSharingAlgos.xWing]),
        commands: [
          _conveyor((args, open) async {
            opened = await open(waitForPqStartup: false);
            return 0;
          })
        ],
        atLookUp: server.lookUp);

    expect(run_.code, 0, reason: run_.err);
    final preferences = opened!.getPreferences()!;
    expect(
        _postureOf(preferences.posture),
        _postureOf(PqPosture.pqActive.copyWith(
            keyEstablishmentAlgorithms: ['ml-kem-1024'],
            sealsToKeyAlgorithms: ['ml-kem-1024'])));
    expect(preferences.keyEstablishmentAlgorithms, ['ml-kem-1024']);
    expect(preferences.sealsToKeyAlgorithms, ['ml-kem-1024']);
    expect(opened!.atKeysIo!.describeSource(approvingAtSign), keys);
    final from = await _clientConfigsOn(server.lookUp, approvingAtSign);
    expect(from, isNotEmpty, reason: 'the control: it authenticated');
    for (final config in from) {
      expect(config['appName'], 'noports_test');
      expect(config['appVersion'], '6.1.0');
    }
  });

  test("a host's command can open a client at a posture it names", () async {
    final keys = await keyfile();
    AtClient? opened;

    final run_ = await run(
        commandArgs('conveyor', keys,
            ['--kems', 'ml-kem-1024', '--posture', 'pqActive']),
        defaults: const ProgramDefaults(posture: PqPosture.pqActive),
        commands: [
          _conveyor((args, open) async {
            opened =
                await open(posture: PqPosture.legacy, waitForPqStartup: false);
            return 0;
          })
        ],
        atLookUp: _openingServer().lookUp);

    expect(run_.code, 0, reason: run_.err);
    expect(
        _postureOf(opened!),
        _postureOf(PqPosture.legacy.copyWith(
            keyEstablishmentAlgorithms: ['ml-kem-1024'],
            sealsToKeyAlgorithms: ['ml-kem-1024'])),
        reason: 'legacy, the posture named, with the KEMs --kems names');
    expect(opened!.atKeysIo!.describeSource(approvingAtSign), keys);
  });

  test("a host's command's client opens in no namespace unless it names one",
      () async {
    final keys = await keyfile();
    String? unnamed;
    String? named;

    final run_ = await run(commandArgs('conveyor', keys),
        commands: [
          _conveyor((args, open) async {
            final first = await open(waitForPqStartup: false);
            unnamed = first.getPreferences()!.namespace;
            await first.stop();
            final second =
                await open(waitForPqStartup: false, namespace: 'sshnp');
            named = second.getPreferences()!.namespace;
            return 0;
          })
        ],
        atLookUp: _openingServer().lookUp);
    expect(run_.code, 0, reason: run_.err);
    expect(unnamed, isNull);
    expect(named, 'sshnp');

    final server = _heldServer();
    final running = run(commandArgs('approve', keys, ['-i', 'e-1']),
        atLookUp: server.lookUp);
    final own = await _clientWhileRunning();
    final ownNamespace = own.getPreferences()!.namespace;
    server.release();
    await running;
    expect(ownNamespace, 'at_activate',
        reason: "at_activate's own commands keep their namespace");
  });

  test("at_activate stops the clients a host's command leaves open", () async {
    final keys = await keyfile();
    final clients = <AtClient>[];

    final run_ = await run(commandArgs('conveyor', keys),
        commands: [
          _conveyor((args, open) async {
            clients.add(await open(waitForPqStartup: false));
            await clients.first.stop();
            clients.add(await open(waitForPqStartup: false));
            expect(clients.last.isStopped, isFalse,
                reason: 'the control: live while the command runs');
            return 0;
          })
        ],
        atLookUp: _openingServer().lookUp);

    expect(run_.code, 0, reason: run_.err);
    expect([for (final c in clients) c.isStopped], [true, true]);
  });

  test(
      "a client a host's command is still opening when it returns is "
      'stopped once it opens', () async {
    final keys = await keyfile();
    final authenticating = Completer<void>();
    final lookUp = _openingServer().lookUp;
    when(() => lookUp.pkamAuthenticate()).thenAnswer((_) async {
      await authenticating.future;
      return true;
    });
    late Future<AtClient> opening;
    var opened = false;

    final run_ = await run(commandArgs('conveyor', keys),
        commands: [
          _conveyor((args, open) async {
            opening = open(waitForPqStartup: false)
              ..then((_) => opened = true).ignore();
            return 0;
          })
        ],
        atLookUp: lookUp);

    expect(run_.code, 0, reason: run_.err);
    expect(opened, isFalse, reason: 'the control: still opening at return');
    authenticating.complete();
    final client = await opening;
    expect(client.isStopped, isTrue);
  });

  test(
      "a host's command that throws an ArgumentError ends as a built-in "
      'command does', () async {
    final run_ = await run([
      'conveyor',
      '-a',
      approvingAtSign,
      '-r',
      '127.0.0.1:1'
    ], commands: [
      _conveyor((args, open) async =>
          throw ArgumentError('--grants needs a namespace'))
    ]);

    expect(run_.code, 1);
    final err = run_.err;
    final said = err.indexOf(
        'Argument error for command conveyor: --grants needs a namespace');
    expect(said, isNot(-1), reason: err);
    expect(err.indexOf('Usage: conveyor', said), greaterThan(said));
    expect(err, contains('--atsign'),
        reason: 'the usage lists the arguments every command shares');
  });

  test(
      "a host's command that finds its keyfile unusable is reported as a "
      "built-in command's is", () async {
    final plain = await keyfile(name: 'plain');
    final keys = '${dir.path}/protected.atKeys';
    await FileAtKeysIo(filePath: (_) => keys, passPhrase: 'a pass phrase')
        .write(approvingAtSign,
            await FileAtKeysIo(filePath: (_) => plain).read(approvingAtSign));

    final hosted = await run(commandArgs('conveyor', keys), commands: [
      _conveyor((args, open) async {
        await open(waitForPqStartup: false);
        return 0;
      })
    ]);
    final builtIn = await run(commandArgs('list', keys));

    expect(builtIn.code, 1);
    expect(builtIn.err, contains('passphrase'),
        reason: "the control: list's report is the keyfile's pass phrase");
    expect(hosted.code, 1);
    expect(hosted.err, builtIn.err);
  });

  test("a host's command is listed in the usage", () async {
    final command = _conveyor((args, open) async => 0);

    final usage = await runMain(['--help'], commands: [command]);
    final help = await runMain(['conveyor', '--help'], commands: [command]);

    expect(usage.code, 0);
    final listing =
        usage.err.substring(usage.err.lastIndexOf('Commands: (use'));
    expect(listing, contains('\n    conveyor\n'));
    expect(listing.indexOf('conveyor'), greaterThan(listing.indexOf('cancel')),
        reason: "added after at_activate's own");
    expect(help.code, 0);
    expect(help.err, contains('Usage: conveyor'));
    expect(help.err, contains(command.usage));
  });

  test("a host's command cannot take a built-in command's name", () async {
    var ran = 0;
    final out = CapturedOutput();

    await IOOverrides.runZoned(() async {
      expect(
          () => AtActivate.main([
                '--version'
              ], commands: [
                AtActivateCommand('enroll', usage: 'enrols',
                    run: (_, __) async {
                  ran++;
                  return 0;
                })
              ]),
          throwsA(isA<ArgumentError>()
              .having((e) => e.invalidValue, 'invalidValue', 'enroll')));
    }, stdout: () => out, stderr: () => out);

    expect(out.text, isEmpty, reason: 'not even --version was served');
    expect(ran, 0);
  });

  /// Every `Version:` line at_activate prints across the runs that print
  /// one, run through `AtActivate.main` with [programVersion].
  Future<List<String>> versionLines(String? programVersion) async {
    final lines = <String>[];
    for (final args in [
      <String>[],
      ['--version'],
      ['--help'],
      ['version', '-a', '@alice', '-r', '127.0.0.1:1'],
      ['help', '-a', '@alice', '-r', '127.0.0.1:1'],
      ['onboard', '-a', '@alice', '-r', '127.0.0.1:1', '--version'],
    ]) {
      final run_ = await runMain(args,
          program: programVersion == null ? 'at_activate' : 'noports_test',
          programVersion: programVersion);
      final printed = '${run_.out}${run_.err}'
          .split('\n')
          .where((line) => line.contains('Version:'))
          .toList();
      expect(printed, hasLength(1), reason: '$args prints one');
      lines.addAll(printed);
    }
    return lines;
  }

  test("the version line names the program's version and at_client_cli's",
      () async {
    final lines = await versionLines('6.1.0');

    expect(lines, hasLength(6));
    expect(
        lines.toSet(), {'Version: 6.1.0 (at_client_cli $atClientCliVersion)'});
  });

  test("at_activate's own version line is unchanged", () async {
    final lines = await versionLines(null);

    expect(lines, hasLength(6));
    expect(lines.toSet(), {'Version: $atClientCliVersion'});
  });

  test('a --namespaces item with no access is refused by name', () async {
    final server = _enrollmentServer();
    final args = enrollArgs();
    args[args.indexOf('wavi:rw')] = 'sshnp:rw,sshrvd';

    final run_ = await run(args, atLookUp: server.lookUp);

    expect(run_.code, 1);
    expect(
        run_.err,
        contains('Argument error for command enroll: --namespaces '
            'item "sshrvd" names no access; give each item as namespace:access, '
            'such as sshrvd:rw'));
    expect(server.sent, isEmpty);
    expect(File('${dir.path}/new.atKeys').existsSync(), isFalse);
  });

  test('a client createAtClient opens leaves nothing on disk', () async {
    final atSign = '@nodisk${DateTime.now().microsecondsSinceEpoch}';
    final keys = '${dir.path}/nodisk.atKeys';
    await FileAtKeysIo(filePath: (_) => keys).write(atSign, randomLegacyKeys());
    final stores = Directory('${getHomeDirectory()}/.atsign/storage/$atSign');
    expect(stores.existsSync(), isFalse, reason: 'the control: none yet');

    await expectLater(
        createAtClient(
            atSign: atSign,
            atKeysFilePath: keys,
            rootDomain: '127.0.0.1:${await refusedPort()}',
            posture: PqPosture.legacy,
            waitForPqStartup: false,
            maxConnectAttempts: 1),
        throwsA(isA<UnAuthenticatedException>()),
        reason: 'the client was opened, stayed offline and was stopped');

    expect(stores.existsSync(), isFalse);
    expect(Directory('${Directory.systemTemp.path}/$atSign').existsSync(),
        isFalse);

    final kept =
        Directory('${getHomeDirectory()}/.atsign/storage/$approvingAtSign');
    List<String> entries() => kept.existsSync()
        ? [for (final e in kept.listSync(recursive: true)) e.path]
        : [];
    final before = entries();
    Object? storage;
    final run_ = await run(commandArgs('conveyor', await keyfile()),
        commands: [
          _conveyor((args, open) async {
            final opened =
                await open(posture: PqPosture.legacy, waitForPqStartup: false);
            storage = (opened as AtClientImpl).storage;
            return 0;
          })
        ],
        atLookUp: _openingServer().lookUp);
    expect(run_.code, 0, reason: run_.err);
    expect(storage, isA<InMemoryAtClientStorage>(),
        reason: "a command's client keeps its store in memory");
    expect(entries(), before, reason: 'no store was made for it');
  });

  test(
      "a host's test runs at_activate's own commands on the connections it "
      'gives', () async {
    final enrolling = _TestAtServer(_enrollmentServer());
    final opening = _TestAtServer(_openingServer());
    final asking = _TestAtServer(_enrollmentServer());
    final cancelling = _TestAtServer(_enrollmentServer());
    final keys = await keyfile();
    AtClient? opened;

    final enrolled = await runMain(enrollArgs(),
        defaultPosture: PqPosture.pqActive, connections: enrolling.connections);
    final conveyed = await runMain(commandArgs('conveyor', keys),
        defaultPosture: PqPosture.pqActive,
        commands: [
          _conveyor((args, open) async {
            opened = await open(waitForPqStartup: false);
            await opened!.stop();
            return 0;
          })
        ],
        connections: opening.connections);
    final status = await runMain(
        ['status', '-a', approvingAtSign, '-r', '127.0.0.1:1'],
        connections: asking.connections);
    final cancelled = await runMain(
        commandArgs('cancel', '${dir.path}/absent.atKeys'),
        connections: cancelling.connections);

    expect(enrolling.server.sent, contains(startsWith('enroll:request:')),
        reason: enrolled.err);
    expect(enrolling.connectedAs, contains(approvingAtSign));
    expect(conveyed.code, 0, reason: conveyed.err);
    expect(opened, isNotNull);
    expect(opening.connectedAs, contains(approvingAtSign));
    expect(status.err, contains('refused by the mocked atServer'),
        reason: 'the public key was asked of the test atServer');
    expect(asking.connectedAs, contains(approvingAtSign));
    expect(cancelled.code, 1, reason: cancelled.err);
    expect(cancelled.err, contains('has no pending enrollment request'));
    for (final server in [enrolling, opening, asking]) {
      expect(server.askedFor, contains(approvingAtSign),
          reason: 'every address is asked of the test atDirectory');
    }
  });

  group('Beyond the scenarios', () {
    test("a host's test store is the one each command client opens", () async {
      final opening = _TestAtServer(_openingServer());
      final stores = <String>[];
      AtClient? opened;

      final run_ = await runMain(commandArgs('conveyor', await keyfile()),
          defaultPosture: PqPosture.pqActive,
          commands: [
            _conveyor((args, open) async {
              opened = await open(waitForPqStartup: false);
              await opened!.stop();
              return 0;
            })
          ],
          connections: AtActivateConnections(
              lookUps: opening.connections.lookUps,
              atDirectory: opening.connections.atDirectory,
              storage: (atSign) {
                stores.add(atSign);
                return InMemoryAtClientStorage(
                    atSign: atSign, closedByClient: true);
              }));

      expect(run_.code, 0, reason: run_.err);
      expect(stores, [approvingAtSign]);
    });

    test("createAtClient's client runs in at_activate's namespace", () async {
      final atSign = '@inns${DateTime.now().microsecondsSinceEpoch}';
      final keys = '${dir.path}/inns.atKeys';
      await FileAtKeysIo(filePath: (_) => keys)
          .write(atSign, randomLegacyKeys());

      final opening = expectLater(
          createAtClient(
              atSign: atSign,
              atKeysFilePath: keys,
              rootDomain: '127.0.0.1:${await refusedPort()}',
              posture: PqPosture.legacy,
              waitForPqStartup: false,
              maxConnectAttempts: 1),
          throwsA(isA<UnAuthenticatedException>()));
      final namespace =
          (await _clientWhileRunning()).getPreferences()!.namespace;
      await opening;

      expect(namespace, 'at_activate');
    });

    test('a bad registrar certificate is accepted only by the run that asks',
        () async {
      Future<EnrollerSettings> settingsFrom(List<String> extra) async =>
          enrollerSettingsFrom(
              AuthCliArgs()
                  .createOnboardCommandParser()
                  .parse(onboardArgs().skip(1).toList() + extra),
              program: 'at_activate',
              programVersion: null,
              connections: null,
              announcePosture: false);

      final asking = await settingsFrom(['--allow-bad-registrar-certs']);
      final next = await settingsFrom([]);
      final enrolling = await enrollerSettingsFrom(
          AuthCliArgs()
              .createEnrollCommandParser()
              .parse(enrollArgs().skip(1).toList()),
          program: 'at_activate',
          programVersion: null,
          connections: null,
          announcePosture: false);

      expect(asking.allowBadRegistrarCerts, isTrue,
          reason: 'the control: the flag reached the settings');
      expect(next.allowBadRegistrarCerts, isFalse,
          reason: 'a later onboard in this process did not inherit it');
      expect(enrolling.allowBadRegistrarCerts, isFalse,
          reason: 'enroll has no such option');
      expect(
          OnboardingUtil(null, allowBadCertificates: true).allowBadCertificates,
          isTrue);
      expect(OnboardingUtil(null).allowBadCertificates, isFalse,
          reason: 'a registrar client built after one that asked');
    });

    test("onboard and enroll open a host's test store", () {
      final store = InMemoryAtClientStorage(atSign: approvingAtSign);
      final settings = EnrollerSettings(
          AtClientPreference()..rootDomain = '127.0.0.1',
          atKeysFilePath: '${dir.path}/new.atKeys',
          connections: AtActivateConnections(
              lookUps: _TestAtServer(_enrollmentServer()).connections.lookUps,
              atDirectory: FixedSecondaryAddressFinder('127.0.0.1', 1),
              storage: (_) => store));

      expect(settings.storageFor(approvingAtSign), same(store));
    });

    test(
        "at_activate's own command stops its client, so a host can run "
        'another in the same process', () async {
      final opening = _TestAtServer(_openingServer());
      final keys = await keyfile();

      final first = await runMain(commandArgs('otp', keys),
          connections: opening.connections);
      final second = await runMain(commandArgs('otp', keys),
          connections: opening.connections);

      expect(opening.connectedAs.where((a) => a == approvingAtSign).length,
          greaterThanOrEqualTo(2),
          reason: 'the control: both runs opened a client\n${first.err}');
      expect(second.err, isNot(contains('already live')), reason: second.err);
    });

    test('the expiry enroll is given with -e is the one its request asks for',
        () async {
      final server = _enrollmentServer();

      final run_ =
          await run(enrollArgs(['-e', '2h,30m']), atLookUp: server.lookUp);

      expect(server.sent, contains(startsWith('enroll:request:')),
          reason: run_.err);
      expect(_enrollmentRequest(server.sent)['apkamKeysExpiryInMillis'],
          const Duration(hours: 2, minutes: 30).inMilliseconds);
    });

    test('enroll with no -e asks for keys that never expire', () async {
      final server = _enrollmentServer();

      final run_ = await run(enrollArgs(), atLookUp: server.lookUp);

      expect(server.sent, contains(startsWith('enroll:request:')),
          reason: run_.err);
      expect(_enrollmentRequest(server.sent)['apkamKeysExpiryInMillis'], 0);
    });

    test('an -e that is not a duration is refused by name before enroll sends',
        () async {
      final server = _enrollmentServer();

      final run_ =
          await run(enrollArgs(['-e', '2h30m']), atLookUp: server.lookUp);

      expect(run_.code, 1);
      expect(run_.err, contains('--expiry "2h30m" is not a duration'));
      expect(server.sent, isEmpty);
    });

    test('a negative -e is refused by name before enroll sends', () async {
      final server = _enrollmentServer();

      final run_ =
          await run(enrollArgs(['--expiry=-1h']), atLookUp: server.lookUp);

      expect(run_.code, 1);
      expect(
          run_.err,
          contains(
              '--expiry "-1h" must be whole milliseconds, at least 1ms, or 0s for no expiry'));
      expect(server.sent, isEmpty);
    });

    test('an empty -e is refused before enroll sends, not read as no expiry',
        () async {
      final server = _enrollmentServer();

      final run_ = await run(enrollArgs(['-e', '']), atLookUp: server.lookUp);

      expect(run_.code, 1);
      expect(run_.err, contains('--expiry "" is not a duration'));
      expect(server.sent, isEmpty);
    });

    test('spp with an empty -e sets its passcode with no expiry of its own',
        () async {
      final server = _openingServer();

      final run_ = await run(
          commandArgs('spp', await keyfile(), ['-s', 'ABC123', '-e', '']),
          atLookUp: server.lookUp);

      expect(run_.err, isNot(contains('is not a duration')), reason: run_.err);
      expect(server.sent.where((c) => c.startsWith('otp:put:')),
          ['otp:put:ABC123:ttl:${AtClient.defaultSppExpiry.inMilliseconds}\n'],
          reason: 'the client was given no expiry, so its default applies');
    });

    test('otp with an empty -e asks for a passcode with no expiry', () async {
      final server = _openingServer();

      final run_ = await run(commandArgs('otp', await keyfile(), ['-e', '']),
          atLookUp: server.lookUp);

      expect(run_.err, isNot(contains('is not a duration')), reason: run_.err);
      expect(server.sent.where((c) => c.startsWith('otp:get')), ['otp:get\n']);
    });

    test('otp the atServer refuses exits 1 and prints no passcode', () async {
      final server = _openingServer();

      final run_ = await run(commandArgs('otp', await keyfile()),
          atLookUp: server.lookUp);

      expect(server.sent.where((c) => c.startsWith('otp:get')), ['otp:get\n'],
          reason: 'the control: the request was sent');
      expect(run_.code, 1);
      expect(run_.err, contains('refused by the mocked atServer'));
      expect(run_.out, isEmpty);
    });

    test('otp with -e asks for a passcode that lasts that long', () async {
      final server = _openingServer();

      await run(commandArgs('otp', await keyfile(), ['-e', '10m']),
          atLookUp: server.lookUp);

      expect(server.sent.where((c) => c.startsWith('otp:get')),
          ['otp:get:ttl:600000\n']);
    });

    for (final command in ['otp', 'spp']) {
      test('$command refuses an -e that is not a duration before it connects',
          () async {
        final server = _openingServer();

        final run_ = await run(
            commandArgs(command, await keyfile(), ['-e', '2h30m']),
            atLookUp: server.lookUp);

        expect(run_.code, 1);
        expect(run_.err, contains('--expiry "2h30m" is not a duration'));
        expect(run_.err, isNot(contains('Connecting')));
        expect(server.sent, isEmpty);
      });
    }

    for (final command in ['otp', 'spp']) {
      test('$command refuses a zero -e before it connects', () async {
        final server = _openingServer();

        final run_ = await run(
            commandArgs(command, await keyfile(), ['-e', '0s']),
            atLookUp: server.lookUp);

        expect(run_.code, 1);
        expect(
            run_.err, contains('--expiry "0s" must be whole milliseconds, at least 1ms\n'));
        expect(run_.err, isNot(contains('Connecting')));
        expect(server.sent, isEmpty);
      });
    }

    test('enroll with -e 0s asks for keys that never expire', () async {
      final server = _enrollmentServer();

      await run(enrollArgs(['-e', '0s']), atLookUp: server.lookUp);

      expect(_enrollmentRequest(server.sent)['apkamKeysExpiryInMillis'], 0);
    });

    for (final command in ['otp', 'spp']) {
      test('$command refuses a negative -e before it connects', () async {
        final server = _openingServer();

        final run_ = await run(
            commandArgs(command, await keyfile(), ['-e', '-1h']),
            atLookUp: server.lookUp);

        expect(run_.code, 1);
        expect(
            run_.err, contains('--expiry "-1h" must be whole milliseconds, at least 1ms\n'));
        expect(run_.err, isNot(contains('Connecting')));
        expect(server.sent, isEmpty);
      });
    }

    test("a host's test atServer answers the hint for keys not on this machine",
        () async {
      final asking = _TestAtServer(_enrollmentServer());

      final run_ = await runMain(
          commandArgs('list', '${dir.path}/absent.atKeys'),
          connections: asking.connections);

      expect(run_.code, 1);
      expect(asking.server.sent, contains(startsWith('lookup:publickey')),
          reason: run_.err);
    });

    test('at_activate help lists the arguments common to all commands',
        () async {
      final run_ = await runMain(['help']);

      expect(run_.err, contains('Arguments common to all commands'));
      expect(run_.err, contains('--kems'));
    });

    test(
        "a host's command opening a second client while the first is open is "
        'refused plainly', () async {
      final keys = await keyfile();
      AtClient? first;

      final run_ = await run(commandArgs('conveyor', keys),
          defaults: const ProgramDefaults(posture: PqPosture.pqActive),
          commands: [
            _conveyor((args, open) async {
              first = await open(waitForPqStartup: false);
              await open(waitForPqStartup: false);
              return 0;
            })
          ],
          atLookUp: _openingServer().lookUp);

      expect(first, isNotNull, reason: 'the control: the first client opened');
      expect(run_.code, 1);
      expect(run_.err, contains('stop() the existing client first'));
      expect(run_.err, isNot(contains('Argument error')),
          reason: 'the refusal is not reported as a usage error');
      await first?.stop();
    });

    test('--kems reads a KEM named in any case', () async {
      final server = _enrollmentServer();

      await run(enrollArgs(['--posture', 'pqActive', '--kems', 'ML-KEM-1024']),
          atLookUp: server.lookUp);

      expect(_advertisedKems(_enrollmentRequest(server.sent)), ['ml-kem-1024'],
          reason: "as NoPorts' released --kems reads it");
    });

    test('--kems naming a KEM twice counts it once', () async {
      final parsed = AuthCliArgs().createEnrollCommandParser().parse(
          enrollArgs(['--posture', 'pqActive', '--kems', 'x-wing,x-wing'])
              .skip(1)
              .toList());

      final preference = (await enrollerSettingsFrom(parsed,
              program: 'at_activate',
              programVersion: null,
              connections: null,
              announcePosture: false))
          .preference;

      expect(preference.keyEstablishmentAlgorithms, ['x-wing']);
      expect(preference.sealsToKeyAlgorithms, ['x-wing']);
    });

    test('--kems accepts every KEM at_client mints, and xwing for x-wing', () {
      List<String>? read(String kems) => ProgramDefaults.none.kemsIn(
          AuthCliArgs().createEnrollCommandParser().parse(['--kems', kems]));

      for (final kem in SecretSharingAlgos.keyAlgos) {
        expect(read(kem), [kem]);
      }
      expect(read('xwing'), [SecretSharingAlgos.xWing]);
    });

    test('--kems help lists the KEMs at_client mints, xwing as a spelling',
        () async {
      final help = _flat((await runMain(['--help'])).err);

      expect(help,
          contains('comma-separated list of x-wing (or xwing), ml-kem-1024.'));
      expect(help, isNot(contains('xwing, ml')),
          reason: 'xwing is a spelling of x-wing, not a third KEM');
    });

    test("--kems help states a host's default KEMs and required KEM", () async {
      final plain = _flat((await runMain(['--help'])).err);
      final hosted = _flat((await runMain(['--help'],
              defaultPosture: PqPosture.pqActive,
              defaultKems: [
                SecretSharingAlgos.mlKem1024,
                SecretSharingAlgos.xWing
              ],
              requiredKem: SecretSharingAlgos.mlKem1024))
          .err);

      expect(
          plain, contains("Unset, every command uses the posture's own lists"));
      expect(plain, isNot(contains('which must hold')));
      expect(
          hosted,
          contains(
              'x-wing (or xwing), ml-kem-1024, which must hold ml-kem-1024.'));
      expect(hosted, contains('Unset, every command uses ml-kem-1024,x-wing'));
      for (final help in [plain, hosted]) {
        expect(
            help,
            contains("At a post-quantum posture, a command's client adds a "
                'key for each KEM the list names that its enrollment lacks, '
                'and retires none.'));
        expect(
            help,
            contains('At the legacy posture, --kems changes nothing for a '
                'keyfile holding no post-quantum keys.'));
      }
    });

    test(
        'a required KEM refuses a --kems list lacking it through '
        'AtActivate.main', () async {
      final run_ = await runMain(enrollArgs(['--kems', 'x-wing']),
          defaultPosture: PqPosture.pqActive,
          defaultKems: [SecretSharingAlgos.mlKem1024],
          requiredKem: SecretSharingAlgos.mlKem1024);

      expect(run_.code, 1);
      expect(
          run_.err, contains('--kems "x-wing": a list must hold ml-kem-1024'));
      expect(File('${dir.path}/new.atKeys').existsSync(), isFalse);
    });

    test(
        '--kems naming a KEM at_client does not mint is refused by a command '
        'that opens no client', () async {
      final run_ = await run([
        'version',
        '-a',
        approvingAtSign,
        '-r',
        '127.0.0.1:1',
        '--kems',
        'ml-kem-768'
      ]);

      expect(run_.code, 1);
      expect(run_.err, contains('"ml-kem-768" is not a KEM at_client mints'));
      expect(run_.out, isNot(contains('Version:')));
    });

    for (final (item, refusal) in [
      (
        'sshrvd:',
        'item "sshrvd:" names no access; give each item as '
            'namespace:access, such as sshrvd:rw'
      ),
      (
        ':rw',
        'item ":rw" names no namespace; give each item as namespace:access'
      ),
      (
        'sshrvd:rw:x',
        'item "sshrvd:rw:x" has more than one colon; give each item as '
            'namespace:access'
      ),
    ]) {
      test('a --namespaces item "$item" is refused before anything is sent',
          () async {
        final server = _enrollmentServer();
        final args = enrollArgs();
        args[args.indexOf('wavi:rw')] = 'sshnp:rw,$item';

        final run_ = await run(args, atLookUp: server.lookUp);

        expect(run_.code, 1);
        expect(
            run_.err,
            contains('Argument error for command enroll: --namespaces '
                '$refusal'));
        expect(server.sent, isEmpty);
        expect(File('${dir.path}/new.atKeys').existsSync(), isFalse);
      });
    }

    test('a --namespaces item that is empty is refused as empty', () async {
      final server = _enrollmentServer();
      final args = enrollArgs();
      args[args.indexOf('wavi:rw')] = 'sshnp:rw,';

      final run_ = await run(args, atLookUp: server.lookUp);

      expect(run_.code, 1);
      expect(
          run_.err,
          contains('Argument error for command enroll: --namespaces has an '
              'empty item; give each item as namespace:access'));
      expect(server.sent, isEmpty);
    });

    group('interactive', () {
      Future<_Run> interactiveRun(String input) async =>
          run(commandArgs('interactive', await keyfile()),
              stdin: FakeStdin(input: input),
              commands: [_conveyor((args, open) async => 0)],
              program: 'noports_test',
              programVersion: '6.1.0',
              atLookUp: _openingServer().lookUp);

      test('lists no host commands and answers Unknown for one', () async {
        final run_ = await interactiveRun('help\nconveyor\nexit\n');

        expect(run_.code, 0, reason: run_.err);
        final listing = run_.err.substring(
            run_.err.lastIndexOf('Commands: (use'),
            run_.err.lastIndexOf('Type "exit"'));
        expect(listing, contains('\n    cancel\n'),
            reason: "the control: at_activate's own commands are listed");
        expect(listing, isNot(contains('conveyor')));
        expect(run_.err, contains('Unknown command: conveyor'));
      });

      test('otp refuses an -e out of range and the session carries on',
          () async {
        final server = _openingServer();

        final run_ = await run(commandArgs('interactive', await keyfile()),
            stdin: FakeStdin(input: 'otp -e 0s\nversion\nexit\n'),
            atLookUp: server.lookUp);

        expect(run_.code, 0, reason: run_.err);
        expect(
            run_.err, contains('--expiry "0s" must be whole milliseconds, at least 1ms\n'));
        expect(server.sent.where((c) => c.startsWith('otp:')), isEmpty);
        expect(run_.out, contains('Version: '),
            reason: 'the control: the next line ran');
      });

      test("version names the program's version beside at_client_cli's",
          () async {
        final run_ = await interactiveRun('version\nexit\n');

        expect(run_.code, 0, reason: run_.err);
        expect(run_.out,
            contains('Version: 6.1.0 (at_client_cli $atClientCliVersion)'));
      });
    });

    group('AtActivate.main refuses a program\'s mistakes before anything runs',
        () {
      Future<int> mainWith(
              {List<String>? defaultKems,
              String? requiredKem,
              List<String> names = const []}) =>
          AtActivate.main(['--version'],
              defaultKems: defaultKems,
              requiredKem: requiredKem,
              commands: [
                for (final name in names)
                  AtActivateCommand(name, usage: '', run: (_, __) async => 0)
              ]);

      test('a command named twice', () {
        expect(
            () => mainWith(names: ['conveyor', 'conveyor']),
            throwsA(isA<ArgumentError>()
                .having((e) => e.message, 'message', contains('named twice'))));
      });

      test('default KEMs naming none', () {
        expect(
            () => mainWith(defaultKems: []),
            throwsA(isA<ArgumentError>()
                .having((e) => e.name, 'name', 'defaultKems')));
      });

      test('default KEMs naming one at_client does not mint', () {
        expect(
            () => mainWith(defaultKems: ['ml-kem-768']),
            throwsA(isA<ArgumentError>()
                .having((e) => e.invalidValue, 'invalidValue', 'ml-kem-768')));
      });

      test('default KEMs naming one twice', () {
        expect(
            () => mainWith(defaultKems: [
                  SecretSharingAlgos.mlKem1024,
                  SecretSharingAlgos.mlKem1024
                ]),
            throwsA(isA<ArgumentError>().having(
                (e) => e.message, 'message', contains('names a KEM twice'))));
      });

      test('default KEMs lacking the required KEM', () {
        expect(
            () => mainWith(
                defaultKems: [SecretSharingAlgos.xWing],
                requiredKem: SecretSharingAlgos.mlKem1024),
            throwsA(isA<ArgumentError>().having((e) => e.message, 'message',
                contains('must hold ml-kem-1024'))));
      });

      test('a required KEM without default KEMs', () {
        expect(
            () => mainWith(requiredKem: SecretSharingAlgos.mlKem1024),
            throwsA(isA<ArgumentError>().having((e) => e.message, 'message',
                contains('needs defaultKems holding it'))));
      });

      test('a required KEM at_client does not mint', () {
        expect(
            () => mainWith(requiredKem: 'ml-kem-768'),
            throwsA(isA<ArgumentError>()
                .having((e) => e.name, 'name', 'requiredKem')
                .having(
                    (e) => e.message, 'message', contains('at_client mints'))));
      });
    });
  });
}

/// A posture's settings, compared field by field: a posture with KEMs
/// applied is a new value, never identical to the named one.
Object _postureOf(Object of) {
  final posture =
      of is AtClient ? of.getPreferences()!.posture : of as PqPosture;
  return {
    'authenticationKeyAlgorithm': posture.authenticationKeyAlgorithm,
    'dataSigningKeyAlgorithms': posture.dataSigningKeyAlgorithms,
    'seedNamespaceKeys': posture.seedNamespaceKeys,
    'keyExchangeMode': posture.keyExchangeMode,
    'writesPqByDefault': posture.writesPqByDefault,
    'configuresPqProviders': posture.configuresPqProviders,
    'disallowLegacyEncryption': posture.disallowLegacyEncryption,
    'mintLegacyMaterial': posture.mintLegacyMaterial,
    'sealsToKeyAlgorithms': posture.sealsToKeyAlgorithms,
    'keyEstablishmentAlgorithms': posture.keyEstablishmentAlgorithms,
  };
}

/// The one client a run has open, once it has opened it: a command stops
/// its client when it ends, so this is read while it runs.
Future<AtClient> _clientWhileRunning() async {
  for (var i = 0; i < 500; i++) {
    final open = AtClientImpl.atClientInstanceMap.values;
    if (open.isNotEmpty) return open.single;
    await Future.delayed(const Duration(milliseconds: 10));
  }
  throw StateError('the run opened no client within 5 seconds');
}

/// An atServer a client authenticates to that refuses everything, holding
/// each command sent once a client is live until [release], so a test can
/// read the client while the command runs.
({MockAtLookupImpl lookUp, void Function() release}) _heldServer() {
  final lookUp = lookUpAnswering(() async => true);
  final released = Completer<void>();
  Future<String> held(Invocation _) async {
    if (AtClientImpl.atClientInstanceMap.isNotEmpty) await released.future;
    throw StateError('refused by the mocked atServer');
  }

  when(() => lookUp.executeCommand(any(), auth: any(named: 'auth')))
      .thenAnswer(held);
  when(() => lookUp.executeVerb(any())).thenAnswer(held);
  return (
    lookUp: lookUp,
    release: () {
      if (!released.isCompleted) released.complete();
    }
  );
}

/// Whitespace in [text] collapsed, so a wrapped help line reads whole.
String _flat(String text) => text.replaceAll(RegExp(r'\s+'), ' ');

/// The one enrollment request in [sent], as the JSON it carried.
Map<String, dynamic> _enrollmentRequest(List<String> sent) {
  final requests = sent.where((c) => c.startsWith('enroll:request:')).toList();
  expect(requests, hasLength(1), reason: 'one request was sent: $sent');
  final command = requests.single;
  return jsonDecode(command.substring(command.indexOf('{')))
      as Map<String, dynamic>;
}

/// The KEMs the key package [request] carries advertises keys for, in its
/// order; none when it carries no key package.
List<String> _advertisedKems(Map<String, dynamic> request) {
  final payload = request['metadata']?['keyPackage']?['payload'] as String?;
  if (payload == null) return [];
  final package =
      jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(payload))))
          as Map<String, dynamic>;
  return [
    for (final key in package['keys'] as List)
      if (key['use'] == 'enc') key['alg'] as String
  ];
}

/// The algorithms of the data signing keys [request] publishes.
List<String> _dataSigningAlgorithms(Map<String, dynamic> request) => [
      for (final key in (request['apsk']?['keys'] as List?) ?? const [])
        key['alg'] as String
    ];

/// The clientConfig of the `from:` each authenticator installed on [lookUp]
/// sends for [atSign].
Future<List<Map<String, dynamic>>> _clientConfigsOn(
    MockAtLookupImpl lookUp, String atSign) async {
  final prefix = 'from:$atSign:clientConfig:';
  final configs = <Map<String, dynamic>>[];
  for (final authenticator in verify(() => lookUp.authenticator = captureAny())
      .captured
      .whereType<AtAuthenticator>()) {
    final recorder = FromRecorder();
    await authenticator(recorder);
    expect(recorder.from, startsWith(prefix));
    configs.add(jsonDecode(recorder.from!.substring(prefix.length).trim())
        as Map<String, dynamic>);
  }
  return configs;
}

/// An atServer that answers [approvingAtSign]'s public key, records the
/// enrollment request it is sent and refuses it, so that the run ends there.
({MockAtLookupImpl lookUp, List<String> sent}) _enrollmentServer() {
  final lookUp = MockAtLookupImpl();
  final sent = <String>[];
  when(() => lookUp.executeCommand(any(), auth: any(named: 'auth')))
      .thenAnswer((i) async {
    sent.add(i.positionalArguments.first as String);
    throw StateError('refused by the mocked atServer');
  });
  when(() => lookUp.executeVerb(any())).thenAnswer((i) async {
    final builder = i.positionalArguments.first as VerbBuilder;
    if (builder is LookupVerbBuilder && builder.atKey.key == 'publicKey') {
      return 'data:${demo.encryptionPublicKeyMap[approvingAtSign]!}';
    }
    sent.add(builder.buildCommand());
    throw StateError('refused by the mocked atServer');
  });
  when(() => lookUp.close()).thenAnswer((_) async {});
  when(lookUp.stop).thenAnswer((_) async {});
  when(() => lookUp.isConnectionAvailable()).thenReturn(false);
  return (lookUp: lookUp, sent: sent);
}

/// An atServer as the registrar leaves it: no encryption public key yet, an
/// enrollment approved as soon as it is asked for, and every update and
/// delete accepted; it records what it is sent.
({MockAtLookupImpl lookUp, List<String> sent}) _onboardingServer() {
  final lookUp = MockAtLookupImpl();
  final sent = <String>[];
  when(() => lookUp.executeCommand(any(), auth: any(named: 'auth')))
      .thenAnswer((i) async {
    final command = i.positionalArguments.first as String;
    sent.add(command);
    if (command.startsWith('lookup:publickey')) return 'data:null';
    if (command.startsWith('enroll:request:')) {
      return 'data:${jsonEncode({
            'enrollmentId': 'first-1',
            'status': 'approved'
          })}';
    }
    throw StateError('the mocked atServer has no answer for: $command');
  });
  when(() => lookUp.executeVerb(any())).thenAnswer((i) async {
    final builder = i.positionalArguments.first as VerbBuilder;
    sent.add(builder.buildCommand());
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
  return (lookUp: lookUp, sent: sent);
}

/// An atServer a client authenticates to and that refuses everything the
/// client then sends, recording it.
({MockAtLookupImpl lookUp, List<String> sent}) _openingServer() {
  final lookUp = lookUpAnswering(() async => true);
  final sent = <String>[];
  when(() => lookUp.executeCommand(any(), auth: any(named: 'auth')))
      .thenAnswer((i) async {
    sent.add(i.positionalArguments.first as String);
    throw StateError('refused by the mocked atServer');
  });
  when(() => lookUp.executeVerb(any())).thenAnswer((i) async {
    sent.add((i.positionalArguments.first as VerbBuilder).buildCommand());
    throw StateError('refused by the mocked atServer');
  });
  return (lookUp: lookUp, sent: sent);
}

/// The conveyor command, running [handler].
AtActivateCommand _conveyor(
        Future<int> Function(ArgResults args, ClientOpener open) handler) =>
    AtActivateCommand('conveyor',
        usage: 'Sends the private halves of the keys to each keyfile that '
            'asks.',
        run: handler);

/// A test's atServer, reached through [connections]: every connection is
/// [server]'s, and the atDirectory names it for every atSign asked.
final class _TestAtServer {
  _TestAtServer(this.server);

  final ({MockAtLookupImpl lookUp, List<String> sent}) server;

  /// The atSigns a connection was built for.
  final connectedAs = <String>[];

  /// The atSigns the atDirectory was asked for.
  final askedFor = <String>[];

  late final connections = AtActivateConnections(
      lookUps: (
              {required String atSign,
              required AtRootDomain rootDomain,
              required AtAuthenticator? authenticator,
              SecondaryAddressFinder? secondaryAddressFinder}) =>
          _connectAs(atSign, secondaryAddressFinder),
      atDirectory: _AskedAtDirectory(askedFor));

  /// [server]'s connection, after asking [atDirectory] for [atSign], as a
  /// real connection would before it connects.
  AtLookupMuxable _connectAs(
      String atSign, SecondaryAddressFinder? atDirectory) {
    connectedAs.add(atSign);
    atDirectory?.findSecondary(atSign).ignore();
    return server.lookUp;
  }
}

/// An atDirectory that names the loopback for every atSign, recording each.
final class _AskedAtDirectory implements SecondaryAddressFinder {
  _AskedAtDirectory(this.asked);

  final List<String> asked;
  final _loopback = FixedSecondaryAddressFinder('127.0.0.1', 1);

  @override
  Future<SecondaryAddress> findSecondary(String atSign, {Duration? timeout}) {
    asked.add(atSign);
    return _loopback.findSecondary(atSign, timeout: timeout);
  }
}
