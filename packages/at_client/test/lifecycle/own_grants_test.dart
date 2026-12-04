import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client_io.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../test_utils/hive_store.dart';
import '../test_utils/mocks.dart';
import '../test_utils/no_keys.dart';
import '../test_utils/transport.dart';

/// `client.ownGrants()`: the grants of the credential a client
/// authenticates with, from its keys store first.
///
/// Catalogue: features/at_client/own_grants.feature
void main() {
  const atSign = '@owngrants';
  late Directory dir;
  late MockRemoteSecondary remote;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('own_grants_');
  });

  tearDown(() async {
    for (final client
        in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
      await client.stop();
    }
    AtClientImpl.atClientInstanceMap.clear();
    dir.deleteSync(recursive: true);
  });

  /// A keys store recording [grants] for [enrollmentId], named buzz on pixel.
  AtKeysIo recording(String enrollmentId, Map<String, String> grants) =>
      InMemoryAtKeysIo.holding(
          atSign,
          AtKeys()
            ..recordEnrollmentSnapshot(enrollmentId,
                namespaces: grants, appName: 'buzz', deviceName: 'pixel'));

  /// A client of [atSign] running as [enrollmentId], over [keys] (none by
  /// default) and a remote secondary that answers nothing unless stubbed,
  /// or the client's own when [ownRemote].
  Future<AtClient> client(
      {String? enrollmentId, AtKeysIo? keys, bool ownRemote = false}) async {
    remote = MockRemoteSecondary();
    final c = await AtClientImpl.create(
        atSign, 'wavi', AtClientPreference()..hiveStoragePath = dir.path,
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        atKeysIo: keys ?? noKeysFor(atSign),
        remoteSecondary: ownRemote ? null : remote,
        storage: hiveStoreAt(atSign, dir.path));
    c.syncService = MockSyncService();
    c.enrollmentId = enrollmentId;
    return c;
  }

  String record(Object? namespace) => 'data:${jsonEncode({
            'appName': 'buzz',
            'deviceName': 'pixel',
            'namespace': namespace,
            'status': 'approved',
          })}';

  void answer(String? Function() reply) =>
      when(() => remote.executeCommand(any(), auth: true))
          .thenAnswer((_) async => reply());

  void verifyNothingAsked() =>
      verifyNever(() => remote.executeCommand(any(), auth: any(named: 'auth')));

  test('A client on its Atsign\'s primary keys has no limit, and asks nothing',
      () async {
    for (final id in [null, '', 'primary']) {
      final c = await client(enrollmentId: id);

      final own = await c.ownGrants();

      expect(own.isPrimary, isTrue, reason: 'enrollment id $id');
      expect(own.namespaces, {'*': 'rw', '__manage': 'rw'});
      verifyNothingAsked();
      await c.stop();
      AtClientImpl.atClientInstanceMap.clear();
    }
  });

  test(
      'An enrolled client whose keys store records its grants reads them '
      'there, and asks nothing', () async {
    final c = await client(
        enrollmentId: 'e-1',
        keys: recording('e-1', {'sshrvd': 'r', 'sshnp': 'rw'}));

    final first = await c.ownGrants();
    final second = await c.ownGrants();

    for (final own in [first, second]) {
      expect(own.isPrimary, isFalse);
      expect(own.namespaces.entries.map((e) => '${e.key}: ${e.value}'),
          ['sshrvd: r', 'sshnp: rw']);
      expect(() => own.namespaces['other'] = 'rw', throwsUnsupportedError,
          reason: 'the answer cannot be changed, as the primary one cannot');
    }
    verifyNothingAsked();
  });

  test(
      'An enrolled client whose keys store records no grants fetches its '
      'enrollment record, once', () async {
    final c = await client(enrollmentId: 'e-1');
    answer(() => record({'sshnp': 'rw'}));

    expect((await c.ownGrants()).namespaces, {'sshnp': 'rw'});
    expect((await c.ownGrants()).namespaces, {'sshnp': 'rw'});

    verify(() => remote.executeCommand('enroll:fetch:{"enrollmentId":"e-1"}\n',
        auth: true)).called(1);
  });

  test('Grants recorded as an empty set read as an empty map', () async {
    final recorded =
        await client(enrollmentId: 'e-1', keys: recording('e-1', {}));
    final fromKeysStore = await recorded.ownGrants();
    expect(fromKeysStore.isPrimary, isFalse);
    expect(fromKeysStore.namespaces, isEmpty);
    await recorded.stop();
    AtClientImpl.atClientInstanceMap.clear();

    final fetched = await client(enrollmentId: 'e-1');
    answer(() => record({}));
    final fromAtServer = await fetched.ownGrants();
    expect(fromAtServer.isPrimary, isFalse);
    expect(fromAtServer.namespaces, isEmpty);
  });

  test(
      'A silent atServer does not delay a client whose keys store records '
      'its grants', () async {
    final c = await client(
        enrollmentId: 'e-1', keys: recording('e-1', {'sshnp': 'rw'}));
    when(() => remote.executeCommand(any(), auth: true))
        .thenAnswer((_) => Completer<String?>().future);

    final own = await c.ownGrants().timeout(const Duration(seconds: 5));

    expect(own.namespaces, {'sshnp': 'rw'});
  });

  test(
      'With no grants recorded and no atServer in reach, the record local '
      'storage holds answers, until the atServer is back', () async {
    final c = await client(enrollmentId: 'e-1');
    await c.getLocalSecondary()!.putValue(
        'local:e-1$atSign',
        jsonEncode({
          'namespace': {'sshnp': 'r'}
        }));
    var calls = 0;
    when(() => remote.executeCommand(any(), auth: true)).thenAnswer((_) async {
      if (++calls == 1) {
        throw SecondaryConnectException('atServer unreachable');
      }
      return record({'sshnp': 'rw'});
    });

    expect((await c.ownGrants()).namespaces, {'sshnp': 'r'});
    expect((await c.ownGrants()).namespaces, {'sshnp': 'rw'},
        reason: 'the next read asks the atServer, which is back');
    expect(calls, 2);
  });

  test(
      'The record local storage answered is not given once the atServer is '
      'back', () async {
    final c = await client(enrollmentId: 'e-1');
    await c.getLocalSecondary()!.putValue(
        'local:e-1$atSign',
        jsonEncode({
          'namespace': {'sshnp': 'r'}
        }));
    var calls = 0;
    when(() => remote.executeCommand(any(), auth: true)).thenAnswer((_) async {
      if (++calls == 1) {
        throw SecondaryConnectException('atServer unreachable');
      }
      return 'data:not-an-enrollment-record';
    });

    expect((await c.ownGrants()).namespaces, {'sshnp': 'r'},
        reason: 'the control: local storage answers while offline');
    for (var read = 2; read <= 3; read++) {
      await expectLater(c.ownGrants(), throwsA(isA<AtException>()),
          reason: 'read $read');
      expect(calls, read, reason: 'read $read asks the atServer');
    }
  });

  group(
      'A client that cannot tell what its grants are gets an AtException, '
      'never a guess', () {
    const replyText = 'reply-text-not-to-repeat';
    final cases = <String, ({Future<String?> Function() reply, String cause})>{
      'no atServer in reach and no record in local storage': (
        reply: () async =>
            throw SecondaryConnectException('atServer unreachable'),
        cause: 'atServer unreachable'
      ),
      'an atServer that refuses the fetch': (
        reply: () async =>
            throw UnAuthorizedException('AT0027: Apkam Access Revoked'),
        cause: 'Apkam Access Revoked'
      ),
      'an answer that is not JSON': (
        reply: () async => 'data:$replyText',
        cause: 'FormatException'
      ),
      'an answer that is a list': (
        reply: () async => 'data:["$replyText"]',
        cause: 'TypeError'
      ),
      'an answer that is null': (
        reply: () async => 'data:null',
        cause: 'TypeError'
      ),
      'a record whose namespaces are a list': (
        reply: () async => record([replyText]),
        cause: 'TypeError'
      ),
      'a record with no namespaces': (
        reply: () async => record(null),
        cause: 'holds no namespaces'
      ),
      'a record with an access that is not text': (
        reply: () async => record({replyText: 5}),
        cause: 'not text'
      ),
      'a record with an access that is a map': (
        reply: () async => record({
              'sshnp': {'row': 1}
            }),
        cause: 'not text'
      ),
    };
    for (final MapEntry(key: name, value: (:reply, :cause)) in cases.entries) {
      test(name, () async {
        final c = await client(enrollmentId: 'e-9');
        var calls = 0;
        when(() => remote.executeCommand(any(), auth: true)).thenAnswer((_) {
          calls++;
          return reply();
        });

        await expectLater(
            c.ownGrants(),
            throwsA(isA<AtException>()
                .having((e) => e.message, 'message', contains('e-9'))
                .having((e) => e.message, 'message', contains(cause))
                .having(
                    (e) => e.message, 'message', isNot(contains(replyText)))));
        await expectLater(c.ownGrants(), throwsA(isA<AtException>()));
        expect(calls, 2, reason: 'the next read asks the atServer again');
      });
    }
  });

  test('A stopped client\'s read ends as its stop', () async {
    final keys = _ClosableAtKeysIo();
    await keys.write(atSign, AtKeys());
    final c = await client(enrollmentId: 'e-1', keys: keys, ownRemote: true);
    await c.stop();

    await expectLater(c.ownGrants(), throwsA(isA<StoppedException>()));

    keys.closed = true;
    await expectLater(c.ownGrants(), throwsA(isA<StoppedException>()),
        reason: 'a keys store its session closed at the stop');
  });

  test(
      'A stopped client whose keys store records its grants still answers '
      'them', () async {
    final c = await client(
        enrollmentId: 'e-1',
        keys: recording('e-1', {'sshnp': 'rw'}),
        ownRemote: true);
    await c.stop();

    expect((await c.ownGrants()).namespaces, {'sshnp': 'rw'});
  });

  test('Reads that arrive together share one fetch', () async {
    final c = await client(enrollmentId: 'e-1');
    final reply = Completer<String?>();
    when(() => remote.executeCommand(any(), auth: true))
        .thenAnswer((_) => reply.future);

    final reads = [c.ownGrants(), c.ownGrants()];
    reply.complete(record({'sshnp': 'rw'}));

    for (final own in await Future.wait(reads)) {
      expect(own.namespaces, {'sshnp': 'rw'});
    }
    verify(() => remote.executeCommand(any(), auth: true)).called(1);
  });

  test('A client with no local store does not read as primary', () async {
    final c = MockAtClient();
    when(() => c.enrollmentId).thenReturn('e-1');
    when(() => c.getLocalSecondary()).thenReturn(null);

    await expectLater(c.ownGrants(), throwsA(isA<AtException>()));
  });
}

/// A keys store that, once [closed], throws on a read as a closed store does.
class _ClosableAtKeysIo extends InMemoryAtKeysIo {
  var closed = false;

  @override
  FutureOr<AtKeys> read(String atsign) => closed
      ? throw StateError('this key store is closed')
      : super.read(atsign);
}
