import 'dart:async';
import 'dart:convert';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client_io.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/pq_client_bootstrap.dart'
    show PqStartupGates;
import 'package:at_client/src/manager/monitor.dart' show Monitor;
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_client/src/service/sync_service_impl.dart';
import 'package:at_client/src/transformer/request_transformer/notify_request_transformer.dart';
import 'package:at_client/src/transformer/response_transformer/notification_response_transformer.dart';
import 'package:at_commons/at_builders.dart';
import 'package:crypto/crypto.dart' show sha512;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/ml_dsa_keyfile.dart' show keyfileHolding;
import 'test_utils/no_keys.dart';
import 'test_utils/no_op_services.dart';
import 'test_utils/transport.dart';

const _alice = '@alice';
const _bob = '@bob';
const _namespace = 'todos';

// NOTE: the marker is a frozen wire value: releases already in the field
// compare it with their own key's digest, so these are raw literals, not the
// constant that defines it.
const _marker = ':pubKeyHash:post-quantum-not-legacy:hashingAlgo:sha512:';

/// One atSign's post-quantum providers over its own key ring.
class _Providers {
  final InMemoryNskeyKeyRing ring = InMemoryNskeyKeyRing();
  final ContentKeyCache cache = ContentKeyCache();
  late final CkManager manager = CkManager(cache: cache, keyRing: ring);
  late final NskeyProvider nskey = NskeyProvider(keyRing: ring, cache: cache);
  late final SymmetricAesGcmProvider data =
      SymmetricAesGcmProvider(cache: cache, ckManager: manager);

  CryptoConfig get config => CryptoConfig(
      defaultProviderId: data.id, providers: [data, nskey], keyRing: ring);
}

/// A monitor that never connects.
class _QuietMonitor extends Fake implements Monitor {
  @override
  Future<void> close() async {}

  @override
  Future<void> stop() async {}
}

/// Alice's atServer: it keeps every `update:` and `notify:` command alice's
/// client sends, and serves bob's legacy encryption public key.
class _AliceServer {
  final MockRemoteSecondary remote = MockRemoteSecondary();
  final List<String> updates = [];
  final List<String> notifies = [];

  _AliceServer(String bobsLegacyPublicKey) {
    final lookUp = MockAtLookupImpl();
    when(() => remote.atLookUp).thenReturn(lookUp);
    when(() => remote.executeVerb(any())).thenAnswer((inv) async {
      final builder = inv.positionalArguments.first as VerbBuilder;
      final command = builder.buildCommand();
      if (builder is UpdateVerbBuilder) {
        updates.add(command);
        return 'data:1';
      }
      if (builder is LLookupVerbBuilder &&
          builder.atKey.key.startsWith(AtConstants.atEncryptionSharedKey)) {
        return 'data:null';
      }
      if (builder is PLookupVerbBuilder &&
          command == 'plookup:publickey$_bob\n') {
        return 'data:$bobsLegacyPublicKey';
      }
      throw StateError('no atServer answer for $command');
    });
    when(() => remote.executeCommand(any(), auth: any(named: 'auth')))
        .thenAnswer((inv) async {
      final command = inv.positionalArguments.first as String;
      if (command == 'info\n') return 'data:{}';
      if (command.startsWith('notify:')) {
        notifies.add(command);
        return 'data:1';
      }
      throw StateError('no atServer answer for $command');
    });
  }

  /// The one `update:` command for [key], an atServer key name.
  String updateOf(String key) =>
      updates.singleWhere((c) => c.endsWith(':$key ${_valueOf(c)}\n'),
          orElse: () => fail('no single update of $key in $updates'));

  static String _valueOf(String command) =>
      command.substring(command.lastIndexOf(' ') + 1).trim();
}

/// Bob's atServer: it serves the records alice's commands wrote, as the
/// atServer stores and serves them.
class _BobServer {
  final MockRemoteSecondary remote = MockRemoteSecondary();

  /// The records by the name a `lookup:` asks for, as `metaData` and value.
  final Map<String, ({Map metaData, String value})> records = {};

  _BobServer() {
    final lookUp = MockAtLookupImpl();
    when(() => remote.atLookUp).thenReturn(lookUp);
    when(() => remote.executeVerb(any())).thenAnswer((inv) async {
      final command =
          (inv.positionalArguments.first as VerbBuilder).buildCommand();
      // NOTE: a record written with a ttr is also served as bob's cached
      // copy, as the atServer caches it on receipt.
      final lookup =
          RegExp(r'^(?:lookup|llookup):(all|meta):(cached:@bob:)?(.+)\n$')
              .firstMatch(command);
      if (lookup == null) throw StateError('no atServer answer for $command');
      final name = lookup.group(3)!;
      final record = records[name];
      if (record == null ||
          (lookup.group(2) != null && record.metaData['ttr'] == null)) {
        throw AtKeyNotFoundException(name);
      }
      return lookup.group(1) == 'meta'
          ? 'data:${jsonEncode(record.metaData)}'
          : 'data:${jsonEncode({
                  'key': name,
                  'data': record.value,
                  'metaData': record.metaData,
                })}';
    });
    when(() => remote.executeCommand(any(), auth: any(named: 'auth')))
        .thenAnswer((inv) async {
      final command = inv.positionalArguments.first as String;
      if (command == 'info\n') return 'data:{}';
      throw StateError('no atServer answer for $command');
    });
  }

  /// Stores an `update:` command alice's client sent to bob, as the atServer
  /// parses it with the shared grammar.
  void store(String command) {
    final parsed = UpdateVerbBuilder.getBuilder(command.trim())!;
    final key = parsed.atKey;
    records['${key.key}${key.sharedBy}'] =
        (metaData: parsed.atKey.metadata.toJson(), value: parsed.value);
  }
}

/// The notification an atServer's monitor hands bob for [command], a
/// `notify:` alice's client sent, parsed with the shared grammar and framed
/// as the atServer frames it.
AtNotification _delivered(String command) {
  final p = VerbUtil.getVerbParam(VerbSyntax.notify, command.trim())!;
  final hash = p[AtConstants.sharedWithPublicKeyHash];
  return AtNotification.fromJson({
    'id': p['id'],
    'from': '@${p['atSign']}',
    'to': '@${p['forAtSign']}',
    'key': '@${p['forAtSign']}:${p['atKey']}@${p['atSign']}',
    'value': p['value'],
    'operation': p['operation'],
    'epochMillis': DateTime.now().millisecondsSinceEpoch,
    'messageType': 'MessageType.key',
    AtConstants.isEncrypted: p[AtConstants.isEncrypted] == 'true',
    'metadata': {
      AtConstants.sharedWithPublicKeyHash: hash == null
          ? null
          : jsonEncode({
              'hash': hash,
              'hashingAlgo': p[AtConstants.sharedWithPublicKeyHashingAlgo],
            }),
      AtConstants.appMetadata:
          Metadata.decodeAppMetadata(p[AtConstants.appMetadata])?.toJson(),
    },
  });
}

/// The provider id a command's `appMetadata` names.
String? _providerIn(String command) {
  final encoded =
      RegExp(r':appMetadata:([^:@\s]+):').firstMatch(command)?.group(1);
  return encoded == null
      ? null
      : Metadata.decodeAppMetadata(encoded)?.providerId;
}

/// Every write at_client seals with a post-quantum provider carries a public
/// key hash older at_client releases check before decrypting, and skip the
/// value on; a legacy write keeps its real hash, an unencrypted one carries
/// none, and the current client reads a marked value as before.
///
/// Catalogue: features/at_client/pq_legacy_marker.feature
void main() {
  late XWingKeyPair bobsNskey;
  late RsaKeyPair alicesRsa;
  late RsaKeyPair bobsRsa;

  setUpAll(() async {
    bobsNskey = await XWingKeyPair.generate();
    alicesRsa = RsaKeyPair.generate();
    bobsRsa = RsaKeyPair.generate();
    registerFallbackValue(UpdateVerbBuilder());
  });

  /// The hash of bob's legacy encryption public key a legacy write carries.
  String bobsLegacyHash() =>
      sha512.convert(utf8.encode(bobsRsa.atPublicKey.publicKey)).toString();

  /// Alice's client at [posture] writing to [server], with [providers]
  /// configured unless [posture] configures none.
  Future<AtClientImpl> alice(_AliceServer server,
      {_Providers? providers,
      PqPosture posture = PqPosture.pqActive,
      bool fallback = false}) async {
    final preference = AtClientPreference(
        posture: posture, pqStartupGates: const PqStartupGates.inert())
      ..namespace = _namespace
      ..allowLegacyCryptoFallback = fallback;
    if (providers != null) preference.crypto = providers.config;
    final built = await AtClientImpl.create(_alice, _namespace, preference,
            lookUps: loopbackLookUps(),
            secondaryAddressFinder: defaultAtDirectory,
            atKeysIo: await keyfileHolding(_alice,
                encryptionKeyPair: alicesRsa,
                selfEncryptionKey: AESKey.generate(32).key),
            remoteSecondary: server.remote,
            storage:
                InMemoryAtClientStorage(atSign: _alice, closedByClient: true))
        as AtClientImpl;
    addTearDown(built.stop);
    built.syncService = NoOpSyncService();
    await built.pqBootstrap?.startupComplete;
    providers?.manager.rotateOwnNamespaceKeyIfAsked = null;
    return built;
  }

  /// Alice's providers at pqActive, holding her key at todos, with bob
  /// advertising his key there unless [bobAdvertises] is false.
  Future<_Providers> background({bool bobAdvertises = true}) async {
    final p = _Providers();
    final alicesNskey = await XWingKeyPair.generate();
    p.ring.seedKeypair(_alice, _namespace,
        publicKey: alicesNskey.publicKeyBytes,
        privateKey: alicesNskey.privateKeyBytes);
    if (bobAdvertises) {
      p.ring.seedPublicOnly(_bob, _namespace,
          publicKey: bobsNskey.publicKeyBytes);
    }
    return p;
  }

  AtKey toBob() => AtKey.fromString('$_bob:x.$_namespace$_alice');

  /// The `notify:` command alice's client sends for [key] carrying [value].
  Future<String> notify(AtClient client, AtKey key, String value,
      {bool encrypt = true}) async {
    final params = NotificationParams.forUpdate(key, value: value);
    // NOTE: NotificationService.notify sets this before it transforms.
    params.atKey.metadata.isEncrypted = encrypt;
    final builder =
        await NotificationRequestTransformer(client).transform(params);
    return builder.buildCommand();
  }

  test('A post-quantum notification carries the marker', () async {
    final server = _AliceServer(bobsRsa.atPublicKey.publicKey);
    final client = await alice(server, providers: await background());

    final command = await notify(client, toBob(), 'memo');

    expect(_providerIn(command), 'at/symmetric/AES/GCM',
        reason: 'the premise: the notification was sealed post-quantum');
    expect(command, contains(_marker),
        reason: 'A post-quantum notification carries the marker');
  });

  test(
      'A post-quantum notification sent without a notify request carries the '
      'marker', () async {
    final server = _AliceServer(bobsRsa.atPublicKey.publicKey);
    final client = await alice(server, providers: await background());
    final service = await NotificationServiceImpl.create(client,
        monitor: _QuietMonitor(),
        secondaryAddressFinder: defaultAtDirectory) as NotificationServiceImpl;

    await service.send(
        to: _bob.toAtsign(), idAndNamespace: 'x.$_namespace', body: 'memo');

    final command = server.notifies.single;
    expect(_providerIn(command), 'at/symmetric/AES/GCM',
        reason: 'the premise: the notification was sealed post-quantum');
    expect(command, contains(_marker),
        reason: 'A post-quantum notification sent without a notify request '
            'carries the marker');
  });

  test('A post-quantum put carries the marker', () async {
    final server = _AliceServer(bobsRsa.atPublicKey.publicKey);
    final client = await alice(server, providers: await background());

    await client.put(toBob(), 'memo',
        putRequestOptions: PutRequestOptions()..useRemoteAtServer = true);

    final command = server.updateOf('$_bob:x.$_namespace$_alice');
    expect(_providerIn(command), 'at/symmetric/AES/GCM',
        reason: 'the premise: the record was sealed post-quantum');
    expect(command, contains(_marker),
        reason: 'A post-quantum put carries the marker');
  });

  /// Every command [client]'s sync pushes to the atServer, once one for
  /// [name] is among them: a real sync service over the client's local
  /// storage and sync queue, whose atServer accepts every batch entry.
  Future<List<String>> pushedBySync(AtClient client, String name) async {
    final remote = MockRemoteSecondary();
    // NOTE: the commit id each round reads, the same on both sides, so the
    // round pushes the queue and pulls nothing.
    when(() => remote.executeVerb(any()))
        .thenAnswer((_) async => 'data:[{"value":"7"}]');
    final commands = <String>[];
    final reached = Completer<void>();
    when(() => remote.executeCommand(any(that: startsWith('batch:')),
        auth: any(named: 'auth'))).thenAnswer((inv) async {
      final entries = jsonDecode((inv.positionalArguments.first as String)
          .trim()
          .substring('batch:'.length)) as List;
      commands.addAll([for (final e in entries) e['command'] as String]);
      if (!reached.isCompleted && commands.any((c) => c.contains(':$name '))) {
        reached.complete();
      }
      return 'data:${jsonEncode([
            for (final e in entries)
              {
                'id': e['id'],
                'response': {'data': '7'}
              }
          ])}';
    });
    final owner = MockAtClient(posture: PqPosture.pqActive);
    when(() => owner.getCurrentAtSign()).thenReturn(_alice);
    when(() => owner.enrollmentId).thenReturn(null);
    when(() => owner.getLocalSecondary())
        .thenReturn(client.getLocalSecondary());
    when(() => owner.get(any()))
        .thenAnswer((_) async => AtValue()..value = '7');
    final notifications = MockNotificationService();
    when(() => notifications.subscribe(
            regex: any(named: 'regex'),
            shouldDecrypt: any(named: 'shouldDecrypt')))
        .thenAnswer((_) => const Stream<AtNotification>.empty());
    when(() => owner.notificationService).thenReturn(notifications);
    final sync = await SyncServiceImpl.create(owner,
        remoteSecondary: remote, warmStartSync: false) as SyncServiceImpl;
    addTearDown(sync.close);

    sync.sync();
    await reached.future.timeout(const Duration(seconds: 10));
    return commands;
  }

  test('A post-quantum put with the default routing carries the marker',
      () async {
    final server = _AliceServer(bobsRsa.atPublicKey.publicKey);
    final client = await alice(server, providers: await background());
    const name = '$_bob:x.$_namespace$_alice';

    await client.put(toBob(), 'memo');

    expect(server.updates.where((c) => c.contains(':$name ')), isEmpty,
        reason: 'the premise: the put went to local storage, not to the '
            'atServer');
    final stored = await client.getLocalSecondary()!.keyStore!.getMeta(name);
    expect(stored?.appMetadata?.providerId, 'at/symmetric/AES/GCM',
        reason: 'the premise: the record was sealed post-quantum');
    expect(stored?.pubKeyHash?.hash, 'post-quantum-not-legacy',
        reason: 'A post-quantum put with the default routing carries the '
            'marker: the record in her local storage carries the marker as '
            'its public key hash');
    expect(stored?.pubKeyHash?.hashingAlgo, 'sha512',
        reason: 'A post-quantum put with the default routing carries the '
            'marker: under the algorithm sha512');

    final pushed = await pushedBySync(client, name);

    final update = pushed.singleWhere((c) => c.contains(':$name '),
        orElse: () => fail('no single sync update of $name in $pushed'));
    expect(update, startsWith('update:'),
        reason: 'the premise: sync sends the record as an update');
    expect(update, contains(_marker),
        reason: 'A post-quantum put with the default routing carries the '
            'marker: the update that sync sends to the atServer carries it '
            'too');
  });

  test("A content key's conveyance carries the marker", () async {
    final server = _AliceServer(bobsRsa.atPublicKey.publicKey);
    final client = await alice(server, providers: await background());

    await client.put(toBob(), 'memo',
        putRequestOptions: PutRequestOptions()..useRemoteAtServer = true);

    final conveyances =
        server.updates.where((c) => c.contains('.__ck.$_namespace$_alice '));
    expect(conveyances.where((c) => c.contains(':$_bob:')), hasLength(1),
        reason: "the premise: bob's conveyance went out, through a put that "
            'seals it');
    expect(conveyances.where((c) => !c.contains(':$_bob:')), hasLength(1),
        reason: "the premise: alice's own sibling copy went out, sealed before "
            'its put');
    for (final command in conveyances) {
      expect(command, contains(_marker),
          reason: "A content key's conveyance carries the marker");
      expect(_providerIn(command), 'at/nskey/XWING',
          reason: 'it was sealed post-quantum');
    }
  });

  test('A legacy write carries its real public key hash', () async {
    final server = _AliceServer(bobsRsa.atPublicKey.publicKey);
    final client = await alice(server, posture: PqPosture.legacy);

    final command = await notify(client, toBob(), 'memo');

    expect(_providerIn(command), 'legacy',
        reason: 'the premise: the notification was sealed legacy');
    expect(command,
        contains(':pubKeyHash:${bobsLegacyHash()}:hashingAlgo:sha512:'),
        reason: 'A legacy write carries its real public key hash');
    expect(command, isNot(contains('post-quantum-not-legacy')));
  });

  test('A write that falls back to legacy carries its real public key hash',
      () async {
    final server = _AliceServer(bobsRsa.atPublicKey.publicKey);
    final client = await alice(server,
        providers: await background(bobAdvertises: false),
        posture: PqPosture.pqActive.copyWith(disallowLegacyEncryption: false),
        fallback: true);

    final command = await notify(client, toBob(), 'memo');

    expect(_providerIn(command), 'legacy',
        reason: 'the premise: with no key from bob, the write fell back to '
            'legacy');
    expect(command,
        contains(':pubKeyHash:${bobsLegacyHash()}:hashingAlgo:sha512:'),
        reason: 'A write that falls back to legacy carries its real public '
            'key hash');
    expect(command, isNot(contains('post-quantum-not-legacy')),
        reason: 'A write that falls back to legacy carries its real public '
            'key hash, not the marker');
  });

  test('An unencrypted write carries no public key hash', () async {
    final server = _AliceServer(bobsRsa.atPublicKey.publicKey);
    final client = await alice(server, providers: await background());

    final command = await notify(client, toBob(), 'memo', encrypt: false);

    expect(command, contains(':memo\n'),
        reason: 'the premise: the value went as given, unencrypted');
    expect(command, isNot(contains(':pubKeyHash:')),
        reason: 'An unencrypted write carries no public key hash');
    expect(command, isNot(contains(':hashingAlgo:')),
        reason: 'An unencrypted write carries no public key hash');
  });

  test(
      'The current at_client opens a marked notification and reads a marked '
      'record', () async {
    final aliceServer = _AliceServer(bobsRsa.atPublicKey.publicKey);
    final writer = await alice(aliceServer, providers: await background());
    final notified = await notify(writer, toBob(), 'memo by notify');
    await writer.put(toBob(), 'memo by put',
        putRequestOptions: PutRequestOptions()..useRemoteAtServer = true);

    final bobServer = _BobServer();
    for (final command
        in aliceServer.updates.where((c) => c.contains(':$_bob:'))) {
      bobServer.store(command);
    }
    final bobs = _Providers();
    bobs.ring.seedKeypair(_bob, _namespace,
        publicKey: bobsNskey.publicKeyBytes,
        privateKey: bobsNskey.privateKeyBytes);
    final reader = await AtClientImpl.create(
            _bob,
            _namespace,
            AtClientPreference(
                posture: PqPosture.pqActive,
                pqStartupGates: const PqStartupGates.inert())
              ..namespace = _namespace
              ..crypto = bobs.config,
            lookUps: loopbackLookUps(),
            secondaryAddressFinder: defaultAtDirectory,
            atKeysIo: noKeysFor(_bob),
            remoteSecondary: bobServer.remote,
            storage:
                InMemoryAtClientStorage(atSign: _bob, closedByClient: true))
        as AtClientImpl;
    addTearDown(reader.stop);
    await reader.pqBootstrap?.startupComplete;

    final arrived = _delivered(notified);
    expect(arrived.metadata?.pubKeyHash?.hash, 'post-quantum-not-legacy',
        reason: 'the premise: the notification bob received is marked');
    final opened = await NotificationResponseTransformer(reader)
        .transform(Tuple<AtNotification, NotificationConfig>()
          ..one = arrived
          ..two = (NotificationConfig()..shouldDecrypt = true));
    final read = await reader.get(toBob(),
        getRequestOptions: GetRequestOptions()..useRemoteAtServer = true);

    expect(opened.value, 'memo by notify',
        reason: 'The current at_client opens a marked notification');
    expect(read.metadata?.pubKeyHash?.hash, 'post-quantum-not-legacy',
        reason: 'the premise: the record bob read is marked');
    expect(read.value, 'memo by put',
        reason: 'The current at_client reads a marked record');
    for (final metadata in [opened.metadata!, read.metadata!]) {
      final scheme = await reader.schemeOf(toBob()..metadata = metadata);
      expect(scheme.providerId, 'at/symmetric/AES/GCM',
          reason: 'it reports the scheme each was sealed with');
      expect(scheme.keyAlgorithm, SecretSharingAlgos.xWing,
          reason: 'it reports the scheme each was sealed with');
    }
  });
}
