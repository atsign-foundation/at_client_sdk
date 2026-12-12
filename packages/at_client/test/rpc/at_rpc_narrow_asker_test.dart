import 'dart:async';
import 'dart:convert';

import 'package:at_chops/at_chops.dart' show XWingKeyPair;
import 'package:at_client/at_client.dart';
import 'package:at_client/src/service/notify_refusal.dart';
import 'package:at_client/src/transformer/request_transformer/notify_request_transformer.dart';
import 'package:at_commons/at_builders.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../test_utils/mocks.dart';

const _alice = '@alice';
const _plant = '@plant';
const _carol = '@carol';
const _role = 'dev.x.atsc';
const _pump = 'pump.dev.x.atsc';
const _valve = 'valve.dev.x.atsc';
const _domain = 'auth_check';

/// A key ring that records every level it is asked about, and fails the
/// next [failuresLeft] lookups.
class _Ring extends InMemoryNskeyKeyRing {
  final List<String> lookedUp = [];
  int failuresLeft = 0;

  @override
  Future<NskeyAdvertisement?> currentPublic(String owner, String namespace) {
    lookedUp.add('$owner:$namespace');
    if (failuresLeft > 0) {
      failuresLeft--;
      throw AtTimeoutException('$owner did not answer');
    }
    return super.currentPublic(owner, namespace);
  }

  /// Publishes a fresh key of [owner]'s at [namespace], returning its kid.
  Future<String> publish(String owner, String namespace) async {
    final pair = await XWingKeyPair.generate();
    return seedPublicOnly(owner, namespace, publicKey: pair.publicKeyBytes);
  }
}

/// The request handler of an answering half, recording what it is told.
class _Handler implements AtRpcCallbacks {
  final List<({int id, String from, String? arrivedUnder})> told = [];
  final List<AtRpcResp> responses = [];

  @override
  Future<AtRpcResp> handleRequest(AtRpcReq request, String fromAtSign) async {
    told.add((
      id: request.reqId,
      from: fromAtSign,
      arrivedUnder: request.arrivedUnder
    ));
    return AtRpcResp(
        reqId: request.reqId,
        respType: AtRpcRespType.success,
        payload: {'allowed': true});
  }

  @override
  Future<void> handleResponse(AtRpcResp response) async =>
      responses.add(response);
}

/// A provider other than the built-in ones, which says whether it can seal
/// to a recipient in a namespace, records what it was asked about, and
/// fails the next [failuresLeft] asks.
class _OtherProvider extends Fake implements CryptoProvider, ReportsReadiness {
  _OtherProvider({required this.ready});

  @override
  final String id = 'test/other';
  final bool ready;
  final List<(String, String)> asked = [];
  int failuresLeft = 0;

  @override
  Future<bool> isReadyFor(
      CryptoContext context, String atSign, String namespace) async {
    asked.add((atSign, namespace));
    if (failuresLeft > 0) {
      failuresLeft--;
      throw AtTimeoutException('$atSign did not answer');
    }
    return ready;
  }
}

/// One Atsign's client at pqActive, with the post-quantum providers over a
/// recording key ring unless `pqProviders` is false, whose notifications are
/// recorded and, when [sealing], sealed as the notification service seals
/// them.
class _Side {
  final String atSign;
  final MockAtClient client;
  final MockNotificationService notifications = MockNotificationService();
  final _Ring ring = _Ring();
  late final ContentKeyCache cache = ContentKeyCache();
  late final CkManager manager = CkManager(cache: cache, keyRing: ring);
  late final NskeyProvider nskey = NskeyProvider(keyRing: ring, cache: cache);
  late final SymmetricAesGcmProvider data = SymmetricAesGcmProvider(
      cache: cache, ckManager: resolvesKeys ? manager : null);

  /// Whether [data] resolves namespace keys itself, as it does with a
  /// content-key manager.
  final bool resolvesKeys;

  /// The records this client put, by name: the content-key conveyances.
  final Map<String, AtKey> stored = {};

  /// What it was asked to notify, in order.
  final List<NotificationParams> sent = [];

  /// What sealing a notification threw.
  final List<Object> failures = [];

  /// What each notification returned, in order.
  final List<NotificationResult> results = [];

  /// The subscription regexes it was asked for, in order.
  final List<String> subscribed = [];

  bool sealing = false;

  _Side(this.atSign,
      {Set<String>? locks,
      PqPosture? posture,
      this.resolvesKeys = true,
      bool pqProviders = true})
      : client = MockAtClient(posture: posture ?? PqPosture.pqActive) {
    final remote = MockRemoteSecondary();
    when(() => client.getCurrentAtSign()).thenReturn(atSign);
    when(() => client.enrollmentId).thenReturn('e-$atSign');
    when(() => client.getRemoteSecondary()).thenReturn(remote);
    when(() => client.notificationService).thenReturn(notifications);
    when(() => client.isStopped).thenReturn(false);
    if (pqProviders) {
      client.getPreferences().crypto = CryptoConfig(
          defaultProviderId: data.id, providers: [data, nskey], keyRing: ring);
    }
    final context = CryptoContext(atClient: client);
    when(() => client.put(any(), any(),
            putRequestOptions: any(named: 'putRequestOptions')))
        .thenAnswer((inv) async {
      final key = inv.positionalArguments[0] as AtKey;
      final options =
          inv.namedArguments[#putRequestOptions] as PutRequestOptions?;
      if (options?.alreadyEncrypted != true &&
          options?.shouldEncrypt != false) {
        await nskey.encrypt(context, key, inv.positionalArguments[1] as String);
      }
      stored[key.toString()] = key;
      return true;
    });
    when(() => notifications.currentListenerState)
        .thenReturn(NotificationListenerState.listening);
    when(() => notifications.currentListenerStateStream)
        .thenAnswer((_) => const Stream.empty());
    when(() => notifications.subscribe(
        regex: any(named: 'regex'),
        shouldDecrypt: any(named: 'shouldDecrypt'))).thenAnswer((inv) {
      subscribed.add(inv.namedArguments[#regex] as String);
      // NOTE: never done, or a caller's listener would end and fail its call.
      return StreamController<AtNotification>().stream;
    });
    when(() => notifications.notify(any(),
        checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
        waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
        onSuccess: any(named: 'onSuccess'),
        onError: any(named: 'onError'),
        onSentToSecondary:
            any(named: 'onSentToSecondary'))).thenAnswer((inv) async {
      final params = inv.positionalArguments.first as NotificationParams;
      sent.add(params);
      final result = NotificationResult()..notificationID = params.id;
      if (sealing) {
        try {
          await NotificationRequestTransformer(client).transform(params);
        } on AtException catch (e) {
          failures.add(e);
          result.atClientException = AtExceptionManager.createException(e);
        }
      }
      results.add(result);
      return result;
    });
    when(() => remote.executeVerb(any())).thenAnswer((inv) async {
      final builder = inv.positionalArguments[0] as UpdateVerbBuilder;
      final name = '${builder.atKey}';
      if (locks == null) throw StateError('no atServer locks here: $name');
      if (!locks.add(name)) {
        throw IllegalStateException('Immutable records may not be updated');
      }
      return 'data:-1';
    });
  }

  /// The kid of the namespace key the conveyance to [owner], filed at
  /// [ckNs], was sealed to. A conveyance to this side's own atSign names no
  /// recipient.
  String? sealedTo(String owner, String ckNs) {
    final names = stored.keys.where((k) =>
        k.contains('.__ck.$ckNs$atSign') &&
        (owner == atSign ? !k.contains(':') : k.startsWith('$owner:')));
    if (names.isEmpty) return null;
    return stored[names.single]!.metadata.appMetadata!.additional!['nskeyKid']
        as String?;
  }

  /// The levels this client's ring was asked about that have a label [label].
  Iterable<String> levelsNaming(String label) => ring.lookedUp
      .where((l) => l.substring(l.indexOf(':') + 1).split('.').contains(label));
}

/// An answering half built with serveAskersBeneath, and an asking half built
/// with answererNameSpace, as a device enrollment and its policy service use
/// them.
///
/// `@alice` runs the answering half for the role namespace `dev.x.atsc`;
/// `@plant`'s enrollments `pump` and `valve` ask from `pump.dev.x.atsc` and
/// `valve.dev.x.atsc`.
///
/// Catalogue: features/at_client/rpc_narrow_asker.feature
void main() {
  const r1 =
      'The answering half answers under the namespace a request arrived in';
  const r2 = 'One answering half serves every asker under its role';
  const r3 =
      'The request handler is told the namespace a request arrived under';
  const r4 = 'One asker cannot block another by claiming its request id';
  const r5 =
      'An answer completes a request only if it comes from the Atsign that was '
      'asked';
  const r6 = 'AtRpc built without the new parameters is unchanged';
  const r7 = 'A request is taken only from exactly one label beneath the role';
  const r8 =
      'An asking half built the new way is told when its request cannot be '
      'sent';
  const r9 = 'A request under a crypto provider that seals to no namespace key '
      'is not answered';
  const r10 = 'Both halves on one Atsign';
  const r11 = 'A legacy request is answered with the legacy crypto provider';
  const r12 =
      'An asking half at legacy sends its request with legacy encryption';
  const r13 = 'An asking half at pqReady sends its request under the '
      'namespace-key provider';
  const r14 = 'An asking half at pqReady or above whose caller names the '
      'legacy crypto provider is refused';
  const r15 = 'An answer the atServer refuses for good is not sent again';
  const r16 = 'An answer the atServer refuses for good is still retried by a '
      'half built without serveAskersBeneath';
  const r17 = 'A request notify refuses does not take the place of one still '
      'waiting';
  const r18 = 'An answer naming a request notify refused is not handed on';
  const r19 = 'A request refused on a later attempt can still be answered';
  const r20 = 'A request sent again and refused keeps the place its first send '
      'holds';
  const r21 = 'An answer no scheme can seal is not sent again';
  const r22 = 'An answer no scheme can seal is still retried under the default '
      'by a half built without serveAskersBeneath';

  /// Every line either RPC logger emits at warning or above.
  final warnings = <String>[];

  late _Side policy;
  late _Side plant;
  late _Handler handler;
  late Set<String> locks;

  setUpAll(() {
    registerFallbackValue(NotificationParams());
    registerFallbackValue(FakeUpdateVerbBuilder());
    registerFallbackValue(AtKey());
    registerFallbackValue(PutRequestOptions());
    for (final logger in [AtRpc.logger, AtRpcClient.logger]) {
      logger.level = 'warning';
      logger.logger.onRecord.listen((r) => warnings.add(r.message));
    }
  });

  setUp(() {
    warnings.clear();
    locks = {};
    policy = _Side(_alice, locks: locks);
    plant = _Side(_plant);
    handler = _Handler();
  });

  /// `@alice`'s answering half for [_role] on [side], handing each request to
  /// [handler].
  AtRpc answerer(_Side side,
          {bool enableRequestMutex = false, Set<String>? allowList}) =>
      AtRpc(
          atClient: side.client,
          baseNameSpace: _role,
          domainNameSpace: _domain,
          callbacks: handler,
          allowList: allowList ?? {_plant, _carol},
          isClient: false,
          isServer: true,
          enableRequestMutex: enableRequestMutex,
          serveAskersBeneath: true)
        ..maxSendAttempts = 1;

  /// An asking half on @plant in [_pump], told the answerer's level, handing
  /// answers to [handler].
  AtRpc asker() => AtRpc(
      atClient: plant.client,
      baseNameSpace: _pump,
      domainNameSpace: _domain,
      callbacks: handler,
      allowList: {},
      isClient: true,
      isServer: false,
      answererNameSpace: _role);

  /// An [asker] that has sent request 17 to @alice and request 18 to @carol.
  Future<AtRpc> askedAliceAndCarol() async {
    final rpc = asker();
    await rpc.sendRequest(
        toAtSign: _alice, request: AtRpcReq(reqId: 17, payload: {}));
    await rpc.sendRequest(
        toAtSign: _carol, request: AtRpcReq(reqId: 18, payload: {}));
    return rpc;
  }

  /// A request [id] to `@alice` from [from], named under [under], arriving
  /// in [scheme].
  AtNotification requestTo(int id,
          {String from = _plant,
          String under = _pump,
          String? value,
          String scheme = symmetricAesGcmCryptoProviderId}) =>
      AtNotification.empty()
        ..id = 'n-$id-$from-$under'
        ..key = '$_alice:request.$id.$_domain.__rpcs.$under$from'
        ..from = from
        ..to = _alice
        ..value = value ?? '{"reqId":$id,"payload":{"device":"pump"}}'
        ..metadata =
            (Metadata()..appMetadata = AppMetadata(providerId: scheme));

  /// A request whose success answer's key is [length] characters long.
  AtNotification requestAnsweredAt(int length) {
    const fixed = '@plant:success.17.auth_check.__rpcs..dev.x.atsc@alice';
    return requestTo(17, under: '${'p' * (length - fixed.length)}.$_role');
  }

  /// A [type] answer to request [id], from [from] to `@plant`, under [under].
  AtNotification answerTo(int id,
          {String from = _alice,
          String under = _pump,
          String type = 'success'}) =>
      AtNotification.empty()
        ..id = 'a-$id-$from-$under-$type'
        ..key = '$_plant:$type.$id.$_domain.__rpcs.$under$from'
        ..from = from
        ..to = _plant
        ..value = '{"reqId":$id,"respType":"$type","payload":{"allowed":true},'
            '"message":null}';

  Iterable<String> warningsNaming(String text) =>
      warnings.where((w) => w.contains(text));

  test(
      '$r1: the request is '
      '@alice:request.17.auth_check.__rpcs.pump.dev.x.atsc@plant, sent with '
      'sealToNamespace dev.x.atsc', () async {
    final alicesKey = await plant.ring.publish(_alice, _role);
    plant.sealing = true;

    await asker().sendRequest(
        toAtSign: _alice, request: AtRpcReq(reqId: 17, payload: {}));

    final request = plant.sent.single;
    expect(request.atKey.toString(),
        '@alice:request.17.auth_check.__rpcs.pump.dev.x.atsc@plant');
    expect(request.sealToNamespace, _role);
    expect(plant.failures, isEmpty);
    expect(plant.sealedTo(_alice, _role), alicesKey,
        reason: "sealed to alice's key at dev.x.atsc");
  });

  test(
      '$r1: the answer is '
      '@plant:success.17.auth_check.__rpcs.pump.dev.x.atsc@alice, sent with '
      'sealToNamespace pump.dev.x.atsc and the crypto provider the request '
      'arrived under, at/symmetric/AES/GCM', () async {
    final pumpsKey = await policy.ring.publish(_plant, _pump);
    await policy.ring.publish(_plant, _role);
    policy.sealing = true;

    await answerer(policy).handleRequestNotification(requestTo(17));

    expect(policy.sent.map((p) => p.atKey.toString()), [
      '@plant:ack.17.auth_check.__rpcs.pump.dev.x.atsc@alice',
      '@plant:success.17.auth_check.__rpcs.pump.dev.x.atsc@alice'
    ]);
    expect(policy.sent.map((p) => p.sealToNamespace), [_pump, _pump]);
    expect(policy.sent.map((p) => p.cryptoProviderId),
        [symmetricAesGcmCryptoProviderId, symmetricAesGcmCryptoProviderId]);
    expect(policy.failures, isEmpty);
    expect(policy.sealedTo(_plant, _pump), pumpsKey,
        reason: "sealed to pump's key, not to the one @plant holds at "
            'dev.x.atsc');
  });

  test(
      '$r1: neither send asks any atServer about a level named after the '
      'request id', () async {
    await plant.ring.publish(_alice, _role);
    await policy.ring.publish(_plant, _pump);
    plant.sealing = true;
    policy.sealing = true;

    await asker().sendRequest(
        toAtSign: _alice, request: AtRpcReq(reqId: 17, payload: {}));
    await answerer(policy).handleRequestNotification(requestTo(17));

    expect(plant.ring.lookedUp, contains('$_alice:$_role'),
        reason: 'the control: the ring records what the request looked up');
    expect(policy.ring.lookedUp, contains('$_plant:$_pump'),
        reason: 'and what the answer looked up');
    expect(plant.levelsNaming('17'), isEmpty);
    expect(policy.levelsNaming('17'), isEmpty);
    expect(
        [...plant.ring.lookedUp, ...policy.ring.lookedUp]
            .where((l) => l.contains('__rpcs')),
        isEmpty);
  });

  test(
      '$r1: given pump has published no key at pump.dev.x.atsc, notify '
      'refuses the ack and the answer, as it refuses any notification pinned '
      'to a namespace with no key there at pqActive; the answering half logs '
      'each refusal once, and pump is sent nothing', () async {
    policy.sealing = true;

    await (answerer(policy)..maxSendAttempts = 4)
        .handleRequestNotification(requestTo(17));

    expect(
        policy.sent.map((p) => (p.cryptoProviderId, p.sealToNamespace)),
        [
          (symmetricAesGcmCryptoProviderId, _pump),
          (symmetricAesGcmCryptoProviderId, _pump)
        ],
        reason: 'one attempt at each of the ack and the answer');
    expect(
        policy.failures, everyElement(isA<NamespaceKeyUnavailableException>()));
    expect(policy.failures, hasLength(2),
        reason: 'notify refused both: pump is sent nothing');
    expect(
        warningsNaming(
            'to "@plant" under "pump.dev.x.atsc": notify refused it'),
        hasLength(2),
        reason: 'each warning names the asker and the namespace');
    expect(warningsNaming('will retry'), isEmpty);
    expect(warningsNaming('giving up'), isEmpty);
  });

  test(
      '$r1: a label holding a control character is refused on receipt, the '
      'request named quoted and escaped', () async {
    await answerer(policy)
        .handleRequestNotification(requestTo(17, under: 'pu\u0007mp.$_role'));

    expect(handler.told, isEmpty);
    expect(policy.sent, isEmpty);
    expect(
        warningsNaming(r'Not handling request '
            r'"@alice:request.17.auth_check.__rpcs.pu\u0007mp.dev.x.atsc@plant"'),
        hasLength(1));
    expect(warnings.where((w) => w.contains('\u0007')), isEmpty);
  });

  test(
      '$r1: a request whose payload does not parse is logged with its key '
      'quoted', () async {
    await answerer(policy)
        .handleRequestNotification(requestTo(17, value: 'not json'));

    expect(
        warningsNaming(r'Failed to deserialize AtRpcReq from '
            r'"@alice:request.17.auth_check.__rpcs.pump.dev.x.atsc@plant"'),
        hasLength(1));
  });

  test("$r1: a key @plant publishes at dev.x.atsc does not count as pump's",
      () async {
    await policy.ring.publish(_plant, _role);
    policy.sealing = true;

    await answerer(policy).handleRequestNotification(requestTo(17));

    expect(policy.sent.map((p) => p.sealToNamespace), [_pump, _pump]);
    expect(policy.failures, hasLength(2),
        reason: 'notify refuses a pin with no key at exactly pump.dev.x.atsc');
    expect(policy.ring.lookedUp.toSet(), {'$_plant:$_pump'});
  });

  test(
      '$r1: five requests from an asker with no key at pump.dev.x.atsc make '
      'one lookup there, not one for each ack and answer', () async {
    final rpc = answerer(policy);
    policy.sealing = true;

    for (var id = 17; id < 22; id++) {
      await rpc.handleRequestNotification(requestTo(id));
    }

    expect(policy.sent, hasLength(10),
        reason: 'the control: an ack and an answer to each, pinned');
    expect(
        policy.ring.lookedUp.where((l) => l == '$_plant:$_pump'), hasLength(1));
  });

  test('$r1: a request that arrived legacy is answered legacy, unpinned',
      () async {
    final legacyPolicy = _Side(_alice,
        posture: PqPosture.pqActive.copyWith(disallowLegacyEncryption: false));

    await answerer(legacyPolicy).handleRequestNotification(
        requestTo(17, scheme: legacyCryptoProviderId));

    expect(legacyPolicy.sent.map((p) => p.cryptoProviderId),
        [legacyCryptoProviderId, legacyCryptoProviderId]);
    expect(legacyPolicy.sent.map((p) => p.sealToNamespace), [null, null],
        reason: 'legacy seals to no namespace key');
    expect(legacyPolicy.sent.last.atKey.toString(),
        '@plant:success.17.auth_check.__rpcs.pump.dev.x.atsc@alice');
  });

  /// [side] configured with [other] beside its built-in providers.
  void addProvider(_Side side, _OtherProvider other) =>
      side.client.getPreferences().crypto = CryptoConfig(
          defaultProviderId: side.data.id,
          providers: [side.data, side.nskey, other],
          keyRing: side.ring);

  /// [side] configured as `PqPosture.pqReady` configures a client: the
  /// post-quantum providers registered, and writing legacy.
  void writesLegacy(_Side side) =>
      side.client.getPreferences().crypto = CryptoConfig(
          defaultProviderId: legacyCryptoProviderId,
          providers: [side.data, side.nskey],
          keyRing: side.ring);

  /// The crypto provider notify on [side] chooses for [sent], as its
  /// transformer chooses it before encrypting.
  Future<String> chosenFor(_Side side, NotificationParams sent) =>
      CryptoRuntime(side.client).prepareWrite(sent.atKey,
          requestedProviderId: sent.cryptoProviderId,
          sealToNamespace: sent.sealToNamespace,
          useRemoteAtServer: true,
          stampProviderId: false);

  test(
      '$r11: the ack and the answer name the legacy crypto provider and no '
      'sealToNamespace, go with legacy encryption', () async {
    final ready = _Side(_alice, posture: PqPosture.pqReady);
    writesLegacy(ready);

    await (answerer(ready)..maxSendAttempts = 4).handleRequestNotification(
        requestTo(17, scheme: legacyCryptoProviderId));

    expect(ready.sent.map((p) => (p.cryptoProviderId, p.sealToNamespace)),
        [(legacyCryptoProviderId, null), (legacyCryptoProviderId, null)]);
    expect(ready.sent.last.atKey.toString(),
        '@plant:success.17.auth_check.__rpcs.pump.dev.x.atsc@alice');
    for (final sent in ready.sent) {
      expect(await chosenFor(ready, sent), legacyCryptoProviderId);
    }
    expect(warnings, isEmpty);
  });

  test(
      '$r11: where the answering half runs at pqActive, whose posture refuses '
      'legacy, notify refuses both, neither is retried, and pump is sent '
      'nothing, on one Atsign as on two', () async {
    policy.sealing = true;
    final plantPolicy = _Side(_plant)..sealing = true;
    final ownLegacy = AtNotification.empty()
      ..id = 'own-17'
      ..key = '$_plant:request.17.$_domain.__rpcs.$_pump$_plant'
      ..from = _plant
      ..to = _plant
      ..value = '{"reqId":17,"payload":{"device":"pump"}}'
      ..metadata = (Metadata()
        ..appMetadata = AppMetadata(providerId: legacyCryptoProviderId));

    await (answerer(policy)..maxSendAttempts = 4).handleRequestNotification(
        requestTo(17, scheme: legacyCryptoProviderId));
    await (answerer(plantPolicy, allowList: {_plant})..maxSendAttempts = 4)
        .handleRequestNotification(ownLegacy);

    for (final side in [policy, plantPolicy]) {
      expect(side.sent.map((p) => (p.cryptoProviderId, p.sealToNamespace)),
          [(legacyCryptoProviderId, null), (legacyCryptoProviderId, null)],
          reason: 'one attempt at each of the ack and the answer');
      expect(
          side.failures, everyElement(isA<LegacyEncryptionRefusedException>()));
      expect(side.failures, hasLength(2));
    }
    expect(warningsNaming('notify refused it'), hasLength(4));
    expect(warningsNaming('will retry'), isEmpty);
  });

  /// The success answer to request 17 from @plant, which arrived under
  /// [scheme], as [rpc] sends it.
  Future<void> answer17(AtRpc rpc, {String? scheme, String? arrivedUnder}) =>
      rpc.sendResponse(
          scheme == null ? requestTo(17) : requestTo(17, scheme: scheme),
          AtRpcReq(reqId: 17, payload: {}, arrivedUnder: arrivedUnder),
          AtRpcResp(
              reqId: 17, respType: AtRpcRespType.success, payload: const {}));

  test(
      "$r1: when the lookup of the asker's key at pump.dev.x.atsc fails on its "
      'way, the answer is sent again and goes out sealed there', () async {
    await policy.ring.publish(_plant, _pump);
    policy.ring.failuresLeft = 1;
    policy.sealing = true;

    await answer17(answerer(policy)..maxSendAttempts = 2, arrivedUnder: _pump);

    expect(policy.sent.map((p) => (p.cryptoProviderId, p.sealToNamespace)), [
      (symmetricAesGcmCryptoProviderId, _pump),
      (symmetricAesGcmCryptoProviderId, _pump)
    ]);
    expect(policy.failures, hasLength(1));
    expect(policy.results.last.atClientException, isNull,
        reason: 'the second attempt went out');
    expect(policy.ring.lookedUp.where((l) => l == '$_plant:$_pump'),
        hasLength(greaterThanOrEqualTo(2)),
        reason: 'the failed lookup was asked again on the next attempt');
  });

  /// Has notify on [side] record each send and report the next of [failures]
  /// in its result, null for a send that went out, and none once they run
  /// out.
  void notifyReports(_Side side, List<AtClientException?> failures) {
    final left = [...failures];
    when(() => side.notifications.notify(any(),
        checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
        waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
        onSuccess: any(named: 'onSuccess'),
        onError: any(named: 'onError'),
        onSentToSecondary:
            any(named: 'onSentToSecondary'))).thenAnswer((inv) async {
      final params = inv.positionalArguments.first as NotificationParams;
      side.sent.add(params);
      final result = NotificationResult()..notificationID = params.id;
      result.atClientException = left.isEmpty ? null : left.removeAt(0);
      side.results.add(result);
      return result;
    });
  }

  test(
      '$r1: an answer notify could not seal is not sent again, under its '
      'crypto provider and pin or any other, even where the legacy fallback is '
      'allowed', () async {
    final fallback = _Side(_alice,
        posture: PqPosture.pqActive.copyWith(disallowLegacyEncryption: false));
    fallback.client.getPreferences().allowLegacyCryptoFallback = true;
    notifyReports(fallback, [NamespaceKeyUnavailableException(_plant, _pump)]);
    final rpc = answerer(fallback)..maxSendAttempts = 2;

    await answer17(rpc, arrivedUnder: _pump);

    expect(fallback.sent.map((p) => (p.cryptoProviderId, p.sealToNamespace)),
        [(symmetricAesGcmCryptoProviderId, _pump)]);
    expect(warningsNaming('notify refused it'), hasLength(1));
    expect(warningsNaming("under this client's default"), isEmpty,
        reason: 'nothing is sent again, under the default or any other');
  });

  test(
      '$r1: an answer whose send fails on its way, as a failed fetch of the '
      "asker's public key does, is sent again", () async {
    final ready = _Side(_alice, posture: PqPosture.pqReady);
    notifyReports(ready, [
      AtPublicKeyNotFoundException('Failed to fetch public key of $_plant')
    ]);
    final rpc = answerer(ready)..maxSendAttempts = 2;

    await rpc.sendResponse(
        requestTo(17, scheme: legacyCryptoProviderId),
        AtRpcReq(reqId: 17, payload: {}, arrivedUnder: _pump),
        AtRpcResp(
            reqId: 17, respType: AtRpcRespType.success, payload: const {}));

    expect(ready.sent.map((p) => (p.cryptoProviderId, p.sealToNamespace)),
        [(legacyCryptoProviderId, null), (legacyCryptoProviderId, null)]);
    expect(ready.results.last.atClientException, isNull,
        reason: 'the second attempt went out');
    expect(warningsNaming('notify refused it'), isEmpty);
  });

  test(
      '$r1: an answer sent directly for a request that names no arrivedUnder '
      'is refused', () async {
    await expectLater(
        answerer(policy).sendResponse(
            requestTo(17),
            AtRpcReq(reqId: 17, payload: {}),
            AtRpcResp(
                reqId: 17, respType: AtRpcRespType.success, payload: const {})),
        throwsA(isA<ArgumentError>()));
    expect(policy.sent, isEmpty);
  });

  test(
      '$r1: the answering half subscribes to requests under one or more labels '
      'beneath its role, in any case', () {
    answerer(policy).start();
    final regex = RegExp(policy.subscribed.single);
    bool arrives(String name) => regex.hasMatch('$_alice:$name$_plant');

    expect(arrives('request.17.auth_check.__rpcs.pump.dev.x.atsc'), isTrue);
    expect(arrives('request.17.auth_check.__rpcs.x.pump.dev.x.atsc'), isTrue,
        reason: 'so it can be refused with a warning');
    expect(arrives('request.17.auth_check.__rpcs.dev.x.atsc'), isFalse,
        reason: 'a request at the role is for an answering half built '
            'without serveAskersBeneath there, so this one is not told of it');
    expect(arrives('REQUEST.17.Auth_Check.__RPCS.Pump.DEV.x.atsc'), isTrue);
    expect(arrives('request.17.auth_check.__rpcs.pumpdev.x.atsc'), isFalse);
    expect(arrives('request.17.auth_check.__rpcs.pump.dev_x.atsc'), isFalse,
        reason: 'a dot in a namespace matches only a dot');
    expect(arrives('request.17.auth_checks.__rpcs.pump.dev.x.atsc'), isFalse);
    expect(arrives('request.x17.auth_check.__rpcs.pump.dev.x.atsc'), isFalse);
    expect(arrives('success.17.auth_check.__rpcs.pump.dev.x.atsc'), isFalse);
    for (final name in [
      'requestx17.auth_check.__rpcs.pump.dev.x.atsc',
      'request.17xauth_check.__rpcs.pump.dev.x.atsc',
      'request.17.auth_checkx__rpcs.pump.dev.x.atsc',
      'request.17.auth_check.__rpcsxpump.dev.x.atsc',
      'request.17.auth_check.__rpcs.pump.dev.x.atsc.y',
      'request.12345678901234567.auth_check.__rpcs.pump.dev.x.atsc',
    ]) {
      expect(arrives(name), isFalse, reason: name);
    }
    expect(
        arrives('request.9007199254740991.auth_check.__rpcs.pump.dev.x.atsc'),
        isTrue,
        reason: 'the control: an id of 16 digits arrives');
  });

  test(
      '$r1: the asking half subscribes to answers under its own namespace '
      'alone, in any case', () {
    asker().start();
    final regex = RegExp(plant.subscribed.single);
    bool arrives(String name) => regex.hasMatch('$_plant:$name$_alice');

    for (final type in ['ack', 'nack', 'success', 'error']) {
      expect(arrives('$type.17.auth_check.__rpcs.pump.dev.x.atsc'), isTrue);
    }
    expect(arrives('SUCCESS.17.auth_check.__rpcs.PUMP.dev.x.atsc'), isTrue);
    expect(arrives('success.17.auth_check.__rpcs.valve.dev.x.atsc'), isFalse);
    expect(arrives('success.17.auth_check.__rpcs.pump_dev.x.atsc'), isFalse);
    expect(arrives('request.17.auth_check.__rpcs.pump.dev.x.atsc'), isFalse);
    for (final name in [
      'successx17.auth_check.__rpcs.pump.dev.x.atsc',
      'success.17xauth_check.__rpcs.pump.dev.x.atsc',
      'success.17.auth_checkx__rpcs.pump.dev.x.atsc',
      'success.17.auth_check.__rpcsxpump.dev.x.atsc',
      'success.17.auth_check.__rpcs.pump.dev.x.atsc.y',
      'success.12345678901234567.auth_check.__rpcs.pump.dev.x.atsc',
    ]) {
      expect(arrives(name), isFalse, reason: name);
    }
    expect(
        arrives('success.9007199254740991.auth_check.__rpcs.pump.dev.x.atsc'),
        isTrue,
        reason: 'the control: an id of 16 digits arrives');

    final titled = _Side(_plant);
    AtRpc(
            atClient: titled.client,
            baseNameSpace: '\u01c5\u{10428}.$_role',
            domainNameSpace: _domain,
            callbacks: handler,
            allowList: {},
            isServer: false,
            answererNameSpace: _role)
        .start();
    final other = RegExp(titled.subscribed.single);
    for (final label in [
      '\u01c5\u{10428}',
      '\u01c6\u{10428}',
      '\u01c4\u{10400}',
    ]) {
      expect(
          other.hasMatch(
              '$_plant:success.17.auth_check.__rpcs.$label.dev.x.atsc$_alice'),
          isTrue,
          reason: 'a title-case letter and a letter outside the basic plane '
              'match in every case: ${label.runes.toList()}');
    }
  });

  test('$r1: the answering half is built only as an answer-only instance', () {
    AtRpc build({required bool isClient, required bool isServer}) => AtRpc(
        atClient: policy.client,
        baseNameSpace: _role,
        domainNameSpace: _domain,
        callbacks: handler,
        allowList: {},
        isClient: isClient,
        isServer: isServer,
        serveAskersBeneath: true);

    expect(() => build(isClient: true, isServer: true),
        throwsA(isA<IllegalArgumentException>()));
    expect(() => build(isClient: true, isServer: false),
        throwsA(isA<IllegalArgumentException>()));
    expect(build(isClient: false, isServer: true).serveAskersBeneath, isTrue);
    expect(
        AtRpc.server(
                atClient: policy.client,
                baseNameSpace: _role,
                domainNameSpace: _domain,
                requestHandler: (request, from) async =>
                    AtRpcResp.ack(request: request),
                allowAll: false,
                enableRequestMutex: false,
                serveAskersBeneath: true)
            .serveAskersBeneath,
        isTrue);
  });

  test(
      '$r1: the asking half is built only as an asking instance, at the '
      "answerer's level or one label beneath it", () {
    AtRpc build(String base, String answerer) => AtRpc(
        atClient: plant.client,
        baseNameSpace: base,
        domainNameSpace: _domain,
        callbacks: handler,
        allowList: {},
        isServer: false,
        answererNameSpace: answerer);

    expect(build(_pump, _role).answererNameSpace, _role);
    expect(build(_role, _role).answererNameSpace, _role);
    expect(
        build('Pump.DEV.x.atsc', 'dev.X.atsc').answererNameSpace, 'dev.X.atsc');
    for (final answerer in [_valve, 'ev.x.atsc', 'x.pump.dev.x.atsc', '']) {
      expect(() => build(_pump, answerer),
          throwsA(isA<IllegalArgumentException>()),
          reason: answerer);
    }
    expect(() => build('', ''), throwsA(isA<IllegalArgumentException>()),
        reason: 'an empty answererNameSpace names no level');
    expect(() => build('x.$_pump', _role),
        throwsA(isA<IllegalArgumentException>()),
        reason: 'two labels beneath the answerer, which takes only one');
    expect(
        () => build('.$_role', _role), throwsA(isA<IllegalArgumentException>()),
        reason: 'an empty label');
    expect(
        () => AtRpc(
            atClient: plant.client,
            baseNameSpace: _pump,
            domainNameSpace: _domain,
            callbacks: handler,
            allowList: {},
            isClient: false,
            isServer: true,
            answererNameSpace: _role),
        throwsA(isA<IllegalArgumentException>()),
        reason: 'an instance that does not ask');
    expect(
        AtRpc(
                atClient: plant.client,
                baseNameSpace: _pump,
                domainNameSpace: _domain,
                callbacks: handler,
                allowList: {},
                answererNameSpace: _role)
            .answererNameSpace,
        _role,
        reason: 'the control: an instance that asks and answers');
    expect(
        AtRpcClient(
                serverAtsign: _alice,
                atClient: plant.client,
                baseNameSpace: _pump,
                domainNameSpace: _domain,
                answererNameSpace: _role)
            .rpc
            .answererNameSpace,
        _role);
    expect(
        () => AtRpcClient(
            serverAtsign: _alice,
            atClient: plant.client,
            baseNameSpace: _pump,
            domainNameSpace: _domain,
            answererNameSpace: _valve),
        throwsA(isA<IllegalArgumentException>()));
  });

  test('$r2: each is answered under its own namespace', () async {
    final pumpsKey = await policy.ring.publish(_plant, _pump);
    final valvesKey = await policy.ring.publish(_plant, _valve);
    policy.sealing = true;
    final rpc = answerer(policy);

    await rpc.handleRequestNotification(requestTo(17));
    await rpc.handleRequestNotification(requestTo(18, under: _valve));

    expect(handler.told.map((t) => (t.id, t.arrivedUnder)),
        [(17, _pump), (18, _valve)]);
    expect(policy.sent.map((p) => (p.atKey.toString(), p.sealToNamespace)), [
      ('@plant:ack.17.auth_check.__rpcs.pump.dev.x.atsc@alice', _pump),
      ('@plant:success.17.auth_check.__rpcs.pump.dev.x.atsc@alice', _pump),
      ('@plant:ack.18.auth_check.__rpcs.valve.dev.x.atsc@alice', _valve),
      ('@plant:success.18.auth_check.__rpcs.valve.dev.x.atsc@alice', _valve),
    ]);
    expect(policy.failures, isEmpty);
    expect((policy.sealedTo(_plant, _pump), policy.sealedTo(_plant, _valve)),
        (pumpsKey, valvesKey),
        reason: "pump's answers are sealed to pump's key and valve's to "
            "valve's");
  });

  test("$r3: the handler receives the sender's Atsign and pump.dev.x.atsc",
      () async {
    await answerer(policy).handleRequestNotification(requestTo(17));

    expect(handler.told.single, (id: 17, from: _plant, arrivedUnder: _pump));
  });

  test('$r3: a handler given to AtRpc.server receives the same', () async {
    final told = <(String, String?)>[];
    final rpc = AtRpc.server(
        atClient: policy.client,
        baseNameSpace: _role,
        domainNameSpace: _domain,
        requestHandler: (request, from) async {
          told.add((from, request.arrivedUnder));
          return AtRpcResp.ack(request: request);
        },
        allowList: {_plant.toAtsign()},
        allowAll: false,
        enableRequestMutex: false,
        serveAskersBeneath: true)
      ..maxSendAttempts = 1;

    await rpc.handleRequestNotification(requestTo(17));

    expect(told, [(_plant, _pump)]);
  });

  test(
      "$r3: the namespace is read from the request's key name, folded, never "
      'from its payload', () async {
    await answerer(policy).handleRequestNotification(requestTo(17,
        under: 'PUMP.Dev.x.atsc',
        value: '{"reqId":17,"payload":{"device":"valve"},'
            '"arrivedUnder":"valve.dev.x.atsc"}'));

    expect(handler.told.single.arrivedUnder, _pump);
    await AtRpc(
            atClient: policy.client,
            baseNameSpace: 'Dev.X.atsc',
            rpcsNameSpace: '__RPCS',
            domainNameSpace: 'Auth_Check',
            callbacks: handler,
            allowList: {_plant},
            isClient: false,
            isServer: true,
            serveAskersBeneath: true)
        .handleRequestNotification(requestTo(18));
    expect(handler.told.last, (id: 18, from: _plant, arrivedUnder: _pump),
        reason: 'namespaces an answerer is given in capitals are folded too');
    await answerer(policy).handleRequestNotification(requestTo(19)
      ..key = '@Al.ice:request.19.auth_check.__rpcs.$_pump@PL.ant');
    expect(handler.told.last, (id: 19, from: _plant, arrivedUnder: _pump),
        reason: "the key's Atsigns are compared in canonical form");
    final fromPayload = AtRpcReq.fromJson(
        {'reqId': 1, 'payload': <String, dynamic>{}, 'arrivedUnder': _valve});
    expect(fromPayload.arrivedUnder, isNull);
    final carried = AtRpcReq(reqId: 2, payload: const {}, arrivedUnder: _pump);
    expect(carried.toJson(), {'reqId': 2, 'payload': <String, dynamic>{}});
    expect('$carried', '{"reqId":2,"payload":{}}');
  });

  test(
      '$r3: a nack for a payload that cannot be read goes under the namespace '
      'the request arrived under', () async {
    await answerer(policy)
        .handleRequestNotification(requestTo(17, value: '{"reqId": 17'));

    expect(handler.told, isEmpty);
    expect(policy.sent.single.atKey.toString(),
        '@plant:nack.17.auth_check.__rpcs.pump.dev.x.atsc@alice');
  });

  test('$r4: all three are handled', () async {
    final rpc = answerer(policy, enableRequestMutex: true);

    await rpc.handleRequestNotification(requestTo(17, under: _valve));
    await rpc.handleRequestNotification(requestTo(17));
    await rpc.handleRequestNotification(requestTo(17, from: _carol));

    expect(handler.told.map((t) => (t.from, t.arrivedUnder)),
        [(_plant, _valve), (_plant, _pump), (_carol, _pump)]);
    expect(locks, {
      '252c788e43d005530f30bb1c131b6bf1.session_mutexes.auth_check.__rpcs.'
          'dev.x.atsc@alice',
      '01408b591576bcef2219190b963eadda.session_mutexes.auth_check.__rpcs.'
          'dev.x.atsc@alice',
      'c691131fa709e1fd8688779ebfbccee1.session_mutexes.auth_check.__rpcs.'
          'dev.x.atsc@alice',
    });
  });

  test(
      '$r4: the mutex key is the first 32 hexadecimal characters of a SHA-256 '
      'digest of the asker, the namespace and the id, folded', () async {
    final rpc =
        answerer(policy, enableRequestMutex: true, allowList: {'@Plant'});

    await rpc.handleRequestNotification(requestTo(17, from: '@Plant')
      ..key = '@alice:request.17.auth_check.__rpcs.PUMP.dev.x.atsc@Plant');

    expect(handler.told, hasLength(1));
    expect(locks, {
      '01408b591576bcef2219190b963eadda.session_mutexes.auth_check.__rpcs.'
          'dev.x.atsc@alice'
    });
  });

  test(
      '$r4: one request reaching two answering halves is handled once, '
      'before', () async {
    final first = answerer(policy, enableRequestMutex: true);
    final second =
        answerer(_Side(_alice, locks: locks), enableRequestMutex: true);

    await first.handleRequestNotification(requestTo(17));
    await second.handleRequestNotification(requestTo(17));

    expect(handler.told, hasLength(1));
    expect(locks, hasLength(1));
  });

  test('$r4: the request mutex log lines name the asker, quoted and escaped',
      () async {
    final first = answerer(policy, enableRequestMutex: true);
    final second =
        answerer(_Side(_alice, locks: locks), enableRequestMutex: true);

    AtRpc.logger.level = 'info';
    try {
      await first.handleRequestNotification(requestTo(17));
      await second.handleRequestNotification(requestTo(17));
    } finally {
      AtRpc.logger.level = 'warning';
    }

    expect(warningsNaming('😎 Will handle request from "@plant"; acquired '),
        hasLength(1));
    expect(
        warningsNaming('Will not handle request from "@plant"; could not '
            'acquire mutex'),
        hasLength(1));
  });

  test('$r5: when @carol sends success.17, request 17 is not completed by it',
      () async {
    final rpc = await askedAliceAndCarol();

    await rpc.handleResponseNotification(answerTo(17, from: _carol));

    expect(handler.responses, isEmpty);
    expect(
        warningsNaming('Ignoring the answer '
            '"@plant:success.17.auth_check.__rpcs.pump.dev.x.atsc@carol" '
            'from "@carol"'),
        hasLength(1));
    await rpc.handleResponseNotification(answerTo(18, from: _carol));
    expect(handler.responses.map((r) => r.reqId), [18],
        reason: "the control: @carol's answer to its own request is taken");
  });

  test(
      '$r5: when @alice sends success.17 under a namespace other than the one '
      'request 17 went out under, request 17 is not completed by it', () async {
    final rpc = await askedAliceAndCarol();

    await rpc.handleResponseNotification(answerTo(17, under: _valve));
    await rpc.handleResponseNotification(answerTo(17, under: 'x.$_pump'));
    await rpc.handleResponseNotification(answerTo(17, under: _role));
    final misnamed = [
      '@plant:request.17.auth_check.__rpcs.$_pump@alice',
      '@plant:xsuccess.17.auth_check.__rpcs.$_pump@alice',
      '@plant:successx17.auth_check.__rpcs.$_pump@alice',
      '@plant:success.17xauth_check.__rpcs.$_pump@alice',
      '@plant:success.17.auth_checkx__rpcs.$_pump@alice',
      '@plant:success.17.auth_check.__rpcsxpump.dev.x.atsc@alice',
      '@plant:success.17.auth_check.__rpcs.pumpxdev.x.atsc@alice',
      '@plant:success.17.auth_check.__rpcs.$_pump.y@alice',
      '@carol:success.17.auth_check.__rpcs.$_pump@alice',
      '@plant:success.17.auth_check.__rpcs.$_pump@carol',
    ];
    for (final key in misnamed) {
      await rpc.handleResponseNotification(answerTo(17)..key = key);
    }

    expect(handler.responses, isEmpty);
    expect(warningsNaming('it is not an answer under pump.dev.x.atsc'),
        hasLength(3 + misnamed.length));
    await rpc
        .handleResponseNotification(answerTo(17, under: 'PUMP.dev.x.atsc'));
    expect(handler.responses.map((r) => r.reqId), [17],
        reason: 'the control: under its own namespace, in any case, it is '
            'taken');
  });

  test('$r5: an answer to a request this half never sent is not handed on',
      () async {
    final rpc = await askedAliceAndCarol();

    await rpc.handleResponseNotification(answerTo(19));

    expect(handler.responses, isEmpty);
    expect(warningsNaming('no request 19 this client remembers went to @alice'),
        hasLength(1));
  });

  test(
      '$r5: an asking half compares its namespaces and the Atsign asked '
      'folded', () async {
    final rpc = AtRpc(
        atClient: plant.client,
        baseNameSpace: 'Pump.DEV.x.atsc',
        rpcsNameSpace: '__RPCS',
        domainNameSpace: 'Auth_Check',
        callbacks: handler,
        allowList: {},
        allowAll: true,
        isServer: false,
        answererNameSpace: 'dev.X.atsc');
    await rpc.sendRequest(
        toAtSign: '@Alice', request: AtRpcReq(reqId: 17, payload: {}));

    await rpc.handleResponseNotification(answerTo(17)..from = '@Alice');
    await rpc.sendRequest(
        toAtSign: _alice, request: AtRpcReq(reqId: 18, payload: {}));
    await rpc.handleResponseNotification(answerTo(18)
      ..key = '@PL.ant:success.18.auth_check.__rpcs.$_pump@Al.ice');

    expect(handler.responses.map((r) => r.reqId), [17, 18]);
  });

  test(
      '$r5: an answer naming a request id longer than 16 digits or above '
      '2^53 - 1 is not handed on, and the warning names the id', () async {
    final rpc = asker();
    for (final id in [9007199254740991, 17]) {
      await rpc.sendRequest(
          toAtSign: _alice, request: AtRpcReq(reqId: id, payload: {}));
    }

    for (final digits in [
      '9007199254740992',
      '00000000000000017',
      '9007199254740991'
    ]) {
      await rpc.handleResponseNotification(answerTo(17)
        ..key = '$_plant:success.$digits.auth_check.__rpcs.$_pump$_alice'
        ..value = '{"reqId":$digits,"respType":"success","payload":{},'
            '"message":null}');
    }

    expect(handler.responses.map((r) => r.reqId), [9007199254740991],
        reason: 'the control: 2^53 - 1 is taken');
    for (final digits in ['9007199254740992', '00000000000000017']) {
      expect(
          warningsNaming('its request id "$digits" is longer than 16 digits '
              'or larger than 9007199254740991'),
          hasLength(1),
          reason: digits);
    }
  });

  test("$r5: an answer whose sender is not an Atsign is not handed on",
      () async {
    final rpc = AtRpc(
        atClient: plant.client,
        baseNameSpace: _pump,
        domainNameSpace: _domain,
        callbacks: handler,
        allowList: {},
        allowAll: true,
        isServer: false,
        answererNameSpace: _role);
    await rpc.sendRequest(
        toAtSign: _alice, request: AtRpcReq(reqId: 17, payload: {}));

    await rpc.handleResponseNotification(answerTo(17, from: ''));

    expect(handler.responses, isEmpty);
    expect(warningsNaming('its sender is not an Atsign'), hasLength(1));
  });

  test(
      '$r5: an asking half remembers where its last 1000 unanswered requests '
      'went, so an '
      'answerer that never replies cannot grow what it holds', () async {
    final rpc = await askedAliceAndCarol();
    for (var id = 100; id < 1099; id++) {
      await rpc.sendRequest(
          toAtSign: _alice, request: AtRpcReq(reqId: id, payload: {}));
    }

    await rpc.handleResponseNotification(answerTo(17));
    await rpc.handleResponseNotification(answerTo(18, from: _carol));
    await rpc.handleResponseNotification(answerTo(100));

    expect(handler.responses.map((r) => r.reqId), [18, 100],
        reason: 'of 1001 requests, only the oldest is forgotten');
  });

  test('$r5: a request sent again is remembered from its latest send',
      () async {
    final rpc = await askedAliceAndCarol();
    for (var id = 100; id < 1098; id++) {
      await rpc.sendRequest(
          toAtSign: _alice, request: AtRpcReq(reqId: id, payload: {}));
    }
    await rpc.sendRequest(
        toAtSign: _alice, request: AtRpcReq(reqId: 17, payload: {}));
    await rpc.sendRequest(
        toAtSign: _alice, request: AtRpcReq(reqId: 1098, payload: {}));

    await rpc.handleResponseNotification(answerTo(17));
    await rpc.handleResponseNotification(answerTo(18, from: _carol));

    expect(handler.responses.map((r) => r.reqId), [17],
        reason: 'sent again, request 17 outlasts request 18, first sent '
            'after it');
  });

  test(
      '$r5: when @alice sends the same right answer twice, the second is not '
      'handed on, and a warning names it', () async {
    final client = AtRpcClient(
        serverAtsign: _alice,
        atClient: plant.client,
        baseNameSpace: _pump,
        domainNameSpace: _domain,
        answererNameSpace: _role);
    final call = client.call({'device': 'pump'});
    await Future<void>.delayed(Duration.zero);
    final id = jsonDecode(plant.sent.single.value!)['reqId'] as int;

    await client.rpc.handleResponseNotification(answerTo(id));
    await client.rpc.handleResponseNotification(answerTo(id));

    expect(plant.sent.single.sealToNamespace, _role);
    expect(await call.timeout(Duration(seconds: 5)), {'allowed': true});
    expect(
        warningsNaming('no request $id this client remembers went to @alice'),
        hasLength(1),
        reason: 'answered, the request is forgotten');
    expect(warningsNaming('no completer found'), isEmpty);
  });

  test(
      '$r5: an answered request no longer counts against the 1000 it '
      'remembers, so one still waiting outlasts 1000 later requests that '
      'were answered', () async {
    final rpc = await askedAliceAndCarol();
    for (var id = 100; id < 1100; id++) {
      await rpc.sendRequest(
          toAtSign: _alice, request: AtRpcReq(reqId: id, payload: {}));
      await rpc.handleResponseNotification(
          answerTo(id, type: id.isEven ? 'success' : 'nack'));
    }

    await rpc.handleResponseNotification(answerTo(17, type: 'ack'));
    await rpc.handleResponseNotification(answerTo(17));
    await rpc.handleResponseNotification(answerTo(17));

    expect(handler.responses.skip(1000).map((r) => (r.reqId, r.respType)),
        [(17, AtRpcRespType.ack), (17, AtRpcRespType.success)],
        reason: 'an ack leaves it waiting; the success ends it, so the '
            'repeat is dropped');
    expect(warningsNaming('no request 17 this client remembers went to @alice'),
        hasLength(1));
  });

  for (final type in ['nack', 'error']) {
    test(
        '$r5: when @alice sends the same $type twice, the second is not '
        'handed on, since $type, like success, ends the request', () async {
      final rpc = await askedAliceAndCarol();

      await rpc.handleResponseNotification(answerTo(17, type: type));
      await rpc.handleResponseNotification(answerTo(17, type: type));

      expect(handler.responses.map((r) => (r.reqId, r.respType.name)),
          [(17, type)],
          reason: 'the first $type is taken and the repeat is dropped');
      expect(
          warningsNaming('no request 17 this client remembers went to @alice'),
          hasLength(1));
    });
  }

  test(
      '$r5: an answer that cannot be read, or whose payload names another id '
      'than its key, does not end the request its key names', () async {
    final rpc = await askedAliceAndCarol();

    await rpc.handleResponseNotification(answerTo(17)..value = 'not json');
    await rpc.handleResponseNotification(answerTo(17)
      ..value = '{"reqId":18,"respType":"success","payload":{},'
          '"message":null}');
    await rpc.handleResponseNotification(answerTo(17));

    expect(warningsNaming('Failed to deserialize AtRpcResp'), hasLength(1));
    expect(
        warningsNaming('requestID from the notification key 17 does not match '
            'requestID from the response notification payload 18'),
        hasLength(1));
    expect(handler.responses.map((r) => r.reqId), [17],
        reason: 'refused, neither ends request 17, so the right answer is '
            'still taken');
  });

  test(
      '$r5: an answer from the Atsign asked, spelt otherwise, ends its '
      'request under the folded Atsign, so a repeat is not handed on',
      () async {
    final rpc = AtRpc(
        atClient: plant.client,
        baseNameSpace: _pump,
        domainNameSpace: _domain,
        callbacks: handler,
        allowList: {},
        allowAll: true,
        isServer: false,
        answererNameSpace: _role);
    await rpc.sendRequest(
        toAtSign: _alice, request: AtRpcReq(reqId: 17, payload: {}));

    await rpc.handleResponseNotification(answerTo(17, from: '@Al.ice'));
    await rpc.handleResponseNotification(answerTo(17));

    expect(handler.responses.map((r) => r.reqId), [17],
        reason: 'the first is taken and the repeat is dropped');
    expect(warningsNaming('no request 17 this client remembers went to @alice'),
        hasLength(1));
  });

  test(
      '$r6: an answerer built without them looks for the asker\'s key from '
      'baseNameSpace upward, and pins no seal', () async {
    await policy.ring.publish(_plant, _role);
    final plain = AtRpc(
        atClient: policy.client,
        baseNameSpace: _pump,
        domainNameSpace: _domain,
        callbacks: handler,
        allowList: {_plant},
        isClient: false,
        isServer: true)
      ..maxSendAttempts = 1;

    await plain.handleRequestNotification(requestTo(17));

    expect(policy.sent.map((p) => (p.cryptoProviderId, p.sealToNamespace)), [
      (symmetricAesGcmCryptoProviderId, null),
      (symmetricAesGcmCryptoProviderId, null)
    ]);
    expect(warningsNaming('published no key'), isEmpty);
  });

  test(
      '$r6: an answering half built without the new parameters warns, naming '
      'its base as it is, when the asker has published no key there', () async {
    final plain = AtRpc(
        atClient: policy.client,
        baseNameSpace: _pump,
        domainNameSpace: _domain,
        callbacks: handler,
        allowList: {_plant},
        isClient: false,
        isServer: true)
      ..maxSendAttempts = 1;

    await plain.handleRequestNotification(requestTo(17));

    expect(
        warningsNaming('rather than $symmetricAesGcmCryptoProviderId, the '
            'scheme its request arrived in: it has published no key for '
            'pump.dev.x.atsc to seal the response to'),
        hasLength(2));
  });

  test(
      '$r6: an answering half built without the new parameters retries when '
      'the scheme a request arrived in cannot say whether it is ready, and '
      'never answers under the default', () async {
    final other = _OtherProvider(ready: true)..failuresLeft = 1;
    addProvider(policy, other);
    final plain = AtRpc(
        atClient: policy.client,
        baseNameSpace: _pump,
        domainNameSpace: _domain,
        callbacks: handler,
        allowList: {_plant},
        isClient: false,
        isServer: true)
      ..maxSendAttempts = 2;

    await answer17(plain, scheme: other.id);

    expect(policy.sent.map((p) => (p.cryptoProviderId, p.sealToNamespace)),
        [(other.id, null)]);
    expect(other.asked, [(_plant, _pump), (_plant, _pump)]);
  });

  test(
      '$r6: an answering half built without the new parameters at '
      'pump.dev.x.atsc and one built with serveAskersBeneath at dev.x.atsc '
      'both answer a request named under pump.dev.x.atsc, under different '
      'locks', () async {
    final atPump = AtRpc(
        atClient: policy.client,
        baseNameSpace: _pump,
        domainNameSpace: _domain,
        callbacks: handler,
        allowList: {_plant},
        isClient: false,
        isServer: true,
        enableRequestMutex: true)
      ..maxSendAttempts = 1;
    final atRole = answerer(policy, enableRequestMutex: true);

    await atPump.handleRequestNotification(requestTo(17));
    await atRole.handleRequestNotification(requestTo(17));

    expect(handler.told.map((t) => (t.id, t.arrivedUnder)),
        [(17, null), (17, _pump)]);
    expect(locks, hasLength(2));
  });

  test(
      '$r6: an answering half built without the new parameters gives its '
      'handler a request with no arrivedUnder', () async {
    final plain = AtRpc(
        atClient: policy.client,
        baseNameSpace: _role,
        domainNameSpace: _domain,
        callbacks: handler,
        allowList: {_plant},
        isClient: false,
        isServer: true)
      ..maxSendAttempts = 1;

    await plain.handleRequestNotification(
        requestTo(17, under: _role, scheme: legacyCryptoProviderId));

    expect(handler.told.single, (id: 17, from: _plant, arrivedUnder: null));
  });

  test(
      '$r7: a request under x.pump.dev.x.atsc is not handled: the handler is '
      'not called, nothing is answered, and a warning names the request and '
      'its sender', () async {
    await answerer(policy)
        .handleRequestNotification(requestTo(17, under: 'x.$_pump'));

    expect(handler.told, isEmpty);
    expect(policy.sent, isEmpty);
    expect(
        warningsNaming('Not handling request '
            '"@alice:request.17.auth_check.__rpcs.x.pump.dev.x.atsc@plant" '
            'from "@plant"'),
        hasLength(1));
  });

  test(
      "$r7: a request whose payload names another id than its key is nacked "
      "under the key's id, not the payload's, and not handled", () async {
    const payloadId = 4611686018427387904;
    await answerer(policy).handleRequestNotification(
        requestTo(17, value: '{"reqId":$payloadId,"payload":{}}'));

    expect(handler.told, isEmpty);
    expect(policy.sent.map((p) => p.atKey.toString()),
        ['@plant:nack.17.auth_check.__rpcs.pump.dev.x.atsc@alice']);
    final nack = AtRpcResp.fromJson(jsonDecode(policy.sent.single.value!));
    expect((nack.reqId, nack.respType), (17, AtRpcRespType.nack));
    expect(policy.sent.single.sealToNamespace, _pump);
    expect(
        warningsNaming('requestID from the notification key 17 does not match '
            'requestID from notification payload $payloadId'),
        hasLength(1));
  });

  test(
      '$r7: a request under the role namespace itself, which the subscription '
      'leaves out, is refused the same way when handed to it', () async {
    await answerer(policy)
        .handleRequestNotification(requestTo(17, under: _role));

    expect(handler.told, isEmpty);
    expect(policy.sent, isEmpty);
    expect(
        warningsNaming('Not handling request '
            '"@alice:request.17.auth_check.__rpcs.dev.x.atsc@plant" from '
            '"@plant"'),
        hasLength(1));
  });

  test(
      "$r7: a request whose name only ends with the role's letters, is not "
      'a request to this Atsign from its sender, or is otherwise misnamed, is '
      'refused the same way', () async {
    final rpc = answerer(policy);
    final names = [
      '@alice:request.17.auth_check.__rpcs.pumpdev.x.atsc@plant',
      '@alice:request.x17.auth_check.__rpcs.$_pump@plant',
      '@carol:request.17.auth_check.__rpcs.$_pump@plant',
      '@alice:request.17.auth_check.__rpcs.$_pump@carol',
      '@alice:request.17.auth_checks.__rpcs.$_pump@plant',
      '@alice:request.17xauth_check.__rpcs.$_pump@plant',
      '@alice:request.17.auth_checkx__rpcs.$_pump@plant',
      '@alice:request.17.auth_check.__rpcsxpump.dev.x.atsc@plant',
      '@alice:request.17.auth_check.__rpcs.$_pump.y@plant',
      '@alice:response17.auth_check.__rpcs.$_pump@plant',
      '@al@ice:request.17.auth_check.__rpcs.$_pump@plant',
      '@alice:request.99999999999999999999.auth_check.__rpcs.$_pump@plant',
      '@alice:request.17\n.auth_check.__rpcs.$_pump@plant',
      'alice:request.17.auth_check.__rpcs.$_pump',
    ];
    for (final name in names) {
      await rpc.handleRequestNotification(requestTo(17)..key = name);
    }

    expect(handler.told, isEmpty);
    expect(policy.sent, isEmpty);
    expect(warningsNaming('Not handling request '), hasLength(names.length));
    expect(
        warningsNaming('its request id "99999999999999999999" is longer than '
            '16 digits or larger than 9007199254740991'),
        hasLength(1),
        reason: 'a refusal caused by the id names the id');
    expect(warnings.where((w) => w.contains('\n')), isEmpty,
        reason: 'wire text in a log line is escaped');
    expect(
        warningsNaming(r'"@alice:request.17\u000a.auth_check'), hasLength(1));
  });

  test(
      "$r7: a request whose answer's name would be too long to send is refused "
      "the same way on receipt, without the answer's retry loop", () async {
    final rpc = answerer(policy)..maxSendAttempts = 4;

    await rpc.handleRequestNotification(requestAnsweredAt(249));

    expect(handler.told, isEmpty);
    expect(policy.sent, isEmpty, reason: 'not one attempt to answer');
    expect(
        warningsNaming('from "@plant": an answer to it would have a key longer '
            'than 248 characters'),
        hasLength(1));

    await rpc.handleRequestNotification(requestAnsweredAt(400));
    final clipped = warnings.last;
    expect(clipped, contains('..." from "@plant"'),
        reason: 'a key this long is clipped in the log line');
    expect(clipped.length, lessThan(420));
  });

  test(
      '$r7: a request whose request mutex would have a key too long to take '
      'is refused the same way on receipt', () async {
    final role = '${'r' * 186}.x.atsc';
    AtRpc halfAt(bool enableRequestMutex) => AtRpc(
        atClient: policy.client,
        baseNameSpace: role,
        domainNameSpace: _domain,
        callbacks: handler,
        allowList: {_plant},
        isClient: false,
        isServer: true,
        enableRequestMutex: enableRequestMutex,
        serveAskersBeneath: true)
      ..maxSendAttempts = 1;

    await halfAt(true)
        .handleRequestNotification(requestTo(17, under: 'p.$role'));

    expect(handler.told, isEmpty);
    expect(policy.sent, isEmpty);
    expect(locks, isEmpty);
    expect(
        warningsNaming('its request mutex would have a key longer than 248 '
            'characters'),
        hasLength(1));
    await halfAt(false)
        .handleRequestNotification(requestTo(18, under: 'p.$role'));
    expect(handler.told.map((t) => t.id), [18],
        reason: 'the control: its answer fits, so without the mutex it is '
            'handled');
  });

  test(
      '$r7: a request from a sender that is not an Atsign is refused the same '
      'way, before any ack', () async {
    final rpc = AtRpc(
        atClient: policy.client,
        baseNameSpace: _role,
        domainNameSpace: _domain,
        callbacks: handler,
        allowList: {},
        allowAll: true,
        isClient: false,
        isServer: true,
        enableRequestMutex: true,
        serveAskersBeneath: true)
      ..maxSendAttempts = 1;

    await rpc.handleRequestNotification(requestTo(17, from: '@pl@nt'));

    expect(handler.told, isEmpty);
    expect(policy.sent, isEmpty);
    expect(locks, isEmpty);
    expect(warningsNaming('from "@pl@nt": its sender is not an Atsign'),
        hasLength(1));
  });

  test(
      '$r7: a request id longer than 16 digits or above 2^53 - 1 is refused '
      'the same way, naming the id, and 2^53 - 1 is taken', () async {
    final rpc = answerer(policy);
    for (final digits in [
      '9007199254740992',
      '00000000000000017',
      '9007199254740991'
    ]) {
      await rpc.handleRequestNotification(requestTo(17)
        ..key = '$_alice:request.$digits.auth_check.__rpcs.$_pump$_plant'
        ..value = '{"reqId":$digits,"payload":{}}');
    }

    expect(handler.told.map((t) => t.id), [9007199254740991],
        reason: 'the control: 2^53 - 1 is taken');
    for (final digits in ['9007199254740992', '00000000000000017']) {
      expect(
          warningsNaming('its request id "$digits" is longer than 16 digits '
              'or larger than 9007199254740991'),
          hasLength(1),
          reason: digits);
    }
  });

  test("$r7: one whose answer's name is just short enough is handled",
      () async {
    await answerer(policy).handleRequestNotification(requestAnsweredAt(248));

    expect(handler.told, hasLength(1));
    expect(policy.sent.last.atKey.toString().length, 248,
        reason: 'the control: the answer sent is the length this test '
            'computed');
  });

  test(
      "$r7: a request whose answer's key would fail the notification "
      "service's key validation is refused the same way on receipt, before "
      'any ack', () async {
    final rpc = answerer(policy)..maxSendAttempts = 4;

    for (final label in ['p q', 'p\nq', r'p$q', 'é', 'p:q']) {
      await rpc
          .handleRequestNotification(requestTo(17, under: '$label.$_role'));
    }

    expect(handler.told, isEmpty);
    expect(policy.sent, isEmpty, reason: 'not one attempt to ack or answer');
    final refused = warningsNaming('from "@plant": an answer to it would have '
        'a key the notification service refuses as malformed');
    expect(refused, hasLength(5));
    expect(refused.where((w) => w.contains('\n')), isEmpty,
        reason: 'the newline in a label is escaped in the log line');

    for (final label in ['pump-1', 'p_q', 'P']) {
      await rpc
          .handleRequestNotification(requestTo(18, under: '$label.$_role'));
    }
    expect(handler.told.map((t) => t.arrivedUnder),
        ['pump-1.$_role', 'p_q.$_role', 'p.$_role'],
        reason: 'the control: labels the key format allows are handled');
  });

  test(
      '$r7: a request from a sender not on the allow list is ignored, its key '
      'and sender quoted and escaped in the log line, and under allowAll '
      'logged the same way', () async {
    AtRpc.logger.level = 'finest';
    try {
      await answerer(policy).handleRequestNotification(
          requestTo(17, from: '@dave', under: 'pu\u0007mp.$_role'));
    } finally {
      AtRpc.logger.level = 'warning';
    }

    expect(handler.told, isEmpty);
    expect(
        warningsNaming(r'Request notification '
            r'"@alice:request.17.auth_check.__rpcs.pu\u0007mp.dev.x.atsc@dave" '
            'value: {"reqId":17,'),
        hasLength(1),
        reason: 'the detail line quotes the key and gives the value');
    expect(
        warningsNaming(r'Ignoring request from atSign "@dave" which is not on '
            r'the allowList (and allowAll is false) : '
            r'"@alice:request.17.auth_check.__rpcs.pu\u0007mp.dev.x.atsc@dave"'),
        hasLength(1));

    final open = AtRpc(
        atClient: policy.client,
        baseNameSpace: _role,
        domainNameSpace: _domain,
        callbacks: handler,
        allowList: {},
        allowAll: true,
        isClient: false,
        isServer: true,
        serveAskersBeneath: true);
    AtRpc.logger.level = 'info';
    try {
      await open.handleRequestNotification(
          requestTo(18, from: '@dave', under: 'pu\u0007mp.$_role'));
    } finally {
      AtRpc.logger.level = 'warning';
    }
    expect(
        warningsNaming(r'Will handle request from atSign "@dave" which is not '
            r'on allowList (but allowAll is true) : '
            r'"@alice:request.18.auth_check.__rpcs.pu\u0007mp.dev.x.atsc@dave"'),
        hasLength(1));
    expect(warnings.where((w) => w.contains('\u0007')), isEmpty);
  });

  /// An [AtRpcClient] on [side] in [_pump], told the answerer's level, that
  /// makes two attempts to send each request.
  AtRpcClient askingClient(_Side side) => AtRpcClient(
      serverAtsign: _alice,
      atClient: side.client,
      baseNameSpace: _pump,
      domainNameSpace: _domain,
      answererNameSpace: _role)
    ..rpc.maxSendAttempts = 2;

  test(
      '$r12: the request names no crypto provider and no sealToNamespace, '
      'goes with legacy encryption', () async {
    final legacy = _Side(_plant, posture: PqPosture.legacy, pqProviders: false);
    plant = legacy;

    await (asker()..maxSendAttempts = 2).sendRequest(
        toAtSign: _alice, request: AtRpcReq(reqId: 17, payload: {}));

    final request = legacy.sent.single;
    expect(request.atKey.toString(),
        '@alice:request.17.auth_check.__rpcs.pump.dev.x.atsc@plant');
    expect((request.cryptoProviderId, request.sealToNamespace), (null, null));
    expect(await chosenFor(legacy, request), legacyCryptoProviderId);
  });

  test(
      '$r12: the answer goes with legacy encryption and no sealToNamespace, '
      'at an answering half at legacy as at pqReady', () async {
    final legacy = _Side(_alice, posture: PqPosture.legacy, pqProviders: false);
    final ready = _Side(_alice, posture: PqPosture.pqReady);
    writesLegacy(ready);

    for (final side in [legacy, ready]) {
      await answerer(side).handleRequestNotification(
          requestTo(17, scheme: legacyCryptoProviderId));
      expect(side.sent.map((p) => (p.cryptoProviderId, p.sealToNamespace)),
          [(legacyCryptoProviderId, null), (legacyCryptoProviderId, null)]);
      for (final sent in side.sent) {
        expect(await chosenFor(side, sent), legacyCryptoProviderId);
      }
    }
    expect(warnings, isEmpty);
  });

  test(
      '$r13: the request names no crypto provider and carries '
      "sealToNamespace dev.x.atsc, is sealed under the namespace-key provider "
      "to @alice's key there", () async {
    final ready = _Side(_plant, posture: PqPosture.pqReady);
    writesLegacy(ready);
    plant = ready;
    final alicesKey = await ready.ring.publish(_alice, _role);
    ready.sealing = true;

    await asker().sendRequest(
        toAtSign: _alice, request: AtRpcReq(reqId: 17, payload: {}));

    final request = ready.sent.single;
    expect((request.cryptoProviderId, request.sealToNamespace), (null, _role));
    expect(ready.failures, isEmpty);
    expect(request.atKey.metadata.appMetadata?.providerId,
        symmetricAesGcmCryptoProviderId,
        reason: 'stamped with the crypto provider it was sealed under');
    expect(ready.sealedTo(_alice, _role), alicesKey);
  });

  test(
      '$r13: the answer names that crypto provider and sealToNamespace '
      'pump.dev.x.atsc, at an answering half at pqReady as at pqActive',
      () async {
    final ready = _Side(_alice, posture: PqPosture.pqReady);
    writesLegacy(ready);

    for (final side in [ready, policy]) {
      final pumpsKey = await side.ring.publish(_plant, _pump);
      side.sealing = true;
      await answerer(side).handleRequestNotification(requestTo(17));
      expect(side.sent.map((p) => (p.cryptoProviderId, p.sealToNamespace)), [
        (symmetricAesGcmCryptoProviderId, _pump),
        (symmetricAesGcmCryptoProviderId, _pump)
      ]);
      expect(side.failures, isEmpty);
      expect(side.sealedTo(_plant, _pump), pumpsKey);
    }
  });

  test(
      '$r14: at pqReady, the call completes at once with the error notify '
      'gave, which says the legacy crypto provider seals to no namespace key, '
      'and the request is not retried', () async {
    final ready = _Side(_plant, posture: PqPosture.pqReady);
    writesLegacy(ready);
    plant = ready;
    final alicesKey = await ready.ring.publish(_alice, _role);
    ready.sealing = true;
    final client = askingClient(ready);
    final call = client
        .call({'device': 'pump'}, cryptoProviderId: legacyCryptoProviderId);

    await expectLater(
        call.timeout(const Duration(seconds: 5)),
        throwsA(isA<ArgumentError>()
            .having((e) => e.name, 'name', 'sealToNamespace')
            .having((e) => '${e.message}', 'message',
                contains('seals to no namespace key'))));
    expect(ready.sent.map((p) => (p.cryptoProviderId, p.sealToNamespace)),
        [(legacyCryptoProviderId, _role)],
        reason: 'one attempt, not two');
    expect(ready.results, isEmpty, reason: 'notify encrypted nothing');
    expect(client.completerMap, isEmpty);

    await asker().sendRequest(
        toAtSign: _alice,
        request: AtRpcReq(reqId: 18, payload: {}),
        cryptoProviderId: symmetricAesGcmCryptoProviderId);
    expect(ready.sealedTo(_alice, _role), alicesKey,
        reason: 'the control: naming the namespace-key provider is sealed');
  });

  test(
      '$r14: at pqActive, the call completes at once with the refusal of '
      'legacy encryption, and the request is not retried', () async {
    final active = _Side(_plant);
    plant = active;
    final alicesKey = await active.ring.publish(_alice, _role);
    active.sealing = true;
    final client = askingClient(active);
    final call = client
        .call({'device': 'pump'}, cryptoProviderId: legacyCryptoProviderId);

    await expectLater(call.timeout(const Duration(seconds: 5)),
        throwsA(isA<LegacyEncryptionRefusedException>()));
    expect(active.sent, hasLength(1), reason: 'one attempt, not two');
    expect(active.failures.single, isA<LegacyEncryptionRefusedException>(),
        reason: 'notify encrypted nothing');
    expect(client.completerMap, isEmpty);

    await asker().sendRequest(
        toAtSign: _alice,
        request: AtRpcReq(reqId: 18, payload: {}),
        cryptoProviderId: symmetricAesGcmCryptoProviderId);
    expect(active.sealedTo(_alice, _role), alicesKey,
        reason: 'the control: naming the namespace-key provider is sealed');
  });

  test(
      '$r8: an answerer with no key at dev.x.atsc, where notify returns an '
      'undelivered result: the call completes at once with the error notify '
      'gave, and no answer is waited for', () async {
    plant.sealing = true;
    final client = askingClient(plant);

    Object? error;
    try {
      await client.call({'device': 'pump'}).timeout(const Duration(seconds: 5));
    } catch (e) {
      error = e;
    }

    expect(plant.results, hasLength(1), reason: 'one attempt, not two');
    expect(plant.results.single.atClientException,
        isA<NamespaceKeyUnavailableException>());
    expect(error, same(plant.results.single.atClientException));
    expect(client.completerMap, isEmpty);
    expect(
        warningsNaming('to @alice: notify refused it, so it is not sent again')
            .where((w) => w.startsWith('Not sending request ')),
        hasLength(1));
  });

  test(
      '$r8: a content key the asking enrollment may not file: the call '
      'completes at once with the error notify gave', () async {
    notifyReports(plant, [
      ContentKeyFilingRefusedException(
          _alice, _pump, 'no grant lets this enrollment file it')
    ]);
    final client = askingClient(plant)..rpc.maxSendAttempts = 4;

    await expectLater(
        client.call({'device': 'pump'}).timeout(const Duration(seconds: 5)),
        throwsA(isA<ContentKeyFilingRefusedException>()));
    expect(plant.sent, hasLength(1), reason: 'one attempt, not four');
    expect(client.completerMap, isEmpty);
  });

  test(
      '$r8: a request whose sealed value is longer than maxDataSize: the call '
      'completes at once with the error notify gave', () async {
    notifyReports(plant, [
      NotifyValueTooLargeException(
          'The length of value exceeds the maximum allowed length.')
    ]);
    final client = askingClient(plant)..rpc.maxSendAttempts = 4;

    await expectLater(
        client.call({'device': 'pump'}).timeout(const Duration(seconds: 5)),
        throwsA(isA<NotifyValueTooLargeException>()));
    expect(plant.sent, hasLength(1), reason: 'one attempt, not four');
    expect(client.completerMap, isEmpty);
  });

  test(
      "$r8: the error notify gave is quoted and escaped in the asking half's "
      'warnings, a refusal as a failure that is retried', () async {
    notifyReports(plant, [
      AtEncryptionException('x\ny'),
      AtEncryptionException('x\ny'),
      ContentKeyFilingRefusedException(_alice, _pump, 'x\ny'),
    ]);
    final client = askingClient(plant);

    await expectLater(
        client.call({'device': 'pump'}).timeout(const Duration(seconds: 10)),
        throwsA(isA<AtEncryptionException>()));
    await expectLater(
        client.call({'device': 'pump'}).timeout(const Duration(seconds: 5)),
        throwsA(isA<ContentKeyFilingRefusedException>()));

    final shown = warnings
        .where((w) =>
            w.startsWith('Exception ') || w.contains('notify refused it'))
        .toList();
    expect(shown, hasLength(3),
        reason: 'the control: a retry, a give-up and a refusal');
    expect(shown.where((w) => w.contains('\n')), isEmpty);
    expect(shown.where((w) => w.contains(r'x\u000ay')), hasLength(3),
        reason: 'each shows the failure escaped');
  });

  test(
      '$r8: a client at pqReady whose config registers no namespace-key '
      'provider: the call completes at once with the error notify threw, and '
      'no answer is waited for', () async {
    final bare = _Side(_plant, posture: PqPosture.pqReady, pqProviders: false)
      ..sealing = true;
    final client = askingClient(bare);

    await expectLater(
        client.call({'device': 'pump'}).timeout(const Duration(seconds: 5)),
        throwsA(isA<ArgumentError>()
            .having((e) => e.name, 'name', 'sealToNamespace')));
    expect(bare.sent, hasLength(1), reason: 'one attempt, not two');
    expect(client.completerMap, isEmpty);
  });

  test(
      '$r8: a request whose send fails on its way, as a lookup that times out '
      'does, is sent again', () async {
    await plant.ring.publish(_alice, _role);
    plant.ring.failuresLeft = 1;
    plant.sealing = true;

    await (asker()..maxSendAttempts = 2).sendRequest(
        toAtSign: _alice, request: AtRpcReq(reqId: 17, payload: {}));

    expect(plant.results, hasLength(2));
    expect(
        plant.results.first.atClientException,
        isA<AtClientException>()
            .having((e) => e.message, 'message', contains('did not answer'))
            .having((e) => e, 'type', isNot(isA<AtEncryptionException>())));
    expect(plant.results.last.atClientException, isNull,
        reason: 'the second attempt went out');
  });

  test(
      '$r8: a request whose id lies outside 0 to 2^53 - 1 is refused with '
      'ArgumentError naming the id, before anything is sent, and 2^53 - 1 is '
      'sent', () async {
    final rpc = asker();

    for (final id in [9007199254740992, -1]) {
      await expectLater(
          rpc.sendRequest(
              toAtSign: _alice, request: AtRpcReq(reqId: id, payload: {})),
          throwsA(isA<ArgumentError>()
              .having((e) => '$e', 'text', contains('$id'))));
    }
    expect(plant.sent, isEmpty);

    await rpc.sendRequest(
        toAtSign: _alice,
        request: AtRpcReq(reqId: 9007199254740991, payload: {}));
    expect(plant.sent, hasLength(1));
  });

  test(
      '$r6: an asking half built without the new parameters sends a request '
      'of any id', () async {
    final plain = AtRpc(
        atClient: plant.client,
        baseNameSpace: _pump,
        domainNameSpace: _domain,
        callbacks: handler,
        allowList: {},
        isClient: true,
        isServer: false)
      ..maxSendAttempts = 2;

    await plain.sendRequest(
        toAtSign: _alice,
        request: AtRpcReq(reqId: 9007199254740992, payload: {}));

    expect(
        plant.sent.map((p) => '${p.atKey}'),
        [
          '@alice:request.9007199254740992.auth_check.__rpcs.pump.dev.x.atsc@plant'
        ],
        reason: 'an id above 2^53 - 1 is sent, not refused');
  });

  /// Pump's asking half built without the new parameters, sending request 17
  /// to @alice under [scheme]; returns what @alice receives.
  Future<AtNotification> sentByPlainAsker(String scheme) async {
    await AtRpc(
            atClient: plant.client,
            baseNameSpace: _pump,
            domainNameSpace: _domain,
            callbacks: handler,
            allowList: {},
            isClient: true,
            isServer: false)
        .sendRequest(
            toAtSign: _alice,
            request: AtRpcReq(reqId: 17, payload: {}),
            cryptoProviderId: scheme);
    expect(plant.sent.map((p) => (p.cryptoProviderId, p.sealToNamespace)),
        [(scheme, null)],
        reason: 'the request went under $scheme, unpinned');
    return requestTo(17, scheme: scheme);
  }

  test(
      '$r9: the answer names that crypto provider and sealToNamespace '
      'pump.dev.x.atsc, notify refuses the pin, nothing is retried, and pump '
      'is sent nothing', () async {
    final other = _OtherProvider(ready: true);
    addProvider(policy, other);
    addProvider(plant, _OtherProvider(ready: true));
    final request = await sentByPlainAsker(other.id);
    policy.sealing = true;

    await (answerer(policy)..maxSendAttempts = 4)
        .handleRequestNotification(request);

    expect(policy.sent.map((p) => (p.cryptoProviderId, p.sealToNamespace)),
        [(other.id, _pump), (other.id, _pump)],
        reason: 'one attempt at each of the ack and the answer');
    expect(policy.sent.last.atKey.toString(),
        '@plant:success.17.auth_check.__rpcs.pump.dev.x.atsc@alice');
    expect(
        warningsNaming('notify refused it')
            .where((w) => w.contains('provider seals to no namespace key')),
        hasLength(2));
    expect(warningsNaming('will retry'), isEmpty);
    expect(other.asked, isEmpty,
        reason: 'the answering half asks the provider nothing about the asker');
    expect(policy.ring.lookedUp, isEmpty,
        reason: 'no namespace key was looked for');
  });

  test(
      '$r9: a crypto provider id the request names is quoted, escaped and '
      "clipped in the refusal's warning", () async {
    policy.sealing = true;
    final rpc = answerer(policy);

    await rpc.handleRequestNotification(requestTo(17, scheme: 'x\ny'));
    await rpc.handleRequestNotification(requestTo(18, scheme: 'y' * 5000));

    final refused = warningsNaming('notify refused it').toList();
    expect(refused, hasLength(4),
        reason: 'the control: the ack and the answer to each were refused');
    expect(refused.where((w) => w.contains('\n')), isEmpty);
    expect(refused.where((w) => w.contains(r'the x\u000ay provider')),
        hasLength(2),
        reason: 'the id is shown escaped');
    expect(refused.map((w) => w.length), everyElement(lessThan(600)));
  });

  test(
      '$r9: under AES with no content-key manager, the answer names the pin, '
      'notify refuses it, and nothing is retried', () async {
    final noResolver = _Side(_alice, resolvesKeys: false)..sealing = true;
    plant = _Side(_plant, resolvesKeys: false);
    final request = await sentByPlainAsker(symmetricAesGcmCryptoProviderId);

    await (answerer(noResolver)..maxSendAttempts = 4)
        .handleRequestNotification(request);

    expect(
        noResolver.sent.map((p) => (p.cryptoProviderId, p.sealToNamespace)), [
      (symmetricAesGcmCryptoProviderId, _pump),
      (symmetricAesGcmCryptoProviderId, _pump)
    ]);
    expect(
        warningsNaming('notify refused it')
            .where((w) => w.contains('needs a content-key manager')),
        hasLength(2));
    expect(noResolver.ring.lookedUp, isEmpty,
        reason: 'no namespace key was looked for');
  });

  group('$r10:', () {
    /// pump's key at [_pump] on [side]'s ring, private included, returning
    /// its kid.
    Future<String> holdPumpsKey(_Side side) async {
      final pair = await XWingKeyPair.generate();
      return side.ring.seedKeypair(_plant, _pump,
          publicKey: pair.publicKeyBytes, privateKey: pair.privateKeyBytes);
    }

    /// A request [id] from pump to its own Atsign.
    AtNotification ownRequest(int id) => AtNotification.empty()
      ..id = 'own-$id'
      ..key = '$_plant:request.$id.$_domain.__rpcs.$_pump$_plant'
      ..from = _plant
      ..to = _plant
      ..value = '{"reqId":$id,"payload":{"device":"pump"}}'
      ..metadata = (Metadata()
        ..appMetadata =
            AppMetadata(providerId: symmetricAesGcmCryptoProviderId));

    test(
        'the request is '
        '@plant:request.17.auth_check.__rpcs.pump.dev.x.atsc@plant, sent with '
        "no sealToNamespace and sealed as @plant's own data at "
        'pump.dev.x.atsc', () async {
      final pumpsKey = await holdPumpsKey(plant);
      plant.sealing = true;

      await asker().sendRequest(
          toAtSign: _plant, request: AtRpcReq(reqId: 17, payload: {}));

      final request = plant.sent.single;
      expect(request.atKey.toString(),
          '@plant:request.17.auth_check.__rpcs.pump.dev.x.atsc@plant');
      expect(request.sealToNamespace, isNull);
      expect(plant.failures, isEmpty);
      expect(plant.sealedTo(_plant, _pump), pumpsKey,
          reason: "sealed to pump's own key, which policy opens once it "
              'holds its private, as the live pack shows');
    });

    test(
        'the answer is '
        '@plant:success.17.auth_check.__rpcs.pump.dev.x.atsc@plant, sent with '
        'no sealToNamespace and sealed at pump.dev.x.atsc', () async {
      final plantPolicy = _Side(_plant, locks: locks);
      final pumpsKey = await holdPumpsKey(plantPolicy);
      plantPolicy.sealing = true;

      await answerer(plantPolicy, allowList: {_plant})
          .handleRequestNotification(ownRequest(17));

      expect(plantPolicy.sent.map((p) => p.atKey.toString()), [
        '@plant:ack.17.auth_check.__rpcs.pump.dev.x.atsc@plant',
        '@plant:success.17.auth_check.__rpcs.pump.dev.x.atsc@plant'
      ]);
      expect(plantPolicy.sent.map((p) => p.sealToNamespace), [null, null]);
      expect(plantPolicy.sent.map((p) => p.cryptoProviderId),
          [symmetricAesGcmCryptoProviderId, symmetricAesGcmCryptoProviderId]);
      expect(plantPolicy.failures, isEmpty);
      expect(plantPolicy.sealedTo(_plant, _pump), pumpsKey,
          reason: "sealed to pump's key, which pump opens with its own "
              'private');
    });

    test(
        "the request goes under no named provider, so a client whose posture "
        'writes legacy, as pqReady does, sends it legacy', () async {
      plant = _Side(_plant, posture: PqPosture.pqReady);
      writesLegacy(plant);

      await asker().sendRequest(
          toAtSign: _plant, request: AtRpcReq(reqId: 17, payload: {}));

      final request = plant.sent.single;
      expect(request.cryptoProviderId, isNull,
          reason: 'no provider named, so what its posture writes: legacy');
      expect(request.sealToNamespace, isNull);
      expect(await chosenFor(plant, request), legacyCryptoProviderId);
    });

    test(
        'the request goes under legacy on a client that configures no '
        'post-quantum provider, as at PqPosture.legacy', () async {
      plant = _Side(_plant, posture: PqPosture.legacy, pqProviders: false);

      await asker().sendRequest(
          toAtSign: _plant, request: AtRpcReq(reqId: 17, payload: {}));

      final request = plant.sent.single;
      expect(request.cryptoProviderId, isNull,
          reason: 'no provider named, so what its posture writes: legacy');
      expect(request.sealToNamespace, isNull);
      expect(await chosenFor(plant, request), legacyCryptoProviderId);
    });

    test(
        'an answer under a crypto provider the answering client does not '
        'register, as at PqPosture.legacy, is refused once and not retried',
        () async {
      final legacy =
          _Side(_plant, posture: PqPosture.legacy, pqProviders: false)
            ..sealing = true;

      await (answerer(legacy, allowList: {_plant})..maxSendAttempts = 4)
          .handleRequestNotification(ownRequest(17));

      expect(
          legacy.sent.map((p) => (p.cryptoProviderId, p.sealToNamespace)),
          [
            (symmetricAesGcmCryptoProviderId, null),
            (symmetricAesGcmCryptoProviderId, null)
          ],
          reason: 'one attempt at each of the ack and the answer');
      expect(legacy.failures, everyElement(isA<CryptoProviderNotRegistered>()));
      expect(legacy.failures, hasLength(2));
      expect(warningsNaming('notify refused it'), hasLength(2));
    });

    test('the handler receives @plant and pump.dev.x.atsc', () async {
      final plantPolicy = _Side(_plant, locks: locks);
      await holdPumpsKey(plantPolicy);
      plantPolicy.sealing = true;

      await answerer(plantPolicy, allowList: {_plant})
          .handleRequestNotification(ownRequest(17));

      expect(handler.told, [(id: 17, from: _plant, arrivedUnder: _pump)]);
    });
  });

  /// The atServer's AT0009 reply to a notify of the answer to request 17.
  AtNotifyErrorReplyException refusedForGood() => AtNotifyErrorReplyException(
      'UnAuthorized client in request : not authorized to notify',
      errorCode: 'AT0009');

  test(r15, () async {
    notifyReports(policy, [refusedForGood(), refusedForGood()]);

    await answer17(answerer(policy)..maxSendAttempts = 2, arrivedUnder: _pump);

    expect(policy.sent, hasLength(1),
        reason: 'an answer the atServer refuses for good is sent once');
    expect(
        warningsNaming('"Exception: UnAuthorized client in request : not '
            'authorized to notify"'),
        hasLength(1),
        reason: 'one warning names the refusal, quoted');
    expect(warningsNaming('will retry'), isEmpty,
        reason: 'nothing more is sent for request 17');
  });

  test(r16, () async {
    notifyReports(policy, [refusedForGood(), refusedForGood()]);
    final plain = AtRpc(
        atClient: policy.client,
        baseNameSpace: _role,
        domainNameSpace: _domain,
        callbacks: handler,
        allowList: {_plant},
        isClient: false,
        isServer: true)
      ..maxSendAttempts = 2;

    await plain.sendResponse(
        requestTo(17, under: _role, scheme: legacyCryptoProviderId),
        AtRpcReq(reqId: 17, payload: {}),
        AtRpcResp(
            reqId: 17, respType: AtRpcRespType.success, payload: const {}));

    expect(policy.sent, hasLength(2),
        reason: 'a half built without serveAskersBeneath retries every '
            'failed send, a refusal for good among them');
  });

  test(r21, () async {
    notifyReports(policy, [
      SealingSchemeMismatchException('no scheme seals it'),
      SealingSchemeMismatchException('no scheme seals it')
    ]);

    await answer17(answerer(policy)..maxSendAttempts = 2, arrivedUnder: _pump);

    expect(policy.sent, hasLength(1),
        reason: 'an answer no scheme can seal is tried once');
    expect(warningsNaming('"Exception: no scheme seals it"'), hasLength(1),
        reason: 'one warning names the refusal, quoted');
    expect(warningsNaming('will retry'), isEmpty,
        reason: 'nothing more is tried for request 17');
  });

  test(
      'An answer whose sealed value is longer than maxDataSize is not sent '
      'again', () async {
    notifyReports(policy, [
      NotifyValueTooLargeException(
          'The length of value exceeds the maximum allowed length.'),
      NotifyValueTooLargeException(
          'The length of value exceeds the maximum allowed length.')
    ]);

    await answer17(answerer(policy)..maxSendAttempts = 2, arrivedUnder: _pump);

    expect(policy.sent, hasLength(1),
        reason: 'an answer too long to send is tried once');
    expect(warningsNaming('will retry'), isEmpty,
        reason: 'nothing more is tried for request 17');
  });

  test(r22, () async {
    final fallback = _Side(_alice,
        posture: PqPosture.pqActive.copyWith(disallowLegacyEncryption: false));
    fallback.client.getPreferences().allowLegacyCryptoFallback = true;
    await fallback.ring.publish(_plant, _role);
    notifyReports(
        fallback, [SealingSchemeMismatchException('no scheme seals it')]);
    final plain = AtRpc(
        atClient: fallback.client,
        baseNameSpace: _role,
        domainNameSpace: _domain,
        callbacks: handler,
        allowList: {_plant},
        isClient: false,
        isServer: true)
      ..maxSendAttempts = 2;

    await plain.sendResponse(
        requestTo(17, under: _role, scheme: symmetricAesGcmCryptoProviderId),
        AtRpcReq(reqId: 17, payload: {}),
        AtRpcResp(
            reqId: 17, respType: AtRpcRespType.success, payload: const {}));

    expect(fallback.sent.map((p) => p.cryptoProviderId),
        [symmetricAesGcmCryptoProviderId, null],
        reason: 'the second try answers under the default');
    expect(warningsNaming("under this client's default"), hasLength(1));
  });

  /// Three of the refusals notify can give a request: no key at the
  /// namespace, a content key it may not file, and the atServer's refusal
  /// for good.
  List<AtClientException> refusals() => [
        NamespaceKeyUnavailableException(_alice, _role),
        ContentKeyFilingRefusedException(
            _alice, _pump, 'no grant lets this enrollment file it'),
        refusedForGood(),
      ];

  /// Sends request [id] to `@alice` from [rpc], returning what it threw, or
  /// null when it was sent.
  Future<Object?> sendCaught(AtRpc rpc, int id) => rpc
      .sendRequest(toAtSign: _alice, request: AtRpcReq(reqId: id, payload: {}))
      .then<Object?>((_) => null, onError: (Object e) => e);

  test(r17, () async {
    final kinds = refusals();
    notifyReports(plant, [
      null,
      null,
      for (var i = 0; i < 1000; i++) kinds[i % kinds.length],
    ]);
    final rpc = await askedAliceAndCarol();

    final thrown = [
      for (var id = 100; id < 1100; id++) await sendCaught(rpc, id),
    ];
    await rpc.handleResponseNotification(answerTo(17));

    expect(thrown, everyElement(isNotNull),
        reason: 'the control: notify refused every further request');
    expect(handler.responses.map((r) => r.reqId), [17],
        reason: 'refused requests do not push request 17 out of the 1000');
  });

  test(r18, () async {
    notifyReports(plant, [refusedForGood()]);
    final rpc = asker();

    expect(await sendCaught(rpc, 19), isA<AtNotifyErrorReplyException>(),
        reason: 'the control: notify refused request 19');
    await rpc.handleResponseNotification(answerTo(19));

    expect(handler.responses, isEmpty,
        reason: 'a request refused on its first attempt is forgotten, so '
            'its answer is not handed on');
    expect(warningsNaming('no request 19 this client remembers went to @alice'),
        hasLength(1));
  });

  test(r19, () async {
    notifyReports(plant,
        [AtClientException.message('Request timed out'), refusedForGood()]);
    final rpc = asker()..maxSendAttempts = 2;

    expect(await sendCaught(rpc, 17), isA<AtNotifyErrorReplyException>(),
        reason: 'the control: the second attempt was refused');
    expect(plant.sent, hasLength(2));
    await rpc.handleResponseNotification(answerTo(17));

    expect(handler.responses.map((r) => r.reqId), [17],
        reason: 'the atServer may have taken the first attempt');
  });

  test(r20, () async {
    notifyReports(plant, [null, null, refusedForGood()]);
    final rpc = await askedAliceAndCarol();

    expect(await sendCaught(rpc, 17), isA<AtNotifyErrorReplyException>(),
        reason: 'the control: notify refused request 17 sent again');
    await rpc.handleResponseNotification(answerTo(17));

    expect(handler.responses.map((r) => r.reqId), [17],
        reason: 'the first send of request 17 still waits for its answer');
  });
}
