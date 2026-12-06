import 'dart:convert';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show AtData, AtKeyValueStore, AtMetaData;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';

class _MockKeyStore extends Mock
    implements AtKeyValueStore<String, AtData, AtMetaData?> {}

/// What the shared store holds under a record name: the at-key it was written
/// with, and whether the value is sealed to a namespace key.
typedef _Held = ({AtKey key, String value, bool sealed});

/// A write as its reader receives it.
typedef _Written = ({AtKey key, String cipher});

/// One enrollment of @alice: its own client, content key cache, manager and
/// key ring, over the store every enrollment shares.
class _Enrollment {
  final MockAtClient client;
  final CryptoContext context;
  final NskeyProvider nskey;
  final CkManager manager;
  final SymmetricAesGcmProvider data;

  /// Every conveyance name this enrollment asked the store for, in order,
  /// marked `(remote)` when it asked the atServer.
  final List<String> asked = [];

  _Enrollment(this.client, this.context, this.nskey, this.manager, this.data);
}

/// An own write's content key is filed under one name, and a reader still
/// opens one at_client 4.2.0 filed under the `@alice:` name.
///
/// Two enrollments of @alice, each with its own cache and manager, share one
/// store standing in for local storage and the atServer, which answer alike.
/// A notify is modelled as the write it prepares, `prepareForWrite` with the
/// remote route and then `encrypt`; no notification transport runs.
///
/// Catalogue: features/at_client/pq_own_content_key_one_name.feature
void main() {
  const alice = '@alice';
  const bob = '@bob';
  const todos = 'todos';

  late XWingKeyPair aliceTodos;
  late XWingKeyPair bobTodos;
  late Map<String, _Held> store;
  late List<String> deleted;

  setUpAll(() async {
    aliceTodos = await XWingKeyPair.generate();
    bobTodos = await XWingKeyPair.generate();
    registerFallbackValue(AtKey());
  });

  setUp(() {
    store = {};
    deleted = [];
  });

  _Enrollment enrollment(String enrollmentId) {
    final cache = ContentKeyCache();
    final ring = InMemoryNskeyKeyRing()
      ..seedKeypair(alice, todos,
          publicKey: aliceTodos.publicKeyBytes,
          privateKey: aliceTodos.privateKeyBytes)
      ..seedPublicOnly(bob, todos, publicKey: bobTodos.publicKeyBytes);
    final nskey = NskeyProvider(keyRing: ring, cache: cache);
    final manager = CkManager(cache: cache, keyRing: ring);
    final client = MockAtClient(posture: PqPosture.pqActive);
    when(() => client.getCurrentAtSign()).thenReturn(alice);
    when(() => client.enrollmentId).thenReturn(enrollmentId);
    // NOTE: a share's sibling copy is sealed through the runtime, which finds
    // the provider in the client's config.
    client.getPreferences().crypto = CryptoConfig(
        defaultProviderId: symmetricAesGcmCryptoProviderId, providers: [nskey]);
    final context = CryptoContext(atClient: client);
    final e = _Enrollment(client, context, nskey, manager,
        SymmetricAesGcmProvider(cache: cache, ckManager: manager));

    when(() => client.put(any(), any(),
            putRequestOptions: any(named: 'putRequestOptions')))
        .thenAnswer((inv) async {
      final key = inv.positionalArguments[0] as AtKey;
      final value = inv.positionalArguments[1] as String;
      final options =
          inv.namedArguments[#putRequestOptions] as PutRequestOptions?;
      final seal = options?.shouldEncrypt ?? true;
      store[key.toString()] = (
        key: key,
        value: seal ? await nskey.encrypt(context, key, value) : value,
        sealed: seal || (options?.alreadyEncrypted ?? false),
      );
      return true;
    });

    Future<AtValue> serve(Invocation inv) async {
      final asked = inv.positionalArguments[0] as AtKey;
      final options =
          inv.namedArguments[#getRequestOptions] as GetRequestOptions?;
      final name = asked.toString();
      if (name.contains('.__ck.')) {
        e.asked.add(
            (options?.useRemoteAtServer ?? false) ? '$name (remote)' : name);
      }
      final held = store[name];
      if (held == null) throw AtKeyNotFoundException(name);
      if (held.sealed) {
        final asRead = AtKey.fromString(name)
          ..metadata.appMetadata = held.key.metadata.appMetadata;
        await nskey.decrypt(context, asRead, held.value);
      }
      return AtValue()..value = held.value;
    }

    when(() => client.get(any())).thenAnswer(serve);
    when(() => client.get(any(),
        getRequestOptions: any(named: 'getRequestOptions'))).thenAnswer(serve);

    // NOTE: a delete of a name that holds nothing answers true and throws
    // nothing, as LocalSecondary does.
    when(() => client.delete(any(),
            deleteRequestOptions: any(named: 'deleteRequestOptions')))
        .thenAnswer((inv) async {
      final name = (inv.positionalArguments[0] as AtKey).toString();
      deleted.add(name);
      store.remove(name);
      return true;
    });
    return e;
  }

  AtKey own(String name) => AtKey()
    ..key = name
    ..namespace = todos
    ..sharedBy = alice
    ..metadata = Metadata();

  AtKey toAlice(String name) => own(name)..sharedWith = alice;

  Future<_Written> put(_Enrollment e, AtKey key, String text) async {
    await e.data.prepareForWrite(e.context, key);
    return (key: key, cipher: await e.data.encrypt(e.context, key, text));
  }

  Future<_Written> notify(_Enrollment e, AtKey key, String text) async {
    await e.data.prepareForWrite(e.context, key, useRemoteAtServer: true);
    return (key: key, cipher: await e.data.encrypt(e.context, key, text));
  }

  AtKey asReceived(_Written w) => AtKey.fromString(w.key.toString())
    ..metadata.appMetadata = w.key.metadata.appMetadata;

  Future<String> read(_Enrollment e, _Written w) =>
      e.data.decrypt(e.context, asReceived(w), w.cipher);

  String ckKidOf(_Written w) =>
      w.key.metadata.appMetadata!.additional!['ckKid'] as String;

  String oneName(String ckKid) => '$ckKid.__ck.todos@alice';
  String atAliceName(String ckKid) => '@alice:$ckKid.__ck.todos@alice';

  Iterable<String> conveyances() =>
      store.keys.where((k) => k.contains('.__ck.'));

  /// Files the record at [oneName] under [atAliceName] instead, as at_client
  /// 4.2.0 files a key an `@alice:` value cut, or under both with [keepOne].
  void fileAtAliceName(String ckKid, {bool keepOne = false}) {
    final held =
        keepOne ? store[oneName(ckKid)]! : store.remove(oneName(ckKid))!;
    store[atAliceName(ckKid)] = (
      key: AtKey.fromString(atAliceName(ckKid))
        ..metadata.appMetadata = held.key.metadata.appMetadata,
      value: held.value,
      sealed: held.sealed,
    );
  }

  test(
      'a put and then a notify to alice\'s own atSign both open on another '
      'enrollment', () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('x'), 'one');
    final y = await notify(e1, toAlice('y'), 'two');
    expect(ckKidOf(y), ckKidOf(x));

    final e2 = enrollment('e2');
    expect(await read(e2, y), 'two',
        reason: 'A put and then a notify to alice\'s own atSign both open on '
            'another enrollment: the notification, read first');
    expect(await read(e2, x), 'one',
        reason: 'A put and then a notify to alice\'s own atSign both open on '
            'another enrollment: the put, read after it');
  });

  test(
      'a notify to alice\'s own atSign and then a put both open on another '
      'enrollment', () async {
    final e1 = enrollment('e1');
    final y = await notify(e1, toAlice('y'), 'two');
    final x = await put(e1, own('x'), 'one');
    expect(ckKidOf(x), ckKidOf(y));

    final e2 = enrollment('e2');
    expect(await read(e2, x), 'one',
        reason: 'A notify to alice\'s own atSign and then a put both open on '
            'another enrollment: the put, read first');
    expect(await read(e2, y), 'two',
        reason: 'A notify to alice\'s own atSign and then a put both open on '
            'another enrollment: the notification, read after it');
    expect(e2.asked, [oneName(ckKidOf(y))],
        reason: 'A notify to alice\'s own atSign and then a put both open on '
            'another enrollment: the key is found at its one name, first');
  });

  test('the record\'s name follows the level, not the verb', () async {
    final e1 = enrollment('e1');
    final y = await put(e1, toAlice('y'), 'two');
    final x = await put(e1, own('x'), 'one');
    expect(ckKidOf(x), ckKidOf(y));

    final e2 = enrollment('e2');
    expect(await read(e2, x), 'one',
        reason: 'The record\'s name follows the level, not the verb: '
            'x.todos@alice, read first');
    expect(await read(e2, y), 'two',
        reason: 'The record\'s name follows the level, not the verb: '
            '@alice:y.todos@alice, read after it');
    expect(e2.asked, [oneName(ckKidOf(y))],
        reason: 'The record\'s name follows the level, not the verb: a key '
            'an @alice: put cut is found at its one name, first');
  });

  test('an own write files its content key under one name', () async {
    final e1 = enrollment('e1');
    final y = await notify(e1, toAlice('y'), 'two');

    expect(conveyances(), [oneName(ckKidOf(y))],
        reason: 'An own write files its content key under one name: at '
            '<ckKid>.__ck.todos@alice, and nothing at the @alice: name');
  });

  test(
      'a content key at_client 4.2.0 filed under the @alice: name still '
      'opens', () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('x'), 'one');
    final ckKid = ckKidOf(x);
    fileAtAliceName(ckKid);
    expect(conveyances(), [atAliceName(ckKid)]);

    final e2 = enrollment('e2');
    expect(await read(e2, x), 'one',
        reason: 'A content key at_client 4.2.0 filed under the @alice: name '
            'still opens');
    expect(
        e2.asked,
        [
          oneName(ckKid),
          '${oneName(ckKid)} (remote)',
          atAliceName(ckKid),
        ],
        reason: 'A content key at_client 4.2.0 filed under the @alice: name '
            'still opens: the one name is asked for in both places first');
  });

  /// Answers [e]'s metadata reads for `schemeOf`. Local storage holds the
  /// store's records when [synced]. When [served], the atServer answers
  /// `llookup:meta` by the name asked, and `lookup:meta` of an own name from
  /// its `@alice:` name, as at_server's lookup does; otherwise it must not be
  /// asked.
  void answerMetadata(_Enrollment e,
      {required bool synced, required bool served}) {
    final local = MockLocalSecondary();
    final keyStore = _MockKeyStore();
    when(() => e.client.getLocalSecondary()).thenReturn(local);
    when(() => local.keyStore).thenReturn(keyStore);
    when(() => keyStore.getMeta(any())).thenAnswer((inv) async {
      final held = synced ? store[inv.positionalArguments[0] as String] : null;
      return held == null
          ? null
          : AtMetaData.fromCommonsMetadata(held.key.metadata, alice);
    });
    final remote = MockRemoteSecondary();
    when(() => e.client.getRemoteSecondary()).thenReturn(remote);
    when(() => remote.executeVerb(any())).thenAnswer((inv) async {
      final command =
          (inv.positionalArguments[0] as VerbBuilder).buildCommand();
      if (!served) throw StateError('the atServer is not asked here: $command');
      final llookup = RegExp(r'^llookup:meta:(.+)\n$').firstMatch(command);
      final lookup = RegExp(r'^lookup:meta:(.+)\n$').firstMatch(command);
      final name = llookup != null
          ? llookup.group(1)!
          : lookup != null && !lookup.group(1)!.contains(':')
              ? '$alice:${lookup.group(1)}'
              : throw StateError('unexpected command: $command');
      final held = store[name];
      if (held == null) throw AtKeyNotFoundException(name);
      return 'data:${jsonEncode(held.key.metadata.toJson())}';
    });
  }

  test(
      'the scheme of a value whose key is filed under the @alice: name is '
      'reported', () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('x'), 'one');
    fileAtAliceName(ckKidOf(x));

    final e2 = enrollment('e2');
    answerMetadata(e2, synced: true, served: false);

    final scheme = await e2.client.schemeOf(asReceived(x));
    expect(scheme.keyAlgorithm, SecretSharingAlgos.xWing,
        reason: 'The scheme of a value whose key is filed under the @alice: '
            'name is reported');
  });

  test(
      'a cold enrollment reports the scheme of an own value from its key\'s '
      'record at the one name on the atServer', () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('x'), 'one');
    expect(conveyances(), [oneName(ckKidOf(x))]);

    final e2 = enrollment('e2');
    answerMetadata(e2, synced: false, served: true);

    final scheme = await e2.client.schemeOf(asReceived(x));
    expect(scheme.keyAlgorithm, SecretSharingAlgos.xWing,
        reason: 'the record is on the atServer only, at the one name, which '
            'the atServer serves to its own atSign under that name');
  });

  test(
      'a cold enrollment reports the scheme of an own value from its key\'s '
      'record at the @alice: name on the atServer', () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('x'), 'one');
    fileAtAliceName(ckKidOf(x));

    final e2 = enrollment('e2');
    answerMetadata(e2, synced: false, served: true);

    final scheme = await e2.client.schemeOf(asReceived(x));
    expect(scheme.keyAlgorithm, SecretSharingAlgos.xWing,
        reason: 'The scheme of a value whose key is filed under the @alice: '
            'name is reported, when that record is on the atServer only');
  });

  test('a content key filed under neither name is still reported unavailable',
      () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('x'), 'one');
    final ckKid = ckKidOf(x);
    store.remove(oneName(ckKid));
    expect(conveyances(), isEmpty);

    final e2 = enrollment('e2');
    await expectLater(
        read(e2, x), throwsA(isA<ContentKeyUnavailableException>()),
        reason: 'A content key filed under neither name is still reported '
            'unavailable');
    expect(
        e2.asked,
        [
          oneName(ckKid),
          '${oneName(ckKid)} (remote)',
          atAliceName(ckKid),
          '${atAliceName(ckKid)} (remote)',
        ],
        reason: 'A content key filed under neither name is still reported '
            'unavailable, after both names are asked for in both places');
  });

  test('rotating out a content key deletes it under both names', () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('x'), 'one');
    final superseded = ckKidOf(x);
    fileAtAliceName(superseded, keepOne: true);
    expect(conveyances(),
        unorderedEquals([oneName(superseded), atAliceName(superseded)]));

    await e1.manager
        .rotateContentKey(e1.context, own('x'), deleteSuperseded: true);

    expect(store.keys, isNot(contains(oneName(superseded))),
        reason: 'Rotating out a content key deletes it under both names: the '
            'one name');
    expect(store.keys, isNot(contains(atAliceName(superseded))),
        reason: 'Rotating out a content key deletes it under both names: the '
            '@alice: name');
  });

  test('rotating out a content key filed under one name only succeeds',
      () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('x'), 'one');
    final superseded = ckKidOf(x);
    expect(conveyances(), [oneName(superseded)]);

    final successor = await e1.manager
        .rotateContentKey(e1.context, own('x'), deleteSuperseded: true);

    expect(successor.ckKid, isNot(superseded));
    expect(e1.manager.cache.current(alice, todos)?.ckKid, successor.ckKid,
        reason: 'Rotating out a content key filed under one name only '
            'succeeds, and its successor is current');
    expect(deleted, contains(atAliceName(superseded)),
        reason: 'Rotating out a content key filed under one name only '
            'succeeds, though the @alice: name held nothing to delete');
  });

  test(
      'a writer whose current key is filed under the @alice: name files a '
      'fresh one after a restart', () async {
    final e1 = enrollment('e1');
    final before = await put(e1, own('x'), 'one');
    final remembered = ckKidOf(before);
    fileAtAliceName(remembered);

    final restarted = enrollment('e1');
    final x = await put(restarted, own('x'), 'two');

    expect(restarted.asked,
        [oneName(remembered), '${oneName(remembered)} (remote)'],
        reason: 'A writer whose current key is filed under the @alice: name '
            'files a fresh one after a restart: it looks for the key its '
            'pointer names under the one name only');
    expect(ckKidOf(x), isNot(remembered),
        reason: 'A writer whose current key is filed under the @alice: name '
            'files a fresh one after a restart: a fresh content key is cut');
    expect(conveyances(), contains(oneName(ckKidOf(x))),
        reason: 'A writer whose current key is filed under the @alice: name '
            'files a fresh one after a restart, at its one name');
    expect(await read(enrollment('e2'), x), 'two',
        reason: 'A writer whose current key is filed under the @alice: name '
            'files a fresh one after a restart, and E2 reads it');
  });

  test('a share\'s content key is filed as before', () async {
    final e1 = enrollment('e1');
    final shared = await put(e1, own('x')..sharedWith = bob, 'for bob');
    final ckKid = ckKidOf(shared);

    expect(
        conveyances(),
        unorderedEquals(
            ['@bob:$ckKid.__ck.todos@alice', '$ckKid.__ck.todos@alice']),
        reason: 'A share\'s content key is filed as before: at '
            '@bob:<ckKid>.__ck.todos@alice, with alice\'s sibling copy at '
            '<ckKid>.__ck.todos@alice');
    expect(
        store['$ckKid.__ck.todos@alice']!
            .key
            .metadata
            .appMetadata!
            .additional!['destination'],
        bob,
        reason: 'A share\'s content key is filed as before: the record at '
            '<ckKid>.__ck.todos@alice is the sibling copy naming bob');
  });
}
