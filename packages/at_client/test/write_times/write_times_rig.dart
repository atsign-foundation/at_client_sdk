/// Catalogue: features/at_client/write_carries_times.feature
library;

import 'dart:convert';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/pq_startup_gates.dart';
import 'package:test/test.dart';

import '../test_utils/fake_at_server.dart';
import '../test_utils/ml_dsa_keyfile.dart';
import '../test_utils/mocks.dart';
import '../test_utils/transport.dart';

const atSign = '@alice';
const namespace = 'wavi';

const hour = Duration(hours: 1);

/// Where a put goes and what it asks of the SDK.
class Route {
  const Route(this.name,
      {required this.remote,
      this.public = false,
      this.shouldEncrypt = true,
      this.alreadyEncrypted = false});

  final String name;
  final bool remote;
  final bool public;
  final bool shouldEncrypt;
  final bool alreadyEncrypted;

  PutRequestOptions options() {
    final options = PutRequestOptions()
      ..shouldEncrypt = shouldEncrypt
      ..alreadyEncrypted = alreadyEncrypted;
    if (remote) options.useRemoteAtServer = true;
    return options;
  }

  AtKey key(String name) => public
      ? AtKey.public(name, namespace: namespace, sharedBy: atSign).build()
      : AtKey.self(name, namespace: namespace, sharedBy: atSign).build();
}

const deviceWrite = Route('device write', remote: false);

const everyRoute = [
  deviceWrite,
  Route('remote public', remote: true, public: true),
  Route('remote encrypted', remote: true),
  Route('alreadyEncrypted, device write',
      remote: false, shouldEncrypt: false, alreadyEncrypted: true),
  Route('alreadyEncrypted, remote',
      remote: true, shouldEncrypt: false, alreadyEncrypted: true),
  Route('shouldEncrypt: false, device write',
      remote: false, shouldEncrypt: false),
  Route('shouldEncrypt: false, remote', remote: true, shouldEncrypt: false),
];

final remoteRoutes = everyRoute.where((route) => route.remote).toList();

/// [time] in UTC at the millisecond precision every store keeps.
DateTime toMillis(DateTime time) =>
    DateTime.fromMillisecondsSinceEpoch(time.millisecondsSinceEpoch,
        isUtc: true);

/// The instant [offset] from now, in UTC at millisecond precision.
DateTime fromNow(Duration offset) => toMillis(DateTime.now().add(offset));

Matcher between(DateTime from, DateTime to) => isA<DateTime>().having(
    (time) => !time.isBefore(from) && !time.isAfter(to),
    'within $from .. $to',
    isTrue);

/// The instants just before and just after a call, which bracket the one
/// reading of the clock the call makes.
class Call {
  Call._(this.from, this.to);

  final DateTime from;
  final DateTime to;

  static Future<Call> of(Future<Object?> Function() body) async {
    final from = toMillis(DateTime.now());
    await body();
    return Call._(
        from, toMillis(DateTime.now()).add(const Duration(milliseconds: 1)));
  }

  /// Matches the instant of the call moved by [offset].
  Matcher instant([Duration offset = Duration.zero]) =>
      between(from.add(offset), to.add(offset));

  /// Matches the milliseconds from the call to [time].
  Matcher millisUntil(DateTime time) => allOf(
      isNotNull,
      inInclusiveRange(time.difference(to).inMilliseconds - 1,
          time.difference(from).inMilliseconds + 1));
}

/// The times a write states: read from the command the atServer was sent, or
/// from the record the device stored.
class Stated {
  Stated(
      {this.ttl,
      this.ttb,
      this.expiresAt,
      this.availableAt,
      this.createdAt,
      this.updatedAt});

  final int? ttl;
  final int? ttb;
  final DateTime? expiresAt;
  final DateTime? availableAt;
  final DateTime? createdAt;
  final DateTime? updatedAt;

  @override
  String toString() => 'ttl=$ttl ttb=$ttb expiresAt=$expiresAt '
      'availableAt=$availableAt createdAt=$createdAt updatedAt=$updatedAt';
}

/// The times a record already held carries, for [Rig.readBack].
class Held {
  Held(
      {this.ttl,
      this.ttb,
      this.expiresAt,
      this.availableAt,
      DateTime? createdAt,
      DateTime? updatedAt})
      : createdAt = createdAt ?? fromNow(const Duration(days: -2)),
        updatedAt = updatedAt ?? fromNow(const Duration(days: -1));

  final int? ttl;
  final int? ttb;
  final DateTime? expiresAt;
  final DateTime? availableAt;
  final DateTime createdAt;
  final DateTime updatedAt;
}

class _Record {
  _Record(this.value, this.metaData);

  String? value;
  final Map<String, dynamic> metaData;
}

/// A real client over a [FakeAtServer] that holds records as an atServer
/// does, and in-memory storage.
class Rig {
  Rig._(this.server);

  final FakeAtServer server;
  late final AtClient client;

  final Map<String, _Record> _atServer = {};

  /// Every `update` command the atServer was sent, oldest first.
  final List<String> updates = [];

  static final RsaKeyPair _encryptionKeyPair = RsaKeyPair.generate();
  static final String _selfKey = AESKey.generate(32).key;

  static Future<Rig> open(
      {RemoteLocalPref? remoteLocalPref,
      AtClientStorage? storage,
      CryptoConfig? crypto,
      PqPosture posture = PqPosture.legacy}) async {
    final rig = Rig._(FakeAtServer(atSign: atSign));
    rig.server.answerVerb = rig._answer;
    final preference = AtClientPreference(
        posture: posture, pqStartupGates: const PqStartupGates.inert())
      ..namespace = namespace
      ..monitorAutoStart = false;
    if (remoteLocalPref != null) preference.remoteLocalPref = remoteLocalPref;
    if (crypto != null) preference.crypto = crypto;
    rig.client = await buildAtClient(
        atSign: atSign,
        namespace: namespace,
        preference: preference,
        secondaryAddressFinder: defaultAtDirectory,
        atKeysIo: await keyfileHolding(atSign,
            encryptionKeyPair: _encryptionKeyPair, selfEncryptionKey: _selfKey),
        lookUps: rig.server.lookUps,
        storage: storage ??
            InMemoryAtClientStorage(atSign: atSign, closedByClient: true),
        // NOTE: a device write stays queued, so no push reaches the atServer
        // among the commands a test reads.
        syncServiceBuilder: (_) => MockSyncService());
    addTearDown(rig.client.stop);
    await (rig.client as AtClientImpl).pqBootstrap?.startupComplete;
    // NOTE: the fake accepts the client's credential, as an atServer accepts
    // the atSign's own PKAM, so an authenticated command reaches it.
    rig.client.getRemoteSecondary()!.atLookUp.authenticator = (_) async => true;
    return rig;
  }

  Future<bool> put(Route route, AtKey key, [String value = 'the value']) =>
      client.put(key, value, putRequestOptions: route.options());

  /// What the last write of [key] stated, on the route it took.
  Future<Stated> written(Route route, AtKey key) async =>
      route.remote ? sent(key) : await stored(key);

  /// The times in the last `update` command sent for [key].
  Stated sent(AtKey key) {
    final params = updates.reversed
        .map(_paramsOf)
        .firstWhere((params) => _nameOf(params) == key.toString(),
            orElse: () => fail('the atServer was sent no update of $key; '
                'it was sent $updates'));
    DateTime? time(String name) =>
        params[name] == null ? null : DateTime.parse(params[name]!);
    int? millis(String name) =>
        params[name] == null ? null : int.parse(params[name]!);
    return Stated(
        ttl: millis('ttl'),
        ttb: millis('ttb'),
        expiresAt: time('expiresAt'),
        availableAt: time('availableAt'),
        createdAt: time('createdAt'),
        updatedAt: time('updatedAt'));
  }

  /// The times in the record the device holds for [key].
  Future<Stated> stored(AtKey key) async {
    final metaData =
        await client.getLocalSecondary()!.keyStore!.getMeta(key.toString());
    if (metaData == null) fail('the device holds no record of $key');
    return Stated(
        ttl: metaData.ttl,
        ttb: metaData.ttb,
        expiresAt: metaData.expiresAt?.toUtc(),
        availableAt: metaData.availableAt?.toUtc(),
        createdAt: metaData.createdAt?.toUtc(),
        updatedAt: metaData.updatedAt?.toUtc());
  }

  /// Writes a record on [route], gives it [held]'s times where the route keeps
  /// it, and returns its key as a `get` leaves it.
  Future<AtKey> readBack(Route route, String name, Held held,
      {String value = 'first value'}) async {
    await seed(route, name, held, value: value);
    final key = route.key(name);
    final read = await client.get(key,
        getRequestOptions: route.remote
            ? (GetRequestOptions()..useRemoteAtServer = true)
            : null);
    expect(read.value, value, reason: 'the record the test starts from');
    expect(key.metadata.createdAt, held.createdAt,
        reason: 'the get leaves the record\'s times on the key');
    return key;
  }

  Future<void> seed(Route route, String name, Held held,
      {String value = 'first value'}) async {
    final key = route.key(name);
    await put(route, key, value);
    if (route.remote) {
      final metaData = _atServer[key.toString()]!.metaData;
      for (final MapEntry(key: field, value: time) in {
        'expiresAt': held.expiresAt,
        'availableAt': held.availableAt,
        'createdAt': held.createdAt,
        'updatedAt': held.updatedAt,
      }.entries) {
        metaData[field] = time?.toString();
      }
      metaData['ttl'] = held.ttl;
      metaData['ttb'] = held.ttb;
      return;
    }
    final keyStore = client.getLocalSecondary()!.keyStore!;
    final data = (await keyStore.get(key.toString()))!;
    data.metaData!
      ..ttl = held.ttl
      ..ttb = held.ttb
      ..expiresAt = held.expiresAt
      ..availableAt = held.availableAt
      ..createdAt = held.createdAt
      ..updatedAt = held.updatedAt;
    await keyStore.restore(key.toString(), data);
    await client.getLocalSecondary()!.removeFromSyncQueue(key.toString());
  }

  static Map<String, String?> _paramsOf(String command) {
    final line = command.substring(0, command.length - 1);
    final params = VerbUtil.getVerbParam(
        line.startsWith('update:meta')
            ? VerbSyntax.update_meta
            : VerbSyntax.update,
        line);
    if (params == null) fail('not an update command: $command');
    return params;
  }

  static String _nameOf(Map<String, String?> params) {
    final scope = params['publicScope'] != null
        ? 'public:'
        : params['forAtSign'] != null
            ? '@${params['forAtSign']}:'
            : '';
    return '$scope${params['atKey']}@${params['atSign']}';
  }

  /// Keeps what an `update` sets, leaving every field it does not name, and
  /// serves it to a `llookup`.
  String? _answer(String command) {
    if (command.startsWith('update:')) {
      updates.add(command);
      final params = _paramsOf(command);
      final record =
          _atServer.putIfAbsent(_nameOf(params), () => _Record(null, {}));
      if (!command.startsWith('update:meta')) record.value = params['value'];
      for (final field in [
        'createdAt',
        'updatedAt',
        'expiresAt',
        'availableAt',
        'dataSignature',
        'sharedKeyStatus',
        'sharedKeyEnc',
        'pubKeyCS',
        'encoding',
        'encKeyName',
        'encAlgo',
        'ivNonce',
        'skeEncKeyName',
        'skeEncAlgo',
      ]) {
        if (params[field] != null) record.metaData[field] = params[field];
      }
      for (final field in ['ttl', 'ttb', 'ttr']) {
        if (params[field] != null) {
          record.metaData[field] = int.parse(params[field]!);
        }
      }
      for (final field in ['ccd', 'isBinary', 'isEncrypted', 'immutable']) {
        if (params[field] != null) {
          record.metaData[field] = params[field] == 'true';
        }
      }
      if (params['appMetadata'] != null) {
        record.metaData['appMetadata'] =
            Metadata.decodeAppMetadata(params['appMetadata'])!.toJson();
      }
      return 'data:1';
    }
    if (command.startsWith('llookup:')) {
      final name =
          command.trim().replaceFirst(RegExp(r'^llookup:(all:|meta:)?'), '');
      final record = _atServer[name];
      if (record == null) {
        return 'error:AT0015-key not found : $name does not exist in keystore';
      }
      return 'data:${jsonEncode({
            'key': name,
            'data': record.value,
            'metaData': record.metaData,
          })}';
    }
    return null;
  }
}
