import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client_io.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/pq_client_bootstrap.dart'
    show PqStartupGates;
import 'package:at_commons/at_builders.dart';
import 'package:at_demo_data/at_demo_data.dart' as demo;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../test_utils/mocks.dart';
import '../test_utils/recorded_logs.dart';
import '../test_utils/transport.dart';

/// A retrofit carries over the app and device names of the enrollment it
/// replaces, with the grants its keys store records.
///
/// Catalogue: features/at_client/own_grants.feature
void main() {
  const atSign = '@retrofitnames';
  const enrollmentId = 'e-1';
  final logs = RecordedLogs();

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(FakeLookupVerbBuilder());
  });

  setUp(logs.records.clear);

  tearDown(() async {
    for (final client
        in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
      await client.stop();
    }
    AtClientImpl.atClientInstanceMap.clear();
  });

  /// A legacy keys store enrolled as [enrollmentId], which authenticates
  /// with RSA-2048 so that a post-quantum start retrofits it, recording
  /// "sshnp: rw" for it under [appName] and [deviceName].
  Future<_FlushCountingAtKeysIo> keysStore(
      {String? appName, String? deviceName}) async {
    const demoAtSign = '@alice\u{1F6E0}';
    final keys = AtKeys.legacy(
      apkamPublicKey: demo.pkamPublicKeyMap[demoAtSign],
      apkamPrivateKey: demo.pkamPrivateKeyMap[demoAtSign],
      encryptionPublicKey: demo.encryptionPublicKeyMap[demoAtSign],
      encryptionPrivateKey: demo.encryptionPrivateKeyMap[demoAtSign],
      selfEncryptionKey: demo.aesKeyMap[demoAtSign],
      enrollmentId: enrollmentId,
    )..recordEnrollmentSnapshot(enrollmentId,
        namespaces: {'sshnp': 'rw'}, appName: appName, deviceName: deviceName);
    final io = _FlushCountingAtKeysIo();
    await io.write(atSign, keys);
    return io;
  }

  /// An atServer that answers `enroll:fetch` with [fetch] and refuses every
  /// command on the connection a retrofit requests its enrollment on, which
  /// it records in [requested].
  ({MockRemoteSecondary remote, List<String> requested}) atServer(
      Future<String?> Function() fetch) {
    final requested = <String>[];
    final lookUp = MockAtLookupImpl();
    when(() => lookUp.executeCommand(any(), auth: any(named: 'auth')))
        .thenAnswer((invocation) async {
      requested.add(invocation.positionalArguments.first as String);
      return 'error:AT0011-Internal server exception';
    });
    when(() => lookUp.close()).thenAnswer((_) async {});
    final remote = MockRemoteSecondary();
    when(() => remote.atLookUp).thenReturn(lookUp);
    when(() => remote.executeVerb(any())).thenAnswer((invocation) async =>
        invocation.positionalArguments.first is ScanVerbBuilder
            ? 'data:[]'
            : 'data:null');
    when(() => remote.executeCommand(any(that: startsWith('enroll:fetch')),
        auth: any(named: 'auth'))).thenAnswer((_) => fetch());
    when(() => remote.executeCommand(any(that: startsWith('enroll:listns')),
        auth: any(named: 'auth'))).thenAnswer((_) async => 'data:[]');
    return (remote: remote, requested: requested);
  }

  Future<AtClientImpl> start(AtKeysIo io, MockRemoteSecondary remote) async {
    AtClientImpl.atClientInstanceMap.removeWhere((key, _) =>
        key == atSign || (key is String && key.startsWith('$atSign|')));
    return await AtClientImpl.create(
            atSign,
            'buzz',
            AtClientPreference(
                posture: PqPosture.pqReady,
                pqStartupGates: const PqStartupGates.inert()),
            lookUps: loopbackLookUps(),
            secondaryAddressFinder: await refusingAtDirectory(),
            remoteSecondary: remote,
            atKeysIo: io,
            enrollmentId: enrollmentId,
            storage:
                InMemoryAtClientStorage(atSign: atSign, closedByClient: true))
        as AtClientImpl;
  }

  /// The parameters of the one `enroll:request` in [requested].
  Map<String, dynamic> enrollRequest(List<String> requested) {
    final request = requested.singleWhere(
        (c) => c.startsWith('enroll:request:'),
        orElse: () => throw TestFailure(
            'the retrofit sent no enroll:request. Commands seen: $requested'));
    return jsonDecode(request.substring('enroll:request:'.length).trim())
        as Map<String, dynamic>;
  }

  test(
      'A retrofit takes the app and device name its keys store does not '
      'record from the atServer', () async {
    const scenario = 'A retrofit takes the app and device name its keys store '
        'does not record from the atServer';
    final io = await keysStore();
    final server = atServer(() async => 'data:${jsonEncode({
              'appName': 'wavi',
              'deviceName': 'pixel',
              'namespace': {'sshnp': 'r', 'other': 'rw'},
              'status': 'approved',
            })}');

    await start(io, server.remote);

    final params = enrollRequest(server.requested);
    expect(params['appName'], 'wavi', reason: scenario);
    expect(params['deviceName'], 'pixel', reason: scenario);
    expect(params['namespaces'], {'sshnp': 'rw'},
        reason: '$scenario: the grants are the recorded ones, never the '
            'atServer record\'s');
    verify(() => server.remote.executeCommand(
        'enroll:fetch:{"enrollmentId":"$enrollmentId"}\n',
        auth: true)).called(1);
    final held = (await io.read(atSign)).enrollmentInfo(enrollmentId)!;
    expect(held.namespaces, {'sshnp': 'rw'}, reason: scenario);
    expect((held.appName, held.deviceName), (null, null),
        reason: '$scenario: the names fetched are not written');
  });

  test(
      'A retrofit whose atServer cannot name the app and device comes up on '
      'the current enrollment', () async {
    const scenario = 'A retrofit whose atServer cannot name the app and '
        'device comes up on the current enrollment';
    final io = await keysStore();
    final server = atServer(
        () async => throw AtConnectException('the atServer cannot be reached'));

    final client = await start(io, server.remote);

    expect(
        logs.at('WARNING'),
        contains(contains('Enrollment $enrollmentId is due a retrofit, but '
            'its record does not name an app and device to carry over')),
        reason: scenario);
    expect(client.enrollmentId, enrollmentId, reason: scenario);
    expect(
        server.requested.where((c) => c.startsWith('enroll:request:')), isEmpty,
        reason: scenario);
    verify(() => server.remote.executeCommand(
        'enroll:fetch:{"enrollmentId":"$enrollmentId"}\n',
        auth: true)).called(1);
    expect(io.flushes, 0, reason: '$scenario: nothing is written');
  });

  test(
      'A retrofit whose atServer answers a record naming no app or device '
      'comes up on the current enrollment', () async {
    const scenario = 'A retrofit whose atServer cannot name the app and '
        'device comes up on the current enrollment';
    final io = await keysStore();
    final server = atServer(() async => 'data:${jsonEncode({
              'namespace': {'sshnp': 'rw'},
              'status': 'approved',
            })}');

    final client = await start(io, server.remote);

    expect(
        logs.at('WARNING').where(
            (m) => m.contains('does not name an app and device to carry over')),
        hasLength(1),
        reason: '$scenario: the atServer\'s record lacks a name, and the '
            'warning is logged once');
    expect(client.enrollmentId, enrollmentId,
        reason: '$scenario: the client stays on its current enrollment');
    expect(
        server.requested.where((c) => c.startsWith('enroll:request:')), isEmpty,
        reason: '$scenario: no enrollment is requested');
    verify(() => server.remote.executeCommand(
        'enroll:fetch:{"enrollmentId":"$enrollmentId"}\n',
        auth: true)).called(1);
    expect(io.flushes, 0, reason: '$scenario: nothing is written');
  });

  test(
      'A retrofit whose keys store records the app and device name asks the '
      'atServer nothing for them', () async {
    const scenario = 'A retrofit whose keys store records the app and device '
        'name asks the atServer nothing for them';
    final io = await keysStore(appName: 'buzz', deviceName: 'laptop');
    final server = atServer(() async => 'data:${jsonEncode({
              'appName': 'wavi',
              'deviceName': 'pixel',
              'namespace': {'sshnp': 'rw'},
              'status': 'approved',
            })}');

    await start(io, server.remote);

    verifyNever(() => server.remote.executeCommand(
        any(that: startsWith('enroll:fetch')),
        auth: any(named: 'auth')));
    final params = enrollRequest(server.requested);
    expect(params['appName'], 'buzz', reason: scenario);
    expect(params['deviceName'], 'laptop', reason: scenario);
    expect(params['namespaces'], {'sshnp': 'rw'}, reason: scenario);
  });
}

/// An in-memory keys store that counts what it writes after it is first
/// filled.
class _FlushCountingAtKeysIo extends InMemoryAtKeysIo {
  var flushes = 0;

  @override
  FutureOr<void> flush(Atsign atsign, AtKeys atKeys) {
    flushes++;
    return super.flush(atsign, atKeys);
  }
}
