import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../test_utils/fake_at_server.dart';
import '../test_utils/get_failures.dart';
import '../test_utils/mocks.dart';
import '../test_utils/ml_dsa_keyfile.dart';
import '../test_utils/recorded_logs.dart';
import '../test_utils/reopened_client.dart';
import '../test_utils/test_keypairs.dart';

/// Catalogue: features/at_client/connection_failure_cause.feature
void main() {
  const atSign = '@alice';
  final keys = keysHoldingApkam(atSign, null, pkamKeyPairFor(atSign, null));
  late FakeAtServer server;
  late AtClient client;
  late Duration timeoutWas;
  final logs = RecordedLogs();

  /// The verbs [server] has been asked, in order.
  late List<String> verbs;

  setUpAll(() {
    logs.installOn();
    timeoutWas = AtNetworkTimeouts.defaultTimeout;
    AtNetworkTimeouts.defaultTimeout = const Duration(seconds: 1);
  });

  tearDownAll(() => AtNetworkTimeouts.defaultTimeout = timeoutWas);

  setUp(() async {
    verbs = [];
    server = FakeAtServer(atSign: atSign, runsClientAuthenticator: true);
    client = await openOn(
        server, atSign, keys, InMemoryAtClientStorage(atSign: atSign));
    expect(client.connection.current.isOnline, isTrue,
        reason: '${client.connection.current}');
  });

  tearDown(() async {
    await client.stop();
    AtClientImpl.atClientInstanceMap.clear();
  });

  const lookup = 'llookup:all:phone.wavi@alice';
  final ownKey = AtKey.fromString('phone.wavi@alice');

  /// Makes [server] answer each verb as [answer] says, recording it in
  /// [verbs].
  void answering(String? Function(String verb) answer) =>
      server.answerVerb = (command) {
        verbs.add(command.trim());
        return answer(command.trim());
      };

  /// Ends the connection [verb] was sent on, as a dropped network does.
  Future<void> dropConnectionOf(String verb) => server.sockets
      .lastWhere((s) => s.written.any((c) => c.trim() == verb))
      .serverCloses();

  Future<Object> thrownBy(Future<Object?> Function() call) async {
    try {
      await call();
    } catch (e) {
      return e;
    }
    fail('the call returned instead of throwing');
  }

  Future<Object> thrownByGet() => thrownBy(() => client.get(ownKey,
      getRequestOptions: GetRequestOptions()..useRemoteAtServer = true));

  String errorReply(String code, String description) => 'error:${jsonEncode({
            'errorCode': code,
            'errorDescription': description
          })}';

  test(
      'a get whose connection goes away before its reply is classified '
      'unreachable', () async {
    answering((verb) {
      if (verb != lookup) return null;
      unawaited(Future<void>(() => dropConnectionOf(verb)));
      return FakeAtServer.silence;
    });

    final thrown = await thrownByGet();

    expect(verbs.last, lookup);
    expect(thrown.runtimeType, AtClientException);
    expect((thrown as AtException).message,
        'Exception: The connection went away before a response arrived');
    expect(isTransportFailure(thrown), isTrue);
  });

  test('a get with no reply in time is classified unreachable', () async {
    answering((verb) => verb == lookup ? FakeAtServer.silence : null);

    final thrown = await thrownByGet();

    expect(verbs.last, lookup);
    expect(thrown.runtimeType, AtClientException);
    expect(
        (thrown as AtException).message,
        matches(
            r'^Exception: Waited for 1000 millis\. No response after \S+ \S+ $'));
    expect(isTransportFailure(thrown), isTrue);
  });

  test(
      'a remote key listing whose connection goes away is classified '
      'unreachable', () async {
    answering((verb) {
      if (!verb.startsWith('scan')) return null;
      unawaited(Future<void>(() => dropConnectionOf(verb)));
      return FakeAtServer.silence;
    });

    final thrown = await thrownBy(
        () => client.getAtKeys(regex: 'wavi', useRemoteAtServer: true));

    expect(verbs.last, 'scan wavi');
    expect(thrown.runtimeType, AtException);
    expect((thrown as AtException).message,
        'Exception: The connection went away before a response arrived');
    expect(isTransportFailure(thrown), isTrue);
  });

  test(
      'a command sent with executeCommand whose connection goes away is '
      'classified unreachable', () async {
    answering((verb) {
      if (verb != lookup) return null;
      unawaited(Future<void>(() => dropConnectionOf(verb)));
      return FakeAtServer.silence;
    });

    final thrown = await thrownBy(() =>
        client.getRemoteSecondary()!.executeCommand('$lookup\n', auth: true));

    expect(verbs.last, lookup);
    expect(thrown, isA<ConnectionInvalidException>());
    expect(isTransportFailure(thrown), isTrue);
  });

  test(
      'a command sent with executeCommand and answered with an error reply '
      'keeps the reply as its original error', () async {
    answering((verb) => verb == lookup
        ? errorReply('AT0015', 'phone.wavi@alice does not exist')
        : null);

    final thrown = await thrownBy(() => client
        .getRemoteSecondary()!
        .executeCommand('$lookup\n', auth: true)) as AtException;

    expect(verbs.last, lookup);
    expect(thrown, isA<KeyNotFoundException>());
    expect(
        thrown.originalError,
        isA<AtLookUpException>()
            .having((e) => e.isErrorReply, 'isErrorReply', isTrue)
            .having((e) => e.errorCode, 'errorCode', 'AT0015'));
    expect(isTransportFailure(thrown), isFalse);
  });

  test('a get answered with an error reply is classified as it was before',
      () async {
    const text = 'Timeout waiting for response';
    answering((verb) => verb == lookup ? errorReply('AT0023', text) : null);

    final thrown = await thrownByGet() as AtException;

    expect(verbs.last, lookup);
    expect(thrown.runtimeType, AtClientException);
    expect(thrown.message, text);
    expect(
        thrown.originalError,
        isA<AtLookUpException>()
            .having((e) => e.isErrorReply, 'isErrorReply', isTrue),
        reason: 'the control: the reply is kept as the original error');
    final classified = shape(classifyConnectionFailure(thrown));
    final transport = isTransportFailure(thrown);
    thrown.originalError = null;
    expect(shape(classifyConnectionFailure(thrown)), classified);
    expect(isTransportFailure(thrown), transport);
  });

  test(
      'a read-receipt listing whose read loses its connection is not '
      'remembered as complete', () async {
    final fixture = await _ReceiptsFixture.make(dropSecondRead: true);

    final thrown = await thrownBy(() => fixture.item.readBy);

    expect(fixture.reads, 2);
    expect(isTransportFailure(thrown), isTrue);
    fixture.dropSecondRead = false;
    expect(await fixture.item.readBy,
        {for (final r in _ReceiptsFixture.readers) r.toAtsign()});
  });

  test(
      'wasMarkedReadByMe and markReadByMe throw when the read loses its '
      'connection, and write nothing', () async {
    final fixture =
        await _ReceiptsFixture.make(dropSecondRead: true, ownedByBob: true);
    final failures = <Object>[];

    failures.add(await thrownBy(() => fixture.item.readBy));
    fixture.dropAgain();
    failures.add(await thrownBy(fixture.item.wasMarkedReadByMe));
    fixture.dropAgain();
    failures.add(await thrownBy(fixture.item.markReadByMe));

    expect(failures.map(isTransportFailure), everyElement(isTrue));
    verifyNever(() => fixture.atClient.put(any(), any()));
    fixture.dropSecondRead = false;
    expect(await fixture.item.readBy,
        {for (final r in _ReceiptsFixture.readers) r.toAtsign()});
  });

  test('a failed readBy load leaves no live subscription', () async {
    var handled = 0;
    final zone = Zone.current.fork(specification: ZoneSpecification(
        runUnary: <R, T>(self, parent, zone, R Function(T) f, T arg) {
      handled++;
      return parent.runUnary(zone, f, arg);
    }));
    final fixture =
        await zone.run(() => _ReceiptsFixture.make(dropSecondRead: true));
    Future<int> handledBy(String reader) async {
      final before = handled;
      await fixture.receiptFrom(reader);
      return handled - before;
    }

    await thrownBy(() => zone.run(() => fixture.item.readBy));
    final afterOne = await handledBy('@zed');
    fixture.dropAgain();
    await thrownBy(() => zone.run(() => fixture.item.readBy));
    expect(await handledBy('@yara'), afterOne,
        reason: 'a live subscription from each failed load would handle the '
            'receipt as well');

    fixture.dropSecondRead = false;
    await zone.run(() => fixture.item.readBy);
    expect(await handledBy('@xena'), greaterThan(afterOne),
        reason: 'the control: a load that succeeds keeps its subscription');
  });

  test('a failure in the sent-receipt scan clears the cache and rethrows',
      () async {
    final fixture =
        await _ReceiptsFixture.make(dropSecondRead: false, ownedByBob: true);
    final scanFailure = StateError('the owner-anchored scan failed');
    var scans = 0;
    when(() => fixture.atClient.getAtKeys(regex: any(named: 'regex')))
        .thenAnswer((invocation) async {
      scans++;
      if (scans == 2) throw scanFailure;
      final regex = RegExp(invocation.namedArguments[#regex] as String);
      return [
        for (final reader in _ReceiptsFixture.readers)
          AtKey.fromString('@bob:r.__rr.idr.${_ReceiptsFixture._ns}$reader'),
      ].where((k) => regex.hasMatch(k.toString())).toList();
    });

    final thrown = await thrownBy(() => fixture.item.readBy);

    expect(scans, 2);
    expect(thrown, same(scanFailure));
    expect(fixture.item.readBySnapshot, isEmpty);
  });

  test('an unreadable receipt is skipped and the rest are returned', () async {
    final fixture = await _ReceiptsFixture.make(
        dropSecondRead: false, unreadable: {'@carol'});
    final before = logs.records.length;

    final readers = await fixture.item.readBy;

    expect(readers, {
      for (final r in _ReceiptsFixture.readers)
        if (r != '@carol') r.toAtsign()
    });
    expect(
        logs.records.skip(before).where((r) =>
            r.level == 'WARNING' &&
            r.message.startsWith('readBy: skipping __rr decode error')),
        hasLength(1));
  });
}

String shape(AtConnectionState? state) =>
    state == null ? 'null' : '${state.outcome.name}/${state.cause?.name}';

/// An item with read receipts from [readers], on a collection of `@alice`'s
/// whose reads go through `AtClient.get`: owned by `@alice`, or by `@bob`
/// when [ownedByBob]. Its receipt reads lose their connection on the second
/// while [dropSecondRead] is set, and those of [unreadable] readers hold a
/// value that cannot be decoded.
class _ReceiptsFixture {
  _ReceiptsFixture._(
    this.item,
    this.atClient,
    this._notifications, {
    required this.dropSecondRead,
  });

  static const readers = ['@bob', '@carol', '@dave', '@erin', '@frank'];
  static const _ns = 'tasks.myapp';

  final CItem<String> item;
  final MockAtClient atClient;
  final StreamController<AtNotification> _notifications;
  int reads = 0;
  bool dropSecondRead;

  static Future<_ReceiptsFixture> make({
    required bool dropSecondRead,
    bool ownedByBob = false,
    Set<String> unreadable = const {},
  }) async {
    final wentAway =
        await thrownByGetFor(ConnectionInvalidException(connectionWentAway));
    final itemOwner = ownedByBob ? '@bob' : '@alice';
    final keys = [
      if (ownedByBob) AtKey.fromString('idr.$_ns$itemOwner'),
      for (final reader in readers)
        AtKey.fromString('$itemOwner:r.__rr.idr.$_ns$reader'),
    ];
    final atClient = MockAtClient();
    final notifications = StreamController<AtNotification>.broadcast();
    addTearDown(notifications.close);
    late final _ReceiptsFixture fixture;
    when(() => atClient.atSign).thenReturn('@alice'.toAtsign());
    when(() => atClient.getAtKeys(regex: any(named: 'regex')))
        .thenAnswer((invocation) async {
      final regex = RegExp(invocation.namedArguments[#regex] as String);
      return keys.where((k) => regex.hasMatch(k.toString())).toList();
    });
    when(() => atClient.get(any())).thenAnswer((invocation) async {
      final key = invocation.positionalArguments.first as AtKey;
      final isReceipt = key.toString().contains('__rr');
      if (isReceipt) {
        fixture.reads++;
        if (fixture.dropSecondRead && fixture.reads == 2) throw wentAway;
      }
      return AtValue()
        ..value = isReceipt && unreadable.contains(key.sharedBy)
            ? 'not json'
            : jsonEncode({
                'type': 'n/a',
                'obj': isReceipt ? {'readAt': '2026-12-15T00:00:00.000Z'} : 'x',
              })
        ..metadata = (Metadata()
          ..createdAt = DateTime.now().toUtc()
          ..expiresAt = DateTime.now().add(const Duration(days: 1)));
    });
    final collection = collectionWithInjectedNotifications<String>(
        atClient, _ns, const Duration(days: 1),
        notifications: notifications.stream);
    final item = ownedByBob
        ? (await collection.getItems()).single
        : collection.draft(obj: 'x', id: 'idr');
    fixture = _ReceiptsFixture._(item, atClient, notifications,
        dropSecondRead: dropSecondRead);
    return fixture;
  }

  /// Makes the next load lose its connection on its second receipt read.
  void dropAgain() {
    reads = 0;
    dropSecondRead = true;
  }

  /// Delivers a read receipt for [item] from [reader].
  Future<void> receiptFrom(String reader) async {
    _notifications.add(AtNotification(
      'nid-$reader',
      '@alice:${DateTime.now().microsecondsSinceEpoch}.__rr.idr.$_ns$reader',
      reader,
      '@alice',
      DateTime.now().millisecondsSinceEpoch,
      'key',
      false,
      operation: 'update',
    ));
    for (var i = 0; i < 3; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }
}
