import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_client_cli/src/commands/auth_cli.dart'
    show
        EnrollerSettings,
        awaitStartupTail,
        enroll,
        enrolDevice,
        reportRunAgain,
        runAgainExitCode,
        wrappedMain;
import 'package:at_commons/at_builders.dart' show VerbBuilder;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'lifecycle_rig.dart';

class _FakeVerbBuilder extends Fake implements VerbBuilder {}

/// `at_activate enroll` on a keyfile whose enrollment has already completed:
/// live keys recorded under the app, device and namespaces the run asks for
/// are confirmed with the atServer by one PKAM and opened, and any others are
/// refused as before.
///
/// Catalogue: features/at_client_cli/enroll_already_enrolled.feature
///
/// The keyfile is made by a first run against a mocked atServer that
/// approves at once, so the names it records are the ones an approval
/// leaves. The second run's atServer is another mocked lookup. An exit code
/// is the one `wrappedMain` gives what the run threw: [runAgainExitCode]
/// where `reportRunAgain` answers it, else 1.
void main() {
  const atSign = approvingAtSign;
  const enrollmentId = approvedEnrollmentId;
  late Directory dir;
  late String keysPath;

  setUpAll(() => registerFallbackValue(_FakeVerbBuilder()));

  setUp(() {
    dir = Directory.systemTemp.createTempSync('enroll_already_enrolled_');
    keysPath = '${dir.path}/${atSign}_buzz_key.atKeys';
  });

  /// Stops every client an earlier run left in the instance map, so nothing
  /// opens a second one against a connection nothing owns.
  Future<void> stopClients() async {
    for (final client
        in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
      await client.stop();
    }
  }

  tearDown(() async {
    await stopClients();
    AtClientImpl.atClientInstanceMap.clear();
    AtClientManager.getInstance().reset();
    dir.deleteSync(recursive: true);
  });

  Future<AtClientPreference> preference() async =>
      AuthCliArgs.preferenceUnder(PqPosture.legacy)
        ..rootDomain = InternetAddress.loopbackIPv4.address
        ..rootPort = await refusedPort()
        ..namespace = 'at_activate';

  EnrollerSettings settingsFor(AtClientPreference pref) =>
      EnrollerSettings(pref,
          atKeysFilePath: keysPath, storagePath: '${dir.path}/storage');

  /// What one run of enroll did: the client it opened, or what it threw,
  /// with the exit code that gives, and what it printed. [keys] stands in for
  /// the keyfile store, when given, and [ignoredOnLiveKeys] are the typed
  /// options a run reports as ignored on live keys.
  Future<({AtClient? client, Object? error, int exit, String out, String err})>
      run(
          {required MockAtLookupImpl lookUp,
          String app = 'buzz',
          String device = 'phone',
          Map<String, String> namespaces = const {'buzz': 'rw'},
          List<String> ignoredOnLiveKeys = const [],
          FileAtKeysIo? keys}) async {
    final out = _Captured();
    final err = _Captured();
    final pref = await preference();
    AtClient? client;
    Object? error;
    var exit = 0;
    await IOOverrides.runZoned(() async {
      try {
        client = await enrolDevice(
            atSign: atSign,
            settings: keys == null
                ? settingsFor(pref)
                : _SettingsWithKeys(pref, keys,
                    atKeysFilePath: keysPath,
                    storagePath: '${dir.path}/storage'),
            app: app,
            device: device,
            otp: 'ABC123',
            namespaces: namespaces,
            signingAlgo: SigningAlgoType.rsa2048,
            retryInterval: const Duration(milliseconds: 10),
            ignoredOnLiveKeys: ignoredOnLiveKeys,
            atLookUp: lookUp);
      } catch (e) {
        error = e;
        exit = reportRunAgain(e) ?? 1;
      }
    }, stdout: () => out, stderr: () => err);
    return (
      client: client,
      error: error,
      exit: exit,
      out: out.text,
      err: err.text,
    );
  }

  /// Fills the keyfile with the live keys of enrollment [enrollmentId] as an
  /// approved run of enroll leaves them, recorded as app "buzz" on device
  /// "phone" with namespaces "buzz:rw". The first run's client is stopped
  /// unless [keepOpen], when it is returned still live.
  Future<AtClient?> enrolled({bool keepOpen = false}) async {
    final first = await run(
        lookUp:
            approvingAtServer(decide: (_) async => true, wrapped: []).lookUp);
    expect(first.error, isNull, reason: 'the first run enrols');
    if (!keepOpen) {
      await first.client!.stop();
      AtClientImpl.atClientInstanceMap.clear();
      AtClientManager.getInstance().reset();
    }
    final held = await FileAtKeysIo(filePath: (_) => keysPath).read(atSign);
    final info = held.enrollmentInfo(enrollmentId);
    expect((
      held.enrollmentToAuthenticateAs(),
      held.pendingEnrollmentIds.length,
      info?.appName,
      info?.deviceName,
      '${info?.namespaces}'
    ), (
      enrollmentId,
      0,
      'buzz',
      'phone',
      '{buzz: rw}'
    ),
        reason: 'the control: an approved keyfile holds live keys and the '
            'names its request was filed under');
    return keepOpen ? first.client : null;
  }

  /// An atServer for the second run, whose PKAMs [answer] answers, counted in
  /// the returned `pkams`.
  ({MockAtLookupImpl lookUp, List<String> sent, List<int> pkams}) atServer(
      Future<bool> Function() answer) {
    final pkams = <int>[];
    final server = approvingAtServer(
        decide: (attempt) {
          pkams.add(attempt);
          return answer();
        },
        wrapped: []);
    return (lookUp: server.lookUp, sent: server.sent, pkams: pkams);
  }

  Iterable<String> requests(List<String> sent) =>
      sent.where((c) => c.startsWith('enroll:'));

  /// One run of the `enroll` command for app "buzz" on device "phone" with
  /// namespaces "buzz:rw", with [options] typed after those, ending the
  /// client it opened: whether it finished, what it threw, and what it
  /// printed, its colour codes taken out.
  Future<({bool? finished, Object? error, String out, String err})> command(
      MockAtLookupImpl lookUp, List<String> options) async {
    final out = _Captured();
    final err = _Captured();
    final args = AuthCliArgs().createEnrollCommandParser().parse([
      '-a', atSign, '-k', keysPath, //
      '-r', '127.0.0.1:${await refusedPort()}',
      '--posture', 'legacy',
      '-s', 'ABC123', '-p', 'buzz', '-d', 'phone', '-n', 'buzz:rw',
      ...options,
    ]);
    bool? finished;
    Object? error;
    await IOOverrides.runZoned(() async {
      try {
        finished = await enroll(args,
            program: 'at_activate',
            programVersion: null,
            atLookUp: lookUp,
            storagePath: '${dir.path}/storage');
      } catch (e) {
        error = e;
      }
    }, stdout: () => out, stderr: () => err);
    // A run that threw after opening its client leaves it in the map; the
    // helper ends every client it is about to drop the reference to, as
    // tearDown does, so the next row opens against nothing still live.
    await stopClients();
    AtClientImpl.atClientInstanceMap.clear();
    AtClientManager.getInstance().reset();
    String plain(String text) =>
        text.replaceAll(RegExp(r'\u001b\[[0-9;]*m'), '');
    return (
      finished: finished,
      error: error,
      out: plain(out.text),
      err: plain(err.text),
    );
  }

  test(
      'enroll on a keyfile holding the live keys it asks for confirms them '
      'and exits 0', () async {
    await enrolled();
    final server = atServer(() async => true);

    final second = await run(lookUp: server.lookUp);
    final client = second.client;

    expect(second.error, isNull);
    expect(second.exit, 0);
    expect(requests(server.sent), isEmpty,
        reason: 'it sends no enrollment request');
    expect(second.out, contains('Enrollment ID: $enrollmentId\n'));
    expect(
        second.out,
        contains('$atSign is already enrolled as $enrollmentId, with its keys '
            'in $keysPath'));
    expect(second.err, isNot(contains('To give the request up')),
        reason: 'there is no request to give up');
    expect(server.pkams, isNotEmpty,
        reason: 'the atServer was asked to accept the keys');
    expect(client!.enrollmentId, enrollmentId);
    expect(client.connection.current.isOnline, isTrue,
        reason: 'the client is open on the confirmed keys');
    await awaitStartupTail(client);
    await client.stop();
  });

  test(
      'enroll on live keys that also passes --expiry or --key-exchange says '
      'they change nothing and exits 0', () async {
    await enrolled();
    final control = await command(atServer(() async => true).lookUp, const []);
    expect(control.finished, isTrue,
        reason: 'the control: with neither option typed, the same run '
            'confirms the keys');
    expect(control.out, contains('is already enrolled as $enrollmentId'));
    expect(control.err, isNot(contains('ignored')),
        reason: 'the control: it says nothing of ignored options');
    for (final (options, says) in const [
      (['--expiry', '30d'], '--expiry was ignored. To use it'),
      (['-e', '30d'], '--expiry was ignored. To use it'),
      (['--key-exchange', 'pq'], '--key-exchange was ignored. To use it'),
      (
        ['--expiry', '30d', '--key-exchange', 'pq'],
        '--expiry and --key-exchange were ignored. To use them'
      ),
    ]) {
      final row = options.join(' ');
      final server = atServer(() async => true);

      final second = await command(server.lookUp, options);

      expect(second.error, isNull, reason: row);
      expect(second.finished, isTrue, reason: '$row: it exits 0');
      expect(requests(server.sent), isEmpty,
          reason: '$row: it sends no enrollment request');
      expect(server.pkams, isNotEmpty,
          reason: '$row: the control: the atServer confirmed the keys');
      expect(
          second.err,
          contains('[Information] Already enrolled as $enrollmentId, so '
              '$says, enroll with a new keyfile (-k) and device name (-d).\n'),
          reason: row);
      expect(second.out, isNot(contains('ignored')), reason: row);
    }
  });

  test('enroll compares namespace names lowercased', () async {
    await enrolled();
    final server = atServer(() async => true);

    final second =
        await run(lookUp: server.lookUp, namespaces: const {'BUZZ': 'rw'});

    expect(second.error, isNull);
    expect(second.exit, 0);
    expect(requests(server.sent), isEmpty);
    expect(
        second.out,
        contains('$atSign is already enrolled as $enrollmentId, with its keys '
            'in $keysPath'));
    await second.client!.stop();
  });

  test(
      'enroll on live keys the atServer refuses names the cause, changes '
      'nothing and exits 1', () async {
    await enrolled();
    final before = File(keysPath).readAsStringSync();
    for (final (code, says) in const [
      ('AT0027', "is revoked, and the Atsign's manager can unrevoke it"),
      ('AT0029', 'has expired or the atServer no longer holds it'),
      ('AT0401', 'did not authenticate'),
    ]) {
      final server = atServer(() async => throw AtAuthErrorReplyException(
          'Failed connecting to $atSign. error:$code:refused',
          errorCode: code));

      final second = await run(lookUp: server.lookUp);

      expect(requests(server.sent), isEmpty, reason: code);
      expect(server.pkams, hasLength(1),
          reason: '$code: one PKAM asked the atServer');
      expect(
          second.error,
          isA<AtEnrollmentException>().having(
              (e) => e.message,
              'message',
              contains('enrollment $enrollmentId $says; nothing in the keyfile '
                  '$keysPath of $atSign was changed')),
          reason: code);
      expect(second.exit, 1, reason: code);
      expect(File(keysPath).readAsStringSync(), before,
          reason: '$code: the keyfile is as it was');
    }
  });

  test(
      'enroll on live keys it cannot confirm because the atServer cannot be '
      'reached exits 75', () async {
    await enrolled();
    final before = File(keysPath).readAsStringSync();
    final server =
        atServer(() async => throw AtConnectException('Connection refused'));

    final second = await run(lookUp: server.lookUp);

    expect(requests(server.sent), isEmpty);
    expect(second.exit, runAgainExitCode);
    expect(runAgainExitCode, 75);
    expect(
        second.err,
        contains('The atServer of $atSign could not be reached to confirm '
            'enrollment $enrollmentId, whose keys are in the keyfile '
            '$keysPath; nothing was changed'));
    expect(second.err, contains('Run the same command again.'));
    expect(File(keysPath).readAsStringSync(), before);
  });

  test(
      'enroll on live keys whose confirmation fails for another reason exits '
      '1, not 75', () async {
    await enrolled();
    final before = File(keysPath).readAsStringSync();
    for (final (row, failure) in [
      (
        'no atServer in the atDirectory',
        SecondaryNotFoundException('No secondary url found for atsign: $atSign')
      ),
      ('an answer it cannot read', AtException('an answer it cannot read')),
    ]) {
      final server = atServer(() async => throw failure);

      final second = await run(lookUp: server.lookUp);

      expect(server.pkams, hasLength(1),
          reason: '$row: the control: the confirmation asked the atServer');
      expect(second.error, same(failure), reason: row);
      expect(second.err, isNot(contains('Run the same command again')),
          reason: row);
      expect(second.exit, 1, reason: row);
      expect(File(keysPath).readAsStringSync(), before, reason: row);
    }
  });

  test(
      'enroll on live keys the keyfile no longer authenticates as by the '
      'time they are confirmed refuses the keyfile', () async {
    await enrolled();
    final keyfile = FileAtKeysIo(filePath: (_) => keysPath);
    final json = (await keyfile.read(atSign)).toJson()
      ..['enrollmentId'] = 'e-2';
    final changing = _KeyfileChangedAsConfirmed(keysPath, () async {
      File(keysPath).deleteSync();
      await keyfile.write(atSign, AtKeys.fromJson(json));
    });
    final server = atServer(() async => true);

    final second = await run(lookUp: server.lookUp, keys: changing);

    expect(changing.changes, 1,
        reason: 'the control: the keyfile changed as the confirmation read '
            'it');
    expect((await keyfile.read(atSign)).enrollmentToAuthenticateAs(), 'e-2',
        reason: 'the control: it now authenticates as another enrollment');
    expect(second.out, isNot(contains('already enrolled')));
    expect(requests(server.sent), isEmpty);
    expect(
        second.error,
        isA<AtEnrollmentException>().having((e) => e.message, 'message',
            contains('Give a new enrollment an AtKeys store of its own')));
    expect(second.exit, 1);
  });

  test(
      'enroll that confirms live keys it then cannot open says nothing of '
      'success', () async {
    final live = await enrolled(keepOpen: true);
    final server = atServer(() async => true);

    final second = await run(lookUp: server.lookUp);

    expect(server.pkams, isNotEmpty,
        reason: 'the control: the atServer accepted the keys');
    expect(second.error, isA<StateError>(),
        reason: 'the control: the first run\'s client is still live');
    expect(second.out, isNot(contains('already enrolled')));
    expect(second.exit, 1);
    await live!.stop();
  });

  test('enroll that confirms live keys leaves the keyfile owner-only',
      () async {
    await enrolled();
    await Process.run('chmod', ['644', keysPath]);
    expect(File(keysPath).statSync().mode & 0x1ff, 0x1a4,
        reason: 'the control: the keyfile is readable by others');
    final server = atServer(() async => true);

    final second = await run(lookUp: server.lookUp);

    expect(second.exit, 0);
    expect(File(keysPath).statSync().mode & 0x1ff, 0x180);
    await second.client!.stop();
  }, testOn: 'mac-os || linux');

  test(
      'enroll on live keys recorded under other names refuses the keyfile, '
      'naming how to go on with either', () async {
    await enrolled();
    final before = File(keysPath).readAsStringSync();
    for (final (app, device, namespaces, ending) in const [
      ('wavi', 'phone', {'buzz': 'rw'}, '(-k).'),
      ('buzz', 'tablet', {'buzz': 'rw'}, '(-k).'),
      ('buzz', 'phone', {'buzz': 'r'}, '(-k) and device name (-d).'),
      (
        'buzz',
        'phone',
        {'buzz': 'rw', 'wavi': 'rw'},
        '(-k) and device name (-d).'
      ),
    ]) {
      final row = '$app on $device with $namespaces';
      final server = atServer(() async => true);

      final second = await run(
          lookUp: server.lookUp,
          app: app,
          device: device,
          namespaces: namespaces,
          // An option was typed, as the CLI would pass it, so a regression
          // that prints the ignored-option notice here has something to print.
          ignoredOnLiveKeys: const ['--expiry']);

      expect(server.pkams, isEmpty, reason: '$row: it makes no PKAM');
      expect(requests(server.sent), isEmpty, reason: row);
      expect(
          second.error,
          isA<AtEnrollmentException>().having(
              (e) => e.message,
              'message',
              '$keysPath holds $atSign\'s keys for app "buzz", device '
                  '"phone", namespaces "buzz:rw". To use them, run again with '
                  'those values. To enroll as asked, use a new keyfile '
                  '$ending'),
          reason: '$row: it names what the keyfile records and the ways on');
      expect(second.exit, 1, reason: row);
      expect(second.err, isNot(contains('ignored')),
          reason: '$row: the refusal says nothing of options it would ignore');
      expect(File(keysPath).readAsStringSync(), before, reason: row);
    }
  });

  /// Rewrites the keyfile's one enrollment with [change] applied to its
  /// entry.
  Future<void> rewriteEnrollment(void Function(Map entry) change) async {
    final keyfile = FileAtKeysIo(filePath: (_) => keysPath);
    final json = (await keyfile.read(atSign)).toJson();
    change((json['enrollments'] as List).single as Map);
    File(keysPath).deleteSync();
    await keyfile.write(atSign, AtKeys.fromJson(json));
  }

  test(
      'enroll shows the names a keyfile records escaped and clipped in its '
      'refusal', () async {
    await enrolled();
    await rewriteEnrollment((entry) => entry
      ..['appName'] = 'bu\u001bzz"q'
      ..['deviceName'] = 'ph"one'
      ..['namespaces'] = {'na\rme': 'r"w'});
    final server = atServer(() async => true);

    final second = await run(lookUp: server.lookUp, app: 'wavi');

    expect(
        second.error,
        isA<AtEnrollmentException>().having(
            (e) => e.message,
            'message',
            contains('for app "bu\\u001bzz\\"q", device "ph\\"one", namespaces '
                '"na\\u000dme:r\\"w". To use them')));

    final longPath = '${dir.path}/${'k' * 200}.atKeys';
    File(keysPath).copySync(longPath);
    keysPath = longPath;

    final long = await run(lookUp: server.lookUp, app: 'wavi');

    expect(
        long.error,
        isA<AtEnrollmentException>().having(
            (e) => e.message,
            'message',
            allOf(startsWith('${clipForMessage(longPath)} holds'),
                isNot(contains(longPath)))),
        reason: 'a path past 180 characters is clipped');
  });

  test(
      'enroll on keys that hold no authentication material, recorded under '
      'other names, goes on to file a request', () async {
    await enrolled();
    final keyfile = FileAtKeysIo(filePath: (_) => keysPath);
    final json = (await keyfile.read(atSign)).toJson()
      ..remove('aesPkamPrivateKey')
      ..remove('aesPkamPublicKey')
      ..remove('apkamSymmetricKey');
    File(keysPath).deleteSync();
    await keyfile.write(atSign, AtKeys.fromJson(json));
    final held = await keyfile.read(atSign);
    final info = held.enrollmentInfo(enrollmentId);
    expect((held.holdsAuthenticationMaterial, info?.appName), (false, 'buzz'),
        reason: 'the control: names recorded, no authentication material');
    final server = atServer(() async => true);

    final second = await run(lookUp: server.lookUp, app: 'wavi');

    expect(second.error, isNull);
    expect(requests(server.sent), isNotEmpty,
        reason: 'it files a request, as for a keyfile holding no keys');
    await second.client?.stop();
  });

  test(
      'enroll on keys that hold no authentication material, recorded under '
      'the names asked for, is refused for having no credential and sends no '
      'request', () async {
    await enrolled();
    final keyfile = FileAtKeysIo(filePath: (_) => keysPath);
    final json = (await keyfile.read(atSign)).toJson()
      ..remove('aesPkamPrivateKey')
      ..remove('aesPkamPublicKey')
      ..remove('apkamSymmetricKey');
    File(keysPath).deleteSync();
    await keyfile.write(atSign, AtKeys.fromJson(json));
    expect((await keyfile.read(atSign)).holdsAuthenticationMaterial, isFalse,
        reason: 'the control: no authentication material');
    final server = atServer(() async => true);

    final second = await run(lookUp: server.lookUp);

    expect(second.error, isA<AtNoCredentialException>());
    expect(requests(server.sent), isEmpty, reason: 'it files no request');
  });

  test(
      'enroll on live keys with no recorded names refuses the keyfile as '
      'before', () async {
    await enrolled();
    final keyfile = FileAtKeysIo(filePath: (_) => keysPath);
    final json = (await keyfile.read(atSign)).toJson();
    for (final entry in json['enrollments'] as List) {
      (entry as Map)
        ..remove('appName')
        ..remove('deviceName')
        ..remove('namespaces');
    }
    File(keysPath).deleteSync();
    await keyfile.write(atSign, AtKeys.fromJson(json));
    final held = await keyfile.read(atSign);
    final info = held.enrollmentInfo(enrollmentId);
    expect((
      held.holdsAuthenticationMaterial,
      info?.appName,
      info?.deviceName,
      info?.namespaces
    ), (
      true,
      null,
      null,
      null
    ), reason: 'the control: live keys, and no names recorded');
    final server = atServer(() async => true);

    final second = await run(lookUp: server.lookUp);

    expect(server.pkams, isEmpty, reason: 'it makes no PKAM');
    expect(requests(server.sent), isEmpty);
    expect(
        second.error,
        isA<AtEnrollmentException>().having((e) => e.message, 'message',
            contains('Give a new enrollment an AtKeys store of its own')));
    expect(second.exit, 1);
  });

  test(
      'wrappedMain exits 75, with no ERROR line, when the atServer cannot be '
      'reached to confirm live keys', () async {
    await enrolled();
    final port = await refusedPort();
    final err = _Captured();

    final exit = await IOOverrides.runZoned(
        () => wrappedMain([
              'enroll', '-a', atSign, '-k', keysPath, //
              '-r', '127.0.0.1:$port',
              '--posture', 'legacy',
              '-s', 'ABC123', '-p', 'buzz', '-d', 'phone', '-n', 'buzz:rw',
            ], program: 'at_activate', programVersion: null),
        stdout: () => _Captured(),
        stderr: () => err);

    expect(err.text,
        contains('could not be reached to confirm enrollment $enrollmentId'));
    expect(exit, 75);
    expect(err.text, isNot(contains('ERROR')));
    expect(err.text, isNot(contains('contact support')));
  });
}

/// Stands in for stdout or stderr, keeping what is written to it.
class _Captured implements Stdout {
  final List<String> written = [];

  String get text => written.join();

  @override
  void write(Object? object) => written.add('$object');

  @override
  void writeln([Object? object = '']) => written.add('$object\n');

  @override
  bool get hasTerminal => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Settings whose keyfile store is [keys].
class _SettingsWithKeys extends EnrollerSettings {
  _SettingsWithKeys(super.preference, this.keys,
      {required super.atKeysFilePath, super.storagePath});

  final FileAtKeysIo keys;

  @override
  FileAtKeysIo keysFor(String atSign) => keys;
}

/// A keyfile that runs [change] as `Atsign.authenticatesAs` reads it, as
/// another process writing it then would, counting each run in [changes].
class _KeyfileChangedAsConfirmed extends FileAtKeysIo {
  _KeyfileChangedAsConfirmed(String path, this.change)
      : super(filePath: (_) => path);

  final Future<void> Function() change;
  var changes = 0;

  @override
  Future<AtKeys> read(String atsign) async {
    if (StackTrace.current.toString().contains('authenticatesAs')) {
      changes++;
      await change();
    }
    return super.read(atsign);
  }
}
