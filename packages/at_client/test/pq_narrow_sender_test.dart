import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/src/crypto/nskey/start_up_seeding.dart';
import 'package:at_client/src/transformer/request_transformer/notify_request_transformer.dart';
import 'package:at_client/src/transformer/request_transformer/put_request_transformer.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show CommitOp;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';

const _plant = '@plant';
const _alice = '@alice';
const _carol = '@carol';
const _dev = 'dev.x.atsc';
const _pump = 'pump.dev.x.atsc';
const _valve = 'valve.dev.x.atsc';

typedef _Held = ({AtKey key, String value, bool sealed});

/// Every atServer here, as one store: what each client wrote, deleted and
/// asked for, by name.
class _Server {
  final Map<String, _Held> records = {};
  final List<String> written = [];
  final List<String> deleted = [];
  final List<String> asked = [];

  /// The options each record was last put with, by name.
  final Map<String, PutRequestOptions?> options = {};

  /// Every name written, deleted or asked for.
  Iterable<String> get touched => [...written, ...deleted, ...asked];
}

/// A client's start-up seeding, and the enrollment record its grants are
/// read from.
typedef _Started = ({
  StartUpSeeding seeding,
  Future<Enrollment?> Function() enrollment
});

/// One client's post-quantum providers over its own key ring and storage.
class _Client {
  final String atSign;
  final MockAtClient client;
  final InMemoryNskeyKeyRing ring;
  final SymmetricAesGcmProvider data;
  final CryptoContext context;

  _Client(this.atSign, this.client, this.ring, this.data)
      : context = CryptoContext(atClient: client);

  CkManager get manager => data.ckManager!;
}

/// A legacy provider recording what it seals.
class _Legacy extends CryptoProvider {
  final List<String> sealed = [];

  @override
  String get id => legacyCryptoProviderId;

  @override
  Future<String> encrypt(
      CryptoContext context, AtKey atKey, String value) async {
    sealed.add(value);
    return 'legacy $value';
  }

  @override
  Future<String> decrypt(
          CryptoContext context, AtKey atKey, String value) async =>
      value;
}

/// A sender that may not write a content-key record at its recipient's key
/// level files it, and its own copy, at its own level, sealed to the
/// recipient's key where that key is.
///
/// Catalogue: features/at_client/pq_narrow_sender.feature
void main() {
  final logs = RecordedLogs();
  late Map<String, XWingKeyPair> keys;
  late _Server server;

  setUpAll(() async {
    logs.installOn(level: 'info');
    keys = {
      for (final name in [
        'alice@dev',
        'alice@dev.next',
        'plant@pump',
        'plant@valve',
        'plant@dev',
        'plant@dev.next',
        'plant@pump.dev.session.atsc',
        'plant@pump.dev.authz.atsc',
        'carol@atsc',
      ])
        name: await XWingKeyPair.generate()
    };
    registerFallbackValue(AtKey());
    registerFallbackValue(PutRequestOptions());
    registerFallbackValue(GetRequestOptions());
    registerFallbackValue(DeleteRequestOptions());
  });

  setUp(() {
    server = _Server();
    logs.records.clear();
  });

  tearDown(() => StartUpSeeding.wait = const Duration(seconds: 30));

  /// A started client: its start-up seeds under [grants] and has finished,
  /// unless [seeding] is given, and its enrollment record holds [grants], or
  /// is none, for the primary enrollment, when [grants] is null; [enrollment]
  /// answers instead when given.
  _Started started(Map<String, String>? grants,
          {StartUpSeeding? seeding,
          Future<Enrollment?> Function()? enrollment}) =>
      (
        seeding: seeding ??
            (StartUpSeeding()
              ..seeding(grants?.keys.toSet() ?? const {})
              ..finish()),
        enrollment: enrollment ??
            () async => grants == null ? null : enrollmentHolding(grants),
      );

  /// A client of [atSign] on [enrollmentId], over a ring [keyed] fills, whose
  /// writes and reads go to [server] and to its own local storage, whose
  /// manager waits on [seeding]'s start-up and reads its grants from
  /// [seeding]'s enrollment record.
  _Client clientOf(String atSign,
      {String? enrollmentId,
      _Started? seeding,
      PqPosture posture = PqPosture.pqActive,
      required void Function(InMemoryNskeyKeyRing ring) keyed,
      CryptoConfig Function(InMemoryNskeyKeyRing ring)? config}) {
    final ring = InMemoryNskeyKeyRing();
    keyed(ring);
    final crypto = config?.call(ring) ?? CryptoConfig.nskey(keyRing: ring);
    final c = MockAtClient(posture: posture);
    c.getPreferences().crypto = crypto;
    when(() => c.getCurrentAtSign()).thenReturn(atSign);
    when(() => c.enrollmentId).thenReturn(enrollmentId);
    final local = <String, _Held>{};
    when(() => c.put(any(), any(),
            putRequestOptions: any(named: 'putRequestOptions')))
        .thenAnswer((inv) async {
      final key = inv.positionalArguments[0] as AtKey;
      var value = inv.positionalArguments[1] as String;
      final options =
          inv.namedArguments[#putRequestOptions] as PutRequestOptions?;
      var sealed = options?.alreadyEncrypted == true;
      if (options?.shouldEncrypt ?? true) {
        key.metadata.appMetadata =
            AppMetadata(providerId: options!.cryptoProviderId!);
        value = await CryptoRuntime(c).encryptForPut(key, value);
        sealed = true;
      }
      final name = key.toString();
      final held = (key: key, value: value, sealed: sealed);
      server.records[name] = held;
      server.options[name] = options;
      local[name] = held;
      server.written.add(name);
      return true;
    });
    Future<bool> delete(Invocation inv) async {
      final name = (inv.positionalArguments[0] as AtKey).toString();
      server.deleted.add(name);
      server.records.remove(name);
      local.remove(name);
      return true;
    }

    when(() => c.delete(any(),
            deleteRequestOptions: any(named: 'deleteRequestOptions')))
        .thenAnswer(delete);
    when(() => c.delete(any())).thenAnswer(delete);
    when(() => c.get(any(), getRequestOptions: any(named: 'getRequestOptions')))
        .thenAnswer((inv) async {
      final asked = (inv.positionalArguments[0] as AtKey).toString();
      server.asked.add(asked);
      final remote =
          (inv.namedArguments[#getRequestOptions] as GetRequestOptions?)
                  ?.useRemoteAtServer ==
              true;
      final held = remote
          ? server.records[asked.replaceFirst('cached:', '')]
          : local[asked];
      if (held == null) throw AtKeyNotFoundException(asked);
      if (!held.sealed) return AtValue()..value = held.value;
      final fetched = AtKey()
        ..key = held.key.key
        ..namespace = held.key.namespace
        ..sharedBy = held.key.sharedBy
        ..sharedWith = held.key.sharedWith
        ..metadata = (Metadata()
          ..appMetadata = held.key.metadata.appMetadata
          ..isEncrypted = true);
      return AtValue()
        ..value = await CryptoRuntime(c).decryptForGet(fetched, held.value);
    });
    final data = crypto.lookup(symmetricAesGcmCryptoProviderId)
        as SymmetricAesGcmProvider;
    data.ckManager?.startUpSeeding = seeding?.seeding;
    if (seeding != null) stubEnrollment(c, seeding.enrollment);
    return _Client(atSign, c, ring, data);
  }

  void holds(
      InMemoryNskeyKeyRing ring, String owner, String level, String name) {
    final pair = keys[name]!;
    ring.seedKeypair(owner, level,
        publicKey: pair.publicKeyBytes, privateKey: pair.privateKeyBytes);
  }

  /// The kid of the key pair [name], as any key ring advertising it names it.
  String kidOf(String name) => InMemoryNskeyKeyRing()
      .seedPublicOnly('@any', 'any', publicKey: keys[name]!.publicKeyBytes);

  String sees(
          InMemoryNskeyKeyRing ring, String owner, String level, String name) =>
      ring.seedPublicOnly(owner, level, publicKey: keys[name]!.publicKeyBytes);

  /// pump's client: `pump.dev.x.atsc:rw` on @plant, holding its own key
  /// there unless [ownKey] is false, and seeing alice's key at dev.x.atsc.
  /// When it [seeds] nothing, its enrollment record still holds that grant.
  _Client pump(
      {_Started? seeding,
      bool ownKey = true,
      String enrollmentId = 'pump-eid',
      bool seeds = true}) {
    final p = clientOf(_plant,
        enrollmentId: enrollmentId,
        seeding: seeds ? (seeding ?? started({_pump: 'rw'})) : null,
        keyed: (ring) {
      sees(ring, _alice, _dev, 'alice@dev');
      if (ownKey) holds(ring, _plant, _pump, 'plant@pump');
    });
    if (!seeds) {
      stubEnrollment(p.client, () async => enrollmentHolding({_pump: 'rw'}));
    }
    return p;
  }

  /// policy's client: `dev.x.atsc:rw` on @alice, holding alice's key there.
  _Client policy({void Function(InMemoryNskeyKeyRing ring)? also}) =>
      clientOf(_alice,
          enrollmentId: 'policy-eid',
          seeding: started({_dev: 'rw'}), keyed: (ring) {
        holds(ring, _alice, _dev, 'alice@dev');
        also?.call(ring);
      });

  /// [from] shares `<id>.<namespace>` with [to] as a notification does: its
  /// conveyance routed remote-first, [sealTo] required where given.
  Future<({AtKey key, String ciphertext})> share(
      _Client from, String to, String id, String namespace,
      {String? sealTo, String plaintext = 'pressure 4 bar'}) async {
    final value = AtKey()
      ..key = id
      ..namespace = namespace
      ..sharedBy = from.atSign
      ..sharedWith = to
      ..metadata = Metadata();
    await from.data.prepareForWrite(from.context, value,
        useRemoteAtServer: true, sealToNamespace: sealTo);
    return (
      key: value,
      ciphertext: await from.data.encrypt(from.context, value, plaintext)
    );
  }

  /// [shared] as its recipient's client is handed it: the name split at its
  /// last dot, with the appMetadata it was written with.
  AtKey received(({AtKey key, String ciphertext}) shared) =>
      AtKey.fromString(shared.key.toString())
        ..metadata =
            (Metadata()..appMetadata = shared.key.metadata.appMetadata);

  Future<String> read(
          _Client reader, ({AtKey key, String ciphertext}) shared) =>
      reader.data.decrypt(reader.context, received(shared), shared.ciphertext);

  Map<String, dynamic> stamped(({AtKey key, String ciphertext}) shared) =>
      shared.key.metadata.appMetadata!.additional!;

  String ckKidOf(({AtKey key, String ciphertext}) shared) =>
      stamped(shared)['ckKid'] as String;

  Map<String, dynamic>? recordAbout(String name) =>
      server.records[name]?.key.metadata.appMetadata?.additional;

  /// Opens [name]'s envelope with [pair]'s private, bound as a record of
  /// [sharedBy] sealed at [level], or null when it will not open.
  Future<Uint8List?> openWith(
      String name, String pair, String sharedBy, String level) async {
    try {
      return await pqOpen(
          XWingPureDartAlgo.instance,
          keys[pair]!.privateKeyBytes,
          base64Decode(server.records[name]!.value),
          info: Uint8List.fromList(utf8.encode('at/nskey:$sharedBy:$level')));
    } catch (_) {
      return null;
    }
  }

  Iterable<String> warningsAbout(String text) =>
      logs.at('WARNING').where((m) => m.contains(text));

  const n1 = 'A sender that may not write at the recipient\'s key level shares '
      'a notification';

  test(
      '$n1: the recipient\'s record is filed at its own level, sealed to the '
      'key alice advertises at dev.x.atsc, with ns dev.x.atsc', () async {
    final p = pump();

    final shared = await share(p, _alice, 'report', _pump, sealTo: _dev);

    final record = '$_alice:${ckKidOf(shared)}.__ck.$_pump$_plant';
    expect(server.records.keys, contains(record));
    expect(
        recordAbout(record),
        allOf(containsPair('ns', _dev),
            containsPair('nskeyKid', kidOf('alice@dev'))));
    expect(await openWith(record, 'alice@dev', _plant, _dev), isNotNull,
        reason: 'sealed to alice\'s key at dev.x.atsc, bound to that level');
  });

  test(
      '$n1: nothing is written, or attempted, at <ckKid>.__ck.dev.x.atsc on '
      '@plant', () async {
    final p = pump();

    await share(p, _alice, 'report', _pump, sealTo: _dev);

    expect(
        server.touched.where((n) => n.contains('.__ck.$_dev$_plant')), isEmpty);
  });

  test(
      '$n1: the value names ckNs pump.dev.x.atsc and carries the same fields '
      'as any value', () async {
    final p = pump();

    final shared = await share(p, _alice, 'report', _pump, sealTo: _dev);

    expect(stamped(shared).keys.toSet(), {'ckKid', 'salt', 'iv', 'ns', 'ckNs'});
    expect(stamped(shared)['ckNs'], _pump);
    expect(stamped(shared)['ns'], _pump);
  });

  test(
      '$n1: the recipient\'s record goes sealed, remote-first, with ttr -1 '
      'and ccd, as a share\'s record does', () async {
    final shared = await share(pump(), _alice, 'report', _pump, sealTo: _dev);
    final record = '$_alice:${ckKidOf(shared)}.__ck.$_pump$_plant';
    final held = server.records[record]!;

    final command = (await PutRequestTransformer().transform(
            Tuple<AtKey, dynamic>()
              ..one = held.key
              ..two = held.value,
            requestOptions: server.options[record]))
        .buildCommand();

    expect(command, startsWith('update:ttr:-1:ccd:true:'));
    expect(command, contains(':isEncrypted:true:'));
    expect(command, contains(' ${held.value}\n'));
    expect(server.options[record]!.useRemoteAtServer, isTrue);
  });

  test('$n1: policy opens the value', () async {
    final p = pump();
    final shared = await share(p, _alice, 'report', _pump, sealTo: _dev);

    expect(await read(policy(), shared), 'pressure 4 bar');
  });

  test(
      '$n1: pump warns, once per cut, that it filed at its own level and '
      'that a recipient on 4.1.0-rc.1 or earlier cannot open the value',
      () async {
    final p = pump();

    final first = await share(p, _alice, 'report', _pump, sealTo: _dev);
    await share(p, _alice, 'status', _pump, sealTo: _dev);

    final warned = warningsAbout('filed it at its own level $_pump');
    expect(warned, hasLength(1), reason: 'one cut, two shares');
    expect(
        warned.single,
        allOf(contains(ckKidOf(first)), contains('at $_dev'),
            contains('cannot open the value')));
  });

  /// pump's client, holding [grants] instead of `pump.dev.x.atsc:rw`.
  _Client granted(Map<String, String> grants) => pump(seeding: started(grants));

  test('$n1: a read-only grant at dev.x.atsc counts as may not write there',
      () async {
    final shared = await share(
        granted({_pump: 'rw', _dev: 'r'}), _alice, 'report', _pump,
        sealTo: _dev);

    expect(stamped(shared)['ckNs'], _pump);
  });

  test(
      '$n1: a level broader than dev.x.atsc is never where it files, so '
      'with dev.x.atsc read-only and x.atsc writable it is refused', () async {
    await expectLater(
        share(granted({_dev: 'r', 'x.atsc': 'rw'}), _alice, 'report', _pump,
            sealTo: _dev),
        throwsA(isA<ContentKeyFilingRefusedException>()));
    expect(server.written, isEmpty);
  });

  const n2 = 'The same for a stored share, read by its recipient';

  test('$n2: policy, holding no content key, opens it from the filing level',
      () async {
    final p = pump();
    final shared = await share(p, _alice, 'device_info', _pump);
    final reader = policy();
    server.asked.clear();

    expect(await read(reader, shared), 'pressure 4 bar');
    final record = '$_alice:${ckKidOf(shared)}.__ck.$_pump$_plant';
    expect(server.asked.first, 'cached:$record');
    expect(server.asked.where((n) => n.contains('.__ck.$_dev@')), isEmpty);
  });

  const n3 = 'A writer that may write at the recipient\'s level files there';

  _Client console() => clientOf(_plant,
          enrollmentId: 'console-eid',
          seeding: started({_dev: 'rw'}), keyed: (ring) {
        sees(ring, _alice, _dev, 'alice@dev');
        holds(ring, _plant, _dev, 'plant@dev');
        holds(ring, _plant, _pump, 'plant@pump');
      });

  test(
      '$n3: the record, the value\'s ckNs and the record\'s ns all name '
      'dev.x.atsc, where a reader that keeps a key at its record\'s ns looks',
      () async {
    final shared = await share(console(), _alice, 'report', _pump);

    final record = '$_alice:${ckKidOf(shared)}.__ck.$_dev$_plant';
    expect(server.records.keys, contains(record));
    expect(stamped(shared)['ckNs'], _dev);
    expect(recordAbout(record)!['ns'], _dev);
    expect(await read(policy(), shared), 'pressure 4 bar');
    expect(warningsAbout('filed it at its own level'), isEmpty);
  });

  test('$n3: console gets no copy of its own, with a warning', () async {
    final shared = await share(console(), _alice, 'report', _pump);

    expect(server.written, [
      '$_alice:${ckKidOf(shared)}.__ck.$_dev$_plant',
      startsWith('__ckcur.')
    ]);
    expect(
        warningsAbout('is at $_dev, broader than $_plant\'s own level $_pump'),
        hasLength(1));
  });

  test('$n3: an enrollment holding *:rw files at dev.x.atsc', () async {
    final shared = await share(granted({'*': 'rw'}), _alice, 'report', _pump,
        sealTo: _dev);

    expect(stamped(shared)['ckNs'], _dev);
    expect(
        server.written.first, '$_alice:${ckKidOf(shared)}.__ck.$_dev$_plant');
  });

  test('$n3: the primary enrollment (*:rw) files at dev.x.atsc', () async {
    final own = clientOf(_plant,
        seeding: started(null),
        keyed: (ring) => sees(ring, _alice, _dev, 'alice@dev'));

    final shared = await share(own, _alice, 'report', _pump, sealTo: _dev);

    expect(stamped(shared)['ckNs'], _dev);
    expect(
        server.written.first, '$_alice:${ckKidOf(shared)}.__ck.$_dev$_plant');
  });

  const n4 = 'The direction towards the narrow party is unchanged';

  test(
      '$n4: the record is at pump.dev.x.atsc, sealed to pump\'s key there, '
      'the value names ckNs pump.dev.x.atsc, and pump opens it', () async {
    final writer =
        policy(also: (ring) => sees(ring, _plant, _pump, 'plant@pump'));

    final shared =
        await share(writer, _plant, 'success.r1', _pump, sealTo: _pump);

    final record = '$_plant:${ckKidOf(shared)}.__ck.$_pump$_alice';
    expect(
        recordAbout(record),
        allOf(containsPair('ns', _pump),
            containsPair('nskeyKid', kidOf('plant@pump'))));
    expect(stamped(shared)['ckNs'], _pump);
    expect(warningsAbout('filed it at its own level'), isEmpty);
    expect(await read(pump(), shared), 'pressure 4 bar');
  });

  test('$n4: a record naming no ns is opened at the namespace in its name',
      () async {
    final writer =
        policy(also: (ring) => sees(ring, _plant, _pump, 'plant@pump'));
    final shared =
        await share(writer, _plant, 'success.r2', _pump, sealTo: _pump);
    final record = '$_plant:${ckKidOf(shared)}.__ck.$_pump$_alice';
    expect(recordAbout(record), containsPair('ns', _pump));
    recordAbout(record)!.remove('ns');

    expect(await read(pump(), shared), 'pressure 4 bar');
  });

  const n5 = 'The narrow sender keeps its own copy, at its own level';

  test(
      '$n5: the writer\'s copy is filed at pump.dev.x.atsc, sealed to pump\'s '
      'own key there, naming its destination and ckNs', () async {
    final shared = await share(pump(), _alice, 'report', _pump, sealTo: _dev);

    final copy = '${ckKidOf(shared)}.__ck.$_pump$_plant';
    expect(recordAbout(copy), {
      'recipientKind': 'nskey',
      'ckKid': ckKidOf(shared),
      'nskeyKid': kidOf('plant@pump'),
      'ns': _pump,
      'destination': _alice,
      'ckNs': _pump,
      'cutBy': 'pump-eid',
      'cutAt': isA<String>(),
    });
    expect(await openWith(copy, 'plant@pump', _plant, _pump), isNotNull);
  });

  test(
      '$n5: a second client of the pump enrollment, with empty storage, '
      'opens the stored share', () async {
    final shared = await share(pump(), _alice, 'device_info', _pump);

    expect(await read(pump(), shared), 'pressure 4 bar');
  });

  test(
      '$n5: after a restart, the next notification cites the same ckKid and '
      'no new record is written', () async {
    final before = await share(pump(), _alice, 'report', _pump, sealTo: _dev);
    final written = List.of(server.written);

    final after = await share(pump(), _alice, 'report', _pump, sealTo: _dev);

    expect(ckKidOf(after), ckKidOf(before));
    expect(server.written, written);
  });

  /// console's client, `dev.x.atsc:rw` on @plant, holding its own keys at
  /// dev.x.atsc and pump.dev.x.atsc and seeing carol's key at atsc.
  _Client consoleToCarol() => clientOf(_plant,
          enrollmentId: 'console-eid',
          seeding: started({_dev: 'rw'}), keyed: (ring) {
        sees(ring, _carol, 'atsc', 'carol@atsc');
        holds(ring, _plant, _dev, 'plant@dev');
        holds(ring, _plant, _pump, 'plant@pump');
      });

  test(
      '$n5: a writer holding a key beneath the grant it files at, as console '
      'holds pump\'s, keeps a copy sealed at the filing level, and its next '
      'start resumes the same key', () async {
    final before = await share(consoleToCarol(), _carol, 'report', _pump);
    final copy = '${ckKidOf(before)}.__ck.$_dev$_plant';

    expect(stamped(before)['ckNs'], _dev);
    expect(server.records.keys, contains(copy),
        reason: 'the writer\'s copy is filed at dev.x.atsc');
    expect(
        recordAbout(copy),
        allOf(containsPair('ns', _dev), containsPair('ckNs', _dev),
            containsPair('nskeyKid', kidOf('plant@dev'))));
    expect(await openWith(copy, 'plant@dev', _plant, _dev), isNotNull);
    final written = List.of(server.written);

    final after = await share(consoleToCarol(), _carol, 'status', _pump);

    expect(ckKidOf(after), ckKidOf(before));
    expect(server.written, written,
        reason: 'the restarted writer opens its copy, so writes nothing');
  });

  test(
      '$n5: once its own key at the filing level is replaced, a writer that '
      'also holds a more specific key cuts a fresh content key, its copy '
      'sealed to the new key', () async {
    final writer = consoleToCarol();
    final before = await share(writer, _carol, 'report', _pump);
    holds(writer.ring, _plant, _dev, 'plant@dev.next');

    final after = await share(writer, _carol, 'status', _pump);

    expect(ckKidOf(after), isNot(ckKidOf(before)));
    final copy = '${ckKidOf(after)}.__ck.$_dev$_plant';
    expect(server.records.keys, contains(copy));
    expect(
        recordAbout(copy), containsPair('nskeyKid', kidOf('plant@dev.next')));
  });

  test(
      'Two daemons serving one device read each other\'s shares: the second '
      'opens the first\'s share from the writer\'s copy', () async {
    final shared = await share(pump(), _alice, 'device_info', _pump);
    final second =
        pump(enrollmentId: 'pump2-eid', seeding: started({_pump: 'rw'}));
    server.asked.clear();

    expect(await read(second, shared), 'pressure 4 bar');
    expect(server.asked.first, '${ckKidOf(shared)}.__ck.$_pump$_plant');
    expect(server.asked.where((n) => n.startsWith('$_alice:')), isEmpty);
  });

  test(
      'Two daemons serving one device read each other\'s shares: a value and '
      'the writer\'s copy naming ckNs PUMP.dev.x.atsc are read at '
      'pump.dev.x.atsc, folded', () async {
    final shared = await share(pump(), _alice, 'device_info', _pump);
    final copy = '${ckKidOf(shared)}.__ck.$_pump$_plant';
    server.records[copy]!.key.metadata.appMetadata!.additional!['ckNs'] =
        'PUMP.dev.x.atsc';
    stamped(shared)['ckNs'] = 'PUMP.dev.x.atsc';
    final second =
        pump(enrollmentId: 'pump2-eid', seeding: started({_pump: 'rw'}));

    expect(await read(second, shared), 'pressure 4 bar');
    expect(second.data.cache.get(_alice, _pump, ckKidOf(shared)), isNotNull);
  });

  test('A content key is never used outside the level it was filed at',
      () async {
    final writer = clientOf(_plant,
        enrollmentId: 'pump-eid',
        seeding: started(
            {'pump.dev.session.atsc': 'rw', 'pump.dev.authz.atsc': 'rw'}),
        keyed: (ring) {
      sees(ring, _carol, 'atsc', 'carol@atsc');
      holds(
          ring, _plant, 'pump.dev.session.atsc', 'plant@pump.dev.session.atsc');
      holds(ring, _plant, 'pump.dev.authz.atsc', 'plant@pump.dev.authz.atsc');
    });
    final carol = clientOf(_carol,
        enrollmentId: 'carol-eid',
        seeding: started({'atsc': 'rw'}),
        keyed: (ring) => holds(ring, _carol, 'atsc', 'carol@atsc'));

    final session =
        await share(writer, _carol, 'token', 'pump.dev.session.atsc');
    final authz = await share(writer, _carol, 'token', 'pump.dev.authz.atsc');

    expect(ckKidOf(session), isNot(ckKidOf(authz)));
    expect(stamped(session)['ckNs'], 'pump.dev.session.atsc');
    expect(stamped(authz)['ckNs'], 'pump.dev.authz.atsc');
    expect(
        server.records.keys,
        containsAll([
          '$_carol:${ckKidOf(session)}.__ck.pump.dev.session.atsc$_plant',
          '$_carol:${ckKidOf(authz)}.__ck.pump.dev.authz.atsc$_plant',
        ]));
    expect(await read(carol, session), 'pressure 4 bar');
    expect(await read(carol, authz), 'pressure 4 bar');
  });

  test(
      'A content key is never used outside the level it was filed at: values '
      'with labels beneath the grant, a session id in the key and an item in '
      'the namespace, are filed at pump.dev.x.atsc under one content key, '
      'with the writer\'s copy sealed there', () async {
    final p = pump();

    final session =
        await share(p, _alice, 'response.s7f3e9', _pump, sealTo: _dev);
    final item =
        await share(p, _alice, 'report', 'item-7.$_pump', sealTo: _dev);

    expect(stamped(session)['ckNs'], _pump);
    expect(stamped(item)['ckNs'], _pump);
    final ckKid = ckKidOf(session);
    expect(ckKidOf(item), ckKid);
    expect(server.records.keys.where((name) => name.contains('.__ck.')), [
      '$_alice:$ckKid.__ck.$_pump$_plant',
      '$ckKid.__ck.$_pump$_plant',
    ]);
    expect(
        recordAbout('$ckKid.__ck.$_pump$_plant'),
        allOf(containsPair('ns', _pump), containsPair('ckNs', _pump),
            containsPair('nskeyKid', kidOf('plant@pump'))));
    expect(await read(policy(), session), 'pressure 4 bar');
    expect(await read(policy(), item), 'pressure 4 bar');
  });

  /// carol's client: `atsc:rw` on @carol, holding carol's key there.
  _Client carol() => clientOf(_carol,
      enrollmentId: 'carol-eid',
      seeding: started({'atsc': 'rw'}),
      keyed: (ring) => holds(ring, _carol, 'atsc', 'carol@atsc'));

  for (final listed in [
    [_pump, _dev],
    [_dev, _pump]
  ]) {
    test(
        'A content key is never used outside the level it was filed at: of '
        'two write grants the name ends with, the more specific is where it '
        'files, with ${listed.first} listed first', () async {
      final writer = clientOf(_plant,
          enrollmentId: 'pump-eid',
          seeding: started({for (final grant in listed) grant: 'rw'}),
          keyed: (ring) {
        sees(ring, _carol, 'atsc', 'carol@atsc');
        holds(ring, _plant, _pump, 'plant@pump');
        holds(ring, _plant, _dev, 'plant@dev');
      });

      final shared = await share(writer, _carol, 'report', _pump);

      expect(stamped(shared)['ckNs'], _pump);
      expect(server.records.keys,
          contains('$_carol:${ckKidOf(shared)}.__ck.$_pump$_plant'));
      expect(await read(carol(), shared), 'pressure 4 bar');
    });
  }

  test(
      'A content key is never used outside the level it was filed at: a '
      'read-only grant more specific than a write grant leaves it filed at '
      'the write grant', () async {
    final writer = clientOf(_plant,
        enrollmentId: 'pump-eid',
        seeding: started({_pump: 'r', _dev: 'rw'}), keyed: (ring) {
      sees(ring, _carol, 'atsc', 'carol@atsc');
      holds(ring, _plant, _dev, 'plant@dev');
    });

    final shared = await share(writer, _carol, 'report', _pump);

    expect(stamped(shared)['ckNs'], _dev);
    expect(server.records.keys,
        contains('$_carol:${ckKidOf(shared)}.__ck.$_dev$_plant'));
    expect(await read(carol(), shared), 'pressure 4 bar');
  });

  test(
      'A content key is never used outside the level it was filed at: a '
      'read-only grant listed after a write grant above it may be written '
      'through that grant, as start-up and the atServer both read it, so it '
      'files there', () async {
    final writer = clientOf(_plant,
        enrollmentId: 'pump-eid',
        seeding: started({_dev: 'rw', _pump: 'r'}), keyed: (ring) {
      sees(ring, _carol, 'atsc', 'carol@atsc');
      holds(ring, _plant, _pump, 'plant@pump');
      holds(ring, _plant, _dev, 'plant@dev');
    });

    final shared = await share(writer, _carol, 'report', _pump);

    expect(stamped(shared)['ckNs'], _pump);
    expect(await read(carol(), shared), 'pressure 4 bar');
  });

  for (final (title, grants) in [
    (
      'start-up may not write in pump.dev.x.atsc, though a grant on the '
          'record\'s own name would let the atServer take it there',
      {'__ck.$_pump': 'rw', _pump: 'r', _dev: 'r'}
    ),
    (
      'a grant on the record\'s own name keeps the atServer from taking it at '
          'pump.dev.x.atsc, though start-up may write in pump.dev.x.atsc',
      {'__ck.$_pump': 'r', _pump: 'rw', _dev: 'r'}
    ),
  ]) {
    test(
        'A name no grant of the writer covers is refused, never downgraded: '
        '$title', () async {
      await expectLater(
          share(granted(grants), _alice, 'report', _pump, sealTo: _dev),
          throwsA(isA<ContentKeyFilingRefusedException>().having(
              (e) => e.message, 'message', contains('holds no grant'))));
      expect(server.written, isEmpty, reason: 'no content key was cut');
    });
  }

  test(
      'A content key is never used outside the level it was filed at: a '
      'grant on a reserved namespace the name ends with is never where it '
      'files', () async {
    final writer = clientOf(_plant,
        enrollmentId: 'pump-eid',
        seeding: started({'__rr.$_pump': 'rw', _pump: 'rw'}), keyed: (ring) {
      sees(ring, _alice, _dev, 'alice@dev');
      holds(ring, _plant, _pump, 'plant@pump');
    });

    final shared =
        await share(writer, _alice, 'ack', '__rr.$_pump', sealTo: _dev);

    expect(stamped(shared)['ckNs'], _pump);
  });

  test(
      'A content key is never used outside the level it was filed at: a '
      'grant on a label the key spells in another case is that namespace',
      () async {
    final shared = await share(granted({_pump: 'rw', 'item7.$_pump': 'rw'}),
        _alice, 'report.Item7', _pump,
        sealTo: _dev);

    expect(stamped(shared)['ckNs'], 'item7.$_pump');
  });

  test(
      'A content key is never used outside the level it was filed at: the '
      'writer keeps it at pump.dev.x.atsc, never at dev.x.atsc', () async {
    final p = pump();

    final shared = await share(p, _alice, 'report', _pump, sealTo: _dev);

    expect(p.data.cache.current(_alice, _pump)?.ckKid, ckKidOf(shared));
    expect(p.data.cache.get(_alice, _pump, ckKidOf(shared)), isNotNull);
    expect(p.data.cache.get(_alice, _dev, ckKidOf(shared)), isNull);
    expect(p.data.cache.current(_alice, _dev), isNull);
  });

  for (final ns in <Object>['valve.dev.x.atsc', 7]) {
    test(
        'A content key is never used outside the level it was filed at: a '
        'record filed at pump.dev.x.atsc is not sealed at '
        '${ns is String ? ns : 'a level that is not a string'}', () async {
      final ring = InMemoryNskeyKeyRing();
      sees(ring, _alice, _valve, 'alice@dev');
      final record = AtKey()
        ..key = '0123456789abcdef.__ck'
        ..namespace = _pump
        ..sharedBy = _plant
        ..sharedWith = _alice
        ..metadata = (Metadata()
          ..appMetadata = AppMetadata(
              providerId: nskeyCryptoProviderId, additional: {'ns': ns}));

      await expectLater(
          NskeyProvider(keyRing: ring, cache: ContentKeyCache()).encrypt(
              pump().context,
              record,
              ContentKey(Uint8List.fromList(List.filled(32, 7))).toBase64()),
          throwsA(isA<AtEncryptionException>().having(
              (e) => e.message, 'message', contains('filed at $_pump'))));
    });
  }

  const n9 = 'Replacing a content key works for a narrow sender, and cleans up '
      'where it was filed';

  test(
      '$n9: once alice publishes a new key, a pump client started after it '
      'cuts a fresh content key sealed to it, filed at pump.dev.x.atsc',
      () async {
    final before = await share(pump(), _alice, 'report', _pump);
    final restarted = pump();
    final next = sees(restarted.ring, _alice, _dev, 'alice@dev.next');

    final after = await share(restarted, _alice, 'report', _pump);

    expect(ckKidOf(after), isNot(ckKidOf(before)));
    expect(stamped(after)['ckNs'], _pump);
    final record = '$_alice:${ckKidOf(after)}.__ck.$_pump$_plant';
    expect(recordAbout(record),
        allOf(containsPair('nskeyKid', next), containsPair('ns', _dev)));
  });

  test(
      '$n9: replacing it with the superseded one deleted deletes both its '
      'records at pump.dev.x.atsc, attempts nothing at dev.x.atsc, and does '
      'not throw', () async {
    final p = pump();
    final shared = await share(p, _alice, 'report', _pump);
    final superseded = ckKidOf(shared);
    server.asked.clear();

    final successor = await p.manager
        .rotateContentKey(p.context, shared.key, deleteSuperseded: true);

    expect(server.deleted, [
      '$_alice:$superseded.__ck.$_pump$_plant',
      '$superseded.__ck.$_pump$_plant',
    ]);
    expect(
        server.touched.where((n) => n.contains('.__ck.$_dev$_plant')), isEmpty);
    expect(server.records.keys,
        contains('$_alice:${successor.ckKid}.__ck.$_pump$_plant'));
  });

  test(
      '$n9: policy\'s cached content key for the superseded ckKid is evicted '
      'when its record goes', () async {
    final p = pump();
    final shared = await share(p, _alice, 'report', _pump);
    final reader = policy();
    await read(reader, shared);
    expect(reader.data.cache.get(_alice, _pump, ckKidOf(shared)), isNotNull,
        reason: 'precondition: opened');
    await p.manager
        .rotateContentKey(p.context, shared.key, deleteSuperseded: true);

    ContentKeyEviction(reader.data.cache).onSyncProgressEvent(SyncProgress()
      ..atSign = _alice
      ..syncStatus = SyncStatus.success
      ..keyInfoList = [
        KeyInfo('cached:${server.deleted.first}', SyncDirection.remoteToLocal,
            CommitOp.DELETE)
      ]);

    expect(reader.data.cache.get(_alice, _pump, ckKidOf(shared)), isNull);
  });

  test('A required level the recipient does not advertise is refused',
      () async {
    final p = clientOf(_plant,
        enrollmentId: 'pump-eid',
        seeding: started({_pump: 'rw'}), keyed: (ring) {
      sees(ring, _carol, 'atsc', 'carol@atsc');
      holds(ring, _plant, _pump, 'plant@pump');
    });

    await expectLater(
        share(p, _carol, 'report', _pump, sealTo: _dev),
        throwsA(isA<NamespaceKeyUnavailableException>()
            .having((e) => e.namespace, 'namespace', _dev)));
    expect(server.written, isEmpty);
  });

  const n11 = 'A sibling on the writer\'s Atsign gains nothing';

  _Client valve() => clientOf(_plant,
          enrollmentId: 'valve-eid',
          seeding: started({_valve: 'rw'}), keyed: (ring) {
        sees(ring, _alice, _dev, 'alice@dev');
        holds(ring, _plant, _valve, 'plant@valve');
      });

  for (final holding in [false, true]) {
    test(
        '$n11: valve\'s share under pump\'s name is refused before any content '
        'key is cut, ${holding ? 'holding' : 'not holding'} a current content '
        'key towards alice', () async {
      final v = valve();
      if (holding) {
        final own = await share(v, _alice, 'report', _valve);
        expect(stamped(own)['ckNs'], _valve, reason: 'the control');
      }
      final written = List.of(server.written);

      await expectLater(
          share(v, _alice, 'report', _pump),
          throwsA(isA<ContentKeyFilingRefusedException>()
              .having((e) => e.message, 'message', contains('report.$_pump'))));
      expect(server.written, written);
    });
  }

  const n12 = 'A narrow sender can share before its own key is published';

  /// [future], failing the test rather than waiting past a second.
  Future<T> atOnce<T>(Future<T> future) =>
      future.timeout(const Duration(seconds: 1),
          onTimeout: () => fail('it waited, and was to answer at once'));

  test(
      '$n12: it is sent without waiting, filed at pump.dev.x.atsc, which the '
      'grant alone allows, and policy opens it', () async {
    final seeding = StartUpSeeding()..seeding({_pump});
    final p =
        pump(seeding: started({_pump: 'rw'}, seeding: seeding), ownKey: false);

    final shared =
        await atOnce(share(p, _alice, 'report', _pump, sealTo: _dev));

    expect(stamped(shared)['ckNs'], _pump);
    expect(server.records.keys,
        contains('$_alice:${ckKidOf(shared)}.__ck.$_pump$_plant'));
    expect(await read(policy(), shared), 'pressure 4 bar');
  });

  test(
      '$n12: it goes without the writer\'s copy, with a warning, and the '
      'first share after the key is published cuts a fresh content key with '
      'one', () async {
    final seeding = StartUpSeeding()..seeding({_pump});
    final p =
        pump(seeding: started({_pump: 'rw'}, seeding: seeding), ownKey: false);
    final before = await share(p, _alice, 'report', _pump, sealTo: _dev);
    expect(server.records.keys,
        isNot(contains('${ckKidOf(before)}.__ck.$_pump$_plant')));
    expect(warningsAbout('has not yet published'), hasLength(1));

    holds(p.ring, _plant, _pump, 'plant@pump');
    seeding.finish();
    final after = await share(p, _alice, 'status', _pump, sealTo: _dev);

    expect(ckKidOf(after), isNot(ckKidOf(before)));
    expect(recordAbout('${ckKidOf(after)}.__ck.$_pump$_plant'),
        containsPair('nskeyKid', kidOf('plant@pump')));
  });

  test(
      '$n12: given pump\'s client has not yet read its enrollment\'s grants, '
      'the share asks its atServer for them once, then goes as above',
      () async {
    final answer = Completer<Enrollment?>();
    var asked = 0;
    final p = pump(
        seeding: started({_pump: 'rw'}, enrollment: () {
          asked++;
          return answer.future;
        }),
        ownKey: false);
    var done = false;
    final pending = share(p, _alice, 'report', _pump, sealTo: _dev)
        .whenComplete(() => done = true);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(done, isFalse, reason: 'it waits for the grants');
    expect(server.written, isEmpty);

    answer.complete(enrollmentHolding({_pump: 'rw'}));
    final shared = await atOnce(pending);

    expect(stamped(shared)['ckNs'], _pump);
    expect(asked, 1);
  });

  test(
      '$n12: if no answer comes in time, the share is filed at dev.x.atsc, '
      'with a warning', () async {
    StartUpSeeding.wait = const Duration(milliseconds: 200);
    final p = pump(
        seeding: started({_pump: 'rw'},
            enrollment: () => Completer<Enrollment?>().future));

    final shared = await share(p, _alice, 'report', _pump, sealTo: _dev);

    expect(stamped(shared)['ckNs'], _dev);
    expect(warningsAbout('could not be read'), hasLength(1));
  });

  test(
      '$n12: if reading the grants fails, the share is filed at dev.x.atsc, '
      'with a warning', () async {
    final p = pump(
        seeding: started({_pump: 'rw'},
            enrollment: () async =>
                throw AtKeyNotFoundException('no enrollment record')));

    final shared = await share(p, _alice, 'report', _pump, sealTo: _dev);

    expect(stamped(shared)['ckNs'], _dev);
    expect(warningsAbout('could not be read'), hasLength(1));
  });

  test('$n12: a stop while the grants are read is not caught', () async {
    final p = pump(
        seeding: started({_pump: 'rw'},
            enrollment: () async => throw StoppedException('pump stopped')));

    await expectLater(share(p, _alice, 'report', _pump, sealTo: _dev),
        throwsA(isA<StoppedException>()));
    expect(server.written, isEmpty);
  });

  test('$n12: an enrollment record naming no grants files at dev.x.atsc',
      () async {
    final p = pump(
        seeding: started({_pump: 'rw'},
            enrollment: () async => enrollmentHolding({})));

    final shared = await share(p, _alice, 'report', _pump, sealTo: _dev);

    expect(stamped(shared)['ckNs'], _dev);
  });

  test(
      '$n12: a client whose start-up seeds nothing writes the recipient\'s '
      'record at dev.x.atsc', () async {
    final p = pump(seeds: false);

    final shared = await share(p, _alice, 'report', _pump, sealTo: _dev);

    expect(stamped(shared)['ckNs'], _dev);
    expect(
        server.written.first, '$_alice:${ckKidOf(shared)}.__ck.$_dev$_plant');
    expect(warningsAbout('filed it at its own level'), isEmpty);
  });

  test('A name no grant of the writer covers is refused, never downgraded',
      () async {
    final legacy = _Legacy();
    final v = clientOf(_plant,
        enrollmentId: 'valve-eid',
        posture: PqPosture.pqReady,
        seeding: started({_valve: 'rw'}), keyed: (ring) {
      sees(ring, _alice, _dev, 'alice@dev');
      holds(ring, _plant, _valve, 'plant@valve');
    }, config: (ring) {
      final cache = ContentKeyCache();
      final manager = CkManager(cache: cache, keyRing: ring);
      return CryptoConfig(
          defaultProviderId: legacy.id,
          providers: [
            SymmetricAesGcmProvider(cache: cache, ckManager: manager),
            NskeyProvider(keyRing: ring, cache: cache),
            legacy,
          ],
          keyRing: ring);
    });
    v.client.getPreferences()
      ..namespace = 'x.atsc'
      ..allowLegacyCryptoFallback = true;
    final key = AtKey.fromString('$_alice:report.$_pump$_plant')
      ..metadata.isEncrypted = true;

    await expectLater(
        NotificationRequestTransformer(v.client).transform(
            NotificationParams.forUpdate(key,
                value: 'pressure 4 bar',
                cryptoProviderId: symmetricAesGcmCryptoProviderId,
                sealToNamespace: _dev)),
        throwsA(isA<ContentKeyFilingRefusedException>()
            .having((e) => e.message, 'message', contains('holds no grant'))));
    expect(server.written, isEmpty, reason: 'no content key was cut');
    expect(legacy.sealed, isEmpty, reason: 'nothing went under legacy');
  });

  test(
      'A name no grant of the writer covers is refused, never downgraded: a '
      'grant on ump.dev.x.atsc does not cover report.pump.dev.x.atsc',
      () async {
    await expectLater(
        share(granted({'ump.dev.x.atsc': 'rw'}), _alice, 'report', _pump,
            sealTo: _dev),
        throwsA(isA<ContentKeyFilingRefusedException>()
            .having((e) => e.message, 'message', contains('holds no grant'))));
    expect(server.written, isEmpty, reason: 'no content key was cut');
  });

  test(
      'A name no grant of the writer covers is refused, never downgraded: a '
      'grant recorded as PUMP.Dev.x.atsc does not cover '
      'report.pump.dev.x.atsc, since the atServer compares a grant\'s name '
      'as spelt', () async {
    await expectLater(
        share(granted({'PUMP.Dev.x.atsc': 'rw'}), _alice, 'report', _pump,
            sealTo: _dev),
        throwsA(isA<ContentKeyFilingRefusedException>()
            .having((e) => e.message, 'message', contains('holds no grant'))));
    expect(server.written, isEmpty, reason: 'no content key was cut');
  });

  test(
      'A write to the writer\'s own Atsign takes no filing decision: pump\'s '
      'own value in pump.dev.x.atsc, sealed to its key at dev.x.atsc, is '
      'filed at dev.x.atsc, whatever its grants say', () async {
    final self = clientOf(_plant,
        enrollmentId: 'pump-eid',
        seeding: started({_pump: 'rw'},
            seeding: StartUpSeeding()
              ..seeding(const {})
              ..finish()),
        keyed: (ring) => holds(ring, _plant, _dev, 'plant@dev'));
    final value = AtKey()
      ..key = 'report'
      ..namespace = _pump
      ..sharedBy = _plant
      ..metadata = Metadata();

    await self.data
        .prepareForWrite(self.context, value, useRemoteAtServer: true);
    await self.data.encrypt(self.context, value, 'pressure 4 bar');

    final about = value.metadata.appMetadata!.additional!;
    expect(about['ckNs'], _dev);
    expect(server.written.first, '${about['ckKid']}.__ck.$_dev$_plant');
    expect(warningsAbout('filed it at its own level'), isEmpty);
  });
}
