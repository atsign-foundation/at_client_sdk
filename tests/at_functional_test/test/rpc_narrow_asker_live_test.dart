@Timeout(Duration(minutes: 15))
@Tags(['pq'])
library;

import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client_io.dart';
import 'package:at_client/at_client_mixins.dart' show AtClientSecretSharing;
// ignore: implementation_imports
import 'package:at_client/src/service/notification_service_impl.dart'
    show NotificationServiceImpl;
import 'package:at_functional_test/src/at_keys_initializer.dart'
    show AtEncryptionKeysLoader;
import 'package:at_functional_test/src/config_util.dart';
import 'package:at_functional_test/src/enrolled_client.dart'
    show ApprovedEnrollment, enrolAndApprove;
import 'package:test/test.dart';

import 'test_utils.dart';

/// Every notification a client's monitor hands it, decrypted, from the moment
/// its monitor listens.
class _Inbox {
  final List<AtNotification> seen = [];
  final StreamController<AtNotification> _arrivals =
      StreamController.broadcast();

  /// The first notification whose key contains [part], already seen or yet to
  /// arrive within [timeout].
  Future<AtNotification> first(String part,
      {Duration timeout = const Duration(seconds: 60)}) {
    AtNotification? found() =>
        seen.where((x) => x.key.contains(part)).firstOrNull;
    final already = found();
    if (already != null) return Future.value(already);
    return _arrivals.stream
        .firstWhere((_) => found() != null)
        .then((_) => found()!)
        .timeout(timeout,
            onTimeout: () => throw StateError('no notification of $part '
                'within $timeout; seen: ${seen.map((x) => x.key).toList()}'));
  }

  /// Whether any notification whose key contains [part] has arrived.
  bool holds(String part) => seen.any((n) => n.key.contains(part));

  static Future<_Inbox> of(AtClient client) async {
    final inbox = _Inbox();
    final notifications = client.notificationService as NotificationServiceImpl;
    final subscription =
        notifications.subscribe(shouldDecrypt: true).listen((n) {
      inbox.seen.add(n);
      inbox._arrivals.add(n);
    });
    addTearDown(subscription.cancel);
    await awaitMonitorListening(notifications);
    return inbox;
  }
}

/// What an asking half is answered.
class _Answers implements AtRpcCallbacks {
  final List<AtRpcResp> all = [];
  final Map<int, Completer<AtRpcResp>> _final = {};

  /// The first answer to request [id] other than an ack.
  Future<AtRpcResp> finalFor(int id) =>
      (_final[id] ??= Completer()).future.timeout(const Duration(seconds: 60),
          onTimeout: () => throw StateError('request $id was not answered; '
              'answers seen: ${all.map((r) => '${r.respType.name}.${r.reqId}')}'));

  @override
  Future<AtRpcResp> handleRequest(AtRpcReq request, String fromAtSign) =>
      throw UnimplementedError('an asking half answers nothing');

  @override
  Future<void> handleResponse(AtRpcResp response) async {
    all.add(response);
    if (response.respType == AtRpcRespType.ack) return;
    final done = _final[response.reqId] ??= Completer();
    if (!done.isCompleted) done.complete(response);
  }
}

/// An answering half built with serveAskersBeneath, on a live atServer,
/// answering device enrollments that each hold one namespace beneath its
/// role.
///
/// `@bob🛠` is the scenarios' `@plant`, `@alice🛠` their `@alice`, and the
/// config's third Atsign holds the pump on another Atsign.
///
/// Catalogue: features/at_client/rpc_narrow_asker.feature
void main() {
  TestUtils.isolateStorage('rpc_narrow_asker_live_test');
  // NOTE: unique per run. An enrollment's `(appName, deviceName)` is one-shot
  // and a namespace key already published makes a second run's mint a no-op.
  final runId = DateTime.now().microsecondsSinceEpoch;
  final dev = 'dev.r$runId.atsc';
  final pump = 'pump.$dev';
  final valve = 'valve.$dev';
  final ldev = 'ldev.r$runId.atsc';
  final lpump = 'lpump.$ldev';
  final rpump = 'rpump.$ldev';
  const domain = 'auth_check';
  late String plant;
  late String alice;
  late String third;
  late AtClient plantOwner;
  late AtClient aliceOwner;
  late _Inbox policyInbox;
  late _Inbox plantPolicyInbox;
  late _Inbox pumpInbox;
  late _Inbox valveInbox;
  late _Inbox readyPolicyInbox;
  late _Inbox lpumpInbox;
  late _Inbox rpumpInbox;
  final opened = <AtClient>[];

  /// What the answering half's handler is told, in order.
  final told = <({int id, String from, String? arrivedUnder})>[];

  /// What the answering half on pump's own Atsign is told, in order.
  final plantTold = <({int id, String from, String? arrivedUnder})>[];

  /// Every warning AtRpc logs.
  final warnings = <String>[];

  late AtRpc pumpAsks;
  late AtRpc xPumpAsks;
  late AtRpc valveAsks;
  late AtRpc thirdPumpAsks;
  late AtRpc lpumpAsks;
  late AtRpc rpumpAsks;
  final lpumpAnswers = _Answers();
  final rpumpAnswers = _Answers();
  final pumpAnswers = _Answers();
  final xPumpAnswers = _Answers();
  final valveAnswers = _Answers();
  final thirdPumpAnswers = _Answers();

  Future<AtClient> ownerOf(String atSign) async {
    final loader = AtEncryptionKeysLoader.getInstance();
    final owner = await Atsign(atSign).open(
        keys: InMemoryAtKeysIo.holding(
            atSign, loader.createAtKeysFromDemoKeys(atSign)),
        preference:
            TestUtils.getPreference(atSign, posture: legacyPlusPqProviders),
        namespace: 'asker$runId',
        storage: TestUtils.storageFor(atSign),
        lookUps: secureSocketLookUps(),
        secondaryAddressFinder: TestUtils.atDirectory);
    await loader.setEncryptionKeys(owner, atSign);
    await AtClientSecretSharing.forClient(owner).register();
    opened.add(owner);
    return owner;
  }

  Future<ApprovedEnrollment> approve(
      AtClient owner, String role, Map<String, String> grants) async {
    final atSign = owner.getCurrentAtSign()!;
    final keysIo = InMemoryAtKeysIo();
    await keysIo.write(atSign, AtKeys());
    return enrolAndApprove(
      approver: owner,
      atSign: atSign,
      namespace: grants.keys.first,
      rootDomain: 'vip.ve.atsign.zone',
      rootPort: TestUtils.rootServerPort,
      namespaces: grants,
      deviceName: '$role-$runId',
      atKeysIo: keysIo,
      storage: TestUtils.storage,
    );
  }

  /// A client of [enrollment] at [posture], with its start-up run.
  Future<AtClient> start(ApprovedEnrollment enrollment,
      {PqPosture posture = PqPosture.pqActive}) async {
    final client = (await enrollment.open(
            TestUtils.getPreference(enrollment.atSign, posture: posture)))
        .client;
    await (client as AtClientImpl).pqBootstrap?.startupComplete;
    opened.add(client);
    return client;
  }

  /// An asking half on [client] in [namespace], told the answerer's level,
  /// [answerer], unless [toAnswerer] is false.
  Future<AtRpc> asker(AtClient client, String namespace, _Answers answers,
      {bool toAnswerer = true, String? answerer}) async {
    final rpc = AtRpc(
        atClient: client,
        baseNameSpace: namespace,
        domainNameSpace: domain,
        callbacks: answers,
        allowList: {},
        isClient: true,
        isServer: false,
        answererNameSpace: toAnswerer ? (answerer ?? dev) : null)
      ..start();
    await rpc.ready();
    return rpc;
  }

  /// The `appMetadata` fields [owner]'s atServer holds for [name], read by
  /// the Atsign's own client, or null when it holds no such record.
  Future<Map<String, dynamic>?> heldOn(AtClient owner, String name) async {
    try {
      final response = await owner
          .getRemoteSecondary()!
          .executeCommand('llookup:all:$name\n', auth: true);
      final record = jsonDecode(response!.substring('data:'.length)) as Map;
      final app = Metadata.decodeAppMetadata(
          (record['metaData'] as Map)[AtConstants.appMetadata]);
      return {'providerId': app?.providerId, ...?app?.additional};
    } on KeyNotFoundException {
      return null;
    }
  }

  /// The request mutexes @alice's atServer holds for the answering half.
  Future<Set<String>> locksOnAlice() async {
    final level = 'session_mutexes.$domain.__rpcs.$dev$alice';
    final listed = await aliceOwner.getRemoteSecondary()!.executeCommand(
        'scan:showHidden:true ${RegExp.escape(level)}\n',
        auth: true);
    return (jsonDecode(listed!.substring('data:'.length)) as List)
        .cast<String>()
        .where((name) => name.endsWith('.$level'))
        .toSet();
  }

  setUpAll(() async {
    plant = ConfigUtil.getYaml()['atSign']['secondAtSign'];
    alice = ConfigUtil.getYaml()['atSign']['firstAtSign'];
    third = ConfigUtil.getYaml()['atSign']['rpcThirdAtSign'];
    AtSignLogger.root_level = 'info';
    AtRpc.logger.logger.onRecord.listen((r) {
      if (r.level.value >= 900) warnings.add(r.message);
    });
    plantOwner = await ownerOf(plant);
    aliceOwner = await ownerOf(alice);
    final thirdOwner = await ownerOf(third);
    final pumpEnrollment = await approve(plantOwner, 'pump', {pump: 'rw'});
    final valveEnrollment = await approve(plantOwner, 'valve', {valve: 'rw'});
    final thirdPumpEnrollment = await approve(thirdOwner, 'pump', {pump: 'rw'});
    final policyEnrollment = await approve(aliceOwner, 'policy', {dev: 'rw'});
    final plantPolicyEnrollment =
        await approve(plantOwner, 'plantpolicy', {dev: 'rw'});
    final policyClient = await start(policyEnrollment);
    // NOTE: before pump, so pump's start conveys it the private of pump's key.
    final plantPolicyClient = await start(plantPolicyEnrollment);
    final pumpClient = await start(pumpEnrollment);
    final valveClient = await start(valveEnrollment);
    final thirdPumpClient = await start(thirdPumpEnrollment);
    final readyPolicyEnrollment =
        await approve(aliceOwner, 'readypolicy', {ldev: 'rw'});
    final lpumpEnrollment = await approve(plantOwner, 'lpump', {lpump: 'rw'});
    final rpumpEnrollment = await approve(plantOwner, 'rpump', {rpump: 'rw'});
    // NOTE: before the askers, so its key at ldev is published when they ask.
    final readyPolicyClient =
        await start(readyPolicyEnrollment, posture: PqPosture.pqReady);
    final lpumpClient = await start(lpumpEnrollment, posture: PqPosture.legacy);
    final rpumpClient = await start(rpumpEnrollment, posture: PqPosture.pqReady);

    final answering = AtRpc.server(
        atClient: policyClient,
        baseNameSpace: dev,
        domainNameSpace: domain,
        requestHandler: (request, from) async {
          told.add((
            id: request.reqId,
            from: from,
            arrivedUnder: request.arrivedUnder
          ));
          return AtRpcResp(
              reqId: request.reqId,
              respType: AtRpcRespType.success,
              payload: {'device': request.arrivedUnder});
        },
        allowList: {plant.toAtsign(), third.toAtsign()},
        allowAll: false,
        enableRequestMutex: true,
        serveAskersBeneath: true)
      ..start();
    await answering.ready();
    final answeringOnPlant = AtRpc.server(
        atClient: plantPolicyClient,
        baseNameSpace: dev,
        domainNameSpace: domain,
        requestHandler: (request, from) async {
          plantTold.add((
            id: request.reqId,
            from: from,
            arrivedUnder: request.arrivedUnder
          ));
          return AtRpcResp(
              reqId: request.reqId,
              respType: AtRpcRespType.success,
              payload: {'device': request.arrivedUnder});
        },
        allowList: {plant.toAtsign()},
        allowAll: false,
        enableRequestMutex: true,
        serveAskersBeneath: true)
      ..start();
    await answeringOnPlant.ready();
    final answeringReady = AtRpc.server(
        atClient: readyPolicyClient,
        baseNameSpace: ldev,
        domainNameSpace: domain,
        requestHandler: (request, from) async => AtRpcResp(
            reqId: request.reqId,
            respType: AtRpcRespType.success,
            payload: {'device': request.arrivedUnder}),
        allowList: {plant.toAtsign()},
        allowAll: false,
        enableRequestMutex: true,
        serveAskersBeneath: true)
      ..start();
    await answeringReady.ready();
    readyPolicyInbox = await _Inbox.of(readyPolicyClient);
    lpumpInbox = await _Inbox.of(lpumpClient);
    rpumpInbox = await _Inbox.of(rpumpClient);
    lpumpAsks = await asker(lpumpClient, lpump, lpumpAnswers, answerer: ldev);
    rpumpAsks = await asker(rpumpClient, rpump, rpumpAnswers, answerer: ldev);
    policyInbox = await _Inbox.of(policyClient);
    plantPolicyInbox = await _Inbox.of(plantPolicyClient);
    pumpInbox = await _Inbox.of(pumpClient);
    valveInbox = await _Inbox.of(valveClient);
    pumpAsks = await asker(pumpClient, pump, pumpAnswers);
    // NOTE: an asker two labels beneath dev is refused at construction with
    // answererNameSpace dev, so this one is built without it.
    xPumpAsks =
        await asker(pumpClient, 'x.$pump', xPumpAnswers, toAnswerer: false);
    valveAsks = await asker(valveClient, valve, valveAnswers);
    thirdPumpAsks = await asker(thirdPumpClient, pump, thirdPumpAnswers);
  });

  tearDownAll(() async {
    for (final client in opened.reversed) {
      await client.stop();
    }
  });

  test(
      'The answering half answers under the namespace a request arrived in: '
      "the request goes under pump's namespace sealed at dev, and the answer "
      "under pump's namespace sealed there, with the crypto provider the "
      'request arrived under, and pump opens it', () async {
    final request = AtRpcReq.create({'device': 'pump'});

    await pumpAsks.sendRequest(toAtSign: alice, request: request);

    final answer = await pumpAnswers.finalFor(request.reqId);
    expect(answer.respType, AtRpcRespType.success);
    expect(answer.payload, {'device': pump});
    final arrived = await policyInbox.first('request.${request.reqId}.');
    expect(arrived.key,
        '$alice:request.${request.reqId}.$domain.__rpcs.$pump$plant');
    final requestStamp = arrived.metadata!.appMetadata!;
    expect(requestStamp.providerId, symmetricAesGcmCryptoProviderId);
    expect(requestStamp.additional!['ckNs'], pump);
    expect(
        await heldOn(plantOwner,
            '$alice:${requestStamp.additional!['ckKid']}.__ck.$pump$plant'),
        containsPair('ns', dev),
        reason: "the request's content key is sealed to policy's key at dev");

    final opened = await pumpInbox.first('success.${request.reqId}.');
    expect(opened.key,
        '$plant:success.${request.reqId}.$domain.__rpcs.$pump$alice');
    expect(jsonDecode(opened.value!)['payload'], {'device': pump},
        reason: "pump's own client opens the answer");
    final answerStamp = opened.metadata!.appMetadata!;
    expect(answerStamp.providerId, requestStamp.providerId);
    expect(answerStamp.additional!['ckNs'], pump);
    expect(
        await heldOn(aliceOwner,
            '$plant:${answerStamp.additional!['ckKid']}.__ck.$pump$alice'),
        containsPair('ns', pump),
        reason: "the answer's content key is sealed to pump's key");
  });

  test(
      'One answering half serves every asker under its role: each is '
      "answered under its own namespace, and neither is handed the other's "
      'request or answer', () async {
    final fromPump = AtRpcReq.create({'device': 'pump'});
    final fromValve = AtRpcReq.create({'device': 'valve'});

    await pumpAsks.sendRequest(toAtSign: alice, request: fromPump);
    await valveAsks.sendRequest(toAtSign: alice, request: fromValve);

    expect(
        (await pumpAnswers.finalFor(fromPump.reqId)).payload, {'device': pump});
    expect((await valveAnswers.finalFor(fromValve.reqId)).payload,
        {'device': valve});
    expect((await pumpInbox.first('success.${fromPump.reqId}.')).key,
        '$plant:success.${fromPump.reqId}.$domain.__rpcs.$pump$alice');
    expect((await valveInbox.first('success.${fromValve.reqId}.')).key,
        '$plant:success.${fromValve.reqId}.$domain.__rpcs.$valve$alice');
    await Future<void>.delayed(const Duration(seconds: 5));
    expect(valveInbox.holds('.${fromPump.reqId}.'), isFalse);
    expect(pumpInbox.holds('.${fromValve.reqId}.'), isFalse);
  });

  test(
      'The request handler is told the namespace a request arrived under: the '
      "handler receives the sender's Atsign and pump.dev.x.atsc", () async {
    final request = AtRpcReq.create({'device': 'pump'});

    await pumpAsks.sendRequest(toAtSign: alice, request: request);
    await pumpAnswers.finalFor(request.reqId);

    expect(told.where((t) => t.id == request.reqId),
        [(id: request.reqId, from: plant, arrivedUnder: pump)]);
  });

  test(
      'One asker cannot block another by claiming its request id: all three '
      'are handled', () async {
    final before = await locksOnAlice();
    final sending = Stopwatch()..start();

    await valveAsks.sendRequest(
        toAtSign: alice, request: AtRpcReq(reqId: 17, payload: {}));
    await pumpAsks.sendRequest(
        toAtSign: alice, request: AtRpcReq(reqId: 17, payload: {}));
    await thirdPumpAsks.sendRequest(
        toAtSign: alice, request: AtRpcReq(reqId: 17, payload: {}));

    expect(sending.elapsed, lessThan(const Duration(seconds: 30)));
    final answers = await Future.wait([
      valveAnswers.finalFor(17),
      pumpAnswers.finalFor(17),
      thirdPumpAnswers.finalFor(17)
    ]);
    expect(answers.map((a) => a.payload['device']), [valve, pump, pump]);
    expect(told.where((t) => t.id == 17).map((t) => (t.from, t.arrivedUnder)),
        unorderedEquals([(plant, valve), (plant, pump), (third, pump)]));
    expect((await locksOnAlice()).difference(before),
        allOf(hasLength(3), everyElement(matches(RegExp('^[0-9a-f]{32}\\.')))),
        reason: "three new locks on @alice's atServer, one per asker");
  });

  test(
      'A request is taken only from exactly one label beneath the role: '
      "pump's request under x.pump.dev.x.atsc, which its grant allows, is not "
      'handled, nothing is answered, and a warning names the request and its '
      'sender', () async {
    final refused = AtRpcReq.create({'device': 'x'});
    final control = AtRpcReq.create({'device': 'pump'});

    await xPumpAsks.sendRequest(toAtSign: alice, request: refused);
    await pumpAsks.sendRequest(toAtSign: alice, request: control);

    await pumpAnswers.finalFor(control.reqId);
    final arrived = await policyInbox.first('request.${refused.reqId}.');
    expect(arrived.key,
        '$alice:request.${refused.reqId}.$domain.__rpcs.x.$pump$plant',
        reason: "@plant's atServer took it and @alice's delivered it");
    await Future<void>.delayed(const Duration(seconds: 5));
    expect(told.where((t) => t.id == refused.reqId), isEmpty);
    expect(xPumpAnswers.all, isEmpty);
    expect(pumpInbox.holds('.${refused.reqId}.'), isFalse);
    expect(
        warnings.where(
            (w) => w.startsWith('Not handling request "${arrived.key}" from '
                '"$plant"')),
        hasLength(1));
  });

  test(
      'Both halves on one Atsign: the request goes under pump\'s namespace '
      "sealed as @plant's own data there, the handler receives @plant and "
      "pump's namespace, and pump opens the answer", () async {
    final request = AtRpcReq.create({'device': 'pump'});

    await pumpAsks.sendRequest(toAtSign: plant, request: request);

    final answer = await pumpAnswers.finalFor(request.reqId);
    expect(answer.respType, AtRpcRespType.success);
    expect(answer.payload, {'device': pump});
    expect(plantTold.where((t) => t.id == request.reqId),
        [(id: request.reqId, from: plant, arrivedUnder: pump)]);
    expect(told.where((t) => t.id == request.reqId), isEmpty,
        reason: "@alice's answering half is not asked");

    final arrived = await plantPolicyInbox.first('request.${request.reqId}.');
    expect(arrived.key,
        '$plant:request.${request.reqId}.$domain.__rpcs.$pump$plant');
    final requestStamp = arrived.metadata!.appMetadata!;
    expect(requestStamp.additional!['ckNs'], pump);
    expect(
        await heldOn(plantOwner,
            '$plant:${requestStamp.additional!['ckKid']}.__ck.$pump$plant'),
        containsPair('ns', pump),
        reason: "the request's content key is sealed to pump's own key, not "
            "to @plant's at dev");

    final answerSeen = await pumpInbox.first('success.${request.reqId}.');
    expect(answerSeen.key,
        '$plant:success.${request.reqId}.$domain.__rpcs.$pump$plant');
    expect(jsonDecode(answerSeen.value!)['payload'], {'device': pump},
        reason: "pump's own client opens the answer");
    expect(answerSeen.metadata!.appMetadata!.additional!['ckNs'], pump);
  });

  test(
      'An asking half at legacy sends its request with legacy encryption: the '
      'request goes with legacy encryption and policy opens it, and the answer '
      'goes with legacy encryption and pump opens it', () async {
    final request = AtRpcReq.create({'device': 'lpump'});

    await lpumpAsks.sendRequest(toAtSign: alice, request: request);

    final answer = await lpumpAnswers.finalFor(request.reqId);
    expect(answer.respType, AtRpcRespType.success);
    final arrived = await readyPolicyInbox.first('request.${request.reqId}.');
    expect(arrived.key,
        '$alice:request.${request.reqId}.$domain.__rpcs.$lpump$plant');
    expect(arrived.receivedUnder, legacyCryptoProviderId);
    expect(jsonDecode(arrived.value!)['reqId'], request.reqId,
        reason: 'policy opens it');
    final opened = await lpumpInbox.first('success.${request.reqId}.');
    expect(opened.receivedUnder, legacyCryptoProviderId);
    expect(jsonDecode(opened.value!)['payload'], {'device': lpump},
        reason: "pump's own client opens the answer");
  });

  test(
      'A legacy request is answered with the legacy crypto provider: an '
      'answering half at pqReady sends the ack and the answer with legacy '
      'encryption, and pump opens them', () async {
    final request = AtRpcReq.create({'device': 'lpump'});

    await lpumpAsks.sendRequest(toAtSign: alice, request: request);

    expect((await lpumpAnswers.finalFor(request.reqId)).respType,
        AtRpcRespType.success);
    for (final type in ['ack', 'success']) {
      final seen = await lpumpInbox.first('$type.${request.reqId}.');
      expect(seen.key,
          '$plant:$type.${request.reqId}.$domain.__rpcs.$lpump$alice');
      expect(seen.receivedUnder, legacyCryptoProviderId, reason: type);
      expect(jsonDecode(seen.value!)['reqId'], request.reqId,
          reason: 'pump opens the $type');
    }
  });

  test(
      'An asking half at pqReady sends its request under the namespace-key '
      "provider: the request is sealed to @alice's key at the role and policy "
      "opens it, and the answer names that crypto provider, is sealed to "
      "pump's key, and pump opens it", () async {
    final request = AtRpcReq.create({'device': 'rpump'});

    await rpumpAsks.sendRequest(toAtSign: alice, request: request);

    final answer = await rpumpAnswers.finalFor(request.reqId);
    expect(answer.respType, AtRpcRespType.success);
    final arrived = await readyPolicyInbox.first('request.${request.reqId}.');
    final requestStamp = arrived.metadata!.appMetadata!;
    expect(requestStamp.providerId, symmetricAesGcmCryptoProviderId);
    expect(requestStamp.additional!['ckNs'], rpump);
    expect(
        await heldOn(plantOwner,
            '$alice:${requestStamp.additional!['ckKid']}.__ck.$rpump$plant'),
        containsPair('ns', ldev),
        reason: "the request's content key is sealed to policy's key at ldev");

    final opened = await rpumpInbox.first('success.${request.reqId}.');
    expect(jsonDecode(opened.value!)['payload'], {'device': rpump},
        reason: "pump's own client opens the answer");
    final answerStamp = opened.metadata!.appMetadata!;
    expect(answerStamp.providerId, symmetricAesGcmCryptoProviderId);
    expect(answerStamp.additional!['ckNs'], rpump);
    expect(
        await heldOn(aliceOwner,
            '$plant:${answerStamp.additional!['ckKid']}.__ck.$rpump$alice'),
        containsPair('ns', rpump),
        reason: "the answer's content key is sealed to pump's key");
  });
}
