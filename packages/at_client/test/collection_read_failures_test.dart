import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'lifecycle/at_lookup_messages.dart';
import 'test_utils/fake_at_server.dart';
import 'test_utils/get_failures.dart';
import 'test_utils/mocks.dart';
import 'test_utils/no_keys.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/transport.dart';

/// Catalogue: features/at_client/collection_read_failures.feature
/// An [AtLookUp] whose atServer answers a `scan:` with the [scanned] keys and
/// fails every other verb with [failure].
class _FailingLookUp extends Mock implements AtLookUp {
  _FailingLookUp(List<String> scanned, Object failure) {
    when(() => executeCommand(any(), auth: any(named: 'auth')))
        .thenAnswer((_) async => 'data:ok');
    when(stop).thenAnswer((_) async {});
    when(close).thenAnswer((_) async {});
    when(() => executeVerb(any())).thenAnswer((invocation) async {
      if (invocation.positionalArguments.single is ScanVerbBuilder) {
        return 'data:${jsonEncode(scanned)}';
      }
      throw failure;
    });
  }
}

/// The exceptions at_lookup 4.3.0 gives a response that never came and an
/// atSign with no atDirectory entry, built from the public exception types
/// with the messages from `lifecycle/at_lookup_messages.dart`. The words
/// `classifyConnectionFailure` matches are these.
///
/// at_client's pubspec allows at_lookup `^4.3.0`, so a later 4.x may word these
/// differently: the classifier would then stop recognising what the transport
/// really throws, and only this list would still pass.
List<AtException> atLookupFailures(String atSign) => [
      // The whole response is overdue.
      AtTimeoutException(atLookupResponseOverdue(20)),
      // The atServer goes quiet.
      AtTimeoutException(atLookupServerQuiet(20, '2026-12-07 10:00:00.000 ')),
      // The atDirectory has no entry.
      SecondaryNotFoundException(atLookupNoDirectoryEntry(atSign)),
    ];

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

  test('get, getOrNull and getItems fail with the transport exception itself',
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
    for (final failure in atLookupFailures(at)) {
      final client = await buildAtClient(
          atSign: at,
          namespace: 'wrapped',
          preference: AtClientPreference()
            ..namespace = 'wrapped'
            ..remoteLocalPref = RemoteLocalPref.remoteOnly
            ..monitorAutoStart = false,
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(at),
          atLookUp: _FailingLookUp(['id1.$ns$at'], failure),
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
      expect((errors.single as AtException).message, failure.message);
      await client.stop();
    }
  });

  test(
      'a listing whose read loses its connection ends with that failure, '
      'as AtClient.get rethrows it', () async {
    const at = '@dropped';
    const ns = 'tasks.dropped';
    final client = await buildAtClient(
        atSign: at,
        namespace: 'dropped',
        preference: AtClientPreference()
          ..namespace = 'dropped'
          ..remoteLocalPref = RemoteLocalPref.remoteOnly
          ..monitorAutoStart = false,
        secondaryAddressFinder: defaultAtDirectory,
        atKeysIo: noKeysFor(at),
        atLookUp: _FailingLookUp(['id1.$ns$at', 'id2.$ns$at'],
            wrappedByAtLookUp(ConnectionInvalidException(connectionWentAway))),
        lookUps: FakeAtServer(atSign: at).lookUps,
        storage: InMemoryAtClientStorage(atSign: at, closedByClient: true));
    addTearDown(client.stop);
    final collection = await client.collection<String>(
        ns, const Duration(days: 1),
        eventSource: EventSource.data);

    final errors = await readErrors(collection);

    expect(errors, hasLength(1),
        reason: 'the listing ends at the first read instead of going on to '
            'the second item');
    expect(errors.single.runtimeType, AtClientException);
    expect((errors.single as AtException).message,
        'Exception: $connectionWentAway');
  });

  test('a timeout message with no number in it is not a transport failure',
      () async {
    final collection = buildCollection();

    for (final message in <String>[
      'Full response not received after  millis from remote atServer',
      'Full response not received after millis from remote atServer',
      'Waited for  millis. No response after 2026-12-07 10:00:00.000 ',
    ]) {
      final failure = AtClientException.message(message);
      when(() => atClient.get(any())).thenThrow(failure);

      final errors = await readErrors(collection);

      expect(errors, hasLength(1), reason: message);
      expect(errors.single, isA<CItemReadException>(), reason: message);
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

    test('that is over-long or holds a line break is read by raw cast',
        () async {
      final collection = buildCollection();
      clearMissingFactoryWarningsForTest();

      for (final type in <String>[
        't' * 129,
        'a\nb',
        'a\rb',
        'a\u2028b',
        'a\u2029b',
      ]) {
        logs.records.clear();
        when(() => atClient.get(any())).thenAnswer((_) async => envelope(type));

        final items = await collection.getItemsAsStream().toList();

        expect(items.single.type, type, reason: 'type ${jsonEncode(type)}');
        expect(items.single.obj, 'x', reason: 'read by raw cast');
        final warnings = logs
            .at('WARNING')
            .where((m) => m.contains('No factory registered'))
            .toList();
        expect(warnings, hasLength(1),
            reason: 'one warning for type ${jsonEncode(type)}');
        expect(warnings.single, contains('Falling back to a raw cast'));
      }
    });

    test('that is not a string is unreadable', () async {
      final collection = buildCollection();

      for (final type in <Object?>[7, null, true]) {
        when(() => atClient.get(any())).thenAnswer((_) async => envelope(type));

        final errors = await readErrors(collection);

        expect(errors, hasLength(1), reason: 'type $type');
        expect(errors.single, isA<CItemReadException>(), reason: 'type $type');
        expect(
            (errors.single as CItemReadException).cause,
            isA<FormatException>().having(
                (e) => e.message, 'message', 'item type is not a string'),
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

    /// The tag as the "No factory registered" warning renders it: JSON quoted,
    /// escapes included, clipped with `...`.
    String renderedTag(String warning) =>
        RegExp(r'No factory registered for envelope type tag (.*?) '
                r'while rehydrating')
            .firstMatch(warning)!
            .group(1)!;

    /// [renderedTag], asserted as a clipped rendering: it keeps the JSON
    /// opening quote, marks the omission with `...`, and the whole warning
    /// line still carries a quote for the tag.
    String clippedTag(String warning) {
      final shown = renderedTag(warning);
      expect(shown, startsWith('"'),
          reason: 'the opening quote is kept when the tag is clipped');
      expect(shown, endsWith('...'), reason: 'the omitted text is marked');
      expect(warning, contains('"'), reason: 'the line still quotes the tag');
      return shown;
    }

    test(
        'an over-long stored type is named in one warning clipped to 80 '
        'characters', () async {
      logs.records.clear();
      clearMissingFactoryWarningsForTest();
      final collection = buildCollection();
      final tag = 't' * 1000;
      when(() => atClient.get(any())).thenAnswer((_) async => envelope(tag));

      final items = await collection.getItemsAsStream().toList();

      expect(items.single.type, tag, reason: 'the tag is still read');
      final warning = logs
          .at('WARNING')
          .singleWhere((m) => m.contains('No factory registered'));
      final shown = clippedTag(warning);
      expect(shown.length, 80,
          reason: 'the warning never carries more than 80 characters of it');
      expect(warning, isNot(contains(tag)),
          reason: 'the warning does not carry the stored tag whole');
    });

    test(
        'a stored tag of 78 characters is logged whole, with no clipping '
        'marker', () async {
      // _forLog bounds the JSON-quoted rendering: its two quote characters
      // count toward the 80-character limit, so a plain tag of 78 characters
      // is the longest that fits whole. This case pins the `<=` comparison.
      logs.records.clear();
      clearMissingFactoryWarningsForTest();
      final collection = buildCollection();
      final tag = 't' * 78;
      when(() => atClient.get(any())).thenAnswer((_) async => envelope(tag));

      final items = await collection.getItemsAsStream().toList();

      expect(items.single.type, tag, reason: 'the tag is still read');
      final warning = logs
          .at('WARNING')
          .singleWhere((m) => m.contains('No factory registered'));
      final shown = renderedTag(warning);
      expect(shown, '"$tag"', reason: 'the whole tag is shown, quotes and all');
      expect(shown.length, 80);
      expect(warning, isNot(contains('...')), reason: 'nothing was left out');
    });

    test(
        'a stored tag of 79 characters is clipped to 80 characters ending in '
        'a clipping marker', () async {
      // One character past what the 80-character rendering holds: this case
      // pins the limit itself, so raising it by one would show the tag whole.
      logs.records.clear();
      clearMissingFactoryWarningsForTest();
      final collection = buildCollection();
      final tag = 't' * 79;
      when(() => atClient.get(any())).thenAnswer((_) async => envelope(tag));

      final items = await collection.getItemsAsStream().toList();

      expect(items.single.type, tag, reason: 'the tag is still read');
      final warning = logs
          .at('WARNING')
          .singleWhere((m) => m.contains('No factory registered'));
      final shown = clippedTag(warning);
      expect(shown.length, 80,
          reason: 'the clipped rendering stays at 80 characters');
      expect(warning, isNot(contains(tag)),
          reason: 'the stored tag is not carried whole');
    });

    test(
        'a clipped tag keeps only whole \\uXXXX escapes, never half an '
        'escape', () async {
      // Repeated U+0085 (NEL) renders as `\u0085`, six characters an escape,
      // so clipping one input character at a time would cut through an escape
      // and log a bare `u` or a lone backslash.
      logs.records.clear();
      clearMissingFactoryWarningsForTest();
      final collection = buildCollection();
      final tag = '\u0085' * 60;
      when(() => atClient.get(any())).thenAnswer((_) async => envelope(tag));

      final items = await collection.getItemsAsStream().toList();

      expect(items.single.type, tag, reason: 'the tag is still read');
      final warning = logs
          .at('WARNING')
          .singleWhere((m) => m.contains('No factory registered'));
      final shown = clippedTag(warning);
      expect(
          shown,
          '"\\u0085\\u0085\\u0085\\u0085\\u0085\\u0085\\u0085\\u0085'
          '\\u0085\\u0085\\u0085\\u0085...',
          reason: 'twelve whole escapes, then the clipping marker');
      expect(shown, matches(RegExp(r'^"(?:\\u[0-9a-f]{4})*\.\.\.$')),
          reason: 'every escape kept is complete: none is logged in half');
    });

    test('a clipped tag never splits a surrogate pair', () async {
      // U+1F600 travels as a surrogate pair; clipping between its halves
      // would log a lone surrogate, so a pair is kept or left out whole.
      logs.records.clear();
      clearMissingFactoryWarningsForTest();
      final collection = buildCollection();
      final tag = '${'x' * 18}${'\u{1F600}' * 40}';
      when(() => atClient.get(any())).thenAnswer((_) async => envelope(tag));

      final items = await collection.getItemsAsStream().toList();

      expect(items.single.type, tag, reason: 'the tag is still read');
      final warning = logs
          .at('WARNING')
          .singleWhere((m) => m.contains('No factory registered'));
      final shown = clippedTag(warning);
      expect(shown, '"${'x' * 18}${'\u{1F600}' * 29}...',
          reason: 'eighteen plain characters, then whole pairs only');

      final units = shown.codeUnits;
      for (var i = 0; i < units.length; i++) {
        final unit = units[i];
        if (unit >= 0xd800 && unit <= 0xdbff) {
          final pair = i + 1 < units.length ? units[i + 1] : 0;
          expect(pair, inInclusiveRange(0xdc00, 0xdfff),
              reason: 'the high surrogate at $i keeps its low half');
          i++;
        } else {
          expect(unit >= 0xdc00 && unit <= 0xdfff, isFalse,
              reason: 'no lone low surrogate at $i');
        }
      }
    });

    test(
        'a clipped tag keeps only whole two-character escapes, never half an '
        'escape', () async {
      // A quote renders as `\"`, two characters an escape. With an odd-length
      // plain prefix the escapes start on an even index, so clipping one
      // character at a time would keep a lone backslash and drop its quote.
      logs.records.clear();
      clearMissingFactoryWarningsForTest();
      final collection = buildCollection();
      final tag = 'x${'"' * 45}';
      when(() => atClient.get(any())).thenAnswer((_) async => envelope(tag));

      final items = await collection.getItemsAsStream().toList();

      expect(items.single.type, tag, reason: 'the tag is still read');
      final warning = logs
          .at('WARNING')
          .singleWhere((m) => m.contains('No factory registered'));
      final shown = clippedTag(warning);
      expect(shown, '"x${'\\"' * 37}...',
          reason: 'the prefix, then thirty-seven whole escapes, then the '
              'clipping marker');
      expect(shown, matches(RegExp(r'^"x(?:\\")*\.\.\.$')),
          reason: 'every escape kept is complete: none is logged in half');
      expect(shown, isNot(endsWith('\\...')),
          reason: 'no lone backslash ends the content before the marker');
    });
  });
}
