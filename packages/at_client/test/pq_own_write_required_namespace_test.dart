import 'dart:async';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client_io.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/pq_client_bootstrap.dart'
    show PqStartupGates;
import 'package:at_client/src/crypto/nskey/start_up_seeding.dart';
import 'package:at_client/src/manager/monitor.dart' show Monitor;
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_client/src/transformer/request_transformer/notify_request_transformer.dart';
import 'package:at_commons/at_builders.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/no_keys.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/transport.dart';

const _alice = '@alice';

/// A ring that records every level it is asked about.
class _Ring extends InMemoryNskeyKeyRing {
  final List<String> lookedUp = [];

  @override
  Future<NskeyAdvertisement?> currentPublic(String owner, String namespace) {
    lookedUp.add('$owner:$namespace');
    return super.currentPublic(owner, namespace);
  }
}

/// A ring whose next lookup, once [hold] is set, reads its answer, says so
/// through [reached], and returns it only once [hold] completes.
class _HeldRing extends _Ring {
  Completer<void>? hold;
  final Completer<void> reached = Completer<void>();

  @override
  Future<NskeyAdvertisement?> currentPublic(
      String owner, String namespace) async {
    final answer = await super.currentPublic(owner, namespace);
    final held = hold;
    hold = null;
    if (held != null) {
      reached.complete();
      await held.future;
    }
    return answer;
  }
}

/// A monitor that never connects.
class _QuietMonitor extends Fake implements Monitor {
  @override
  Future<void> close() async {}

  @override
  Future<void> stop() async {}
}

/// One client's post-quantum providers over [ring].
class _Client {
  final _Ring ring;
  final ContentKeyCache cache = ContentKeyCache();
  late final CkManager manager = CkManager(cache: cache, keyRing: ring);
  late final NskeyProvider nskey = NskeyProvider(keyRing: ring, cache: cache);
  late final SymmetricAesGcmProvider data =
      SymmetricAesGcmProvider(cache: cache, ckManager: manager);

  _Client(this.ring);
}

/// A provider registered under the legacy id, recording what it seals.
class _Legacy extends CryptoProvider {
  final List<String> sealed = [];

  @override
  String get id => legacyCryptoProviderId;

  @override
  Future<String> encrypt(
      CryptoContext context, AtKey atKey, String value) async {
    sealed.add(value);
    atKey.metadata.appMetadata = AppMetadata(providerId: id);
    atKey.metadata.isEncrypted = true;
    return 'legacy $value';
  }

  @override
  Future<String> decrypt(
          CryptoContext context, AtKey atKey, String value) async =>
      value;
}

Future<String> _publish(_Ring ring, String owner, String namespace) async {
  final pair = await XWingKeyPair.generate();
  return ring.seedPublicOnly(owner, namespace, publicKey: pair.publicKeyBytes);
}

Future<String> _hold(_Ring ring, String owner, String namespace,
    {XWingKeyPair? pair}) async {
  pair ??= await XWingKeyPair.generate();
  return ring.seedKeypair(owner, namespace,
      publicKey: pair.publicKeyBytes, privateKey: pair.privateKeyBytes);
}

/// Whether [future] is still running after the event queue has drained.
Future<bool> _pending(Future<void> future) async {
  var done = false;
  unawaited(future.then((_) => done = true, onError: (_) => done = true));
  await Future<void>.delayed(const Duration(milliseconds: 50));
  return !done;
}

/// [future], failing the test rather than waiting past a second.
Future<T> _atOnce<T>(Future<T> future) =>
    future.timeout(const Duration(seconds: 1),
        onTimeout: () => fail('it waited, and was to answer at once'));

/// A write to the client's own atSign that requires a namespace is sealed to
/// this atSign's key at exactly that namespace, or falls back or is refused,
/// and never climbs, mints or seals to a key whose private it does not hold.
///
/// Catalogue: features/at_client/pq_own_write_required_namespace.feature
void main() {
  final logs = RecordedLogs();
  late MockAtClient atClient;
  late CryptoContext context;
  late Map<String, ({AtKey key, String value})> store;

  setUpAll(() {
    logs.installOn(level: 'info');
    registerFallbackValue(AtKey());
    registerFallbackValue(PutRequestOptions());
    registerFallbackValue(GetRequestOptions());
    registerFallbackValue(UpdateVerbBuilder());
    registerFallbackValue(NotificationParams());
  });

  setUp(() {
    store = {};
    logs.records.clear();
    atClient = MockAtClient(posture: PqPosture.pqActive);
    when(() => atClient.getCurrentAtSign()).thenReturn(_alice);
    atClient.getPreferences().namespace = 'todos';
    context = CryptoContext(atClient: atClient);
  });

  tearDown(() => StartUpSeeding.wait = const Duration(seconds: 30));

  /// Alice's client at pqActive with her key at todos, whose private it
  /// holds, and the kid of that key.
  Future<(_Client, String)> background() async {
    final c = _Client(_Ring());
    final todos = await _hold(c.ring, _alice, 'todos');
    return (c, todos);
  }

  /// Wires the mock so a conveyance [c] puts is sealed and kept, and so a
  /// mint the client asks for goes to [mint].
  void wire(_Client c,
      {Future<AtReachabilityResult> Function(String namespace)? mint}) {
    when(() => atClient.put(any(), any(),
            putRequestOptions: any(named: 'putRequestOptions')))
        .thenAnswer((inv) async {
      final key = inv.positionalArguments[0] as AtKey;
      final value = inv.positionalArguments[1] as String;
      final options =
          inv.namedArguments[#putRequestOptions] as PutRequestOptions?;
      store[key.toString()] = (
        key: key,
        value: options?.alreadyEncrypted == true
            ? value
            : await c.nskey.encrypt(context, key, value)
      );
      return true;
    });
    when(() => atClient.ensureReachable(any(), timeout: any(named: 'timeout')))
        .thenAnswer((inv) => mint != null
            ? mint(inv.positionalArguments.first as String)
            : Future.value(
                const AtReachabilityResult(AtReachability.postureDoesNotSeed)));
  }

  Future<String> write(_Client c, AtKey key, {String? sealTo}) async {
    await c.data.prepareForWrite(context, key, sealToNamespace: sealTo);
    return c.data.encrypt(context, key, 'memo');
  }

  Map<String, dynamic> stamped(AtKey key) =>
      key.metadata.appMetadata!.additional!;

  /// The one conveyance of a content key filed at [ckNs] on alice's atSign.
  ({AtKey key, String value}) conveyanceAt(String ckNs) =>
      store[store.keys.singleWhere((k) => k.contains('.__ck.$ckNs$_alice'),
          orElse: () => fail('no content key conveyed at $ckNs'))]!;

  /// Whether [c] has no content key current at x.todos.
  bool cacheHoldsNone(_Client c) => c.cache.current(_alice, 'x.todos') == null;

  /// Alice's lookups of her own keys.
  List<String> ownLookups(_Ring ring) =>
      ring.lookedUp.where((l) => l.startsWith('$_alice:')).toList();

  /// A real client for alice at pqActive over [c]'s providers and a legacy
  /// one, writing to [remote], with the legacy fallback when [fallback].
  Future<AtClientImpl> client(
      _Client c, _Legacy legacy, MockRemoteSecondary remote,
      {required bool fallback}) async {
    final preference = AtClientPreference(
        posture: PqPosture.pqActive.copyWith(disallowLegacyEncryption: false),
        pqStartupGates: const PqStartupGates.inert())
      ..namespace = 'todos'
      ..allowLegacyCryptoFallback = fallback
      ..crypto = CryptoConfig(
        defaultProviderId: c.data.id,
        providers: [c.data, c.nskey, legacy],
        keyRing: c.ring,
      );
    final built = await AtClientImpl.create(_alice, 'todos', preference,
            lookUps: loopbackLookUps(),
            secondaryAddressFinder: defaultAtDirectory,
            atKeysIo: noKeysFor(_alice),
            remoteSecondary: remote,
            storage:
                InMemoryAtClientStorage(atSign: _alice, closedByClient: true))
        as AtClientImpl;
    addTearDown(built.stop);
    await built.pqBootstrap?.startupComplete;
    // NOTE: the rotation hook start-up installs reads the atServer, which
    // this fixture does not serve; no test here rotates.
    c.manager.rotateOwnNamespaceKeyIfAsked = null;
    return built;
  }

  /// A remote secondary that acknowledges every update it is sent, and
  /// refuses any other verb, naming it.
  MockRemoteSecondary acknowledging() {
    final remote = MockRemoteSecondary();
    when(() => remote.executeVerb(any())).thenAnswer((inv) async {
      final builder = inv.positionalArguments.first;
      if (builder is UpdateVerbBuilder) return 'data:1';
      throw StateError('no atServer answer for ${builder.runtimeType}');
    });
    return remote;
  }

  /// A put of a.x.todos to alice's own atSign, requiring x.todos, sent to
  /// the atServer.
  Future<bool> putRequiring(AtClientImpl client, AtKey key) =>
      client.put(key, 'memo',
          putRequestOptions: PutRequestOptions()
            ..useRemoteAtServer = true
            ..sealToNamespace = 'x.todos');

  /// The updates [remote] was sent.
  List<UpdateVerbBuilder> sentTo(MockRemoteSecondary remote) => verify(
          () => remote.executeVerb(captureAny(that: isA<UpdateVerbBuilder>())))
      .captured
      .cast<UpdateVerbBuilder>();

  test('A required namespace whose key the writer holds is sealed there',
      () async {
    final (c, _) = await background();
    final pair = await XWingKeyPair.generate();
    final kid = await _hold(c.ring, _alice, 'x.todos', pair: pair);
    wire(c);
    final key = AtKey.fromString('a.x.todos$_alice');
    expect((key.key, key.namespace), ('a.x', 'todos'),
        reason:
            'the premise: a.x.todos is read with its namespace field todos');

    final ciphertext = await write(c, key, sealTo: 'x.todos');

    expect(stamped(key)['ckNs'], 'x.todos');
    expect(stamped(key)['ns'], 'x.todos');
    final conveyance = conveyanceAt('x.todos');
    expect(conveyance.key.metadata.appMetadata!.additional!['ns'], 'x.todos',
        reason: 'the content key is sealed at x.todos');
    expect(conveyance.key.metadata.appMetadata!.additional!['nskeyKid'], kid);
    expect(store.keys.where((k) => k.contains('.__ck.todos$_alice')), isEmpty,
        reason: 'nothing is sealed under the key at todos');

    final reader = _Client(_Ring())
      ..ring.seedKeypair(_alice, 'x.todos',
          publicKey: pair.publicKeyBytes, privateKey: pair.privateKeyBytes);
    await reader.nskey.decrypt(context, conveyance.key, conveyance.value);
    final fromWire = AtKey.fromString(key.toString())
      ..metadata.appMetadata = key.metadata.appMetadata;
    expect(await reader.data.decrypt(context, fromWire, ciphertext), 'memo',
        reason: 'a client holding the x.todos private reads it');
  });

  test('A required namespace never climbs to a broader key', () async {
    final (c, _) = await background();
    final legacy = _Legacy();
    final remote = acknowledging();
    final alices = await client(c, legacy, remote, fallback: true);
    c.ring.lookedUp.clear();

    await putRequiring(alices, AtKey.fromString('a.x.todos$_alice'));

    final sent = sentTo(remote);
    expect(sent.map((b) => '${b.atKey}'), ['a.x.todos$_alice'],
        reason: 'the value alone; no content key is conveyed for it');
    expect(sent.single.value, 'legacy memo');
    expect(sent.single.atKey.metadata.appMetadata?.providerId,
        legacyCryptoProviderId);
    expect(legacy.sealed, ['memo']);
    expect(ownLookups(c.ring), ['$_alice:x.todos'],
        reason: 'todos is never looked up');
    expect(
        logs.at('WARNING').where((m) =>
            m.contains('falling back to legacy encryption') &&
            m.contains('"x.todos"')),
        hasLength(1));
  });

  test('A required namespace with no key is refused without legacy fallback',
      () async {
    final (c, _) = await background();
    final legacy = _Legacy();
    final remote = acknowledging();
    final alices = await client(c, legacy, remote, fallback: false);
    c.ring.lookedUp.clear();

    await expectLater(
        putRequiring(alices, AtKey.fromString('a.x.todos$_alice')),
        throwsA(isA<NamespaceKeyUnavailableException>()
            .having((e) => e.atSign, 'atSign', _alice)
            .having((e) => e.namespace, 'namespace', 'x.todos')));

    verifyNever(() => remote.executeVerb(any()));
    expect(legacy.sealed, isEmpty);
    expect(ownLookups(c.ring), ['$_alice:x.todos'],
        reason: 'todos is never looked up');
  });

  test('A required namespace whose private the writer does not hold is refused',
      () async {
    final (c, _) = await background();
    final kid = await _publish(c.ring, _alice, 'x.todos');
    wire(c);

    await expectLater(
        write(c, AtKey.fromString('a.x.todos$_alice'), sealTo: 'x.todos'),
        throwsA(allOf(
            isA<NskeyPrivateNotHeldException>()
                .having((e) => e.atSign, 'atSign', _alice)
                .having((e) => e.namespace, 'namespace', 'x.todos')
                .having((e) => e.nskeyKid, 'nskeyKid', kid),
            isNot(isA<NamespaceKeyUnavailableException>()))),
        reason: 'no legacy fallback takes it');

    expect(store, isEmpty);
    expect(cacheHoldsNone(c), isTrue);
  });

  test('A required namespace mints nothing', () async {
    final (c, _) = await background();
    final minted = <String>[];
    wire(c, mint: (namespace) async {
      minted.add(namespace);
      await _hold(c.ring, _alice, namespace);
      return const AtReachabilityResult(AtReachability.published);
    });
    final rotationsAsked = <String>[];
    c.manager.rotateOwnNamespaceKeyIfAsked = (namespace) async {
      rotationsAsked.add(namespace);
      await _hold(c.ring, _alice, namespace);
      return true;
    };

    await expectLater(
        write(c, AtKey.fromString('a.x.todos$_alice'), sealTo: 'x.todos'),
        throwsA(isA<NamespaceKeyUnavailableException>()
            .having((e) => e.namespace, 'namespace', 'x.todos')));

    expect(minted, isEmpty);
    expect(rotationsAsked, isEmpty,
        reason: 'the rotation hook, which can publish a generation, is never '
            'asked about a namespace with no key');
    verifyNever(
        () => atClient.ensureReachable(any(), timeout: any(named: 'timeout')));
    expect(
        await InMemoryNskeyKeyRing().currentPublic(_alice, 'x.todos'), isNull,
        reason: 'the control: an empty ring answers null');
    expect(await c.ring.currentPublic(_alice, 'x.todos'), isNull,
        reason: 'no key is published at x.todos');
    expect(store, isEmpty);
  });

  test("A required namespace the key's name does not end with is refused",
      () async {
    final (c, _) = await background();
    wire(c);
    c.ring.lookedUp.clear();

    await expectLater(
        write(c, AtKey.fromString('a.todos$_alice'), sealTo: 'x.todos'),
        throwsA(isA<ArgumentError>()
            .having((e) => e.name, 'name', 'sealToNamespace')));

    expect(c.ring.lookedUp, isEmpty);
    expect(store, isEmpty);
  });

  group('Given a notify to alice\'s own atSign through the notify path', () {
    /// A notification of [key] by alice's client over [c], whose legacy
    /// provider is [legacy], requiring x.todos, with the legacy fallback.
    Future<NotifyVerbBuilder> notify(_Client c, _Legacy legacy, AtKey key) {
      atClient = MockAtClient(
          posture:
              PqPosture.pqActive.copyWith(disallowLegacyEncryption: false));
      when(() => atClient.getCurrentAtSign()).thenReturn(_alice);
      atClient.getPreferences()
        ..namespace = 'todos'
        ..allowLegacyCryptoFallback = true
        ..crypto = CryptoConfig(
          defaultProviderId: c.data.id,
          providers: [c.data, c.nskey, legacy],
          keyRing: c.ring,
        );
      context = CryptoContext(atClient: atClient);
      wire(c);
      key.metadata.isEncrypted = true;
      return NotificationRequestTransformer(atClient).transform(
          NotificationParams.forUpdate(key,
              value: 'memo', sealToNamespace: 'x.todos'));
    }

    test(
        "A notify to the writer's own atSign requiring a namespace is sealed "
        'as a put is', () async {
      final (c, _) = await background();
      final kid = await _hold(c.ring, _alice, 'x.todos');
      final legacy = _Legacy();
      final key = AtKey.fromString('$_alice:a.x.todos$_alice');

      final builder = await notify(c, legacy, key);

      expect(builder.value, isNotNull);
      expect(builder.value, isNot(contains('memo')));
      expect(legacy.sealed, isEmpty);
      expect(stamped(key)['ckNs'], 'x.todos');
      final conveyance = conveyanceAt('x.todos');
      expect(conveyance.key.metadata.appMetadata!.additional!['ns'], 'x.todos');
      expect(conveyance.key.metadata.appMetadata!.additional!['nskeyKid'], kid);
    });

    test(
        "A notify to the writer's own atSign requiring a namespace with no key "
        'falls back as a put does', () async {
      final (c, _) = await background();
      final legacy = _Legacy();
      c.ring.lookedUp.clear();

      final builder =
          await notify(c, legacy, AtKey.fromString('$_alice:a.x.todos$_alice'));

      expect(builder.value, 'legacy memo');
      expect(legacy.sealed, ['memo']);
      expect(store, isEmpty, reason: 'nothing is sealed under the todos key');
      expect(ownLookups(c.ring), ['$_alice:x.todos'],
          reason: 'todos is never looked up');
    });
  });

  test(
      "A write to the writer's own atSign that requires no namespace is "
      'unchanged', () async {
    final (c, todos) = await background();
    await _publish(c.ring, _alice, 'x.todos');
    wire(c);
    final key = AtKey.fromString('a.x.todos$_alice');

    await write(c, key);

    expect(stamped(key)['ckNs'], 'todos');
    expect(
        conveyanceAt('todos').key.metadata.appMetadata!.additional!['nskeyKid'],
        todos);
    expect(
        store.keys.where((k) => k.contains('.__ck.x.todos$_alice')), isEmpty);
  });

  test('A required namespace that start-up seeds is waited for', () async {
    final (c, _) = await background();
    final seeding = StartUpSeeding()..seeding({'x.todos'});
    c.manager.startUpSeeding = seeding;
    wire(c);
    final key = AtKey.fromString('a.x.todos$_alice');

    final writing = write(c, key, sealTo: 'x.todos');
    expect(await _pending(writing), isTrue,
        reason: 'it waits while start-up has not published the key');
    final kid = await _hold(c.ring, _alice, 'x.todos');
    expect(await _pending(writing), isTrue,
        reason: 'and until the seeding step has finished');
    seeding.finish();
    await _atOnce(writing);

    expect(stamped(key)['ckNs'], 'x.todos');
    expect(
        conveyanceAt('x.todos')
            .key
            .metadata
            .appMetadata!
            .additional!['nskeyKid'],
        kid);
  });

  test(
      'A required namespace that start-up fails to seed ends the wait with its '
      'reason', () async {
    final (c, _) = await background();
    final seeding = StartUpSeeding()..seeding({'x.todos'});
    c.manager.startUpSeeding = seeding;
    wire(c);
    final writing =
        write(c, AtKey.fromString('a.x.todos$_alice'), sealTo: 'x.todos');
    expect(await _pending(writing), isTrue,
        reason: 'the premise: it waits for start-up to seed x.todos');

    seeding.failed('x.todos', 'the mint lock is held elsewhere');
    seeding.finish();

    await expectLater(
        _atOnce(writing),
        throwsA(isA<NamespaceKeyUnavailableException>()
            .having((e) => e.atSign, 'atSign', _alice)
            .having((e) => e.namespace, 'namespace', 'x.todos')
            .having((e) => e.message, 'message',
                contains('the mint lock is held elsewhere'))));
    expect(store, isEmpty);
  });

  test('The wait for a required namespace is bounded',
      timeout: const Timeout(Duration(seconds: 10)), () async {
    expect(StartUpSeeding.wait, const Duration(seconds: 30));
    StartUpSeeding.wait = const Duration(milliseconds: 200);
    final (c, _) = await background();
    c.manager.startUpSeeding = StartUpSeeding()..seeding({'x.todos'});
    wire(c);
    final writing =
        write(c, AtKey.fromString('a.x.todos$_alice'), sealTo: 'x.todos');
    expect(await _pending(writing), isTrue,
        reason: 'the premise: it waits for start-up to seed x.todos');

    await expectLater(
        writing,
        throwsA(isA<NamespaceKeyUnavailableException>()
            .having((e) => e.namespace, 'namespace', 'x.todos')
            .having((e) => e.message, 'message',
                contains('start-up has not yet published'))));
    expect(store, isEmpty);
  });

  test(
      'A required namespace that start-up does not seed waits only for '
      'start-up to say what it seeds', () async {
    final (c, _) = await background();
    final seeding = StartUpSeeding();
    c.manager.startUpSeeding = seeding;
    final legacy = _Legacy();
    final remote = acknowledging();
    final alices = await client(c, legacy, remote, fallback: true);
    c.ring.lookedUp.clear();

    final putting = putRequiring(alices, AtKey.fromString('a.x.todos$_alice'));
    expect(await _pending(putting), isTrue,
        reason: 'it waits for start-up to say what it seeds');
    seeding.seeding({'todos'});
    await _atOnce(putting);

    expect(seeding.isFinished, isFalse,
        reason: "the put completed with start-up's seeding step unfinished");
    final sent = sentTo(remote);
    expect(sent.map((b) => '${b.atKey}'), ['a.x.todos$_alice']);
    expect(sent.single.value, 'legacy memo');
    expect(legacy.sealed, ['memo']);
    expect(ownLookups(c.ring), ['$_alice:x.todos'],
        reason: 'todos is never looked up');
  });

  group('Beyond the scenarios', () {
    /// The kid of the namespace key the one content key conveyed at x.todos
    /// was sealed to.
    String? sealedAtXTodos() => conveyanceAt('x.todos')
        .key
        .metadata
        .appMetadata!
        .additional!['nskeyKid'] as String?;

    test(
        'after a rotation, a required namespace is looked up again at exactly '
        'that namespace, whatever a walk remembers missing there', () async {
      final (c, todos) = await background();
      expect(await c.manager.resolver.resolve(_alice, 'x.todos'),
          isA<ResolvedNskey>().having((k) => k.namespace, 'namespace', 'todos'),
          reason: 'the premise: a walk found nothing at x.todos, and '
              'remembers that');
      await _hold(c.ring, _alice, 'x.todos');
      String? rotated;
      c.manager.rotateOwnNamespaceKeyIfAsked = (namespace) async {
        rotated = await _hold(c.ring, _alice, namespace);
        return true;
      };
      wire(c);
      final key = AtKey.fromString('a.x.todos$_alice');

      await write(c, key, sealTo: 'x.todos');

      expect(rotated, isNotNull, reason: 'the premise: the rotation ran');
      expect(sealedAtXTodos(), rotated,
          reason: 'sealed to the generation the rotation published');
      expect(sealedAtXTodos(), isNot(todos));
      expect(stamped(key)['ckNs'], 'x.todos');
      expect(c.cache.currentNskeyKid(_alice, 'x.todos'), rotated,
          reason: 'the content key is recorded against the generation it was '
              'sealed to');

      c.manager.rotateOwnNamespaceKeyIfAsked = (_) async => false;
      final next = AtKey.fromString('b.x.todos$_alice');
      await write(c, next, sealTo: 'x.todos');

      expect(store.keys.where((k) => k.contains('.__ck.x.todos$_alice')),
          hasLength(1),
          reason: 'the next write reuses that content key rather than '
              'cutting another');
      expect(stamped(next)['ckKid'], stamped(key)['ckKid']);
    });

    test(
        'a required namespace whose private is not held is refused before the '
        'rotation hook is asked', () async {
      final (c, _) = await background();
      final kid = await _publish(c.ring, _alice, 'x.todos');
      final rotationsAsked = <String>[];
      c.manager.rotateOwnNamespaceKeyIfAsked = (namespace) async {
        rotationsAsked.add(namespace);
        return true;
      };
      wire(c);

      await expectLater(
          write(c, AtKey.fromString('a.x.todos$_alice'), sealTo: 'x.todos'),
          throwsA(isA<NskeyPrivateNotHeldException>()
              .having((e) => e.namespace, 'namespace', 'x.todos')
              .having((e) => e.nskeyKid, 'nskeyKid', kid)));

      expect(rotationsAsked, isEmpty);
      expect(store, isEmpty);
    });

    test(
        "a key published as start-up's step finishes during the first lookup "
        'is found by a second look', () async {
      final ring = _HeldRing();
      final c = _Client(ring);
      await _hold(ring, _alice, 'todos');
      final seeding = StartUpSeeding()..seeding({'x.todos'});
      c.manager.startUpSeeding = seeding;
      wire(c);
      final hold = Completer<void>();
      ring.hold = hold;
      final key = AtKey.fromString('a.x.todos$_alice');

      final writing = write(c, key, sealTo: 'x.todos');
      await ring.reached.future;
      expect(ring.lookedUp, ['$_alice:x.todos'],
          reason: 'the premise: the first lookup has read nothing there');
      final kid = await _hold(ring, _alice, 'x.todos');
      seeding.finish();
      hold.complete();
      await _atOnce(writing);

      expect(stamped(key)['ckNs'], 'x.todos');
      expect(sealedAtXTodos(), kid);
    });

    test(
        'a required namespace whose key is found does not wait for start-up '
        'seeding exactly that namespace', () async {
      final (c, _) = await background();
      final kid = await _hold(c.ring, _alice, 'x.todos');
      final seeding = StartUpSeeding()..seeding({'x.todos'});
      c.manager.startUpSeeding = seeding;
      wire(c);
      final key = AtKey.fromString('a.x.todos$_alice');

      await _atOnce(write(c, key, sealTo: 'x.todos'));

      expect(seeding.isFinished, isFalse);
      expect(sealedAtXTodos(), kid);
    });

    Matcher refusedSaying(Matcher message) =>
        throwsA(isA<NamespaceKeyUnavailableException>()
            .having((e) => e.atSign, 'atSign', _alice)
            .having((e) => e.namespace, 'namespace', 'x.todos')
            .having((e) => e.message, 'message', message));

    test(
        "after start-up's step finished with a failure at the required "
        'namespace, the refusal carries the reason', () async {
      final (c, _) = await background();
      c.manager.startUpSeeding = StartUpSeeding()
        ..seeding({'x.todos'})
        ..failed('x.todos', 'the mint lock is held elsewhere')
        ..finish();
      wire(c);

      await expectLater(
          _atOnce(write(c, AtKey.fromString('a.x.todos$_alice'),
              sealTo: 'x.todos')),
          refusedSaying(contains('the mint lock is held elsewhere')));
    });

    test(
        'when start-up says it seeds only todos and has recorded a failure at '
        'the required namespace, the refusal carries the reason', () async {
      final (c, _) = await background();
      final seeding = StartUpSeeding()
        ..seeding({'todos'})
        ..failed('x.todos', 'the grants could not be read');
      c.manager.startUpSeeding = seeding;
      wire(c);

      await expectLater(
          _atOnce(write(c, AtKey.fromString('a.x.todos$_alice'),
              sealTo: 'x.todos')),
          refusedSaying(contains('the grants could not be read')));
      expect(seeding.isFinished, isFalse,
          reason: 'the premise: decided while start-up was still seeding');
    });

    test(
        'a wait that runs out before start-up says what it seeds is refused '
        'saying start-up had not said, not that it has not published',
        timeout: const Timeout(Duration(seconds: 10)), () async {
      StartUpSeeding.wait = const Duration(milliseconds: 200);
      final (c, _) = await background();
      c.manager.startUpSeeding = StartUpSeeding();
      wire(c);

      await expectLater(
          write(c, AtKey.fromString('a.x.todos$_alice'), sealTo: 'x.todos'),
          refusedSaying(allOf(
              contains('had not said which namespaces it publishes'),
              isNot(contains('not yet published')))));
    });

    test('a required namespace spelt in another case is stamped folded',
        () async {
      final (c, _) = await background();
      final kid = await _hold(c.ring, _alice, 'x.todos');
      wire(c);
      final key = AtKey.fromString('a.x.todos$_alice');

      await write(c, key, sealTo: 'X.Todos');

      expect(stamped(key)['ns'], 'x.todos');
      expect(stamped(key)['ckNs'], 'x.todos');
      expect(sealedAtXTodos(), kid);
    });

    test(
        'a put through the client conveys the content key at x.todos, then '
        'writes the value stamped there', () async {
      final (c, _) = await background();
      final kid = await _hold(c.ring, _alice, 'x.todos');
      final legacy = _Legacy();
      final remote = acknowledging();
      final alices = await client(c, legacy, remote, fallback: true);

      await putRequiring(alices, AtKey.fromString('a.x.todos$_alice'));

      final sent = sentTo(remote);
      expect(
          sent.map((b) => '${b.atKey}'),
          [
            matches(RegExp(r'^[^.]+\.__ck\.x\.todos@alice$')),
            'a.x.todos$_alice'
          ],
          reason: 'the conveyance first, then the value');
      expect(
          sent.first.atKey.metadata.appMetadata?.additional?['nskeyKid'], kid);
      final value = sent.last;
      expect(value.atKey.metadata.appMetadata?.providerId,
          symmetricAesGcmCryptoProviderId);
      expect(value.atKey.metadata.appMetadata?.additional?['ckNs'], 'x.todos');
      expect(value.value, isNot(contains('memo')));
      expect(legacy.sealed, isEmpty);
    });

    test(
        'a notification sent through the notification service with no key at '
        'the required namespace falls back to legacy', () async {
      final (c, _) = await background();
      final legacy = _Legacy();
      final remote = acknowledging();
      final commands = <String>[];
      when(() => remote.executeCommand(any(), auth: any(named: 'auth')))
          .thenAnswer((inv) async {
        final command = inv.positionalArguments.first as String;
        commands.add(command);
        if (command.startsWith('notify:')) return 'data:ok';
        throw StateError('no atServer answer for $command');
      });
      final alices = await client(c, legacy, remote, fallback: true);
      final service = await NotificationServiceImpl.create(alices,
              monitor: _QuietMonitor(),
              secondaryAddressFinder: defaultAtDirectory)
          as NotificationServiceImpl;
      c.ring.lookedUp.clear();

      await service.send(
          to: _alice.toAtsign(),
          idAndNamespace: 'a.x.todos',
          body: 'memo',
          sealToNamespace: 'x.todos');

      final notify = commands.where((c) => c.startsWith('notify:')).single;
      expect(notify, contains('legacy memo'));
      expect(
          logs.at('WARNING').where((m) => m.startsWith(
              'falling back to legacy encryption for the notification of '
              'a.x.todos:')),
          hasLength(1),
          reason: "the notification service's own fallback, which names the "
              'whole id and namespace');
      expect(legacy.sealed, ['memo']);
      verifyNever(() => remote.executeVerb(any()));
      expect(ownLookups(c.ring), ['$_alice:x.todos']);
    });

    test(
        'an own write whose owner is spelt in another case from the current '
        'atSign asks the rotation policy once', () async {
      when(() => atClient.getCurrentAtSign()).thenReturn('@Alice');
      final (c, todos) = await background();
      final rotationsAsked = <String>[];
      c.manager.rotateOwnNamespaceKeyIfAsked = (namespace) async {
        rotationsAsked.add(namespace);
        return false;
      };
      wire(c);
      final key = AtKey.fromString('a.todos$_alice');
      expect((key.sharedBy, atClient.getCurrentAtSign()), (_alice, '@Alice'),
          reason: 'the premise: the owner and the current atSign differ only '
              'in case');

      await write(c, key);

      expect(rotationsAsked, ['todos']);
      expect(stamped(key)['ckNs'], 'todos');
      expect(
          store.values.single.key.metadata.appMetadata!.additional!['nskeyKid'],
          todos);
    });
  });
}
