// Scenarios: features/at_client_web/js_collections_adapter.feature. Each
// test is named after its scenario.

import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client_web/src/collections/js_collections_adapter.dart';
import 'package:at_client_web/src/exceptions.dart';
import 'package:at_client_web/src/js/error_codes.dart';
import 'package:at_utils/at_utils.dart' show LoggingHandler;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'adapter_test_utils.dart';

const _ns = 'todos.demo';
const _day = Duration(days: 1);

/// Data with [levels] nested containers, the data object itself being the
/// first. Built in a loop, never by literal nesting.
Map<String, dynamic> _nested(int levels) {
  Object? inner = 'leaf';
  for (var i = 0; i < levels; i++) {
    inner = <String, dynamic>{'k': inner};
  }
  return inner! as Map<String, dynamic>;
}

/// A CEvent subtype the adapter does not know, standing in for one a later
/// at_client adds.
final class _LaterEvent extends CEvent {
  _LaterEvent() : super(owner: '@alice'.toAtsign(), id: 'later');
}

/// An error type the adapter has no name for, standing in for one a later
/// at_client throws.
final class _LaterError {}

/// A [CEvent] as the comparable plain values a test asserts on: its type,
/// the subject it names, and the fields belonging to that type.
Map<String, Object?> _shape(CEvent event) => switch (event) {
      CItemUpdated() => {
          'type': 'updated',
          'id': event.id,
          'owner': event.owner,
        },
      CItemDeleted(:final wasExpired) => {
          'type': 'deleted',
          'id': event.id,
          'owner': event.owner,
          'wasExpired': wasExpired,
        },
      CItemAvailable(:final availableAt) => {
          'type': 'available',
          'id': event.id,
          'owner': event.owner,
          'availableAt': availableAt,
        },
      CItemExpiringSoon(:final expiresAt, :final leadTime) => {
          'type': 'expiringSoon',
          'id': event.id,
          'owner': event.owner,
          'expiresAt': expiresAt,
          'leadTime': leadTime,
        },
      CReadReceipt(:final from, :final readAt) => {
          'type': 'readReceipt',
          'id': event.id,
          'owner': event.owner,
          'from': from,
          'readAt': readAt,
        },
      CSubItemUpdated(:final ancestry) || CSubItemDeleted(:final ancestry) => {
          'type':
              event is CSubItemUpdated ? 'subItemUpdated' : 'subItemDeleted',
          'id': event.id,
          'owner': event.owner,
          'ancestry': [
            for (final a in ancestry)
              {'id': a.id, 'subName': a.subName, 'owner': a.owner}
          ],
        },
      _ => {
          'type': 'unknown',
          'id': event.id,
          'owner': event.owner,
        },
    };

/// Collects each log record as `LEVEL|logger|message`.
final class _Collect implements LoggingHandler {
  _Collect(this.lines);

  final List<String> lines;

  @override
  void call(record) =>
      lines.add('${record.level.name}|${record.loggerName}|${record.message}');
}

Matcher _rejectsWith(CollectionFailure kind,
        {String? id, String? owner, String? causeType}) =>
    throwsA(isA<JsCollectionsError>()
        .having(errorCodeOf, 'code', collectionErrorCode(kind))
        .having((e) => e.id, 'id', id ?? anything)
        .having((e) => e.owner, 'owner', owner ?? anything)
        .having((e) => e.causeType, 'kind', causeType ?? anything));

void main() {
  setUpAll(registerAdapterFallbacks);

  test('JsCollectionsError is an AtException and keeps its fields', () {
    final error = JsCollectionsError(CollectionFailure.partialFailure,
        id: 'i',
        owner: '@alice',
        causeType: 'K',
        failures: const [
          {'op': 'put'}
        ]);
    expect(error, isA<AtException>());
    expect(error.kind, CollectionFailure.partialFailure);
    expect(errorCodeOf(error), 'COLLECTION_PARTIAL_FAILURE');
    expect(error.message, 'partialFailure');
    expect(error.id, 'i');
    expect(error.owner, '@alice');
    expect(error.causeType, 'K');
    expect(error.failures, [
      {'op': 'put'}
    ]);
    expect((() {
      try {
        throw error;
      } on AtException catch (e) {
        return e;
      }
    })(), same(error));
    expect(
        error.toString(), 'JsCollectionsError(partialFailure): partialFailure');
  });

  late FakeAtServer server;
  late FakeAtClient alice;

  setUp(() {
    server = FakeAtServer();
    alice = server.client('@alice');
  });

  tearDown(() async {
    await alice.dispose();
  });

  Future<JsCollectionsAdapter> open({String type = 'Todo'}) =>
      JsCollectionsAdapter.open(alice.mock,
          namespace: _ns, type: type, expirationMs: _day.inMilliseconds);

  ItemAddress mine(String id) => (id: id, owner: '@alice'.toAtsign());
  ItemAddress bobs(String id) => (id: id, owner: '@bob'.toAtsign());

  List<String> ids(List<CItem<Map<String, dynamic>>> items) =>
      [for (final item in items) item.id];

  Future<List<CItem<Map<String, dynamic>>>> itemsOf(
          Future<ItemListing> listing) async =>
      (await listing).items;

  Future<List<UnreadableItem>> unreadableOf(
          Future<ItemListing> listing) async =>
      (await listing).unreadable;

  /// @bob writes [id], shared with @alice, and makes @alice's copy of it
  /// unreadable.
  Future<void> bobSharesUnreadable(String id) async {
    final bob = server.client('@bob');
    await rawCollection(bob, _ns, writeTypeTag: 'Todo').create(
      obj: {'title': 'bob'},
      id: id,
      sharedWith: {'@alice'.toAtsign()},
    );
    server.overwriteValues(
      (key) =>
          key.sharedBy?.toAtsign() == '@bob'.toAtsign() &&
          key.sharedWith?.toAtsign() == '@alice'.toAtsign(),
      'not json',
    );
  }

  Future<void> bobShares(String id, Map<String, dynamic> obj) async {
    final bob = server.client('@bob');
    await rawCollection(bob, _ns, writeTypeTag: 'Todo').create(
      obj: obj,
      id: id,
      sharedWith: {'@alice'.toAtsign()},
    );
  }

  // ---------------------------------------------------------------------------
  group('item ids', () {
    final long = 'a' * 65;

    test(
        'An item id AtCollection refuses rejects with COLLECTION_INVALID_ARGUMENT',
        () async {
      final todos = await open();

      for (final id in ['a:b', 'a@b', '', 'a.b', 'a b']) {
        for (final call in <String, Future<Object?> Function()>{
          'create': () => todos.create({'t': 1}, id: id),
          'get': () => todos.get(mine(id)),
          'update': () => todos.update(mine(id), {'t': 2}),
          'share': () => todos.share(mine(id), ['@bob'.toAtsign()]),
          'remove': () => todos.remove(mine(id)),
        }.entries) {
          await expectLater(
              call.value(),
              _rejectsWith(CollectionFailure.invalidArgument,
                  causeType: 'ArgumentError'),
              reason: '${call.key} of "$id"');
        }
      }
      verifyNever(() => alice.mock.put(any(), any()));
      expect(server.keyCount, 0);
    });

    test(
        'An argument AtCollection refuses still rejects with COLLECTION_INVALID_ARGUMENT',
        () async {
      // The item-id arm: a real AtCollection refuses the id.
      final todos = await open();

      await expectLater(
          todos.get(mine('a:b')),
          throwsA(isA<JsCollectionsError>()
              .having(errorCodeOf, 'code', 'COLLECTION_INVALID_ARGUMENT')
              .having((e) => e.causeType, 'kind', 'ArgumentError')
              .having(atErrorMessage, 'message', isNot('invalid argument'))
              .having(
                  (e) => atErrorMessage(e).length, 'bounded', lessThan(200))));

      // The reopen arm: at_client refuses a collection already open on
      // another type tag with `ArgumentError(name: 'typeTag')`.
      final typeTag = MockAtCollection();
      when(() => typeTag.getOrNull('a1', '@alice'.toAtsign())).thenThrow(
          ArgumentError.value('x', 'typeTag',
              'collection is already open with a different type'));

      await expectLater(
          JsCollectionsAdapter(typeTag).get(mine('a1')),
          throwsA(isA<JsCollectionsError>()
              .having(errorCodeOf, 'code', 'COLLECTION_INVALID_ARGUMENT')
              .having((e) => e.refusal, 'refusal', CollectionRefusal.typeTag)
              .having((e) => e.causeType, 'kind', 'ArgumentError')
              .having(atErrorMessage, 'message',
                  'collection is already open with a different type')));

      // The where-clause arm: AtCollection refuses with a plain ArgumentError,
      // which the bridge words as 'invalid argument'.
      final where = MockAtCollection();
      when(() => where.getItemsAsStream())
          .thenThrow(ArgumentError('invalid where clause'));

      await expectLater(
          JsCollectionsAdapter(where)
              .query([(path: 'status', op: PredicateOp.eq, value: 'open')]),
          throwsA(isA<JsCollectionsError>()
              .having(errorCodeOf, 'code', 'COLLECTION_INVALID_ARGUMENT')
              .having((e) => e.causeType, 'kind', 'ArgumentError')
              .having(atErrorMessage, 'message', 'invalid argument')));
    });

    test(
        'A create with an id starting with "_" rejects with COLLECTION_INVALID_ARGUMENT',
        () async {
      final todos = await open();

      await expectLater(
          todos.create({'t': 1}, id: '_a'),
          _rejectsWith(CollectionFailure.invalidArgument,
              causeType: 'ArgumentError'));

      verifyNever(() => alice.mock.put(any(), any()));
      expect(server.keyCount, 0);
    });

    test(
        'A create with an id of 65 characters rejects with COLLECTION_INVALID_ARGUMENT',
        () async {
      final todos = await open();

      await expectLater(
          todos.create({'t': 1}, id: long),
          _rejectsWith(CollectionFailure.invalidArgument,
              causeType: 'ArgumentError'));

      verifyNever(() => alice.mock.put(any(), any()));
      expect(server.keyCount, 0);
    });

    test('A create with the id "A1" returns the item with the id "a1"',
        () async {
      final todos = await open();

      final item = await todos.create({'t': 1}, id: 'A1');

      expect(item.id, 'a1');
      expect(server.hasKey('a1.$_ns@alice'), isTrue);
    });

    test('A get with the id "A1" returns the item created as "a1"', () async {
      final todos = await open();
      await todos.create({'t': 1}, id: 'a1');

      final item = await todos.get(mine('A1'));

      expect(item?.id, 'a1');
      expect(item?.obj, {'t': 1});
    });

    test(
        'A create with the id "A1" when "a1" exists rejects with COLLECTION_ITEM_ALREADY_EXISTS and the id "a1"',
        () async {
      final todos = await open();
      await todos.create({'t': 1}, id: 'a1');

      await expectLater(todos.create({'t': 2}, id: 'A1'),
          _rejectsWith(CollectionFailure.alreadyExists, id: 'a1'));
    });

    test(
        'An update, share or remove of the missing id "B1" rejects with COLLECTION_ITEM_NOT_FOUND and the id "b1"',
        () async {
      final todos = await open();

      for (final call in <String, Future<Object?> Function()>{
        'update': () => todos.update(mine('B1'), {'t': 2}),
        'share': () => todos.share(mine('B1'), ['@bob'.toAtsign()]),
        'remove': () => todos.remove(mine('B1')),
      }.entries) {
        await expectLater(
            call.value(), _rejectsWith(CollectionFailure.notFound, id: 'b1'),
            reason: call.key);
      }
    });

    test(
        'An update of the id "B1" owned by @bob rejects with COLLECTION_ITEM_NOT_OWNER and the id "b1"',
        () async {
      final todos = await open();

      await expectLater(todos.update(bobs('B1'), {'t': 2}),
          _rejectsWith(CollectionFailure.notOwner, id: 'b1'));
    });

    test('A get addresses an item already stored under a 65-character id',
        () async {
      server.putRaw(
          '$long.$_ns@alice',
          jsonEncode({
            'type': 'Todo',
            'obj': {'t': 1}
          }));
      final todos = await open();

      final item = await todos.get(mine(long));

      expect(item?.id, long);
      expect(item?.owner, '@alice');
      expect(item?.obj, {'t': 1});
    });

    test('An item id of 64 allowed characters round-trips', () async {
      final todos = await open();
      final id = 'a${'0-' * 31}_';
      expect(id.length, 64);

      await todos.create({'t': 1}, id: id);

      expect((await todos.get(mine(id)))?.id, id);
    });
  });

  // ---------------------------------------------------------------------------
  group('open', () {
    test(
        'An open passes namespace, expiration, type and eventSource through unchanged',
        () async {
      const hours5 = Duration(hours: 5);
      for (final source in ['data', 'notifs', 'both']) {
        await JsCollectionsAdapter.open(alice.mock,
            namespace: _ns,
            type: 'Todo',
            expirationMs: hours5.inMilliseconds,
            eventSource: source);
      }
      await JsCollectionsAdapter.open(alice.mock,
          namespace: 'notes.demo',
          type: 'Note',
          expirationMs: _day.inMilliseconds);

      for (final source in EventSource.values) {
        verify(() => alice.mock.collection<Map<String, dynamic>>(
              _ns,
              hours5,
              eventSource: source,
              fromJson: null,
              typeTag: null,
              writeTypeTag: 'Todo',
              cleanupOrphansOnCreation: false,
            )).called(1);
      }
      verify(() => alice.mock.collection<Map<String, dynamic>>(
            'notes.demo',
            _day,
            eventSource: EventSource.both,
            fromJson: null,
            typeTag: null,
            writeTypeTag: 'Note',
            cleanupOrphansOnCreation: false,
          )).called(1);
    });

    test('An unknown eventSource rejects with COLLECTION_INVALID_ARGUMENT',
        () async {
      await expectLater(
        JsCollectionsAdapter.open(alice.mock,
            namespace: _ns,
            type: 'Todo',
            expirationMs: _day.inMilliseconds,
            eventSource: 'bogus'),
        _rejectsWith(CollectionFailure.invalidArgument),
      );
    });

    test('An empty type rejects with COLLECTION_INVALID_ARGUMENT', () async {
      for (final type in ['', '   ']) {
        await expectLater(
          open(type: type),
          throwsA(isA<JsCollectionsError>()
              .having(errorCodeOf, 'code', 'COLLECTION_INVALID_ARGUMENT')
              .having((e) => e.refusal, 'refusal', CollectionRefusal.type)
              .having(atErrorMessage, 'message',
                  'type must be a non-empty string of at most 128 characters with no line break')),
        );
      }
      verifyNever(() => alice.mock.collection<Map<String, dynamic>>(
            any(),
            any(),
            eventSource: any(named: 'eventSource'),
            fromJson: any(named: 'fromJson'),
            typeTag: any(named: 'typeTag'),
            writeTypeTag: any(named: 'writeTypeTag'),
            cleanupOrphansOnCreation: any(named: 'cleanupOrphansOnCreation'),
          ));
    });

    test(
        "AtCollection's refusal of a write type tag rejects with COLLECTION_INVALID_ARGUMENT, not the reopen refusal",
        () async {
      for (final tag in [
        't' * 129,
        for (final lineBreak in [
          String.fromCharCode(0x0D),
          String.fromCharCode(0x0A),
          String.fromCharCode(0x2028),
          String.fromCharCode(0x2029),
        ])
          't$lineBreak${'t' * 10}',
      ]) {
        alice.failNextCollection(ArgumentError.value(tag, 'writeTypeTag'));

        await expectLater(
          JsCollectionsAdapter.open(alice.mock,
              namespace: _ns, type: tag, expirationMs: _day.inMilliseconds),
          throwsA(isA<JsCollectionsError>()
              .having(errorCodeOf, 'code', 'COLLECTION_INVALID_ARGUMENT')
              .having((e) => e.refusal, 'refusal', CollectionRefusal.type)
              .having((e) => e.causeType, 'kind', 'ArgumentError')
              .having(atErrorMessage, 'message',
                  'type must be a non-empty string of at most 128 characters with no line break')),
          reason: tag,
        );
      }
    });

    test(
        'a reopen type-tag refusal maps to the reopen message, not the type-bound one',
        () async {
      alice.failNextCollection(ArgumentError.value('Other', 'typeTag',
          'collection is already open with a different type'));

      await expectLater(
        JsCollectionsAdapter.open(alice.mock,
            namespace: _ns, type: 'Other', expirationMs: _day.inMilliseconds),
        throwsA(isA<JsCollectionsError>()
            .having(errorCodeOf, 'code', 'COLLECTION_INVALID_ARGUMENT')
            .having((e) => e.refusal, 'refusal', CollectionRefusal.typeTag)
            .having((e) => e.causeType, 'kind', 'ArgumentError')
            .having(atErrorMessage, 'message',
                'collection is already open with a different type')),
      );
    });

    test('A non-positive expirationMs rejects with COLLECTION_INVALID_ARGUMENT',
        () async {
      for (final ms in [0, -1]) {
        await expectLater(
          JsCollectionsAdapter.open(alice.mock,
              namespace: _ns, type: 'Todo', expirationMs: ms),
          _rejectsWith(CollectionFailure.invalidArgument),
        );
      }
      verifyNever(() => alice.mock.collection<Map<String, dynamic>>(
            any(),
            any(),
            eventSource: any(named: 'eventSource'),
            fromJson: any(named: 'fromJson'),
            typeTag: any(named: 'typeTag'),
            writeTypeTag: any(named: 'writeTypeTag'),
            cleanupOrphansOnCreation: any(named: 'cleanupOrphansOnCreation'),
          ));
    });

    test(
        'an AtClient refusal of a reopen with another expiration maps to COLLECTION_INVALID_ARGUMENT naming reopenExpiration',
        () async {
      await open();

      // AtClient.collection refuses a reopen of the cached collection with
      // another default expiration, which this test injects, and never
      // reopens; the adapter maps that refusal.
      alice.failNextCollection(ArgumentError.value(
          const Duration(days: 2),
          'defaultExpiration',
          'the collection $_ns is already open on this client with a default '
              'expiration of $_day'));

      await expectLater(
        JsCollectionsAdapter.open(alice.mock,
            namespace: _ns,
            type: 'Todo',
            expirationMs: const Duration(days: 2).inMilliseconds),
        throwsA(isA<JsCollectionsError>()
            .having(errorCodeOf, 'code', 'COLLECTION_INVALID_ARGUMENT')
            .having(
                (e) => e.refusal, 'refusal', CollectionRefusal.reopenExpiration)
            .having((e) => e.causeType, 'kind', 'ArgumentError')),
      );
    });

    test('a collection of type binary is refused at open', () async {
      await expectLater(
        open(type: 'binary'),
        throwsA(isA<JsCollectionsError>()
            .having(errorCodeOf, 'code', 'COLLECTION_INVALID_ARGUMENT')
            .having(
                (e) => e.refusal, 'refusal', CollectionRefusal.reservedType)),
      );
      verifyNever(() => alice.mock.collection<Map<String, dynamic>>(
            any(),
            any(),
            eventSource: any(named: 'eventSource'),
            fromJson: any(named: 'fromJson'),
            typeTag: any(named: 'typeTag'),
            writeTypeTag: any(named: 'writeTypeTag'),
            cleanupOrphansOnCreation: any(named: 'cleanupOrphansOnCreation'),
          ));
    });

    test('A failed open rejects with COLLECTION_FAILED naming the error kind',
        () async {
      alice.failNextCollection(StateError('upstream down'));

      await expectLater(open(),
          _rejectsWith(CollectionFailure.failed, causeType: 'StateError'));
    });

    group('An error kind is a name the adapter knows or "Unknown"', () {
      test('An open fails with a known kind named by its literal', () async {
        alice.failNextCollection(AtKeyNotFoundException('gone'));
        await expectLater(
            open(),
            _rejectsWith(CollectionFailure.notFound,
                causeType: 'AtKeyNotFoundException'));

        alice.failNextCollection(FormatException('bad'));
        await expectLater(
            open(),
            _rejectsWith(CollectionFailure.failed,
                causeType: 'FormatException'));
      });

      test('A key-level write fails with a known kind named by its literal',
          () async {
        final todos = await open();
        alice.failPutsWith((key) => key.sharedWith?.toAtsign() == '@bob',
            TimeoutException('t'));

        await expectLater(
          todos.create({'title': 'a'},
              id: 'i1', sharedWith: ['@bob'.toAtsign()]),
          throwsA(
              isA<JsCollectionsError>().having((e) => e.failures, 'failures', [
            {'op': 'put', 'recipient': '@bob', 'kind': 'TimeoutException'}
          ])),
        );
      });

      test('An error of a type the adapter does not know has kind "Unknown"',
          () async {
        alice.failNextCollection(_LaterError());

        await expectLater(open(),
            _rejectsWith(CollectionFailure.failed, causeType: 'Unknown'));
      });

      test('A failed key-level write of an unknown reason has kind "Unknown"',
          () async {
        final todos = await open();
        alice.failPutsWith(
            (key) => key.sharedWith?.toAtsign() == '@bob', _LaterError());

        await expectLater(
          todos.create({'title': 'a'},
              id: 'i1', sharedWith: ['@bob'.toAtsign()]),
          throwsA(
              isA<JsCollectionsError>().having((e) => e.failures, 'failures', [
            {'op': 'put', 'recipient': '@bob', 'kind': 'Unknown'}
          ])),
        );
      });
    });

    test(
        'A record written through the adapter carries its declared type tag on the wire',
        () async {
      final todos = await open();
      await todos.create({'title': 'a'}, id: 'i1');

      final stored = server.storedValue('i1.$_ns@alice');
      expect(stored, isNotNull);
      expect((jsonDecode(stored!) as Map<String, dynamic>)['type'], 'Todo');
    });
  });

  // ---------------------------------------------------------------------------
  group('items', () {
    /// Makes the create-with-id existence check fail: [remote] is thrown by the
    /// atServer lookup and [local] by the local metadata lookup.
    void failExistenceChecks({required Object remote, required Object local}) {
      when(() => alice.mock.getMeta(any(),
              getRequestOptions: any(named: 'getRequestOptions')))
          .thenAnswer((inv) async {
        final options =
            inv.namedArguments[#getRequestOptions] as GetRequestOptions?;
        throw options?.useRemoteAtServer == true ? remote : local;
      });
    }

    test('A create returns the item with id, owner, type, data and sharedWith',
        () async {
      final todos = await open();

      final item = await todos.create({'title': 'a'},
          id: 'i1', sharedWith: ['bob'.toAtsign()]);

      expect(item.id, 'i1');
      expect(item.owner, '@alice');
      expect(item.type, 'Todo');
      expect(item.obj, {'title': 'a'});
      expect(item.sharedWith, ['@bob']);
      expect(item.expiresAt.millisecondsSinceEpoch, isA<int>());
      expect(item.createdAt.millisecondsSinceEpoch, isA<int>());
      expect(item.availableAt?.millisecondsSinceEpoch, isNull);
    });

    test(
        'A create with an existing id rejects with COLLECTION_ITEM_ALREADY_EXISTS',
        () async {
      final todos = await open();
      await todos.create({'title': 'a'}, id: 'i1');

      await expectLater(
        todos.create({'title': 'b'}, id: 'i1'),
        _rejectsWith(CollectionFailure.alreadyExists),
      );
    });

    test(
        'create with an id whose existence check fails rejects COLLECTION_FAILED, not ALREADY_EXISTS',
        () async {
      final todos = await open();
      failExistenceChecks(
          remote: AtTimeoutException('no answer'),
          local: KeyNotFoundException('no record'));

      await expectLater(
        todos.create({'title': 'a'}, id: 'i1'),
        _rejectsWith(CollectionFailure.failed,
            id: 'i1', owner: '@alice', causeType: 'AtException'),
      );
      expect(server.hasKey('i1.$_ns@alice'), isFalse);
    });

    test(
        'create with an id whose existence check fails with a StateError cause rejects COLLECTION_FAILED',
        () async {
      final todos = await open();
      failExistenceChecks(
          remote: StateError('lookup broke'),
          local: KeyNotFoundException('no record'));

      await expectLater(
        todos.create({'title': 'a'}, id: 'i1'),
        _rejectsWith(CollectionFailure.failed,
            id: 'i1', owner: '@alice', causeType: 'AtClientException'),
      );
      expect(server.hasKey('i1.$_ns@alice'), isFalse);
    });

    test(
        'create with an id whose local metadata lookup fails rejects COLLECTION_FAILED',
        () async {
      final todos = await open();
      failExistenceChecks(
          remote: KeyNotFoundException('no record'),
          local: Exception('local store unreadable'));

      await expectLater(
        todos.create({'title': 'a'}, id: 'i1'),
        _rejectsWith(CollectionFailure.failed, id: 'i1', owner: '@alice'),
      );
      expect(server.hasKey('i1.$_ns@alice'), isFalse);
    });

    test('Two creates with one id at once are serialised by the adapter',
        () async {
      registerFallbackValue(<String, dynamic>{});
      registerFallbackValue(<Atsign>{});
      final collection = MockAtCollection();
      when(() => collection.atSign).thenReturn('@alice'.toAtsign());
      final raw = rawCollection(alice, _ns, writeTypeTag: 'Todo');
      final seen = <String>[];
      var exists = false;
      when(() => collection.create(
            obj: any(named: 'obj'),
            id: any(named: 'id'),
            sharedWith: any(named: 'sharedWith'),
          )).thenAnswer((inv) async {
        final id = inv.namedArguments[#id] as String;
        seen.add('create($id) began');
        // Let a create that is not queued start before this one ends.
        await pumpEventQueue();
        if (exists) {
          seen.add('create($id) rejected');
          throw StateError('Cannot create item with id "$id": already exists');
        }
        exists = true;
        seen.add('create($id) wrote');
        return raw.draft(
          obj: inv.namedArguments[#obj] as Map<String, dynamic>,
          id: id,
          sharedWith: inv.namedArguments[#sharedWith] as Set<Atsign>?,
        );
      });
      final todos = JsCollectionsAdapter(collection);

      // Neither create is awaited before the next starts.
      final first = todos.create({'title': 'a'}, id: 'i1');
      final second = todos.create({'title': 'b'}, id: 'i1');
      final outcomes = await Future.wait([
        first.then<Object?>((item) => item, onError: (Object e) => e),
        second.then<Object?>((item) => item, onError: (Object e) => e),
      ]);

      expect(outcomes[0], isA<CItem<Map<String, dynamic>>>());
      expect((outcomes[0] as CItem<Map<String, dynamic>>).obj, {'title': 'a'});
      expect(
        outcomes[1],
        isA<JsCollectionsError>()
            .having(errorCodeOf, 'code', 'COLLECTION_ITEM_ALREADY_EXISTS'),
      );
      // The collection saw the first create finish before the second began.
      expect(seen, [
        'create(i1) began',
        'create(i1) wrote',
        'create(i1) began',
        'create(i1) rejected',
      ]);
    });

    test('A get addresses an item by id and owner', () async {
      await bobShares('a1', {'title': 'bob'});
      final todos = await open();
      await todos.create({'title': 'mine'}, id: 'a1');

      final theirs = await todos.get(bobs('a1'));
      final ours = await todos.get(mine('a1'));

      expect(theirs?.owner, '@bob');
      expect(theirs?.obj, {'title': 'bob'});
      expect(ours?.owner, '@alice');
      expect(ours?.obj, {'title': 'mine'});
      expect(await todos.get(mine('nope')), isNull);
    });

    test(
        'A get of an unreadable item rejects with COLLECTION_ITEM_UNREADABLE naming id and owner',
        () async {
      await bobSharesUnreadable('b1');
      final todos = await open();

      await expectLater(
        todos.get(bobs('b1')),
        throwsA(isA<JsCollectionsError>()
            .having(errorCodeOf, 'code',
                collectionErrorCode(CollectionFailure.unreadable))
            .having((e) => e.id, 'id', 'b1')
            .having((e) => e.owner, 'owner', '@bob')
            .having(atErrorMessage, 'message', isNot(contains('json')))
            .having(
                atErrorMessage, 'message', isNot(contains('FormatException')))),
      );
    });

    test("An item's owner comes from the key's sharedBy, never from its data",
        () async {
      await bobShares('f1', {'owner': '@carol', 'sharedBy': '@carol'});
      server.overwriteValues(
        (key) =>
            key.sharedBy?.toAtsign() == '@bob'.toAtsign() &&
            key.sharedWith?.toAtsign() == '@alice'.toAtsign(),
        jsonEncode({
          'type': 'Todo',
          'owner': '@carol',
          'sharedBy': '@carol',
          'obj': {'owner': '@carol', 'sharedBy': '@carol'},
        }),
      );
      final todos = await open();

      final got = await todos.get(bobs('f1'));
      final listed = (await todos.list()).items;

      expect(got?.owner, '@bob');
      expect(ids(listed), ['f1']);
      expect(listed.single.owner, '@bob');
      expect(await todos.get(mine('f1')), isNull);
      await expectLater(
          todos.update((id: 'f1', owner: '@carol'.toAtsign()), {'x': 1}),
          _rejectsWith(CollectionFailure.notOwner, owner: '@carol'));
    });

    test('A list returns readable items and reports unreadable ones', () async {
      final todos = await open();
      await todos.create({'title': 'a'}, id: 'a1');
      await bobSharesUnreadable('b1');

      expect(ids(await itemsOf(todos.list())), ['a1']);
      expect(await unreadableOf(todos.list()),
          [(id: 'b1', owner: '@bob', kind: CollectionFailure.unreadable)]);
      await expectLater(
        todos.get(bobs('b1')),
        _rejectsWith(CollectionFailure.unreadable, id: 'b1', owner: '@bob'),
      );
    });

    test('a listing whose read fails in transit rejects COLLECTION_FAILED',
        () async {
      await bobShares('a1', {'title': 'bob'});
      final todos = await open();
      when(() => alice.mock.get(any()))
          .thenThrow(AtTimeoutException('no answer'));

      await expectLater(todos.list(), _rejectsWith(CollectionFailure.failed));
      await expectLater(
          todos.get(bobs('a1')), _rejectsWith(CollectionFailure.failed));
    });

    test(
        'a listing whose read the atServer refuses reports the record unreadable',
        () async {
      await bobShares('a1', {'title': 'bob'});
      final todos = await open();
      when(() => alice.mock.get(any()))
          .thenThrow(UnAuthorizedException('not permitted'));

      expect(await unreadableOf(todos.list()),
          [(id: 'a1', owner: '@bob', kind: CollectionFailure.unreadable)]);
    });

    test(
        'A list reports an item nested deeper than 64 levels as unreadable with COLLECTION_ITEM_TOO_DEEP',
        () async {
      final todos = await open();
      await todos.create({'title': 'a'}, id: 'a1');
      await bobShares('deep', _nested(65));

      final listing = await todos.list();

      expect(ids(listing.items), ['a1']);
      expect(listing.unreadable,
          [(id: 'deep', owner: '@bob', kind: CollectionFailure.tooDeep)]);
    });

    test(
        'A query reports an item nested deeper than 64 levels as unreadable with COLLECTION_ITEM_TOO_DEEP',
        () async {
      final todos = await open();
      await todos.create({'title': 'a'}, id: 'a1');
      await bobShares('deep', _nested(65));

      final listing =
          await todos.query([(path: 'title', op: PredicateOp.eq, value: 'a')]);

      expect(ids(listing.items), ['a1']);
      expect(listing.unreadable,
          [(id: 'deep', owner: '@bob', kind: CollectionFailure.tooDeep)]);
    });

    test('A list returns an item nested exactly 64 levels deep', () async {
      await bobShares('edge', _nested(64));
      final todos = await open();

      final listing = await todos.list();

      expect(ids(listing.items), ['edge']);
      expect(listing.unreadable, isEmpty);
      expect(await todos.get(bobs('edge')), isNotNull);
    });

    test(
        'A get of an item nested deeper than 64 levels rejects with COLLECTION_ITEM_TOO_DEEP',
        () async {
      await bobShares('deep', _nested(65));
      final todos = await open();

      await expectLater(todos.get(bobs('deep')),
          _rejectsWith(CollectionFailure.tooDeep, id: 'deep', owner: '@bob'));
    });

    /// @alice's own item [id], rewritten as another client would store it,
    /// with data nested 65 levels.
    Future<void> seedOwnDeep(String id) async {
      final todos = await open();
      await todos.create({'title': 'x'}, id: id);
      server.overwriteValues(
        (key) => key.sharedBy?.toAtsign() == '@alice'.toAtsign(),
        '{"type":"Todo","obj":${'{"k":' * 65}1${'}' * 65}}',
      );
    }

    test('A remove of an own item nested deeper than 64 levels resolves',
        () async {
      await seedOwnDeep('mine');
      final todos = await open();

      await todos.remove(mine('mine'));

      expect(await rawCollection(alice, _ns).getItems(), isEmpty);
    });

    test(
        'A share of an own item nested deeper than 64 levels rejects with COLLECTION_ITEM_TOO_DEEP and writes nothing',
        () async {
      await seedOwnDeep('mine');
      final todos = await open();

      await expectLater(todos.share(mine('mine'), ['@bob'.toAtsign()]),
          _rejectsWith(CollectionFailure.tooDeep, id: 'mine'));

      final stored = await rawCollection(alice, _ns).get('mine', alice.atSign);
      expect(stored.sharedWith, isEmpty);
    });

    test(
        'An update of an own item nested deeper than 64 levels replaces its data and resolves',
        () async {
      await seedOwnDeep('mine');
      final todos = await open();

      final updated = await todos.update(mine('mine'), {'title': 'fixed'});

      expect(updated.obj, {'title': 'fixed'});
      expect((await todos.get(mine('mine')))?.obj, {'title': 'fixed'});
    });

    test(
        'A list reports an item nested 100000 levels deep without overflowing the stack',
        () async {
      await bobShares('huge', {'title': 'x'});
      const depth = 100000;
      server.overwriteValues(
        (key) =>
            key.sharedBy?.toAtsign() == '@bob'.toAtsign() &&
            key.sharedWith?.toAtsign() == '@alice'.toAtsign(),
        '{"type":"Todo","obj":${'{"k":' * depth}1${'}' * depth}}',
      );
      final todos = await open();

      final listing = await todos.list();

      expect(listing.items, isEmpty);
      expect(listing.unreadable,
          [(id: 'huge', owner: '@bob', kind: CollectionFailure.tooDeep)]);
    });

    test(
        'A list leaves out a stored record whose key names no Atsign, and logs a warning naming the key',
        () async {
      final records = <String>[];
      final previous = AtSignLogger.defaultLoggingHandler;
      AtSignLogger.defaultLoggingHandler = _Collect(records);
      addTearDown(() => AtSignLogger.defaultLoggingHandler = previous);
      final todos = await open();
      await todos.create({'title': 'a'}, id: 'a1');
      const ownedByAt = 'b1.$_ns@';
      const unowned = '@bob:b2.$_ns@alice@x';
      expect(AtKey.fromString(ownedByAt).sharedBy, '@',
          reason: 'the first record names "@" as its owner');
      expect(AtKey.fromString(unowned).sharedBy, isNull,
          reason: 'the second record names no owner at all');
      final envelope = jsonEncode({
        'type': 'Todo',
        'obj': {'t': 1}
      });
      server.putRaw(ownedByAt, envelope);
      server.putRaw(unowned, envelope);

      final listing = await todos.list();

      expect(ids(listing.items), ['a1']);
      expect(listing.unreadable, isEmpty);
      for (final stored in [ownedByAt, unowned]) {
        final key = '${AtKey.fromString(stored)}';
        expect(
            records.where((r) => r.startsWith('WARNING|') && r.contains(key)),
            isNotEmpty,
            reason: 'a warning names the key $key; logged: $records');
      }
    });

    test('A list keeps the upstream order of items and recipients', () async {
      final todos = await open();
      // AtCollection lists by key, so 'a-b' ('a-b.todos…') comes before
      // 'a' ('a.todos…'): neither creation order nor id order.
      const created = ['c', 'a', 'a-b'];
      for (final id in created) {
        await todos.create({'title': id},
            id: id, sharedWith: ['@zed'.toAtsign(), '@amy'.toAtsign()]);
      }

      final listed = await itemsOf(todos.list());
      final upstream = await rawCollection(alice, _ns).getItems();

      expect(ids(listed), [for (final item in upstream) item.id]);
      expect(ids(listed), isNot(orderedEquals(created)));
      expect(ids(listed), isNot(orderedEquals([...created]..sort())));
      expect(ids(listed),
          isNot(orderedEquals([...created]..sort((a, b) => b.compareTo(a)))));
      for (final (i, item) in listed.indexed) {
        expect(item.sharedWith, upstream[i].sharedWith.toList());
      }
      expect(listed.first.sharedWith, ['@zed', '@amy']);
    });

    test('Items of every type tag are listed with their type', () async {
      final todos = await open();
      await todos.create({'title': 'mine'}, id: 't1');
      await rawCollection(alice, _ns, writeTypeTag: 'Other')
          .create(obj: {'title': 'other'}, id: 'o1');
      await rawCollection(alice, _ns)
          .create(obj: {'title': 'untagged'}, id: 'n1');

      final types = {
        for (final item in await itemsOf(todos.list())) item.id: item.type
      };

      expect(types, {'t1': 'Todo', 'o1': 'Other', 'n1': 'n/a'});
    });

    test(
        'An update replaces the data and keeps sharedWith, expiresAt and availableAt',
        () async {
      final todos = await open();
      await rawCollection(alice, _ns, writeTypeTag: 'Todo').create(
        obj: {'title': 'a'},
        id: 'i1',
        sharedWith: {'@bob'.toAtsign()},
        expiresAt: DateTime.utc(2100),
        availableAt: DateTime.utc(2000),
      );
      final before = (await todos.get(mine('i1')))!;

      final updated = await todos.update(mine('i1'), {'title': 'b'});
      final after = (await todos.get(mine('i1')))!;

      for (final item in [updated, after]) {
        expect(item.obj, {'title': 'b'});
        expect(item.sharedWith, ['@bob']);
        expect(item.expiresAt.millisecondsSinceEpoch,
            DateTime.utc(2100).millisecondsSinceEpoch);
        expect(item.availableAt?.millisecondsSinceEpoch,
            before.availableAt?.millisecondsSinceEpoch);
      }
      expect(before.obj, {'title': 'a'});
      expect(server.hasKey('@bob:i1.$_ns@alice'), isTrue);
    });

    test(
        "An update of another type's item rejects with COLLECTION_ITEM_WRONG_TYPE",
        () async {
      final todos = await open();
      await rawCollection(alice, _ns, writeTypeTag: 'Other')
          .create(obj: {'title': 'other'}, id: 'o1');

      await expectLater(todos.update(mine('o1'), {'title': 'changed'}),
          _rejectsWith(CollectionFailure.wrongType, id: 'o1', owner: '@alice'));

      final stored = (await todos.get(mine('o1')))!;
      expect(stored.type, 'Other');
      expect(stored.obj, {'title': 'other'});
    });

    test('An update adopts an untagged item and returns its stored createdAt',
        () async {
      final todos = await open();
      await rawCollection(alice, _ns)
          .create(obj: {'title': 'untagged'}, id: 'n1');
      final before = (await todos.get(mine('n1')))!;
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final updated = await todos.update(mine('n1'), {'title': 'adopted'});

      expect(updated.type, 'Todo');
      expect(updated.createdAt.millisecondsSinceEpoch,
          before.createdAt.millisecondsSinceEpoch);
      expect((await todos.get(mine('n1')))?.type, 'Todo');
    });

    test('An update of a missing item rejects with COLLECTION_ITEM_NOT_FOUND',
        () async {
      final todos = await open();

      await expectLater(
        todos.update(mine('nope'), {'title': 'x'}),
        _rejectsWith(CollectionFailure.notFound, id: 'nope', owner: '@alice'),
      );
    });

    test(
        "An update, share or remove of another owner's item rejects with COLLECTION_ITEM_NOT_OWNER",
        () async {
      await bobShares('b1', {'title': 'bob'});
      final todos = await open();

      await expectLater(todos.update(bobs('b1'), {'title': 'mine'}),
          _rejectsWith(CollectionFailure.notOwner, id: 'b1', owner: '@bob'));
      await expectLater(todos.share(bobs('b1'), ['@carol'.toAtsign()]),
          _rejectsWith(CollectionFailure.notOwner, id: 'b1', owner: '@bob'));
      await expectLater(todos.remove(bobs('b1')),
          _rejectsWith(CollectionFailure.notOwner, id: 'b1', owner: '@bob'));

      expect(server.hasKey('b1.$_ns@alice'), isFalse);
      expect((await todos.get(bobs('b1')))?.obj, {'title': 'bob'});
    });

    test(
        "An update addresses the owner's own item when an unreadable peer item shares the id",
        () async {
      await bobSharesUnreadable('a1');
      final todos = await open();
      await todos.create({'title': 'mine'}, id: 'a1');

      final updated = await todos.update(mine('a1'), {'title': 'changed'});

      expect(updated.owner, '@alice');
      expect(updated.obj, {'title': 'changed'});
      expect((await todos.get(mine('a1')))?.obj, {'title': 'changed'});
    });

    test(
        'An update keeps a recipient copy another device writes during the update',
        () async {
      final todos = await open();
      await todos.create({'title': 'a'},
          id: 'i1', sharedWith: ['@bob'.toAtsign()]);
      alice.beforeNextPut(
        (key) => key.toString() == 'i1.$_ns@alice',
        () => server.putRaw('@carol:i1.$_ns@alice', '{}'),
      );

      await todos.update(mine('i1'), {'title': 'b'});

      expect(server.hasKey('@carol:i1.$_ns@alice'), isTrue);
      expect(server.hasKey('@bob:i1.$_ns@alice'), isTrue);
    });

    test('A share adds recipients and keeps existing ones', () async {
      final todos = await open();
      await todos.create({'title': 'a'},
          id: 'i1', sharedWith: ['@carol'.toAtsign()]);

      final shared = await todos.share(mine('i1'), ['bob'.toAtsign()]);

      expect(shared.sharedWith, unorderedEquals(['@carol', '@bob']));
      expect((await todos.get(mine('i1')))?.sharedWith,
          unorderedEquals(['@carol', '@bob']));
      expect(server.hasKey('@carol:i1.$_ns@alice'), isTrue);
      expect(server.hasKey('@bob:i1.$_ns@alice'), isTrue);
    });

    test(
        'A share keeps a recipient copy another device writes during the share',
        () async {
      final todos = await open();
      await todos.create({'title': 'a'},
          id: 'i1', sharedWith: ['@bob'.toAtsign()]);
      alice.beforeNextPut(
        (key) => key.toString().endsWith('i1.$_ns@alice'),
        () => server.putRaw('@carol:i1.$_ns@alice', '{}'),
      );

      await todos.share(mine('i1'), ['@dave'.toAtsign()]);

      expect(server.hasKey('@carol:i1.$_ns@alice'), isTrue);
      expect(server.hasKey('@bob:i1.$_ns@alice'), isTrue);
      expect(server.hasKey('@dave:i1.$_ns@alice'), isTrue);
    });

    test('A share of a missing item rejects with COLLECTION_ITEM_NOT_FOUND',
        () async {
      final todos = await open();

      await expectLater(
        todos.share(mine('nope'), ['@bob'.toAtsign()]),
        _rejectsWith(CollectionFailure.notFound, id: 'nope', owner: '@alice'),
      );
    });

    test(
        'A partial write failure rejects with COLLECTION_PARTIAL_FAILURE naming the recipient',
        () async {
      final todos = await open();
      alice.failPutsFor((key) => key.sharedWith?.toAtsign() == '@bob');

      await expectLater(
        todos.create({'title': 'a'}, id: 'i1', sharedWith: ['@bob'.toAtsign()]),
        throwsA(isA<JsCollectionsError>()
            .having(errorCodeOf, 'code',
                collectionErrorCode(CollectionFailure.partialFailure))
            .having((e) => e.failures, 'failures', [
          {'op': 'put', 'recipient': '@bob', 'kind': 'AtClientException'}
        ])),
      );
    });

    test(
        'A partial failure on a create without an id rejects with the written id and owner',
        () async {
      final todos = await open();
      alice.failPutsFor((key) => key.sharedWith?.toAtsign() == '@bob');

      final error = await todos
          .create({'title': 'a'}, sharedWith: ['@bob'.toAtsign()])
          .then<JsCollectionsError?>((_) => null)
          .catchError((Object e) => e as JsCollectionsError);

      expect(error, isNotNull);
      expect(errorCodeOf(error!), 'COLLECTION_PARTIAL_FAILURE');
      expect(error.id, isNotNull);
      expect(error.owner, '@alice');
      expect(await todos.get(mine(error.id!)), isNotNull);
    });

    test(
        'A remove deletes the item and a missing item rejects with COLLECTION_ITEM_NOT_FOUND',
        () async {
      final todos = await open();
      await todos.create({'title': 'a'}, id: 'i1');

      await todos.remove(mine('i1'));

      expect(await todos.get(mine('i1')), isNull);
      await expectLater(
        todos.remove(mine('i1')),
        _rejectsWith(CollectionFailure.notFound, id: 'i1', owner: '@alice'),
      );
    });

    test(
        'A remove of an item with sub-items rejects with COLLECTION_ITEM_HAS_SUB_ITEMS unless cascade',
        () async {
      final todos = await open();
      await todos.create({'title': 'p'}, id: 'p1');
      final raw = rawCollection(alice, _ns, writeTypeTag: 'Todo');
      final notes = raw.subCollection<Map<String, dynamic>>(
        parent: await raw.get('p1', alice.atSign),
        subName: 'notes',
        defaultExpiration: _day,
        writeTypeTag: 'Note',
      );
      await notes.create(obj: {'text': 'child'}, id: 'n1');

      await expectLater(
        todos.remove(mine('p1')),
        _rejectsWith(CollectionFailure.hasSubItems, id: 'p1', owner: '@alice'),
      );
      expect(await todos.get(mine('p1')), isNotNull);

      await todos.remove(mine('p1'), cascade: true);

      expect(await todos.get(mine('p1')), isNull);
      expect(await notes.getItems(), isEmpty);
    });

    test('an own item whose stored value cannot be decoded is not removed',
        () async {
      final todos = await open();
      await todos.create({'title': 'x'}, id: 'u1');
      server.overwriteValues((key) => '$key' == 'u1.$_ns@alice', 'not json');

      await expectLater(
          todos.remove(mine('u1')),
          _rejectsWith(CollectionFailure.unreadable,
              id: 'u1', owner: '@alice'));
      await expectLater(
          todos.remove(mine('u1'), cascade: true),
          _rejectsWith(CollectionFailure.unreadable,
              id: 'u1', owner: '@alice'));

      expect(server.hasKey('u1.$_ns@alice'), isTrue);
    });

    test('a remove whose own read fails in transit rejects COLLECTION_FAILED',
        () async {
      final todos = await open();
      await todos.create({'title': 'x'}, id: 'u1');
      when(() => alice.mock.get(any()))
          .thenThrow(AtTimeoutException('no answer'));

      await expectLater(todos.remove(mine('u1')),
          _rejectsWith(CollectionFailure.failed, id: 'u1', owner: '@alice'));

      expect(server.hasKey('u1.$_ns@alice'), isTrue);
    });

    test('an own item whose read the atServer refuses is not removed',
        () async {
      final todos = await open();
      await todos.create({'title': 'x'}, id: 'u1');
      when(() => alice.mock.get(any()))
          .thenThrow(UnAuthorizedException('not permitted'));

      await expectLater(
          todos.remove(mine('u1')),
          _rejectsWith(CollectionFailure.unreadable,
              id: 'u1', owner: '@alice'));

      expect(server.hasKey('u1.$_ns@alice'), isTrue);
    });

    test('an unreadable item owned by another atSign cannot be removed',
        () async {
      await bobSharesUnreadable('b1');
      final todos = await open();
      // @alice's copy of what @bob shared, the key a remove would delete.
      const sharedCopy = '@alice:b1.$_ns@bob';
      expect(server.hasKey(sharedCopy), isTrue);

      await expectLater(
        todos.remove(bobs('b1')),
        _rejectsWith(CollectionFailure.notOwner, id: 'b1', owner: '@bob'),
      );
      expect(server.hasKey(sharedCopy), isTrue);
    });

    test(
        'concurrent update, share and remove on one item run sequentially without losing writes',
        () async {
      final todos = await open();
      await todos.create({'title': 'v1'}, id: 'i1');

      final firstPutStarted = Completer<void>();
      final releaseFirstPut = Completer<void>();
      var getCount = 0;
      when(() => alice.mock.get(any())).thenAnswer((inv) {
        getCount++;
        final key = inv.positionalArguments[0] as AtKey;
        return Future.sync(() => server.hasKey(key.toString())
            ? (AtValue()
              ..value = server.storedValue(key.toString())!
              ..metadata = (Metadata()
                ..createdAt = DateTime.now().toUtc()
                ..expiresAt = DateTime.now().toUtc().add(testExpiration)))
            : throw KeyNotFoundException('missing'));
      });
      var blockedFirstPut = false;
      when(() => alice.mock.put(any(), any())).thenAnswer((inv) async {
        final key = inv.positionalArguments[0] as AtKey;
        final value = inv.positionalArguments[1] as String;
        if (!blockedFirstPut && key.toString() == 'i1.$_ns@alice') {
          blockedFirstPut = true;
          firstPutStarted.complete();
          await releaseFirstPut.future;
        }
        server.putRaw(key.toString(), value);
        return true;
      });

      final updating = todos.update(mine('i1'), {'title': 'v2'});
      await firstPutStarted.future;
      final getsBeforeSecond = getCount;
      final sharing = todos.share(mine('i1'), ['@bob'.toAtsign()]);
      await settle();

      // While update holds the per-item lock, share has not started reading.
      expect(getCount, getsBeforeSecond);

      releaseFirstPut.complete();
      final results = await Future.wait([updating, sharing]);
      expect(results[1].obj, {'title': 'v2'});
      expect(results[1].sharedWith, ['@bob']);
      expect(jsonDecode(server.storedValue('@bob:i1.$_ns@alice')!)['obj'],
          {'title': 'v2'});

      // Concurrent update followed by remove leaves the item deleted.
      await todos.create({'title': 'v1'}, id: 'i2');
      blockedFirstPut = false;
      final updateStarted = Completer<void>();
      final releaseUpdate = Completer<void>();
      when(() => alice.mock.put(any(), any())).thenAnswer((inv) async {
        final key = inv.positionalArguments[0] as AtKey;
        final value = inv.positionalArguments[1] as String;
        if (!blockedFirstPut && key.toString() == 'i2.$_ns@alice') {
          blockedFirstPut = true;
          updateStarted.complete();
          await releaseUpdate.future;
        }
        server.putRaw(key.toString(), value);
        return true;
      });

      final u2 = todos.update(mine('i2'), {'title': 'v2'});
      await updateStarted.future;
      final r2 = todos.remove(mine('i2'));
      await settle();
      expect(server.hasKey('i2.$_ns@alice'), isTrue);

      releaseUpdate.complete();
      await Future.wait([u2, r2]);
      expect(server.hasKey('i2.$_ns@alice'), isFalse);
    });

    test('collection get errors carry id and owner', () async {
      final todos = await open();
      await expectLater(
          todos.get(mine('A:B')),
          _rejectsWith(CollectionFailure.invalidArgument,
              id: 'a:b', owner: '@alice'));

      final mockCollection = MockAtCollection();
      when(() => mockCollection.atSign).thenReturn('@alice'.toAtsign());
      when(() => mockCollection.getOrNull(any(), any()))
          .thenThrow(StateError('secret internal details'));
      final wrapped = JsCollectionsAdapter(mockCollection);
      await expectLater(
          wrapped.get(mine('I1')),
          _rejectsWith(CollectionFailure.failed,
              id: 'i1', owner: '@alice', causeType: 'StateError'));

      when(() => mockCollection.getOrNull(any(), any()))
          .thenThrow(StoppedException('stopped'));
      await expectLater(
          wrapped.get(mine('I1')), throwsA(isA<StoppedException>()));
    });

    test(
        'collection list safely skips malformed unreadable keys without throwing in onError',
        () async {
      final records = <String>[];
      final previous = AtSignLogger.defaultLoggingHandler;
      AtSignLogger.defaultLoggingHandler = _Collect(records);
      addTearDown(() => AtSignLogger.defaultLoggingHandler = previous);

      final emptyKey = AtKey()
        ..key = ''
        ..namespace = 'todos.demo'
        ..sharedBy = '@';
      expect(() => emptyKey.toString(), throwsA(isA<InvalidAtKeyException>()));

      final badControlKey = AtKey()
        ..key = 'k\nline\u202ebidi'
        ..namespace = 'todos.demo'
        ..sharedBy = '@';

      final mockCollection = MockAtCollection();
      when(() => mockCollection.atSign).thenReturn('@alice'.toAtsign());
      when(() => mockCollection.getItemsAsStream()).thenAnswer((_) {
        final controller = StreamController<CItem<Map<String, dynamic>>>();
        scheduleMicrotask(() {
          controller.addError(
              CItemReadException(emptyKey, const FormatException('bad')));
          controller.addError(
              CItemReadException(badControlKey, const FormatException('bad')));
          unawaited(controller.close());
        });
        return controller.stream;
      });

      final listing = await JsCollectionsAdapter(mockCollection).list();
      expect(listing.items, isEmpty);
      expect(listing.unreadable, isEmpty);
      expect(records.where((r) => r.startsWith('WARNING|')), hasLength(2));
      expect(records.last, isNot(contains('\n')));
      expect(records.last, isNot(contains('\u202e')));
      expect(records.last, contains(r'\n'));
      expect(records.last, contains(r'\u202e'));
    });
  });

  // ---------------------------------------------------------------------------
  group('query', () {
    Future<JsCollectionsAdapter> seeded() async {
      final todos = await open();
      await todos.create({
        'done': false,
        'prio': 1,
        'meta': {'prio': 2}
      }, id: 'a');
      await todos.create({
        'done': true,
        'prio': 5,
        'meta': {'prio': 7}
      }, id: 'b');
      await todos.create({'done': false, 'prio': null}, id: 'c');
      return todos;
    }

    Future<Set<String>> where(JsCollectionsAdapter todos, String path,
            PredicateOp op, Object? value) async =>
        ids(await itemsOf(todos.query([(path: path, op: op, value: value)])))
            .toSet();

    test(
        'Each where operator maps onto wherePath over nested and missing paths',
        () async {
      final todos = await seeded();

      expect(await where(todos, 'done', PredicateOp.eq, false), {'a', 'c'});
      expect(await where(todos, 'done', PredicateOp.neq, false), {'b'});
      expect(await where(todos, 'prio', PredicateOp.lt, 5), {'a'});
      expect(await where(todos, 'prio', PredicateOp.lte, 5), {'a', 'b'});
      expect(await where(todos, 'prio', PredicateOp.gt, 1), {'b'});
      expect(await where(todos, 'prio', PredicateOp.gte, 5), {'b'});
      expect(await where(todos, 'prio', PredicateOp.isNull, null), {'c'});
      expect(
          await where(todos, 'prio', PredicateOp.isNotNull, null), {'a', 'b'});
      expect(await where(todos, 'meta.prio', PredicateOp.gte, 7), {'b'});
      expect(await where(todos, 'meta.prio', PredicateOp.eq, 2), {'a'});
      expect(await where(todos, 'nope', PredicateOp.isNull, null),
          {'a', 'b', 'c'});
      expect(await where(todos, 'done.deeper', PredicateOp.isNull, null),
          {'a', 'b', 'c'});
    });

    test('Chained where clauses combine with AND', () async {
      final todos = await seeded();

      final both = await itemsOf(todos.query([
        (path: 'done', op: PredicateOp.eq, value: false),
        (path: 'prio', op: PredicateOp.gt, value: 0),
      ]));

      expect(ids(both), ['a']);
    });

    test(
        'An ordering where over mixed types rejects with COLLECTION_TYPE_MISMATCH',
        () async {
      final todos = await open();
      await todos.create({'prio': 1}, id: 'n1');
      await todos.create({'prio': 'high'}, id: 'h');
      await todos.create({'prio': true}, id: 't');

      await expectLater(
        todos.query([(path: 'prio', op: PredicateOp.lt, value: 5)]),
        _rejectsWith(CollectionFailure.typeMismatch),
      );
    });

    test('A bad path or value rejects with COLLECTION_INVALID_ARGUMENT',
        () async {
      final todos = await seeded();
      Matcher naming(String text) => throwsA(isA<JsCollectionsError>()
          .having(errorCodeOf, 'code',
              collectionErrorCode(CollectionFailure.invalidArgument))
          .having(atErrorMessage, 'message', contains(text)));

      await expectLater(
          todos.query([(path: 'meta..prio', op: PredicateOp.eq, value: 1)]),
          naming('meta..prio'));
      await expectLater(
          todos.query(
              [(path: 'prio', op: PredicateOp.lt, value: <String, dynamic>{})]),
          naming('<'));
      // The structured-value refusal is for == and != only.
      await expectLater(
          todos.query(
              [(path: 'prio', op: PredicateOp.lt, value: <String, dynamic>{})]),
          throwsA(isA<JsCollectionsError>().having(
              atErrorMessage, 'message', isNot(contains('object or array')))));
      await expectLater(
          todos.query([(path: 'prio', op: PredicateOp.gte, value: null)]),
          naming('>='));
    });

    test('equality on an object or array value is refused', () async {
      final todos = await seeded();
      Matcher refusedAs(PredicateOp op) => throwsA(isA<JsCollectionsError>()
          .having(errorCodeOf, 'code', 'COLLECTION_INVALID_ARGUMENT')
          .having((e) => e.refusal, 'refusal',
              CollectionRefusal.whereStructuredValue)
          .having((e) => e.subject, 'subject', op.name));

      for (final (op, value) in [
        (PredicateOp.eq, <String, dynamic>{'a': 1}),
        (PredicateOp.neq, <String, dynamic>{'a': 1}),
        (PredicateOp.eq, <Object?>[1]),
        (PredicateOp.neq, <Object?>[1]),
      ]) {
        await expectLater(
            todos.query([(path: 'meta', op: op, value: value)]), refusedAs(op),
            reason: '${op.name} $value');
      }

      // A scalar value still matches.
      expect(await where(todos, 'meta.prio', PredicateOp.eq, 2), {'a'});
      expect(await where(todos, 'meta.prio', PredicateOp.neq, 2), {'b', 'c'});
    });

    test('a where operator the adapter has no path form for is refused',
        () async {
      final todos = await seeded();

      for (final op in [
        PredicateOp.like,
        PredicateOp.inSet,
        PredicateOp.between,
        PredicateOp.contains,
        PredicateOp.startsWith,
      ]) {
        await expectLater(
            todos.query([(path: 'prio', op: op, value: 1)]),
            throwsA(isA<JsCollectionsError>()
                .having(errorCodeOf, 'code', 'COLLECTION_INVALID_ARGUMENT')
                .having((e) => e.refusal, 'refusal',
                    CollectionRefusal.whereOperator)
                .having((e) => e.subject, 'subject', op.name)),
            reason: op.name);
      }
    });

    test('A query returns matching readable items and reports unreadable ones',
        () async {
      final todos = await seeded();
      await bobSharesUnreadable('b1');

      final clause = [(path: 'done', op: PredicateOp.eq, value: false)];

      expect(ids(await itemsOf(todos.query(clause))).toSet(), {'a', 'c'});
      expect(await unreadableOf(todos.query(clause)),
          [(id: 'b1', owner: '@bob', kind: CollectionFailure.unreadable)]);
    });

    test(
        'A query with where clauses over a set with an unreadable record keeps upstream order',
        () async {
      final todos = await open();
      const prios = {'c': 3, 'a': 1, 'a-b': 2, 'd': 4};
      for (final entry in prios.entries) {
        await todos.create({'prio': entry.value}, id: entry.key);
      }
      final upstream = [
        for (final item in await rawCollection(alice, _ns).getItems())
          if ((item.obj['prio'] as int) >= 2 && item.obj['prio'] != 4) item.id
      ];
      expect(upstream.length, 2);
      await bobSharesUnreadable('a-bb');
      await bobSharesUnreadable('zz');

      final clauses = [
        (path: 'prio', op: PredicateOp.gte, value: 2),
        (path: 'prio', op: PredicateOp.lt, value: 4),
      ];

      expect(ids(await itemsOf(todos.query(clauses))), upstream);
      expect(
        [for (final u in await unreadableOf(todos.query(clauses))) u.id],
        unorderedEquals(['a-bb', 'zz']),
      );
    });
  });

  // ---------------------------------------------------------------------------
  group('watch', () {
    test('Each upstream event is delivered once and cancel stops delivery',
        () async {
      final todos = await open();
      await todos.create({'title': 'a'}, id: 't1');
      final events = <CEvent>[];
      final errors = <JsCollectionsError>[];

      final cancel = todos.watch(events.add, onError: errors.add);
      await settle();

      alice.dataEvents.add(DataUpdated(AtKey.fromString('t1.$_ns@alice')));
      await settle();
      alice.dataEvents.add(DataDeleted(AtKey.fromString('t1.$_ns@alice')));
      await settle();
      await cancel();
      await settle();
      alice.dataEvents.add(DataUpdated(AtKey.fromString('t1.$_ns@alice')));
      await settle();

      expect(events.map(_shape).toList(), [
        {'type': 'updated', 'id': 't1', 'owner': '@alice'},
        {'type': 'deleted', 'id': 't1', 'owner': '@alice', 'wasExpired': false},
      ]);
      expect(errors, isEmpty);
    });

    test('An event for an unreadable item is delivered with its id and owner',
        () async {
      await bobSharesUnreadable('b1');
      final todos = await open();
      final events = <CEvent>[];
      final errors = <JsCollectionsError>[];

      final cancel = todos.watch(events.add, onError: errors.add);
      await settle();
      alice.dataEvents.add(DataUpdated(AtKey.fromString('b1.$_ns@bob')));
      await settle();
      await cancel();

      expect(events.map(_shape).toList(), [
        {'type': 'updated', 'id': 'b1', 'owner': '@bob'}
      ]);
      expect(errors, isEmpty);
      await expectLater(
        todos.get(bobs('b1')),
        _rejectsWith(CollectionFailure.unreadable, id: 'b1', owner: '@bob'),
      );
    });

    test(
        'An event for an item nested deeper than 64 levels is delivered with its id and owner',
        () async {
      await bobShares('deep', _nested(65));
      final todos = await open();
      final events = <CEvent>[];
      final errors = <JsCollectionsError>[];

      final cancel = todos.watch(events.add, onError: errors.add);
      await settle();
      alice.dataEvents.add(DataUpdated(AtKey.fromString('deep.$_ns@bob')));
      await settle();
      await cancel();

      expect(events.map(_shape).toList(), [
        {'type': 'updated', 'id': 'deep', 'owner': '@bob'}
      ]);
      expect(errors, isEmpty);
    });

    test('Events for other type tags and missing items are delivered',
        () async {
      final todos = await open();
      await rawCollection(alice, _ns, writeTypeTag: 'Other')
          .create(obj: {'title': 'other'}, id: 'o1');
      final events = <CEvent>[];
      final errors = <JsCollectionsError>[];

      final cancel = todos.watch(events.add, onError: errors.add);
      await settle();
      alice.dataEvents.add(DataUpdated(AtKey.fromString('o1.$_ns@alice')));
      await settle();
      alice.dataEvents.add(
          DataDeleted(AtKey.fromString('o1.$_ns@alice'), wasExpired: true));
      await settle();
      alice.dataEvents.add(DataUpdated(AtKey.fromString('gone.$_ns@alice')));
      await settle();
      await cancel();

      expect(events.map(_shape).toList(), [
        {'type': 'updated', 'id': 'o1', 'owner': '@alice'},
        {'type': 'deleted', 'id': 'o1', 'owner': '@alice', 'wasExpired': true},
        {'type': 'updated', 'id': 'gone', 'owner': '@alice'},
      ]);
      expect(errors, isEmpty);
    });

    group('with test-controlled events', () {
      late StreamController<CEvent> upstream;
      late JsCollectionsAdapter todos;

      setUp(() {
        upstream = StreamController<CEvent>.broadcast();
        final collection = MockAtCollection();
        when(collection.watch).thenAnswer((_) => upstream.stream);
        todos = JsCollectionsAdapter(collection);
      });

      tearDown(() => upstream.close());

      test('Every CEvent subtype and an unknown one reach watch unchanged',
          () async {
        final alice = '@alice'.toAtsign();
        final bob = '@bob'.toAtsign();
        final at = DateTime.utc(2030, 1, 2);
        final ancestry = [CAncestor(id: 'p1', subName: 'notes', owner: bob)];
        final events = <CEvent>[];
        final errors = <JsCollectionsError>[];

        final cancel = todos.watch(events.add, onError: errors.add);
        final sent = <CEvent>[
          CItemUpdated(owner: alice, id: 'i1'),
          CItemDeleted(owner: alice, id: 'i1', wasExpired: true),
          CItemAvailable(owner: alice, id: 'i1', availableAt: at),
          CItemExpiringSoon(
              owner: alice,
              id: 'i1',
              expiresAt: at,
              leadTime: const Duration(minutes: 5)),
          CReadReceipt(owner: alice, id: 'i1', from: bob, readAt: at),
          CSubItemUpdated(owner: bob, id: 'n1', ancestry: ancestry),
          CSubItemDeleted(owner: bob, id: 'n1', ancestry: ancestry),
          _LaterEvent(),
        ];
        sent.forEach(upstream.add);
        await settle();
        await cancel();

        expect(events, orderedEquals([for (final e in sent) same(e)]));
        final chain = [
          {'id': 'p1', 'subName': 'notes', 'owner': '@bob'}
        ];
        expect(events.map(_shape).toList(), [
          {'type': 'updated', 'id': 'i1', 'owner': '@alice'},
          {
            'type': 'deleted',
            'id': 'i1',
            'owner': '@alice',
            'wasExpired': true
          },
          {
            'type': 'available',
            'id': 'i1',
            'owner': '@alice',
            'availableAt': at
          },
          {
            'type': 'expiringSoon',
            'id': 'i1',
            'owner': '@alice',
            'expiresAt': at,
            'leadTime': const Duration(minutes: 5)
          },
          {
            'type': 'readReceipt',
            'id': 'i1',
            'owner': '@alice',
            'from': '@bob',
            'readAt': at
          },
          {
            'type': 'subItemUpdated',
            'id': 'n1',
            'owner': '@bob',
            'ancestry': chain
          },
          {
            'type': 'subItemDeleted',
            'id': 'n1',
            'owner': '@bob',
            'ancestry': chain
          },
          {'type': 'unknown', 'id': 'later', 'owner': '@alice'},
        ]);
        expect(errors, isEmpty);
      });

      test(
          'A stream error reaches onError as a collection error and later events still arrive',
          () async {
        final events = <CEvent>[];
        final errors = <JsCollectionsError>[];

        final cancel = todos.watch(events.add, onError: errors.add);
        upstream.addError(CItemReadException(
            AtKey.fromString('b1.$_ns@bob'), const FormatException('bad')));
        upstream.add(CItemUpdated(owner: '@alice'.toAtsign(), id: 'i1'));
        await settle();
        await cancel();

        expect(errors.single.kind, CollectionFailure.unreadable);
        expect(errors.single.id, 'b1');
        expect(errors.single.owner, '@bob');
        expect(events.map(_shape).toList(), [
          {'type': 'updated', 'id': 'i1', 'owner': '@alice'}
        ]);
      });
    });
  });
}
