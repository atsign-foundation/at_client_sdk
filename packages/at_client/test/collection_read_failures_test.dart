import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/fake_at_server.dart';
import 'test_utils/mocks.dart';
import 'test_utils/no_keys.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/transport.dart';

/// Catalogue: features/at_client/collection_read_failures.feature
/// An [AtLookUp] whose atServer answers a `scan:` with one key and fails
/// every other verb with [failure].
class _FailingLookUp extends Mock implements AtLookUp {
  _FailingLookUp(String scanned, Object failure) {
    when(() => executeCommand(any(), auth: any(named: 'auth')))
        .thenAnswer((_) async => 'data:ok');
    when(stop).thenAnswer((_) async {});
    when(close).thenAnswer((_) async {});
    when(() => executeVerb(any())).thenAnswer((invocation) async {
      if (invocation.positionalArguments.single is ScanVerbBuilder) {
        return 'data:["$scanned"]';
      }
      throw failure;
    });
  }
}

void main() {
  final logs = RecordedLogs();

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(FakeAtKey());
    registerFallbackValue(ScanVerbBuilder());
  });

  late MockAtClient atClient;
  late StreamController<AtNotification> notifStream;

  const selfAtSignStr = '@alice';
  final selfAtSign = selfAtSignStr.toAtsign();
  const namespace = 'tasks.app_1.my_apps';

  setUp(() {
    atClient = MockAtClient();
    notifStream = StreamController<AtNotification>.broadcast();
    when(() => atClient.atSign).thenReturn(selfAtSign);
    when(
      () => atClient.getAtKeys(regex: any(named: 'regex')),
    ).thenAnswer((_) async => [
          AtKey.fromString('id1.$namespace$selfAtSignStr'),
        ]);
  });

  tearDown(() async {
    await notifStream.close();
  });

  AtCollection<String> buildCollection() => collectionWithInjectedNotifications(
        atClient,
        namespace,
        const Duration(days: 7),
        notifications: notifStream.stream,
      );

  /// Every error the read path yields, with the data discarded.
  Future<List<Object>> readErrors(AtCollection<String> collection) async {
    final errors = <Object>[];
    await collection.getItemsAsStream().handleError(errors.add).drain<void>();
    return errors;
  }

  AtValue storedValue(String value) => AtValue()
    ..value = value
    ..metadata = (Metadata()
      ..createdAt = DateTime.now().toUtc()
      ..expiresAt = DateTime.now().add(const Duration(days: 1)));

  test(
      'a read that times out fails the listing instead of marking the item unreadable',
      () async {
    final collection = buildCollection();

    for (final failure in <Object>[
      AtTimeoutException('Waited for 10 millis. No response'),
      SecondaryConnectException('unable to connect to atServer'),
    ]) {
      when(() => atClient.get(any())).thenThrow(failure);

      final errors = await readErrors(collection);

      expect(errors, hasLength(1),
          reason: '${failure.runtimeType} reaches the caller raw');
      expect(errors.single, same(failure));
      expect(errors.single, isNot(isA<CItemReadException>()));
    }
  });

  test('get, getOrNull and getItems fail with the transport error itself',
      () async {
    final collection = buildCollection();
    final failure = AtTimeoutException('Waited for 10 millis. No response');
    when(() => atClient.get(any())).thenThrow(failure);
    final owner = selfAtSign;

    await expectLater(collection.getItems(), throwsA(same(failure)));
    await expectLater(
        collection.getOrNull('id1', owner), throwsA(same(failure)));
    await expectLater(collection.get('id1', owner), throwsA(same(failure)));
  });

  test(
      'a read that times out at the atServer fails the listing with the '
      'timeout, however the client has worded it', () async {
    const at = '@wrapped';
    const ns = 'tasks.wrapped';
    final failures = <Object>[
      AtTimeoutException(
          'Full response not received after 10 millis from remote atServer'),
      AtTimeoutException(
          'Waited for 10 millis. No response after 2026-12-07 10:00:00.000 '),
      SecondaryNotFoundException('No entry in atDirectory for $at'),
    ];
    for (final failure in failures) {
      final client = await buildAtClient(
          atSign: at,
          namespace: 'wrapped',
          preference: AtClientPreference()
            ..namespace = 'wrapped'
            ..remoteLocalPref = RemoteLocalPref.remoteOnly
            ..monitorAutoStart = false,
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(at),
          atLookUp: _FailingLookUp('id1.$ns$at', failure),
          lookUps: FakeAtServer(atSign: at).lookUps,
          storage: InMemoryAtClientStorage(atSign: at, closedByClient: true));
      addTearDown(client.stop);
      final collection = await client.collection<String>(
          ns, const Duration(days: 1),
          eventSource: EventSource.data);

      final errors = await readErrors(collection);

      expect(errors, hasLength(1), reason: failure.toString());
      expect(errors.single, isNot(isA<CItemReadException>()),
          reason: '${failure.runtimeType} read as an unreadable record');
      expect(errors.single, isA<AtException>());
      expect((errors.single as AtException).message,
          (failure as AtException).message);
      await client.stop();
    }
  });

  test(
      'a failure that only mentions a timeout in its text is still reported '
      'unreadable', () async {
    final collection = buildCollection();
    const timeout =
        'Full response not received after 10 millis from remote atServer';

    for (final failure in <Object>[
      AtClientException.message('the value read says: $timeout'),
      FormatException(timeout),
      Exception(timeout),
    ]) {
      when(() => atClient.get(any())).thenThrow(failure);

      final errors = await readErrors(collection);

      expect(errors, hasLength(1), reason: failure.toString());
      expect(errors.single, isA<CItemReadException>(),
          reason: '${failure.runtimeType} is not a transport failure');
    }
  });

  test('a value that cannot be decoded is still reported unreadable', () async {
    final collection = buildCollection();
    when(() => atClient.get(any()))
        .thenAnswer((_) async => storedValue('not json'));

    final errors = await readErrors(collection);

    expect(errors, hasLength(1));
    expect(errors.single, isA<CItemReadException>());
    expect((errors.single as CItemReadException).cause, isA<FormatException>());
  });

  test('a read refused as unauthorised is still reported unreadable', () async {
    final collection = buildCollection();
    when(() => atClient.get(any()))
        .thenThrow(UnAuthorizedException('not allowed'));

    final errors = await readErrors(collection);

    expect(errors, hasLength(1));
    expect(errors.single, isA<CItemReadException>());
    expect((errors.single as CItemReadException).cause,
        isA<UnAuthorizedException>());
  });

  group('a CItemReadException says whether the stored value was undecodable',
      () {
    Future<CItemReadException> readFailure(
        AtCollection<String> collection) async {
      final errors = await readErrors(collection);
      expect(errors, hasLength(1));
      return errors.single as CItemReadException;
    }

    test('it is undecodable for a value that is not an envelope', () async {
      final collection = buildCollection();

      for (final value in <String>[
        'not json',
        '[1, 2]',
        '7',
        jsonEncode({'type': 'n/a'}),
        jsonEncode({'type': 'a\nb', 'obj': 'x'}),
        jsonEncode({'type': 'a\rb', 'obj': 'x'}),
        jsonEncode({'type': 'a\u2028b', 'obj': 'x'}),
        jsonEncode({'type': 'a\u2029b', 'obj': 'x'}),
        jsonEncode({'type': 't' * 129, 'obj': 'x'}),
        jsonEncode({'type': 7, 'obj': 'x'}),
        jsonEncode({'obj': 'x'}),
      ]) {
        when(() => atClient.get(any()))
            .thenAnswer((_) async => storedValue(value));

        final failure = await readFailure(collection);

        expect(failure.isUndecodable, isTrue, reason: 'value $value');
        expect(failure.cause, isA<FormatException>(), reason: 'value $value');
        expect(failure.key.key, startsWith('id1.'), reason: 'value $value');
      }
    });

    test('get, getOrNull and getItems carry it', () async {
      final collection = buildCollection();
      when(() => atClient.get(any()))
          .thenAnswer((_) async => storedValue('not json'));
      final owner = selfAtSign;

      for (final read in <Future<Object?> Function()>[
        () => collection.get('id1', owner),
        () => collection.getOrNull('id1', owner),
        collection.getItems,
      ]) {
        await expectLater(
            read(),
            throwsA(isA<CItemReadException>()
                .having((e) => e.isUndecodable, 'isUndecodable', isTrue)));
      }
    });

    test('the listing goes on past an undecodable record', () async {
      final collection = buildCollection();
      when(() => atClient.getAtKeys(regex: any(named: 'regex')))
          .thenAnswer((_) async => [
                AtKey.fromString('id1.$namespace$selfAtSignStr'),
                AtKey.fromString('id2.$namespace$selfAtSignStr'),
              ]);
      when(() => atClient.get(any())).thenAnswer((i) async {
        final key = i.positionalArguments.single as AtKey;
        return storedValue(key.key.startsWith('id1.')
            ? 'not json'
            : jsonEncode({'type': 'n/a', 'obj': 'x'}));
      });
      final errors = <Object>[];

      final items =
          await collection.getItemsAsStream().handleError(errors.add).toList();

      expect(
          errors.single,
          isA<CItemReadException>()
              .having((e) => e.isUndecodable, 'flag', true));
      expect(items.single.id, 'id2');
    });

    test(
        'a record with no obj that belongs to another parent chain is left '
        'out, not reported', () async {
      final collection = buildCollection();
      when(() => atClient.get(any()))
          .thenAnswer((_) async => storedValue(jsonEncode({
                'type': 'n/a',
                'parents': [
                  {'owner': '@bob', 'id': 'p1', 'subName': 'sub'}
                ],
              })));

      final errors = await readErrors(collection);
      final items =
          await collection.getItemsAsStream().handleError((_) {}).toList();

      expect(errors, isEmpty);
      expect(items, isEmpty);
    });

    test('it is not undecodable for a read the atServer refused', () async {
      final collection = buildCollection();
      when(() => atClient.get(any()))
          .thenThrow(UnAuthorizedException('not allowed'));

      final failure = await readFailure(collection);

      expect(failure.cause, isA<UnAuthorizedException>());
      expect(failure.isUndecodable, isFalse);
    });

    test('it is not undecodable for a decryption that fails on get', () async {
      final collection = buildCollection();
      when(() => atClient.get(any()))
          .thenThrow(AtDecryptionException('no key for this value'));

      final failure = await readFailure(collection);

      expect(failure.cause, isA<AtDecryptionException>());
      expect(failure.isUndecodable, isFalse);
    });

    test(
        'it is not undecodable for a well-formed envelope this reader cannot '
        'turn into its own type', () async {
      final collection = buildCollection();
      when(() => atClient.get(any())).thenAnswer(
          (_) async => storedValue(jsonEncode({'type': 'n/a', 'obj': 123})));

      final failure = await readFailure(collection);

      expect(failure.cause, isA<TypeError>());
      expect(failure.isUndecodable, isFalse);
    });

    test('it is not undecodable unless the constructor is told so', () {
      final key = AtKey.fromString('id1.$namespace$selfAtSignStr');

      expect(CItemReadException(key, 'cause').isUndecodable, isFalse);
      expect(
          CItemReadException(key, 'cause', isUndecodable: true).isUndecodable,
          isTrue);
    });
  });

  group('a peer-supplied type tag', () {
    AtValue envelope(Object? type) => storedValue(jsonEncode({
          'type': type,
          'obj': 'x',
        }));

    test('of up to 128 characters with no line break is read', () async {
      final collection = buildCollection();
      when(() => atClient.get(any()))
          .thenAnswer((_) async => envelope('t' * 128));

      final items = await collection.getItemsAsStream().toList();

      expect(items.single.type, 't' * 128);
    });

    test(
        'that is too long, holds a line break or is not a string is unreadable',
        () async {
      final collection = buildCollection();

      for (final type in <Object?>[
        't' * 129,
        'a\nb',
        'a\rb',
        'a\u2028b',
        'a\u2029b',
        7,
        null,
      ]) {
        when(() => atClient.get(any())).thenAnswer((_) async => envelope(type));

        final errors = await readErrors(collection);

        expect(errors, hasLength(1), reason: 'type $type');
        expect(errors.single, isA<CItemReadException>(), reason: 'type $type');
        expect(
            (errors.single as CItemReadException).cause,
            isA<FormatException>().having((e) => e.message, 'message',
                'item type is not a string of at most 128 characters with no line break'),
            reason: 'type $type');
      }
    });

    test('is logged escaped when no factory is registered for it', () async {
      final collection = buildCollection();
      const tags = <String, String>{
        'next\u0085line': r'next\u0085line',
        'bidi\u202ereversed': r'bidi\u202ereversed',
        'nul\u0000byte': r'nul\u0000byte',
        'del\u007fchar': r'del\u007fchar',
      };

      for (final MapEntry(key: type, value: escaped) in tags.entries) {
        when(() => atClient.get(any())).thenAnswer((_) async => envelope(type));

        final items = await collection.getItemsAsStream().toList();

        expect(items.single.type, type, reason: 'the tag is still read');
        final warning = logs
            .at('WARNING')
            .singleWhere((m) => m.contains(escaped), orElse: () => '');
        expect(warning, isNotEmpty,
            reason: 'a warning names the tag escaped: $escaped');
        expect(warning, contains('No factory registered'));
        expect(warning, isNot(contains(type)),
            reason: 'the raw tag is not logged');
        expect(warning, contains('typeTag: "$escaped")'),
            reason: 'the suggested registration quotes it too');
      }
    });
  });
}
