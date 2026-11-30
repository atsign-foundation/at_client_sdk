import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/src/manager/monitor.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show CommitOp;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/transport.dart';

const _plant = '@plant';
const _alice = '@alice';
const _recipientLevel = 'dev.x.atsc';
const _pumpLevel = 'pump.dev.x.atsc';

/// A monitor that never connects, so a test drives receipt itself.
class _IdleMonitor extends Fake implements Monitor {
  @override
  NotificationListenerState currentState =
      NotificationListenerState.notConnected;
  @override
  NotificationListenerState targetState =
      NotificationListenerState.notConnected;
  @override
  Future<void> start({int? lastNotificationTime}) async {}
  @override
  void stop() {}
  @override
  Stream<NotificationListenerState> get currentStateStream =>
      const Stream.empty();
}

/// A value shared by a sender filing its content key at [_pumpLevel], beneath
/// the level of the recipient's key it is sealed to, and what the sender's
/// atServer holds for it.
class _Narrow {
  /// The value's appMetadata as written.
  final Map<String, dynamic> stamped;
  final String ciphertext;
  final ContentKey ck;

  /// `@alice:<ckKid>.__ck.pump.dev.x.atsc@plant`, as stored.
  final ({AtKey key, String value}) record;

  _Narrow(this.stamped, this.ciphertext, this.ck, this.record);

  String get recordName => '$_alice:${ck.ckKid}.__ck.$_pumpLevel$_plant';
}

/// What a reader built with the given content key cache read and opened.
class _Reader {
  final AtClient client;
  final SymmetricAesGcmProvider data;
  final CryptoContext context;
  final List<String> reads;

  _Reader(this.client, this.data, this.reads)
      : context = CryptoContext(atClient: client);
}

/// A reader refuses a value whose `ckNs` is not a level of its own name, or
/// whose record is filed outside the level it is sealed at, and keeps a key
/// it opens at the level it is filed at.
///
/// Catalogue: features/at_client/pq_narrow_sender.feature
void main() {
  final logs = RecordedLogs();
  late XWingKeyPair aliceKey;

  setUpAll(() async {
    logs.installOn(level: 'info');
    aliceKey = await XWingKeyPair.generate();
    registerFallbackValue(AtKey());
    registerFallbackValue(FakeAtKey());
  });

  setUp(logs.records.clear);

  /// What a sender holding pump.dev.x.atsc:rw writes for
  /// `@alice:report.pump.dev.x.atsc@plant`: a record sealed to alice's key at
  /// dev.x.atsc and filed at pump.dev.x.atsc, and a value citing it. Built
  /// by sealing the record at dev.x.atsc and filing it at pump.dev.x.atsc,
  /// which needs no writer, since the seal binds the record's owner and seal
  /// level, not its name.
  Future<_Narrow> narrowShare({String plaintext = 'pressure 4 bar'}) async {
    final ring = InMemoryNskeyKeyRing()
      ..seedPublicOnly(_alice, _recipientLevel,
          publicKey: aliceKey.publicKeyBytes);
    final cache = ContentKeyCache();
    final writer = MockAtClient(posture: PqPosture.pqActive);
    when(() => writer.getCurrentAtSign()).thenReturn(_plant);
    final context = CryptoContext(atClient: writer);
    final ck = ContentKey(Uint8List.fromList(List.generate(32, (i) => i * 7)));
    final sealedAt = AtKey()
      ..key = '${ck.ckKid}.__ck'
      ..namespace = _recipientLevel
      ..sharedBy = _plant
      ..sharedWith = _alice
      ..metadata = Metadata();
    final envelope = await NskeyProvider(keyRing: ring, cache: cache)
        .encrypt(context, sealedAt, ck.toBase64());
    final filed = AtKey()
      ..key = '${ck.ckKid}.__ck'
      ..namespace = _pumpLevel
      ..sharedBy = _plant
      ..sharedWith = _alice
      ..metadata = (Metadata()..appMetadata = sealedAt.metadata.appMetadata);

    cache.putAsCurrent(_alice, _pumpLevel, ck, 'kid');
    final value = AtKey()
      ..key = 'report'
      ..namespace = _pumpLevel
      ..sharedBy = _plant
      ..sharedWith = _alice
      ..metadata = Metadata();
    final ciphertext = await SymmetricAesGcmProvider(cache: cache)
        .encrypt(context, value, plaintext);
    return _Narrow(Map.of(value.metadata.appMetadata!.additional!), ciphertext,
        ck, (key: filed, value: envelope));
  }

  /// A client of alice's policy enrollment holding alice's key at dev.x.atsc
  /// and no content key, whose atServer serves [held] by name, a cached copy
  /// by its original's name, and records the name of every read.
  _Reader policy(Map<String, ({AtKey key, String value})> held) {
    final ring = InMemoryNskeyKeyRing()
      ..seedKeypair(_alice, _recipientLevel,
          publicKey: aliceKey.publicKeyBytes,
          privateKey: aliceKey.privateKeyBytes);
    final config = CryptoConfig.nskey(keyRing: ring);
    final client = MockAtClient(posture: PqPosture.pqActive);
    client.getPreferences().crypto = config;
    when(() => client.getCurrentAtSign()).thenReturn(_alice);
    final reads = <String>[];
    when(() => client.get(any(),
            getRequestOptions: any(named: 'getRequestOptions')))
        .thenAnswer((inv) async {
      final asked = (inv.positionalArguments[0] as AtKey).toString();
      reads.add(asked);
      final stored = held[asked.replaceFirst('cached:', '')];
      if (stored == null) throw AtKeyNotFoundException(asked);
      final fetched = AtKey()
        ..key = stored.key.key
        ..namespace = stored.key.namespace
        ..sharedBy = stored.key.sharedBy
        ..sharedWith = stored.key.sharedWith
        ..metadata = (Metadata()
          ..appMetadata = stored.key.metadata.appMetadata
          ..isEncrypted = true);
      return AtValue()
        ..value =
            await CryptoRuntime(client).decryptForGet(fetched, stored.value);
    });
    return _Reader(
        client,
        config.lookup(symmetricAesGcmCryptoProviderId)
            as SymmetricAesGcmProvider,
        reads);
  }

  /// The value as a notification hands it to a reader: its name split at the
  /// last dot, carrying [stamped] as its appMetadata.
  AtKey received(Map<String, dynamic> stamped) =>
      AtKey.fromString('$_alice:report.$_pumpLevel$_plant')
        ..metadata = (Metadata()
          ..appMetadata = AppMetadata(
              providerId: symmetricAesGcmCryptoProviderId,
              additional: stamped));

  Map<String, ({AtKey key, String value})> serving(_Narrow share) =>
      {share.recordName: share.record};

  /// A copy of [record] whose appMetadata names [ns] as its seal level.
  ({AtKey key, String value}) sealedAtClaim(
      ({AtKey key, String value}) record, Object ns) {
    final claimed = record.key.metadata.appMetadata!;
    return (
      key: AtKey()
        ..key = record.key.key
        ..namespace = record.key.namespace
        ..sharedBy = record.key.sharedBy
        ..sharedWith = record.key.sharedWith
        ..metadata = (Metadata()
          ..appMetadata = AppMetadata(
              providerId: claimed.providerId,
              additional: {...?claimed.additional, 'ns': ns})),
      value: record.value
    );
  }

  const title =
      'A reader refuses a ckNs the value\'s own name does not end with';
  Matcher naming(String claim) =>
      allOf(contains(claim), contains('report.$_pumpLevel'));
  final forged = <String, ({Object ckNs, Matcher named})>{
    'valve.dev.x.atsc': (
      ckNs: 'valve.dev.x.atsc',
      named: naming('"valve.dev.x.atsc"')
    ),
    'pump.dev.x.atsc.other': (
      ckNs: 'pump.dev.x.atsc.other',
      named: naming('"pump.dev.x.atsc.other"')
    ),
    'other.atsc': (ckNs: 'other.atsc', named: naming('"other.atsc"')),
    'ump.dev.x.atsc': (
      ckNs: 'ump.dev.x.atsc',
      named: naming('"ump.dev.x.atsc"')
    ),
    'an empty string': (ckNs: '', named: contains('names "" as its ckNs')),
    'a non-string': (ckNs: 7, named: naming('a ckNs that is not a string')),
  };

  for (final MapEntry(key: label, value: claim) in forged.entries) {
    test(
        '$title: ckNs $label is refused, naming the mismatch, and no record '
        'is read', () async {
      final share = await narrowShare();
      final reader = policy(serving(share));

      await expectLater(
          reader.data.decrypt(
              reader.context,
              received({...share.stamped, 'ckNs': claim.ckNs}),
              share.ciphertext),
          throwsA(isA<AtDecryptionException>()
              .having((e) => e, 'type',
                  isNot(isA<NskeyPrivateUnavailableException>()))
              .having((e) => e.message, 'message', claim.named)));
      expect(reader.reads, isEmpty,
          reason: 'refused before anything is read at the level it names');
    });
  }

  test('$title: ckNs PUMP.dev.x.atsc is treated as pump.dev.x.atsc', () async {
    final share = await narrowShare();
    final reader = policy(serving(share));

    final opened = await reader.data.decrypt(
        reader.context,
        received({...share.stamped, 'ckNs': 'PUMP.dev.x.atsc'}),
        share.ciphertext);

    expect(opened, 'pressure 4 bar');
    expect(reader.reads, contains('cached:${share.recordName}'),
        reason: 'the record is read at the level folded');
  });

  for (final ns in ['valve.dev.x.atsc', 'other.atsc', 'ump.dev.x.atsc']) {
    test(
        '$title: a record at pump.dev.x.atsc sealed at $ns is refused, '
        'naming both levels', () async {
      final share = await narrowShare();
      final reader = policy({
        share.recordName: sealedAtClaim(share.record, ns),
      });

      await expectLater(
          reader.data.decrypt(
              reader.context, received(share.stamped), share.ciphertext),
          throwsA(isA<AtDecryptionException>()
              .having((e) => e, 'type',
                  isNot(isA<NskeyPrivateUnavailableException>()))
              .having(
                  (e) => e.message,
                  'message',
                  allOf(contains('filed at $_pumpLevel'),
                      contains('sealed at "$ns"')))));
      expect(reader.data.cache.get(_alice, _pumpLevel, share.ck.ckKid), isNull);
      expect(reader.data.cache.get(_alice, ns, share.ck.ckKid), isNull);
    });
  }

  test(
      '$title: a record at pump.dev.x.atsc naming an ns that is not a string '
      'is refused, naming it, and is not reported as not yet available',
      () async {
    final share = await narrowShare();
    final reader = policy({share.recordName: sealedAtClaim(share.record, 7)});

    await expectLater(
        reader.data
            .decrypt(reader.context, received(share.stamped), share.ciphertext),
        throwsA(isA<AtDecryptionException>()
            .having((e) => e, 'type',
                isNot(isA<NskeyPrivateUnavailableException>()))
            .having(
                (e) => e, 'type', isNot(isA<ContentKeyUnavailableException>()))
            .having(
                (e) => e.message,
                'message',
                allOf(contains('names an ns that is not a string'),
                    contains('.__ck.$_pumpLevel')))));
    expect(reader.data.cache.get(_alice, _pumpLevel, share.ck.ckKid), isNull);
  });

  /// [stamped] on the value `report.<namespace>`, its name split where its
  /// writer split it.
  AtKey writtenAs(String namespace, Map<String, dynamic> stamped) => AtKey()
    ..key = 'report'
    ..namespace = namespace
    ..sharedBy = _plant
    ..sharedWith = _alice
    ..metadata = (Metadata()
      ..appMetadata = AppMetadata(
          providerId: symmetricAesGcmCryptoProviderId, additional: stamped));

  test('$title: a value naming no ckNs is read at its own namespace', () async {
    final share = await narrowShare();
    final reader = policy(serving(share));

    final opened = await reader.data.decrypt(
        reader.context,
        writtenAs(_pumpLevel, {...share.stamped}..remove('ckNs')),
        share.ciphertext);

    expect(opened, 'pressure 4 bar');
    expect(reader.reads, contains('cached:${share.recordName}'));
  });

  test(
      '$title: a value whose name spells a label of its ckNs in another case '
      'is read at that level, compared folded', () async {
    final share = await narrowShare();
    final reader = policy(serving(share));
    final value =
        writtenAs(_pumpLevel, {...share.stamped, 'ckNs': 'item7.$_pumpLevel'})
          ..key = 'report.Item7';

    await expectLater(
        reader.data.decrypt(reader.context, value, share.ciphertext),
        throwsA(isA<ContentKeyUnavailableException>()),
        reason: 'no record is held at item7.pump.dev.x.atsc');
    expect(
        reader.reads,
        contains(
            'cached:$_alice:${share.ck.ckKid}.__ck.item7.$_pumpLevel$_plant'),
        reason: 'the level the value names is the one read');
  });

  /// alice's namespace-key provider at dev.x.atsc over [cache].
  NskeyProvider openerAtDev(ContentKeyCache cache) => NskeyProvider(
      keyRing: InMemoryNskeyKeyRing()
        ..seedKeypair(_alice, _recipientLevel,
            publicKey: aliceKey.publicKeyBytes,
            privateKey: aliceKey.privateKeyBytes),
      cache: cache);

  CryptoContext asAlice() {
    final client = MockAtClient(posture: PqPosture.pqActive);
    when(() => client.getCurrentAtSign()).thenReturn(_alice);
    return CryptoContext(atClient: client);
  }

  const n2 = 'The same for a stored share, read by its recipient';

  test(
      '$n2: a record read back by its name, split at its last dot, is still '
      'taken as filed at pump.dev.x.atsc', () async {
    final share = await narrowShare();
    final cache = ContentKeyCache();
    final asRead = AtKey.fromString(share.recordName)
      ..metadata =
          (Metadata()..appMetadata = share.record.key.metadata.appMetadata);
    expect(asRead.namespace, 'atsc',
        reason: 'the premise: split at its last dot');

    await openerAtDev(cache).decrypt(asAlice(), asRead, share.record.value);

    expect(cache.get(_alice, _pumpLevel, share.ck.ckKid), isNotNull);
  });

  test(
      '$n2: a record whose name spells its level in another case is kept at '
      'that level folded', () async {
    final share = await narrowShare();
    final cache = ContentKeyCache();
    final spelt = AtKey.fromString(share.recordName
        .replaceFirst('.__ck.$_pumpLevel', '.__ck.PUMP.dev.x.atsc'))
      ..metadata =
          (Metadata()..appMetadata = share.record.key.metadata.appMetadata);
    expect(spelt.key, contains('PUMP.dev.x'),
        reason: 'the premise: the name keeps its case where it was split');

    await openerAtDev(cache).decrypt(asAlice(), spelt, share.record.value);

    expect(cache.get(_alice, _pumpLevel, share.ck.ckKid), isNotNull);
  });

  /// The notification service of a policy client whose atServer serves
  /// [held], and the names it reads; stopped when the test ends.
  Future<({NotificationServiceImpl service, List<String> reads})> build(
      Map<String, ({AtKey key, String value})> held) async {
    final atClient = MockAtClientImpl();
    final reader = policy(held);
    when(() => atClient.getCurrentAtSign()).thenReturn(_alice);
    when(() => atClient.atSign).thenReturn(_alice.toAtsign());
    when(() => atClient.getPreferences())
        .thenReturn(reader.client.getPreferences());
    when(() => atClient.get(any(),
            getRequestOptions: any(named: 'getRequestOptions')))
        .thenAnswer((inv) => reader.client.get(
            inv.positionalArguments[0] as AtKey,
            getRequestOptions:
                inv.namedArguments[#getRequestOptions] as GetRequestOptions?));
    when(() => atClient.put(any(), any(),
            putRequestOptions: any(named: 'putRequestOptions')))
        .thenAnswer((_) async => true);
    final service = await NotificationServiceImpl.create(atClient,
        monitor: _IdleMonitor(),
        secondaryAddressFinder: defaultAtDirectory) as NotificationServiceImpl;
    addTearDown(service.stopAllSubscriptions);
    return (service: service, reads: reader.reads);
  }

  String frame(Map<String, dynamic> stamped, String ciphertext) =>
      'notification: ${jsonEncode({
            'id': 'n-${stamped.hashCode}',
            'key': '$_alice:report.$_pumpLevel$_plant',
            'from': _plant,
            'to': _alice,
            'epochMillis': DateTime.now().millisecondsSinceEpoch,
            'value': ciphertext,
            'operation': 'update',
            'messageType': MessageTypeEnum.key.toString(),
            AtConstants.isEncrypted: true,
            'metadata': {
              AtConstants.appMetadata: Metadata.encodeAppMetadata(AppMetadata(
                  providerId: symmetricAesGcmCryptoProviderId,
                  additional: stamped)),
            },
          })}\n';

  Future<({List<AtNotification> opened, List<DroppedNotification> dropped})>
      deliver(NotificationServiceImpl service, String frame) async {
    final opened = <AtNotification>[];
    final dropped = <DroppedNotification>[];
    service.subscribe(shouldDecrypt: true).listen(opened.add);
    final sub = service.droppedEvents.listen(dropped.add);
    await service.handleNotificationReceipt(frame);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await sub.cancel();
    return (opened: opened, dropped: dropped);
  }

  test(
      '$title: a ckNs the name does not end with drops the notification '
      'with a warning naming it and its sender, and parks nothing', () async {
    final share = await narrowShare();
    final (:service, :reads) = await build(serving(share));

    final seen = await deliver(
        service,
        frame(
            {...share.stamped, 'ckNs': 'valve.dev.x.atsc'}, share.ciphertext));

    expect(seen.opened, isEmpty);
    expect(
        seen.dropped.map((d) => d.key), ['$_alice:report.$_pumpLevel$_plant']);
    expect(
        logs.at('WARNING').where((m) =>
            m.contains(
                'Dropping notification $_alice:report.$_pumpLevel$_plant') &&
            m.contains('"valve.dev.x.atsc"') &&
            m.contains('$_plant sent')),
        hasLength(1));
    expect(service.parkedTotal, 0,
        reason: 'nothing a later filing could fix, so nothing waits');
    expect(reads.where((r) => r.contains('.__ck.')), isEmpty);
  });

  test(
      '$title: a record sealed at a level it is not filed beneath drops '
      'the notification with a warning, and parks nothing', () async {
    final share = await narrowShare();
    final (:service, reads: _) = await build({
      share.recordName: sealedAtClaim(share.record, 'valve.dev.x.atsc'),
    });

    final seen = await deliver(service, frame(share.stamped, share.ciphertext));

    expect(seen.opened, isEmpty);
    expect(
        seen.dropped.map((d) => d.key), ['$_alice:report.$_pumpLevel$_plant']);
    expect(
        logs.at('WARNING').where((m) =>
            m.contains(
                'Dropping notification $_alice:report.$_pumpLevel$_plant') &&
            m.contains('sealed at "valve.dev.x.atsc"') &&
            m.contains('of $_plant')),
        hasLength(1));
    expect(service.parkedTotal, 0,
        reason: 'a reader holding no private for valve.dev.x.atsc would '
            'otherwise wait for one');
  });

  test('$title: the honest value is delivered and opened — the control',
      () async {
    final share = await narrowShare();
    final (:service, reads: _) = await build(serving(share));

    final seen = await deliver(service, frame(share.stamped, share.ciphertext));

    expect(seen.opened.map((n) => n.value), ['pressure 4 bar']);
    expect(seen.dropped, isEmpty);
  });

  test(
      'The same for a stored share, read by its recipient: a policy client '
      'holding no content key opens it from the record at the filing level',
      () async {
    final share = await narrowShare();
    final reader = policy(serving(share));

    final opened = await reader.data
        .decrypt(reader.context, received(share.stamped), share.ciphertext);

    expect(opened, 'pressure 4 bar');
    expect(reader.reads.first, 'cached:${share.recordName}');
    expect(reader.reads.where((r) => r.contains('.__ck.$_recipientLevel@')),
        isEmpty);
    expect(reader.data.cache.get(_alice, _pumpLevel, share.ck.ckKid)?.bytes,
        share.ck.bytes,
        reason: 'kept at the level it is filed at, where values cite it');
    expect(
        reader.data.cache.get(_alice, _recipientLevel, share.ck.ckKid), isNull,
        reason: 'not at the level of the key it is sealed to');
  });

  test(
      'Replacing a content key works for a narrow sender, and cleans up where '
      'it was filed: the reader\'s cached content key is evicted when its '
      'record goes', () async {
    final share = await narrowShare();
    final reader = policy(serving(share));
    await reader.data
        .decrypt(reader.context, received(share.stamped), share.ciphertext);
    expect(reader.data.cache.get(_alice, _pumpLevel, share.ck.ckKid), isNotNull,
        reason: 'precondition: opened');

    ContentKeyEviction(reader.data.cache).onSyncProgressEvent(SyncProgress()
      ..atSign = _alice
      ..syncStatus = SyncStatus.success
      ..keyInfoList = [
        KeyInfo('cached:${share.recordName}', SyncDirection.remoteToLocal,
            CommitOp.DELETE)
      ]);

    expect(reader.data.cache.get(_alice, _pumpLevel, share.ck.ckKid), isNull);
    await expectLater(
        reader.data.decrypt(policy(const {}).context, received(share.stamped),
            share.ciphertext),
        throwsA(isA<ContentKeyUnavailableException>()),
        reason: 'with its record gone from the atServer, the value no longer '
            'opens');
  });
}
