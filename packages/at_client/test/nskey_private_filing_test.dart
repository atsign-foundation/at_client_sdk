import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:at_auth/at_auth.dart';
import 'package:at_commons/at_commons.dart' show AtBytes, StoppedException;
import 'package:at_commons/atsign.dart' show Atsign, AtsignString;
import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/src/crypto/nskey/nskey_key_ring.dart'
    show NskeyAdvertisement, NskeySeed;
import 'package:at_client/src/crypto/nskey/nskey_private_filing.dart';
import 'package:test/test.dart';

import 'test_utils/nskey_generation.dart';
import 'test_utils/rerunning_at_keys_io.dart';
import 'test_utils/unsavable_at_keys_io.dart';

/// Moving an arriving nskey private out of the transit buffer and into AtKeys.
void main() {
  const atSign = '@alice';
  const namespace = 'app_1.my_apps';

  // NOTE: an X-Wing seed's length. Nothing is published to name a KEM in
  // most tests here, so the seed's length is what names it.
  final privateBytes = Uint8List.fromList(List<int>.generate(32, (i) => i));

  Future<(InMemoryAtKeysIo, NskeyPrivateFiling)> filing() async {
    final io = InMemoryAtKeysIo();
    await io.write(atSign, AtKeys());
    return (io, NskeyPrivateFiling(keysIo: io, atSign: atSign));
  }

  Secret nskeySecret(({String kid, Uint8List seed}) generation, {String? ns}) =>
      Secret(
        namespace: ns ?? namespace,
        name: '${NskeyPrivateFiling.secretNamePrefix}${generation.kid}',
        value: base64Encode(generation.seed),
      );

  test('an arriving private is filed into AtKeys, keyed by namespace and kid',
      () async {
    final (io, filer) = await filing();
    final generation = await nskeyGeneration();

    expect(await filer.file(nskeySecret(generation)), isTrue);

    final keys = await io.read(atSign);
    final material = keys.getAtSignKey(
        NskeyPrivateFiling.keyIdFor(namespace, generation.kid),
        CryptographicMaterialRole.privateDecapsulation);
    expect(material, isNotNull,
        reason: 'this is the only copy that survives a restart — the transit '
            'store is in-memory by design');
    expect(material!.bytes.bytes, generation.seed);
    expect(material.algorithm, CryptographicMaterialAlgorithm.xWing);
  });

  test(
      'Given a key store that cannot save, when a private is filed through '
      'the public file and store, then both return false', () async {
    final io = UnsavableAtKeysIo();
    await io.write(atSign, AtKeys());
    final filer = NskeyPrivateFiling(keysIo: io, atSign: atSign);
    final generation = await nskeyGeneration();

    expect(await filer.file(nskeySecret(generation)), isFalse);
    expect(
        await filer.store(
            namespace: namespace,
            nskeyKid: generation.kid,
            seed: NskeySeed(generation.seed)),
        isFalse);
    expect(io.updates, 2, reason: 'the premise: both reached the save');
  });

  test(
      'Given a value that is not base64, when it arrives as an nskey private, '
      'then it is refused rather than thrown', () async {
    final (io, filer) = await filing();

    await filer.fileArrived(Secret(
        namespace: namespace,
        name: '${NskeyPrivateFiling.secretNamePrefix}0123456789abcdef',
        value: 'not base64!'));

    expect((await io.read(atSign)).keys, isEmpty);
  });

  test('a private for a namespace spelt in capitals is filed under it folded',
      () async {
    final (io, filer) = await filing();
    final generation = await nskeyGeneration();

    expect(
        await filer.file(nskeySecret(generation, ns: 'App_1.My_Apps')), isTrue);

    final keys = await io.read(atSign);
    expect(keys.atSignKeys.map((m) => m.keyId),
        contains('nskey.app_1.my_apps.${generation.kid}'));
  });

  test(
      'a private an earlier release filed under its namespace in capitals is '
      'read under the namespace folded', () async {
    final io = InMemoryAtKeysIo();
    final generation = await nskeyGeneration();
    await io.write(
        atSign,
        AtKeys()
          ..addKey(CryptographicMaterial(
            keyId: 'nskey.App_1.My_Apps.${generation.kid}',
            role: CryptographicMaterialRole.privateDecapsulation,
            algorithm: CryptographicMaterialAlgorithm.xWing,
            bytes: AtBytes(generation.seed),
            createdAt: DateTime.now().toUtc(),
          )));
    final filer = NskeyPrivateFiling(keysIo: io, atSign: atSign);

    expect(await filer.read(namespace, generation.kid), isNotNull);
    expect(await filer.readSeed(namespace, generation.kid), isNotNull);
    expect((await filer.filedFor(namespace)).map((f) => f.nskeyKid),
        [generation.kid]);
  });

  test(
      'a seed another writer files while the update runs again is reported '
      'as already filed', () async {
    final io = RerunningAtKeysIo();
    await io.write(atSign, AtKeys(atsign: atSign.toAtsign()));
    final filer = NskeyPrivateFiling(keysIo: io, atSign: atSign);
    final announced = <Object>[];
    filer.privatesFiled.listen(announced.add);
    final generation = await nskeyGeneration();
    var otherWrote = false;
    io
      ..rerunning = true
      ..between = (_) async {
        if (otherWrote) return;
        otherWrote = true;
        await NskeyPrivateFiling(keysIo: io, atSign: atSign).store(
            namespace: namespace,
            nskeyKid: generation.kid,
            seed: NskeySeed(generation.seed));
      };

    final filed = await filer.store(
        namespace: namespace,
        nskeyKid: generation.kid,
        seed: NskeySeed(generation.seed));
    await pumpEventQueue();

    expect(otherWrote, isTrue);
    expect(await filer.readSeed(namespace, generation.kid), isNotNull,
        reason: 'the other writer filed it');
    expect(filed, isFalse, reason: 'this filing wrote nothing');
    expect(announced, isEmpty);
  });

  test(
      'a rotation owed is reported only when the last run of the update holds '
      'the private', () async {
    final io = RerunningAtKeysIo();
    await io.write(atSign, AtKeys(atsign: atSign.toAtsign()));
    final filer = NskeyPrivateFiling(keysIo: io, atSign: atSign);
    final generation = await nskeyGeneration();
    await filer.store(
        namespace: namespace,
        nskeyKid: generation.kid,
        seed: NskeySeed(generation.seed));
    var otherWrote = false;
    io
      ..rerunning = true
      ..between = (_) async {
        if (otherWrote) return;
        otherWrote = true;
        await io.flush(atSign.toAtsign(), AtKeys(atsign: atSign.toAtsign()));
      };

    final owed = await filer.markRotationOwed(
        namespace, [generation.kid], DateTime.utc(2026, 11, 18));

    expect(otherWrote, isTrue,
        reason: 'the control: the first run held the private and marked it');
    expect(await filer.readSeed(namespace, generation.kid), isNull,
        reason: 'the other writer left a keyfile without the private');
    expect(owed, isFalse,
        reason: 'the last run held no private to owe a rotation for');
    expect(await filer.rotationOwed(namespace, [generation.kid]), isFalse);
  });

  test('the same kid in two namespaces files as two keys', () async {
    final (io, filer) = await filing();
    final generation = await nskeyGeneration();

    await filer.file(nskeySecret(generation));
    await filer.file(nskeySecret(generation, ns: 'other'));

    final keys = await io.read(atSign);
    expect(
        keys.getAtSignKey(
            NskeyPrivateFiling.keyIdFor(namespace, generation.kid),
            CryptographicMaterialRole.privateDecapsulation),
        isNotNull);
    expect(
        keys.getAtSignKey(NskeyPrivateFiling.keyIdFor('other', generation.kid),
            CryptographicMaterialRole.privateDecapsulation),
        isNotNull,
        reason: 'kids are truncated hashes and are not unique across '
            'namespaces, so keying on the kid alone would let one namespace '
            'private silently displace another');
  });

  test('a re-delivered private is not filed twice', () async {
    final (_, filer) = await filing();
    final generation = await nskeyGeneration();

    expect(await filer.file(nskeySecret(generation)), isTrue);
    expect(await filer.file(nskeySecret(generation)), isFalse,
        reason: 'the substrate converges by re-sending, so arrival has to be '
            'idempotent — AtKeys.addKey rejects a duplicate outright');
  });

  test('with nothing published, a seed is filed under the KEM its length names',
      () async {
    final (io, filer) = await filing();
    final earlier = await nskeyGeneration(SecretSharingAlgos.mlKem1024);

    expect(await filer.file(nskeySecret(earlier)), isTrue);

    final material = (await io.read(atSign)).getAtSignKey(
        NskeyPrivateFiling.keyIdFor(namespace, earlier.kid),
        CryptographicMaterialRole.privateDecapsulation);
    expect(material!.algorithm, CryptographicMaterialAlgorithm.mlKem1024,
        reason: 'an earlier generation is no longer published, and filing its '
            'ML-KEM-1024 seed as X-Wing leaves it unopenable');
  });

  test('with nothing published, a seed of no KEM\'s length is refused',
      () async {
    final (io, filer) = await filing();

    expect(
        await filer.file(Secret(
            namespace: namespace,
            name: '${NskeyPrivateFiling.secretNamePrefix}kid-odd',
            value: base64Encode(Uint8List(48)))),
        isFalse,
        reason: 'no KEM this build has could expand it, so a namespace it '
            'claims to open would read as corrupt data instead');
    expect((await io.read(atSign)).keys, isEmpty);
  });

  test('a private with no kid in its name is refused', () async {
    final (io, filer) = await filing();

    expect(
        await filer.file(Secret(
            namespace: namespace,
            name: NskeyPrivateFiling.secretNamePrefix,
            value: base64Encode(privateBytes))),
        isFalse,
        reason: 'without a kid there is no way to tell which generation it '
            'opens, and filing it under a guess would be worse than refusing');
    expect((await io.read(atSign)).keys, isEmpty);
  });

  test('a private that does not derive the published public half is refused',
      () async {
    final real = await XWingKeyPair.generate();
    final other = await XWingKeyPair.generate();
    final io = InMemoryAtKeysIo();
    await io.write(atSign, AtKeys());
    final filer = NskeyPrivateFiling(
      keysIo: io,
      atSign: atSign,
      publishedGeneration: (_, __) async => NskeyAdvertisement.single(
        publicKey: real.publicKeyBytes,
        alg: SecretSharingAlgos.xWing,
        suites: SecretSharingAlgos.openableSuitesFor(SecretSharingAlgos.xWing),
      ),
    );

    expect(
        await filer.file(Secret(
            namespace: namespace,
            name: '${NskeyPrivateFiling.secretNamePrefix}kid-x',
            value: base64Encode(other.privateKeyBytes))),
        isFalse,
        reason: 'filing it would leave this client believing it can open a '
            'namespace it cannot, and the failure would surface later on data '
            'as corruption rather than as a bad key');
    expect((await io.read(atSign)).keys, isEmpty);
  });

  test('a stop while the published half is fetched files nothing', () async {
    final real = await XWingKeyPair.generate();
    final io = InMemoryAtKeysIo();
    await io.write(atSign, AtKeys());
    final filer = NskeyPrivateFiling(
      keysIo: io,
      atSign: atSign,
      publishedGeneration: (_, __) async =>
          throw StoppedException('the lookup for $atSign has been stopped'),
    );

    await expectLater(
        filer.file(Secret(
            namespace: namespace,
            name: '${NskeyPrivateFiling.secretNamePrefix}kid-x',
            value: base64Encode(real.privateKeyBytes))),
        throwsA(isA<StoppedException>()),
        reason: 'nothing published to compare against reads as a pass, so a '
            'stop taken for "nothing published" files a private unchecked');
    expect((await io.read(atSign)).keys, isEmpty);
  });

  test('the matching private is accepted', () async {
    final real = await XWingKeyPair.generate();
    final io = InMemoryAtKeysIo();
    await io.write(atSign, AtKeys());
    final filer = NskeyPrivateFiling(
      keysIo: io,
      atSign: atSign,
      publishedGeneration: (_, __) async => NskeyAdvertisement.single(
        publicKey: real.publicKeyBytes,
        alg: SecretSharingAlgos.xWing,
        suites: SecretSharingAlgos.openableSuitesFor(SecretSharingAlgos.xWing),
      ),
    );

    expect(
        await filer.file(Secret(
            namespace: namespace,
            name: '${NskeyPrivateFiling.secretNamePrefix}kid-x',
            value: base64Encode(real.privateKeyBytes))),
        isTrue,
        reason: 'an X-Wing secret key is its seed, so the public half derives '
            'from it exactly — the check is precise, not heuristic');
  });

  test('the correspondence check follows the advertised KEM, not X-Wing',
      () async {
    // NOTE: the only arm advertising something other than X-Wing, so it is the
    // only one that can tell "derived through the advertised KEM" apart from
    // "derived through X-Wing".
    final mlKem = SecretSharingAlgos.kemFor(SecretSharingAlgos.mlKem1024)!;
    final seed = mlKem.newSeed();
    final pair = await mlKem.keyPairFromSeed(seed);

    final io = InMemoryAtKeysIo();
    await io.write(atSign, AtKeys());
    final filer = NskeyPrivateFiling(
      keysIo: io,
      atSign: atSign,
      publishedGeneration: (_, __) async => NskeyAdvertisement.single(
        publicKey: pair.publicKey,
        alg: SecretSharingAlgos.mlKem1024,
        suites:
            SecretSharingAlgos.openableSuitesFor(SecretSharingAlgos.mlKem1024),
      ),
    );

    expect(
        await filer.file(Secret(
            namespace: namespace,
            name: '${NskeyPrivateFiling.secretNamePrefix}kid-mlkem',
            value: base64Encode(seed))),
        isTrue,
        reason: 'the advertisement names ml-kem-1024, so the arriving seed '
            'must be re-derived through THAT KEM. A seed carries no algorithm '
            'of its own, so the advertisement is the only thing that can say '
            'which one, and assuming X-Wing would reject a correct private');
  });

  test('only nskey privates are filed; other secrets pass through', () async {
    final (io, filer) = await filing();
    final generation = await nskeyGeneration();

    expect(
        await filer.filePending([
          Secret(namespace: namespace, name: 'an-app-token', value: 'v'),
          nskeySecret(generation),
        ]),
        1);

    final keys = await io.read(atSign);
    expect(keys.keys, hasLength(1),
        reason: 'the substrate carries opaque secrets and this only claims its '
            'own — an app secret is none of the crypto layer\'s business');
    expect(
        keys.getAtSignKey(
            NskeyPrivateFiling.keyIdFor(namespace, generation.kid),
            CryptographicMaterialRole.privateDecapsulation),
        isNotNull);
  });

  test('every conveyed generation is filed, not just the newest', () async {
    final (io, filer) = await filing();

    expect(
        await filer.filePending([
          nskeySecret(await nskeyGeneration()),
          nskeySecret(await nskeyGeneration())
        ]),
        2,
        reason: 'data written under a superseded key is still readable, and '
            'only its own private opens it — a client given the current '
            'generation alone could read nothing written before the last '
            'rotation');
    expect((await filer.readAllWhere((ns) => ns == namespace))[namespace],
        hasLength(2));
  });

  test('re-draining the same store files nothing twice', () async {
    final (_, filer) = await filing();
    final held = [nskeySecret(await nskeyGeneration())];

    expect(await filer.filePending(held), 1);
    expect(await filer.filePending(held), 0,
        reason: 'the substrate converges by re-sending, so the same secret is '
            'drained at every start; filing is idempotent on the keyfile');
  });

  test('what is stored is the seed; read() expands, readSeed() does not',
      () async {
    // NOTE: under X-Wing a seed and a secret key are the same bytes, so ML-KEM
    // is the only arm where the two forms differ.
    final kem = SecretSharingAlgos.kemFor(SecretSharingAlgos.mlKem1024)!;
    final seed = NskeySeed(kem.newSeed());
    final pair = await kem.keyPairFromSeed(seed.bytes);
    final (_, filer) = await filing();
    await filer.store(
        namespace: namespace,
        nskeyKid: 'kid-mlkem',
        seed: seed,
        keyAlgo: SecretSharingAlgos.mlKem1024);

    final readBack = await filer.readSeed(namespace, 'kid-mlkem');
    expect(readBack!.bytes, seed.bytes,
        reason: 'readSeed is the conveyable durable form, byte-identical to '
            'what was stored');

    final expanded = await filer.read(namespace, 'kid-mlkem');
    expect(expanded!.bytes, pair.secretKey,
        reason: 'read() answers with the expanded decapsulation key, ready '
            'for pqOpen');
    expect(expanded.bytes, isNot(seed.bytes),
        reason: 'under ML-KEM the two forms differ — the distinction the '
            'NskeySeed/NskeyDecapsulationKey types exist to keep');
  });

  Future<NskeyPrivateFiling> filedUnder(
      CryptographicMaterialAlgorithm algorithm, Uint8List seed) async {
    final keys = AtKeys()
      ..addKey(CryptographicMaterial(
        keyId: NskeyPrivateFiling.keyIdFor(namespace, 'kid-mislabelled'),
        role: CryptographicMaterialRole.privateDecapsulation,
        algorithm: algorithm,
        bytes: AtBytes(seed),
        createdAt: DateTime.now().toUtc(),
      ));
    final io = InMemoryAtKeysIo();
    await io.write(atSign, keys);
    return NskeyPrivateFiling(keysIo: io, atSign: atSign);
  }

  group('an ML-KEM-1024 seed filed under the X-Wing label', () {
    final kem = SecretSharingAlgos.kemFor(SecretSharingAlgos.mlKem1024)!;
    late Uint8List seed;
    late NskeyPrivateFiling filer;

    setUp(() async {
      seed = kem.newSeed();
      filer = await filedUnder(CryptographicMaterialAlgorithm.xWing, seed);
    });

    test('opens under ML-KEM-1024', () async {
      final expanded = await filer.read(namespace, 'kid-mislabelled');

      expect(expanded?.bytes, (await kem.keyPairFromSeed(seed)).secretKey,
          reason: 'at_client 3.15.0-rc1 to rc5 filed a seed nothing '
              'published named as X-Wing whatever its length, and a keyfile '
              'refuses to relabel a material, so its length has to decide');
    });

    test('is reported as ML-KEM-1024', () async {
      final filed = await filer.filedFor(namespace);

      expect(filed.single.keyAlgo, SecretSharingAlgos.mlKem1024,
          reason: 'a caller expands what this reports under the KEM it names, '
              'and X-Wing refuses a 64-byte seed');
    });
  });

  test(
      'a seed filed under a KEM this build lacks is not read, whatever its '
      'length', () async {
    final filer = await filedUnder(CryptographicMaterialAlgorithm.mlKem768,
        SecretSharingAlgos.kemFor(SecretSharingAlgos.mlKem1024)!.newSeed());

    expect(await filer.read(namespace, 'kid-mislabelled'), isNull,
        reason: 'an ML-KEM-768 seed is 64 bytes too, and expanding it under '
            'ML-KEM-1024 yields a key that opens nothing');
    expect(await filer.filedFor(namespace), isEmpty);
  });

  group('Given the namespaces a filing lists as held', () {
    test(
        'when the keyfile cannot be read, then each call in the next 10 '
        'seconds throws the read\'s error, from that one read', () async {
      final io = _CountingUnreadableKeysIo();
      final filer = NskeyPrivateFiling(keysIo: io, atSign: atSign);

      await expectLater(
          filer.filedNamespaces(), throwsA(isA<AtKeysParseException>()));
      await expectLater(
          filer.filedNamespaces(), throwsA(isA<AtKeysParseException>()));

      expect(io.reads, 1);
    });

    test('a read is kept for a minute, and a failed one for 10 seconds', () {
      final filer =
          NskeyPrivateFiling(keysIo: InMemoryAtKeysIo(), atSign: atSign);

      expect(filer.namespacesReadEvery, const Duration(minutes: 1));
      expect(filer.namespacesRetryEvery, const Duration(seconds: 10));
    });

    test(
        'when a failed read\'s window has passed, then the next call reads the '
        'keyfile again', () async {
      final io = _CountingUnreadableKeysIo();
      final filer = NskeyPrivateFiling(
          keysIo: io, atSign: atSign, namespacesRetryEvery: Duration.zero);

      await expectLater(
          filer.filedNamespaces(), throwsA(isA<AtKeysParseException>()));
      await expectLater(
          filer.filedNamespaces(), throwsA(isA<AtKeysParseException>()));

      expect(io.reads, 2);
    });

    test('when there is no keyfile, then it lists nothing', () async {
      final filer =
          NskeyPrivateFiling(keysIo: InMemoryAtKeysIo(), atSign: atSign);

      expect(await filer.filedNamespaces(), isEmpty);
    });

    test(
        'when another process files a private on the same keyfile, then it is '
        'listed once the window has passed', () async {
      final io = InMemoryAtKeysIo();
      await io.write(atSign, AtKeys());
      final here = NskeyPrivateFiling(
          keysIo: io, atSign: atSign, namespacesReadEvery: Duration.zero);
      final there = NskeyPrivateFiling(keysIo: io, atSign: atSign);
      expect(await here.filedNamespaces(), isEmpty);

      expect(
          await there.store(
              namespace: 'todos.demos',
              nskeyKid: 'kid1',
              seed: NskeySeed(privateBytes)),
          isTrue);

      expect(await here.filedNamespaces(), contains('todos.demos'));
    });

    test(
        'when this filing finds a private already filed, then it is listed at '
        'once', () async {
      final io = InMemoryAtKeysIo();
      await io.write(atSign, AtKeys());
      final here = NskeyPrivateFiling(keysIo: io, atSign: atSign);
      final there = NskeyPrivateFiling(keysIo: io, atSign: atSign);
      expect(await here.filedNamespaces(), isEmpty);
      await there.store(
          namespace: 'todos.demos',
          nskeyKid: 'kid1',
          seed: NskeySeed(privateBytes));

      expect(
          await here.store(
              namespace: 'todos.demos',
              nskeyKid: 'kid1',
              seed: NskeySeed(privateBytes)),
          isFalse);

      expect(await here.filedNamespaces(), contains('todos.demos'));
    });

    test(
        'when a second call arrives while the first read of the keyfile is in '
        'flight, then both list what it holds, from that one read', () async {
      final io = _HeldKeysIo();
      await io.write(atSign, AtKeys());
      await NskeyPrivateFiling(keysIo: io, atSign: atSign).store(
          namespace: 'todos.demos',
          nskeyKid: 'kid1',
          seed: NskeySeed(privateBytes));
      final here = NskeyPrivateFiling(keysIo: io, atSign: atSign);
      io
        ..held = Completer<void>()
        ..reads = 0;

      final first = here.filedNamespaces();
      final second = here.filedNamespaces();
      io.held!.complete();

      expect(await second, contains('todos.demos'));
      expect(await first, contains('todos.demos'));
      expect(io.reads, 1);
    });

    test('when the client stops as the keyfile is read, then it says so',
        () async {
      final filer =
          NskeyPrivateFiling(keysIo: _StoppedKeysIo(), atSign: atSign);

      await expectLater(
          filer.filedNamespaces(), throwsA(isA<StoppedException>()));
    });
  });

  group('a key source that cannot be read is not an empty one', () {
    test('a source holding nothing yet reads as a genuine absence', () async {
      final filing =
          NskeyPrivateFiling(keysIo: InMemoryAtKeysIo(), atSign: atSign);

      expect(await filing.read(namespace, 'kid1'), isNull);
      expect(await filing.readSeed(namespace, 'kid1'), isNull);
      expect(await filing.readAll(), isEmpty);
      expect(await filing.readAllWhere((_) => true), isEmpty);
    });

    test('a readable source missing that entry also reads as absence',
        () async {
      final io = InMemoryAtKeysIo();
      await io.write(atSign, AtKeys());
      final filing = NskeyPrivateFiling(keysIo: io, atSign: atSign);

      expect(await filing.read(namespace, 'kid1'), isNull);
      expect(await filing.readSeed(namespace, 'kid1'), isNull);
      expect(await filing.readAll(), isEmpty);
      expect(await filing.readAllWhere((_) => true), isEmpty);
    });

    test('an unreadable source is raised, not reported as absence', () async {
      final filing =
          NskeyPrivateFiling(keysIo: _UnreadableKeysIo(), atSign: atSign);

      await expectLater(
          filing.read(namespace, 'kid1'), throwsA(isA<AtKeysParseException>()));
      await expectLater(filing.readSeed(namespace, 'kid1'),
          throwsA(isA<AtKeysParseException>()));
      await expectLater(filing.readAllWhere((_) => true),
          throwsA(isA<AtKeysParseException>()));
    });

    test('readAll alone tolerates it, because a client is built through it',
        () async {
      // NOTE: readAll alone tolerates an unreadable source, because its caller
      // runs during client construction, where raising would leave the client
      // unbuildable.
      final filing =
          NskeyPrivateFiling(keysIo: _UnreadableKeysIo(), atSign: atSign);

      expect(await filing.readAll(), isEmpty);
    });
  });
}

/// A keyfile that cannot be read, counting how often a read is tried.
/// A key source whose reads wait for [held] to complete, counting them.
class _HeldKeysIo extends InMemoryAtKeysIo {
  Completer<void>? held;
  int reads = 0;

  @override
  Future<AtKeys> read(String atsign) async {
    reads++;
    await held?.future;
    return super.read(atsign);
  }
}

/// A key source whose client has stopped.
class _StoppedKeysIo extends _UnreadableKeysIo {
  @override
  Future<AtKeys> read(String atsign) async =>
      throw StoppedException('the client for $atsign has stopped');
}

class _CountingUnreadableKeysIo extends _UnreadableKeysIo {
  int reads = 0;

  @override
  Future<AtKeys> read(String atsign) {
    reads++;
    return super.read(atsign);
  }
}

/// A key source that exists and cannot be parsed.
///
/// Raises `AtKeysParseException`, never `AtKeysSourceAbsentException`: only the
/// latter means absence.
class _UnreadableKeysIo extends WrittenAtKeysIo {
  @override
  Future<AtKeys> read(String atsign) async =>
      throw AtKeysParseException('the keyfile for $atsign is not JSON');

  @override
  Future<void> write(String atsign, AtKeys atKeys) async {}

  @override
  Future<void> flush(Atsign atsign, AtKeys atKeys) async {}

  @override
  Future<void> update(
      Atsign atsign, FutureOr<bool> Function(AtKeys keys) mutate) async {}
}
