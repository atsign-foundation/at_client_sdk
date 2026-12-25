import 'dart:convert';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client_io.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/pq_client_bootstrap.dart'
    show PqStartupGates;
import 'package:at_client/src/manager/monitor.dart' show Monitor;
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_client/src/transformer/response_transformer/notification_response_transformer.dart';
import 'package:at_commons/at_builders.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/ml_dsa_keyfile.dart' show keyfileHolding;
import 'test_utils/no_keys.dart';
import 'test_utils/no_op_services.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/transport.dart';

const _alice = '@alice';
const _bob = '@bob';
const _idAndNamespace = 'order42.orders.my_app';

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
}

/// Bob's atServer: it serves the records alice's commands wrote.
class _BobServer {
  final MockRemoteSecondary remote = MockRemoteSecondary();
  final Map<String, ({Map metaData, String value})> records = {};

  _BobServer() {
    final lookUp = MockAtLookupImpl();
    when(() => remote.atLookUp).thenReturn(lookUp);
    when(() => remote.executeVerb(any())).thenAnswer((inv) async {
      final command =
          (inv.positionalArguments.first as VerbBuilder).buildCommand();
      final sharedKey =
          RegExp(r'^lookup:(shared_key@\w+)\n$').firstMatch(command);
      if (sharedKey != null) {
        final record = records[sharedKey.group(1)!];
        if (record == null) throw AtKeyNotFoundException(sharedKey.group(1)!);
        return 'data:${record.value}';
      }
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

  /// Stores an `update:` command alice's client sent to bob under the name a
  /// `lookup:` asks for: the whole name below the owner, then the owner.
  void store(String command) {
    final parsed = UpdateVerbBuilder.getBuilder(command.trim())!;
    final key = parsed.atKey;
    final namespace = key.namespace;
    final name = (namespace == null || namespace.isEmpty)
        ? key.key
        : '${key.key}.$namespace';
    records['$name${key.sharedBy}'] =
        (metaData: parsed.atKey.metadata.toJson(), value: parsed.value);
  }
}

/// The notification an atServer's monitor hands bob for [command], a
/// `notify:` alice's client sent, framed as the atServer frames it.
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
      'ivNonce': p['ivNonce'],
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

/// The `ckNs` or `ns` a command's `appMetadata` stamps.
Object? _stampIn(String command, String field) {
  final encoded =
      RegExp(r':appMetadata:([^:@\s]+):').firstMatch(command)?.group(1);
  return encoded == null
      ? null
      : Metadata.decodeAppMetadata(encoded)?.additional?[field];
}

/// What `NotificationService.send` does with `order42.orders.my_app`, which it
/// splits at the last dot into the id `order42.orders` and the namespace
/// `my_app`: what a recipient decrypts, and the namespace key a send to the
/// client's own atSign picks.
///
/// Catalogue: features/at_client/send_namespace_split.feature
void main() {
  const sharesDecrypt = "A share's body decrypts at the recipient whichever "
      "level the recipient's namespace key is at";
  const ownPicksLikePut = "A send to this client's own atSign picks the "
      'namespace key a put of that name would';
  const sealsDeeper = 'sealToNamespace seals a send at a deeper namespace';

  final logs = RecordedLogs();
  late XWingKeyPair bobsNskey;
  late RsaKeyPair alicesRsa;
  late RsaKeyPair bobsRsa;

  setUpAll(() async {
    logs.installOn(level: 'info');
    bobsNskey = await XWingKeyPair.generate();
    alicesRsa = RsaKeyPair.generate();
    bobsRsa = RsaKeyPair.generate();
    registerFallbackValue(UpdateVerbBuilder());
  });

  Future<AtClientImpl> alice(_AliceServer server,
      {_Providers? providers,
      PqPosture posture = PqPosture.pqActive,
      bool fallback = false}) async {
    final preference = AtClientPreference(
        posture: posture, pqStartupGates: const PqStartupGates.inert())
      ..namespace = 'my_app'
      ..allowLegacyCryptoFallback = fallback;
    if (providers != null) preference.crypto = providers.config;
    final built = await AtClientImpl.create(_alice, 'my_app', preference,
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

  /// Alice's providers holding her key at [aliceHolds], with bob advertising
  /// a key at each of [bobAdvertises].
  Future<_Providers> background(
      {required List<String> aliceHolds,
      required List<String> bobAdvertises}) async {
    final p = _Providers();
    for (final namespace in aliceHolds) {
      final pair = await XWingKeyPair.generate();
      p.ring.seedKeypair(_alice, namespace,
          publicKey: pair.publicKeyBytes, privateKey: pair.privateKeyBytes);
    }
    for (final namespace in bobAdvertises) {
      p.ring
          .seedPublicOnly(_bob, namespace, publicKey: bobsNskey.publicKeyBytes);
    }
    return p;
  }

  Future<NotificationServiceImpl> serviceOf(AtClientImpl client) async =>
      await NotificationServiceImpl.create(client,
              monitor: _QuietMonitor(),
              secondaryAddressFinder: defaultAtDirectory)
          as NotificationServiceImpl;

  /// Bob's client, holding his key at [holds] and serving what alice's
  /// [aliceServer] was sent for him.
  Future<AtClientImpl> bobsClient(_AliceServer aliceServer,
      {List<String> holds = const [], bool legacy = false}) async {
    final bobServer = _BobServer();
    for (final command
        in aliceServer.updates.where((c) => c.contains(':$_bob:'))) {
      bobServer.store(command);
    }
    final bobs = _Providers();
    for (final namespace in holds) {
      bobs.ring.seedKeypair(_bob, namespace,
          publicKey: bobsNskey.publicKeyBytes,
          privateKey: bobsNskey.privateKeyBytes);
    }
    final preference = AtClientPreference(
        posture: legacy ? PqPosture.legacy : PqPosture.pqActive,
        pqStartupGates: const PqStartupGates.inert())
      ..namespace = 'my_app';
    if (!legacy) preference.crypto = bobs.config;
    final reader = await AtClientImpl.create(_bob, 'my_app', preference,
            lookUps: loopbackLookUps(),
            secondaryAddressFinder: defaultAtDirectory,
            atKeysIo: legacy
                ? await keyfileHolding(_bob,
                    encryptionKeyPair: bobsRsa,
                    selfEncryptionKey: AESKey.generate(32).key)
                : noKeysFor(_bob),
            remoteSecondary: bobServer.remote,
            storage:
                InMemoryAtClientStorage(atSign: _bob, closedByClient: true))
        as AtClientImpl;
    addTearDown(reader.stop);
    await reader.pqBootstrap?.startupComplete;
    return reader;
  }

  Future<AtNotification> open(AtClientImpl reader, AtNotification arrived) =>
      NotificationResponseTransformer(reader)
          .transform(Tuple<AtNotification, NotificationConfig>()
            ..one = arrived
            ..two = (NotificationConfig()..shouldDecrypt = true));

  group('share, AES-GCM', () {
    test('$sharesDecrypt: at orders.my_app', () async {
      final server = _AliceServer(bobsRsa.atPublicKey.publicKey);
      final client = await alice(server,
          providers: await background(
              aliceHolds: ['orders.my_app'], bobAdvertises: ['orders.my_app']));
      final service = await serviceOf(client);

      await service.send(
          to: _bob.toAtsign(), idAndNamespace: _idAndNamespace, body: 'hello');

      final command = server.notifies.single;
      expect(_providerIn(command), 'at/symmetric/AES/GCM');
      expect(_stampIn(command, 'ckNs'), 'orders.my_app');
      expect(_stampIn(command, 'ns'), 'orders.my_app');
      final arrived = _delivered(command);
      final reader = await bobsClient(server, holds: ['orders.my_app']);
      final opened = await open(reader, arrived);
      expect(opened.value, 'hello');
    });

    test('$sharesDecrypt: at my_app', () async {
      final server = _AliceServer(bobsRsa.atPublicKey.publicKey);
      final client = await alice(server,
          providers: await background(
              aliceHolds: ['my_app'], bobAdvertises: ['my_app']));
      final service = await serviceOf(client);

      await service.send(
          to: _bob.toAtsign(), idAndNamespace: _idAndNamespace, body: 'hello');

      final command = server.notifies.single;
      expect(_providerIn(command), 'at/symmetric/AES/GCM');
      expect(_stampIn(command, 'ckNs'), 'my_app');
      final reader = await bobsClient(server, holds: ['my_app']);
      final opened = await open(reader, _delivered(command));
      expect(opened.value, 'hello');
    });

    test('$sharesDecrypt: legacy provider', () async {
      final server = _AliceServer(bobsRsa.atPublicKey.publicKey);
      final client = await alice(server, posture: PqPosture.legacy);
      final service = await serviceOf(client);

      await service.send(
          to: _bob.toAtsign(), idAndNamespace: _idAndNamespace, body: 'hello');

      final command = server.notifies.single;
      expect(_providerIn(command), 'legacy');
      final reader = await bobsClient(server, legacy: true);
      final opened = await open(reader, _delivered(command));
      expect(opened.value, 'hello');
    });
  });

  group('own write', () {
    final putKey = AtKey.fromString('@alice:order42.orders.my_app@alice');

    Future<_Providers> unheldAtOrdersMyApp() async {
      final p = _Providers();
      p.ring.seedPublicOnly(_alice, 'orders.my_app',
          publicKey: bobsNskey.publicKeyBytes);
      return p;
    }

    PutRequestOptions remotely() =>
        PutRequestOptions()..useRemoteAtServer = true;

    Future<(AtClientImpl, _AliceServer)> aliceWith(_Providers providers,
        {required bool fallback}) async {
      final server = _AliceServer(bobsRsa.atPublicKey.publicKey);
      final client = await alice(server,
          providers: providers,
          posture:
              PqPosture.pqActive.copyWith(disallowLegacyEncryption: !fallback),
          fallback: fallback);
      return (client, server);
    }

    for (final fallback in [false, true]) {
      test(
          '$ownPicksLikePut: advertised but not held (legacy fallback '
          'allowed: $fallback)', () async {
        final (client, server) =
            await aliceWith(await unheldAtOrdersMyApp(), fallback: fallback);
        final service = await serviceOf(client);
        final logged = logs.records.length;

        final send = service.send(
            to: _alice.toAtsign(),
            idAndNamespace: _idAndNamespace,
            body: 'hello');
        final put = client.put(putKey, 'hello', putRequestOptions: remotely());

        if (fallback) {
          await send;
          await put;
          expect(_providerIn(server.notifies.single), 'legacy');
          expect(_providerIn(server.updates.last), 'legacy');
          expect(
              logs.records.skip(logged).where((r) =>
                  r.message.startsWith('falling back to legacy encryption') &&
                  r.message.contains(_idAndNamespace)),
              isNotEmpty);
        } else {
          for (final attempt in [send, put]) {
            await expectLater(
                attempt,
                throwsA(isA<NamespaceKeyUnavailableException>().having(
                    (e) => e.toString(),
                    'message',
                    contains('no published nskey for "my_app"'))));
          }
          expect(server.notifies, isEmpty);
        }
      });
    }

    test('$sealsDeeper: to the own atSign', () async {
      final (client, server) =
          await aliceWith(await unheldAtOrdersMyApp(), fallback: false);
      final service = await serviceOf(client);

      await service.send(
          to: _alice.toAtsign(),
          idAndNamespace: _idAndNamespace,
          body: 'hello',
          sealToNamespace: 'orders.my_app');

      final command = server.notifies.single;
      expect(_providerIn(command), 'at/symmetric/AES/GCM');
      expect(_stampIn(command, 'ckNs'), 'orders.my_app');
    });

    test('$ownPicksLikePut: held at orders.my_app', () async {
      final (client, server) = await aliceWith(
          await background(
              aliceHolds: ['orders.my_app'], bobAdvertises: const []),
          fallback: false);
      final service = await serviceOf(client);

      await service.send(
          to: _alice.toAtsign(),
          idAndNamespace: _idAndNamespace,
          body: 'hello');
      await client.put(putKey, 'hello', putRequestOptions: remotely());

      for (final command in [server.notifies.single, server.updates.last]) {
        expect(_providerIn(command), 'at/symmetric/AES/GCM');
        expect(_stampIn(command, 'ckNs'), 'orders.my_app');
      }
    });
  });
}
