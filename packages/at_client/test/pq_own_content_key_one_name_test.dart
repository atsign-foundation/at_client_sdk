import 'dart:convert';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show AtData, AtKeyValueStore, AtMetaData;
import 'package:at_utils/at_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';

class _MockKeyStore extends Mock
    implements AtKeyValueStore<String, AtData, AtMetaData?> {}

/// Every log line at info or above, as `LEVEL|logger|message`.
final List<String> _logged = [];

class _Capture implements LoggingHandler {
  @override
  void call(record) => _logged
      .add('${record.level.name}|${record.loggerName}|${record.message}');
}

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
/// opens one at_client 4.0 to 4.2 filed under the `@alice:` name.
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
    AtSignLogger.defaultLoggingHandler = _Capture();
    AtSignLogger.root_level = 'info';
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
      return AtValue()
        ..value = held.value
        ..metadata = held.key.metadata;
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
  /// 4.0 to 4.2 file a key an `@alice:` value cut, or under both with
  /// [keepOne].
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
      'a content key at_client 4.0 to 4.2 filed under the @alice: name still '
      'opens', () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('x'), 'one');
    final ckKid = ckKidOf(x);
    fileAtAliceName(ckKid);
    expect(conveyances(), [atAliceName(ckKid)]);

    final e2 = enrollment('e2');
    expect(await read(e2, x), 'one',
        reason:
            'A content key at_client 4.0 to 4.2 filed under the @alice: name '
            'still opens');
    expect(e2.asked, [oneName(ckKid), atAliceName(ckKid)],
        reason:
            'A content key at_client 4.0 to 4.2 filed under the @alice: name '
            'still opens: both names are asked for locally before either is '
            'asked for remotely, so a synced record costs no remote miss');
  });

  /// Answers [e]'s metadata reads for `schemeOf`. Local storage holds the
  /// store's records when [synced]. When [served], the atServer answers as
  /// at_server's does: `llookup:meta` by the name asked, with `data:null` for
  /// a record named in [notLive]; `lookup:meta` of an own name from its
  /// `@alice:` name, live or not; and a name it does not hold with AT0015,
  /// which the client throws as [KeyNotFoundException]. Otherwise it must not
  /// be asked.
  void answerMetadata(_Enrollment e,
      {required bool synced,
      required bool served,
      Set<String> notLive = const {}}) {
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
      if (held == null) {
        throw KeyNotFoundException('$name does not exist in keystore');
      }
      if (llookup != null && notLive.contains(name)) return 'data:null';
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

  /// Files the value [w] wrote as the atServer holds it.
  void fileValue(_Written w) =>
      store[w.key.toString()] = (key: w.key, value: w.cipher, sealed: false);

  /// [w]'s key as a listing of keys gives it, with no `appMetadata`.
  AtKey listed(_Written w) => AtKey.fromString(w.key.toString());

  test(
      'another enrollment reports the scheme of alice\'s own live values from '
      'the atServer', () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('x'), 'one');
    final y = await put(e1, toAlice('y'), 'two');
    fileValue(x);
    fileValue(y);

    final e2 = enrollment('e2');
    answerMetadata(e2, synced: false, served: true);

    for (final w in [x, y]) {
      final scheme = await e2.client.schemeOf(listed(w));
      expect((scheme.providerId, scheme.keyAlgorithm),
          (symmetricAesGcmCryptoProviderId, SecretSharingAlgos.xWing),
          reason: 'Another enrollment reports the scheme of alice\'s own live '
              'values from the atServer: ${w.key}');
    }
  });

  test(
      'another enrollment reports the scheme of a content key filed under '
      'either name from the atServer', () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('x'), 'one');
    fileAtAliceName(ckKidOf(x));
    await e1.manager.rotateContentKey(e1.context, own('y'));
    final y = await put(e1, own('y'), 'two');
    expect(conveyances(),
        unorderedEquals([atAliceName(ckKidOf(x)), oneName(ckKidOf(y))]));

    final e2 = enrollment('e2');
    answerMetadata(e2, synced: false, served: true);

    for (final w in [x, y]) {
      final scheme = await e2.client.schemeOf(asReceived(w));
      expect(scheme.keyAlgorithm, SecretSharingAlgos.xWing,
          reason: 'Another enrollment reports the scheme of a content key '
              'filed under either name from the atServer: '
              '${conveyances().firstWhere((n) => n.contains(ckKidOf(w)))}');
    }
  });

  test(
      'the sharer\'s other enrollment reports the scheme of a share from its '
      'sibling copy', () async {
    final e1 = enrollment('e1');
    final shared = await put(e1, own('x')..sharedWith = bob, 'for bob');
    fileValue(shared);

    final e2 = enrollment('e2');
    answerMetadata(e2, synced: false, served: true);

    final scheme = await e2.client.schemeOf(listed(shared));
    expect((scheme.providerId, scheme.keyAlgorithm),
        (symmetricAesGcmCryptoProviderId, SecretSharingAlgos.xWing),
        reason: 'The sharer\'s other enrollment reports the scheme of a share '
            'from its sibling copy at ${oneName(ckKidOf(shared))}');
  });

  test('another enrollment reports an own legacy value as legacy', () async {
    store['x.todos@alice'] = (
      key: own('x')..metadata = (Metadata()..isEncrypted = true),
      value: 'legacy ciphertext',
      sealed: false,
    );

    final e2 = enrollment('e2');
    answerMetadata(e2, synced: false, served: true);

    final scheme = await e2.client.schemeOf(AtKey.fromString('x.todos@alice'));
    expect(scheme, const ReceivedScheme(providerId: legacyCryptoProviderId),
        reason: 'Another enrollment reports an own legacy value as legacy');
  });

  test(
      'another enrollment reports the scheme of an own public value from its '
      'public record', () async {
    store['card.todos@alice'] = (
      key: own('card')
        ..metadata = (Metadata()
          ..appMetadata = AppMetadata(
              providerId: symmetricAesGcmCryptoProviderId,
              additional: {'ckKid': '0123456789abcdef', 'ckNs': todos})),
      value: 'sealed',
      sealed: false,
    );
    store['public:card.todos@alice'] = (
      key: AtKey.fromString('public:card.todos@alice'),
      value: 'in the clear',
      sealed: false,
    );

    final e2 = enrollment('e2');
    answerMetadata(e2, synced: false, served: true);

    final scheme =
        await e2.client.schemeOf(AtKey.fromString('public:card.todos@alice'));
    expect(scheme, const ReceivedScheme(providerId: legacyCryptoProviderId),
        reason: 'Another enrollment reports the scheme of an own public value '
            'from its public record: public:card.todos@alice is read from '
            'its own record, which names no provider, not from '
            'card.todos@alice beside it');
  });

  test(
      'a value parsed with an empty recipient is read as an own value, under '
      'either name', () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('x'), 'one');
    fileAtAliceName(ckKidOf(x));

    final e2 = enrollment('e2');
    answerMetadata(e2, synced: false, served: true);
    final parsed = AtKey.fromString(':x.todos@alice')
      ..metadata.appMetadata = x.key.metadata.appMetadata;
    expect(parsed.sharedWith, '');

    expect((await e2.client.schemeOf(parsed)).keyAlgorithm,
        SecretSharingAlgos.xWing,
        reason: 'AtKey.fromString gives :x.todos@alice an empty recipient, '
            'which names no one, so its content key is looked for as an own '
            'value\'s, under the @alice: name too');
  });

  test('a value naming a malformed atSign is read as before, without throwing',
      () async {
    final e2 = enrollment('e2');
    answerMetadata(e2, synced: false, served: true);
    final value = AtKey()
      ..key = 'x'
      ..namespace = todos
      ..sharedBy = alice
      ..sharedWith = '@b!b'
      ..metadata = (Metadata()
        ..appMetadata = AppMetadata(
            providerId: symmetricAesGcmCryptoProviderId,
            additional: {'ckKid': '0123456789abcdef', 'ckNs': todos}));

    expect(await e2.client.schemeOf(value),
        const ReceivedScheme(providerId: symmetricAesGcmCryptoProviderId),
        reason: 'a recipient that is not an atSign is compared as written, so '
            'the content key record is not found rather than the call '
            'throwing');
  });

  test(
      'an own value that is expired or not yet live is reported unavailable, '
      'never legacy', () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('x'), 'one');
    final y = await put(e1, toAlice('y'), 'two');
    fileValue(x);
    fileValue(y);

    final e2 = enrollment('e2');
    answerMetadata(e2,
        synced: false,
        served: true,
        notLive: {x.key.toString(), y.key.toString()});
    for (final w in [x, y]) {
      Object? notLive;
      try {
        notLive = await e2.client.schemeOf(listed(w));
      } catch (e) {
        notLive = e;
      }

      store.remove(w.key.toString());
      Object? absent;
      try {
        absent = await e2.client.schemeOf(listed(w));
      } catch (e) {
        absent = e;
      }

      expect(absent, isA<KeyNotFoundException>(),
          reason: 'the atServer answers a record it does not hold with '
              'AT0015, which the client throws as KeyNotFoundException: '
              '${w.key}');
      expect(
          notLive,
          isA<KeyNotFoundException>().having((e) => e.message, 'message',
              contains('the atServer reports no live record named')),
          reason: 'An own value that is expired or not yet live is reported '
              'unavailable, as for a value that does not exist, never '
              'legacy; the atServer answers a record that is not live with '
              'data:null: ${w.key}');
    }
  });

  test(
      'a local value local storage does not hold is not read from the record '
      'beside it', () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('card'), 'one');
    fileValue(x);

    final e2 = enrollment('e2');
    answerMetadata(e2, synced: false, served: true);

    await expectLater(
        e2.client.schemeOf(AtKey.fromString('local:card.todos@alice')),
        throwsA(isA<KeyNotFoundException>()),
        reason: 'local:card.todos@alice is asked for under its own name, '
            'which the atServer does not hold, not as card.todos@alice');
  });

  test(
      'a content key found under neither name leaves the algorithm unknown, '
      'and says so', () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('x'), 'one');
    final ckKid = ckKidOf(x);
    fileValue(x);
    store.remove(oneName(ckKid));

    final e2 = enrollment('e2');
    answerMetadata(e2, synced: false, served: true);
    _logged.clear();

    final scheme = await e2.client.schemeOf(listed(x));
    expect((scheme.providerId, scheme.keyAlgorithm),
        (symmetricAesGcmCryptoProviderId, null),
        reason: 'A content key found under neither name leaves the algorithm '
            'unknown');
    expect(
        _logged.where((l) => l.startsWith('INFO|ReceivedSchemes|')),
        [
          'INFO|ReceivedSchemes|Could not read the conveyance '
              '${oneName(ckKid)} or ${atAliceName(ckKid)}, so the algorithm '
              'its content key was sealed under is unknown'
        ],
        reason: 'A content key found under neither name leaves the algorithm '
            'unknown, and an info line names the record that could not be '
            'read');
  });

  test(
      'a conveyance read that fails leaves the algorithm unknown, and names '
      'both records', () async {
    final e1 = enrollment('e1');
    final x = await put(e1, own('x'), 'one');
    final ckKid = ckKidOf(x);
    fileValue(x);
    store.remove(oneName(ckKid));

    final e2 = enrollment('e2');
    answerMetadata(e2, synced: true, served: false);
    when(() => e2.client.getRemoteSecondary()!.executeVerb(any()))
        .thenThrow(SecondaryConnectException('connection reset'));
    _logged.clear();

    final scheme = await e2.client.schemeOf(listed(x));
    expect((scheme.providerId, scheme.keyAlgorithm),
        (symmetricAesGcmCryptoProviderId, null));
    expect(
        _logged.where((l) => l.startsWith('INFO|ReceivedSchemes|')),
        [
          allOf(
              startsWith('INFO|ReceivedSchemes|Could not read the conveyance '
                  '${oneName(ckKid)} or ${atAliceName(ckKid)}, so the '
                  'algorithm its content key was sealed under is unknown: '),
              contains('connection reset'))
        ],
        reason: 'the failure stops the reads part way, so the line names '
            'both records it may have been reading');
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
          atAliceName(ckKid),
          '${oneName(ckKid)} (remote)',
          '${atAliceName(ckKid)} (remote)',
        ],
        reason: 'A content key filed under neither name is still reported '
            'unavailable, after both names are asked for locally and then '
            'both remotely');
  });

  test('rotating out a content key deletes it under both names', () async {
    final e1 = enrollment('e1');
    final y = await notify(e1, toAlice('y'), 'two');
    final superseded = ckKidOf(y);
    final held = store[oneName(superseded)] ?? store[atAliceName(superseded)]!;
    for (final name in [oneName(superseded), atAliceName(superseded)]) {
      store[name] = (
        key: AtKey.fromString(name)
          ..metadata.appMetadata = held.key.metadata.appMetadata,
        value: held.value,
        sealed: held.sealed,
      );
    }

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
