import 'dart:async';

import 'package:at_client/at_client.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';

/// Catalogue: features/at_client/collection_create_probe.feature
void main() {
  setUpAll(() => registerFallbackValue(FakeAtKey()));

  const namespace = 'todos.demo';
  final alice = '@alice'.toAtsign();

  late MockAtClient atClient;
  late StreamController<AtNotification> notifications;

  /// This device's keystore: each key's string form to the value stored.
  late Map<String, String> local;

  /// The atServer's keystore, same shape. A write through the collection
  /// lands in both, as sync keeps them in step.
  late Map<String, String> remote;

  /// A lookup routed to local storage, or to the atServer, can be told to
  /// fail with the error returned here instead of answering from its store.
  late Object? Function(AtKey key)? localFailure;
  late Object? Function(AtKey key)? remoteFailure;

  /// The stack a failing lookup throws on, when the test names one.
  late StackTrace? lookupStack;

  String keyFor(String id) => '$id.$namespace@alice';

  /// Stores [value] under [id] in [store] as another writer would, with live
  /// metadata.
  void seed(Map<String, String> store, String id, String value) {
    final key = AtKey.fromString(keyFor(id))
      ..metadata = (Metadata()
        ..createdAt = DateTime.now().toUtc()
        ..expiresAt = DateTime.now().toUtc().add(const Duration(days: 7)));
    store[key.toString()] = value;
  }

  setUp(() {
    atClient = MockAtClient();
    notifications = StreamController<AtNotification>.broadcast();
    local = {};
    remote = {};
    localFailure = null;
    remoteFailure = null;
    lookupStack = null;

    when(() => atClient.atSign).thenReturn(alice);
    when(() => atClient.getAtKeys(regex: any(named: 'regex')))
        .thenAnswer((inv) async {
      final pattern = RegExp(inv.namedArguments[#regex] as String);
      return [
        for (final key in {...local.keys, ...remote.keys})
          if (pattern.hasMatch(key)) AtKey.fromString(key),
      ];
    });
    when(() => atClient.get(any())).thenAnswer((inv) async {
      final key = inv.positionalArguments.first as AtKey;
      final value = local[key.toString()];
      if (value == null) throw AtKeyNotFoundException('no record for $key');
      return AtValue()
        ..value = value
        ..metadata = (Metadata()
          ..createdAt = DateTime.now().toUtc()
          ..expiresAt = DateTime.now().toUtc().add(const Duration(days: 7)));
    });
    when(() => atClient.getMeta(any(),
            getRequestOptions: any(named: 'getRequestOptions')))
        .thenAnswer((inv) async {
      final key = inv.positionalArguments.first as AtKey;
      final atServer =
          (inv.namedArguments[#getRequestOptions] as GetRequestOptions?)
                  ?.useRemoteAtServer ==
              true;
      final store = atServer ? remote : local;
      final failure = (atServer ? remoteFailure : localFailure)?.call(key);
      if (failure != null) {
        Error.throwWithStackTrace(failure, lookupStack ?? StackTrace.current);
      }
      if (!store.containsKey(key.toString())) {
        throw AtKeyNotFoundException('no record for $key');
      }
      return Metadata()
        ..createdAt = DateTime.now().toUtc()
        ..expiresAt = DateTime.now().toUtc().add(const Duration(days: 7));
    });
    when(() => atClient.put(any(), any())).thenAnswer((inv) async {
      final key = inv.positionalArguments[0] as AtKey;
      final value = inv.positionalArguments[1] as String;
      local[key.toString()] = value;
      remote[key.toString()] = value;
      return true;
    });
    when(() => atClient.delete(any())).thenAnswer((inv) async {
      final key = (inv.positionalArguments.first as AtKey).toString();
      local.remove(key);
      remote.remove(key);
      return true;
    });
  });

  tearDown(() => notifications.close());

  Future<AtCollection<String>> build() async {
    final collection = collectionWithInjectedNotifications<String>(
      atClient,
      namespace,
      const Duration(days: 7),
      notifications: notifications.stream,
    );
    await pumpEventQueue();
    clearInteractions(atClient);
    return collection;
  }

  test('create with an id does not overwrite when the existence check fails',
      () async {
    const original = 'first';
    seed(remote, 'i1', original);
    remoteFailure = (_) => AtTimeoutException('no answer');
    final todos = await build();

    await expectLater(
      todos.create(obj: 'second', id: 'i1'),
      throwsA(isA<AtTimeoutException>()),
      reason: 'the lookup failed, so the id is not known to be free',
    );

    expect(remote[keyFor('i1')], original);
    verifyNever(() => atClient.put(any(), any()));
    final asked = verify(() => atClient.getMeta(captureAny(),
            getRequestOptions: any(named: 'getRequestOptions')))
        .captured
        .map((key) => '$key')
        .toSet();
    expect(asked, {keyFor('i1')},
        reason: 'the probe asks only for this collection\'s own key');
  });

  test('a remoteOnly create with an id asks only the atServer', () async {
    seed(remote, 'i1', 'first');
    atClient.getPreferences().remoteLocalPref = RemoteLocalPref.remoteOnly;
    final todos = await build();

    await expectLater(
      todos.create(obj: 'second', id: 'i1'),
      throwsA(isA<StateError>()),
      reason: 'the id is held at the atServer, so the create is refused',
    );

    final probe = verify(() => atClient.getMeta(captureAny(),
        getRequestOptions: captureAny(named: 'getRequestOptions'))).captured;
    expect(probe, hasLength(2), reason: 'exactly one metadata probe');
    expect('${probe[0]}', keyFor('i1'));
    expect((probe[1] as GetRequestOptions).useRemoteAtServer, isTrue,
        reason: 'the atServer is asked, never local storage');
    expect(remote[keyFor('i1')], 'first');
    verifyNever(() => atClient.put(any(), any()));
  });

  test('create with an id succeeds after the item was deleted elsewhere',
      () async {
    final todos = await build();
    await todos.create(obj: 'first', id: 'i1');

    // Another client of this atSign deletes the item. Only
    // AtCollection.delete evicts the seen-id cache, so this process still
    // holds "i1" there.
    await atClient.delete(AtKey.fromString(keyFor('i1')));
    clearInteractions(atClient);

    final again = await todos.create(obj: 'second', id: 'i1');

    expect(again.id, 'i1');
    expect(remote[keyFor('i1')], isNotNull);
    verify(() => atClient.getMeta(any(),
        getRequestOptions: any(named: 'getRequestOptions'))).called(2);

    // The same holds when the record expires instead of being deleted: the
    // store answers not-found either way, and the cache is not consulted.
    await todos.create(obj: 'first', id: 'i2');
    local.remove(keyFor('i2'));
    remote.remove(keyFor('i2'));
    clearInteractions(atClient);

    final renewed = await todos.create(obj: 'second', id: 'i2');

    expect(renewed.id, 'i2');
    expect(remote[keyFor('i2')], isNotNull);
    verify(() => atClient.getMeta(any(),
        getRequestOptions: any(named: 'getRequestOptions'))).called(2);
  });

  test(
      'an upsert of an id outside the new-id pattern whose existence check '
      'fails is refused as before', () async {
    remoteFailure = (_) => AtTimeoutException('no answer');
    final todos = await build();

    await expectLater(
      todos.upsert(obj: 'v', id: 'legacy+id'),
      throwsA(isA<ArgumentError>().having((e) => e.message, 'message',
          contains('the atServer could not be checked'))),
    );

    expect(remote, isEmpty);
    verifyNever(() => atClient.put(any(), any()));
  });

  test('create with an id whose local lookup fails surfaces that failure',
      () async {
    const original = 'first';
    seed(local, 'i1', original);
    final failure = AtClientException.message('local store is down');
    localFailure = (_) => failure;
    final todos = await build();

    await expectLater(
      todos.create(obj: 'second', id: 'i1'),
      throwsA(same(failure)),
      reason: 'a failed lookup is not evidence that the id exists',
    );

    expect(local[keyFor('i1')], original);
    verifyNever(() => atClient.put(any(), any()));
  });

  test('a failed lookup is rethrown with the stack it was thrown on', () async {
    seed(remote, 'i1', 'first');
    final thrownOn = StackTrace.fromString('#0 the lookup\n#1 its caller');
    lookupStack = thrownOn;
    final todos = await build();

    for (final lookup in <void Function()>[
      () => remoteFailure = (_) => AtTimeoutException('no answer'),
      () {
        remoteFailure = null;
        localFailure = (_) => AtClientException.message('local store is down');
      },
      () {
        localFailure = null;
        remoteFailure = (_) => StateError('lookup state is broken');
      },
    ]) {
      lookup();
      StackTrace? caught;
      Object? failure;
      try {
        await todos.create(obj: 'second', id: 'i1');
      } catch (e, st) {
        failure = e;
        caught = st;
      }

      expect(failure, isNotNull);
      expect(caught, same(thrownOn), reason: '${failure.runtimeType}');
    }
  });

  test(
      'create with an id whose atServer lookup fails with a StateError is '
      'wrapped in an AtClientException', () async {
    const original = 'first';
    seed(remote, 'i1', original);
    remoteFailure = (_) => StateError('lookup state is broken');
    final todos = await build();

    await expectLater(
      todos.create(obj: 'second', id: 'i1'),
      throwsA(isA<AtClientException>().having(
          (e) => e.message,
          'message',
          'Could not check whether an item with id "i1" exists in '
              '$namespace: lookup state is broken')),
      reason: 'a StateError from create() reads as "already exists", which a '
          'failed lookup did not establish',
    );

    expect(remote[keyFor('i1')], original);
    verifyNever(() => atClient.put(any(), any()));
  });
}
