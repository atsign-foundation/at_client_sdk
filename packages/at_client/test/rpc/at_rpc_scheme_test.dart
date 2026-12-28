import 'dart:async';

import 'package:at_client/at_client.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../support/lookup_fakes.dart';
import '../support/notify_rig.dart';
import '../test_utils/mocks.dart' show MockSecondaryAddressFinder;
import '../test_utils/transport.dart';

class _MockAtClient extends Mock implements AtClient {}

class _MockNotificationService extends Mock implements NotificationService {}

/// A provider known only by its id, which is all a lookup reads.
class _NamedProvider extends Fake implements CryptoProvider {
  _NamedProvider(this.id);

  @override
  final String id;
}

/// A provider that says whether it can seal to a recipient in a namespace,
/// and records what it was asked about.
class _ReadinessProvider extends Fake
    implements CryptoProvider, ReportsReadiness {
  _ReadinessProvider(this.id, {required this.ready});

  @override
  final String id;
  final bool ready;
  final List<(String, String)> asked = [];

  @override
  Future<bool> isReadyFor(
      CryptoContext context, String atSign, String namespace) async {
    asked.add((atSign, namespace));
    return ready;
  }
}

/// A provider that says whether it can seal to a recipient, and whose write
/// finds no namespace key when it is prepared without [hasKey].
class _NamespaceKeyProvider extends Fake
    implements CryptoProvider, ReportsReadiness, PreparesWrites {
  _NamespaceKeyProvider({required this.ready, required this.hasKey});

  @override
  final String id = 'pq-provider';
  bool ready;
  bool hasKey;
  int writesPrepared = 0;

  @override
  Future<bool> isReadyFor(
          CryptoContext context, String atSign, String namespace) async =>
      ready;

  @override
  Future<void> prepareForWrite(CryptoContext context, AtKey atKey,
      {bool? useRemoteAtServer, String? sealToNamespace}) async {
    writesPrepared++;
    if (!hasKey) throw NamespaceKeyUnavailableException('@bob', 'testing');
  }

  @override
  Future<String> encrypt(
          CryptoContext context, AtKey atKey, String plaintext) async =>
      'sealed-with-pq';
}

/// The legacy crypto provider, sealing without keys.
class _PlainLegacyProvider extends Fake implements CryptoProvider {
  @override
  final String id = legacyCryptoProviderId;

  @override
  Future<String> encrypt(
          CryptoContext context, AtKey atKey, String plaintext) async =>
      'sealed-with-legacy';
}

class _Callbacks implements AtRpcCallbacks {
  @override
  Future<AtRpcResp> handleRequest(AtRpcReq request, String fromAtSign) async =>
      AtRpcResp.ack(request: request);

  @override
  Future<void> handleResponse(AtRpcResp response) async {}
}

/// The scheme an RPC request is sent in, and the one its response answers in.
///
/// Catalogue: features/at_client/rpc_response_retry.feature
void main() {
  AtSignLogger.root_level = 'shout';

  late AtClient atClient;
  late List<NotificationParams> sent;

  /// How many of the next notifies come back undelivered, as notify() reports
  /// a value it could not seal or send, and the failure each carries.
  var undelivered = 0;
  AtClientException Function() undeliveredWith =
      () => AtClientException.message('could not send the value');

  setUpAll(() => registerFallbackValue(NotificationParams()));

  /// An RPC on a client configured with [preference], whose notifications are
  /// recorded in [sent].
  AtRpc rpcWith(AtClientPreference preference) {
    atClient = _MockAtClient();
    final notifications = _MockNotificationService();
    sent = [];
    undelivered = 0;
    undeliveredWith =
        () => AtClientException.message('could not send the value');
    when(() => atClient.getCurrentAtSign()).thenReturn('@alice');
    when(() => atClient.getPreferences()).thenReturn(preference);
    when(() => atClient.notificationService).thenReturn(notifications);
    when(() => atClient.isStopped).thenReturn(false);
    when(() => notifications.currentListenerState)
        .thenReturn(NotificationListenerState.listening);
    when(() => notifications.currentListenerStateStream)
        .thenAnswer((_) => const Stream.empty());
    when(() => notifications.subscribe(
            regex: any(named: 'regex'),
            shouldDecrypt: any(named: 'shouldDecrypt')))
        .thenAnswer((_) => const Stream.empty());
    when(() => notifications.notify(any(),
        checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
        waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
        onSuccess: any(named: 'onSuccess'),
        onError: any(named: 'onError'),
        onSentToSecondary: any(named: 'onSentToSecondary'))).thenAnswer((inv) {
      sent.add(inv.positionalArguments[0] as NotificationParams);
      final result = NotificationResult();
      if (undelivered > 0) {
        undelivered--;
        result.atClientException = undeliveredWith();
      }
      return Future.value(result);
    });
    return AtRpc(
        atClient: atClient,
        baseNameSpace: 'testing',
        domainNameSpace: 'schemes',
        callbacks: _Callbacks(),
        allowList: {},
        isClient: true,
        isServer: true);
  }

  AtClientPreference configuredWith(List<CryptoProvider> providers,
          {PqPosture posture = PqPosture.legacy}) =>
      AtClientPreference(posture: posture)
        ..crypto = CryptoConfig(
            defaultProviderId: providers.first.id, providers: providers);

  AtClientPreference configuredFor(List<String> providerIds,
          {PqPosture posture = PqPosture.legacy}) =>
      configuredWith([for (final id in providerIds) _NamedProvider(id)],
          posture: posture);

  AtNotification requestUnder(String? providerId) => AtNotification.empty()
    ..from = '@bob'
    ..metadata = (Metadata()
      ..appMetadata =
          providerId == null ? null : AppMetadata(providerId: providerId));

  final request = AtRpcReq.create({'q': 1});

  test('a request goes out under the provider it is given, else the default',
      () async {
    final rpc = rpcWith(configuredFor(['default-provider']));

    await rpc.sendRequest(
        toAtSign: '@bob', request: request, cryptoProviderId: 'chosen');
    await rpc.sendRequest(toAtSign: '@bob', request: request);

    expect(sent.map((p) => p.cryptoProviderId), ['chosen', null]);
  });

  test('a send is not routed by the provider an earlier send was sealed under',
      () async {
    final rpc = rpcWith(configuredFor(['default-provider', 'sealed']));

    await rpc.sendRequest(
        toAtSign: '@bob', request: request, cryptoProviderId: 'sealed');
    sent.single.atKey.metadata.appMetadata = AppMetadata(providerId: 'sealed');
    await rpc.sendResponse(
        requestUnder(null), request, AtRpcResp.ack(request: request));

    expect(sent.last.atKey.metadata.appMetadata, isNull,
        reason: 'the provider an encryption stamps must not outlive its send');
  });

  test('a response answers in the scheme its request arrived in', () async {
    final rpc =
        rpcWith(configuredFor(['default-provider', 'request-provider']));

    await rpc.sendResponse(requestUnder('request-provider'), request,
        AtRpcResp.ack(request: request));

    expect(sent.single.cryptoProviderId, 'request-provider',
        reason: 'the provider the request arrived under, not this client\'s '
            'default');
    expect(sent.single.atKey.sharedWith, '@bob');
  });

  test('a request that arrived legacy is answered legacy', () async {
    final rpc = rpcWith(configuredFor(['default-provider']));

    await rpc.sendResponse(
        requestUnder(null), request, AtRpcResp.ack(request: request));

    expect(sent.single.cryptoProviderId, legacyCryptoProviderId,
        reason: 'an older client stamps nothing and can read only legacy');
  });

  test('a scheme this client cannot write falls back to its default', () async {
    final refusesLegacy = rpcWith(
        configuredFor(['default-provider'], posture: PqPosture.pqActive));
    await refusesLegacy.sendResponse(
        requestUnder(null), request, AtRpcResp.ack(request: request));
    expect(sent.single.cryptoProviderId, isNull,
        reason: 'a posture that refuses legacy writes answers in its own '
            'default rather than failing to answer at all');

    final unconfigured = rpcWith(configuredFor(['default-provider']));
    await unconfigured.sendResponse(requestUnder('not-configured-here'),
        request, AtRpcResp.ack(request: request));
    expect(sent.single.cryptoProviderId, isNull,
        reason: 'a provider this client does not have cannot seal the '
            'answer');
  });

  test(
      'a request from a requester its scheme cannot seal to is answered under '
      'the default', () async {
    final unready = _ReadinessProvider('pq-provider', ready: false);
    final rpc =
        rpcWith(configuredWith([_NamedProvider('default-provider'), unready]));

    await rpc.sendResponse(
        requestUnder('pq-provider'), request, AtRpcResp.ack(request: request));

    expect(unready.asked, [('@bob', 'testing')],
        reason: 'asked about the requester in this RPC\'s namespace, which '
            'is what the response is sealed to');
    expect(sent.single.cryptoProviderId, isNull,
        reason: 'a post-quantum response to a requester with no key there '
            'fails to seal and never arrives; the default is the one it can '
            'open');
  });

  test('and one its scheme can seal to is answered in that scheme', () async {
    final ready = _ReadinessProvider('pq-provider', ready: true);
    final rpc =
        rpcWith(configuredWith([_NamedProvider('default-provider'), ready]));

    await rpc.sendResponse(
        requestUnder('pq-provider'), request, AtRpcResp.ack(request: request));

    expect(ready.asked, hasLength(1),
        reason: 'the control: readiness was asked here too, so the default '
            'above is the no and not a provider never consulted');
    expect(sent.single.cryptoProviderId, 'pq-provider');
  });

  test(
      'a response the notification service could not send is retried, not '
      'counted as sent', () async {
    final rpc = rpcWith(configuredFor(['default-provider', 'pq-provider']));
    undelivered = 1;

    await rpc.sendResponse(
        requestUnder('pq-provider'), request, AtRpcResp.ack(request: request));

    expect(sent.map((p) => p.cryptoProviderId), ['pq-provider', 'pq-provider'],
        reason: 'the first attempt came back undelivered, so a second went '
            'out, and in the same scheme');
  });

  /// An answerer at pqReady with legacy fallback allowed, whose default, which
  /// a response naming no crypto provider goes out under, is legacy.
  AtRpc answererAtPqReady() =>
      rpcWith(AtClientPreference(posture: PqPosture.pqReady)
        ..allowLegacyCryptoFallback = true
        ..crypto = CryptoConfig(
            defaultProviderId: legacyCryptoProviderId,
            providers: [_NamedProvider('pq-provider')]));

  /// A pqReady preference over [provider] and the legacy crypto provider,
  /// which is the default.
  AtClientPreference sealingWith(CryptoProvider provider,
          {required bool fallbackAllowed}) =>
      AtClientPreference(posture: PqPosture.pqReady)
        ..allowLegacyCryptoFallback = fallbackAllowed
        ..crypto = CryptoConfig(
            defaultProviderId: legacyCryptoProviderId,
            providers: [provider, _PlainLegacyProvider()]);

  /// An answerer over a real notification service, on a client configured
  /// with [preference], and the `notify:` commands its atServer is sent.
  /// [onNotify] is run for each of them, and what it throws is the send's.
  Future<(AtRpc, List<String>)> answererOverNotificationService(
      AtClientPreference preference,
      {void Function()? onNotify}) async {
    final client = NotifyingClient();
    final notified = <String>[];
    final finder = MockSecondaryAddressFinder();
    when(() => finder.findSecondary(any()))
        .thenAnswer((_) async => SecondaryAddress('127.0.0.1', 1));
    when(() => client.getPreferences()).thenReturn(preference);
    when(() => client.isStopped).thenReturn(false);
    when(() => client.getRemoteSecondary()).thenReturn(
        RemoteSecondary('@alice', loopbackPreference(),
            atLookUp: ScriptedAtLookUp((command) async {
      if (command.startsWith('notify:')) {
        notified.add(command);
        onNotify?.call();
      }
      return 'data:ok';
    }), lookUps: loopbackLookUps()));
    final service = await NotificationServiceImpl.create(client,
        monitor: IdleMonitor(),
        secondaryAddressFinder: finder) as NotificationServiceImpl;
    addTearDown(service.stop);
    when(() => client.notificationService).thenReturn(service);
    final rpc = AtRpc(
        atClient: client,
        baseNameSpace: 'testing',
        domainNameSpace: 'schemes',
        callbacks: _Callbacks(),
        allowList: {},
        isClient: false,
        isServer: true)
      ..maxSendAttempts = 2;
    return (rpc, notified);
  }

  test(
      'A response retry keeps the crypto provider when the private key is not '
      'held', () async {
    final rpc = answererAtPqReady();
    undelivered = 1;
    undeliveredWith =
        () => NskeyPrivateNotHeldException('@alice', 'testing', 'kid-1');

    await rpc.sendResponse(
        requestUnder('pq-provider'), request, AtRpcResp.ack(request: request));

    expect(sent.map((p) => p.cryptoProviderId), ['pq-provider', 'pq-provider'],
        reason: 'the second attempt goes out under the same crypto provider, '
            'and none under the default, which is legacy');
  });

  test(
      'A response whose sends keep failing is not sent under another crypto '
      'provider', () async {
    final provider = _NamespaceKeyProvider(ready: true, hasKey: true);
    final (rpc, notified) = await answererOverNotificationService(
        sealingWith(provider, fallbackAllowed: false), onNotify: () {
      // NOTE: from the first send on, the asker has no key to seal to.
      provider
        ..ready = false
        ..hasKey = false;
      // NOTE: not an AtException, so notify throws it rather than report it.
      throw StateError('the connection broke');
    });
    rpc.maxSendAttempts = 3;
    final severe = <String>[];
    final level = AtRpc.logger.logger.level;
    AtRpc.logger.level = 'severe';
    addTearDown(() => AtRpc.logger.logger.level = level);
    final subscription = AtRpc.logger.logger.onRecord
        .listen((record) => severe.add(record.message));
    addTearDown(subscription.cancel);

    await expectLater(
        rpc.sendResponse(requestUnder('pq-provider'), request,
            AtRpcResp.ack(request: request)),
        completes,
        reason: 'sendResponse returns normally');

    expect(notified, [contains('sealed-with-pq')],
        reason: 'nothing is sent under another crypto provider, at any '
            'attempt');
    expect(provider.writesPrepared, 3,
        reason: 'every attempt asked for the same crypto provider');
    expect(severe, [contains('giving up')],
        reason: 'the failure is logged once the attempts run out');
  });

  test('A scheme mismatch is retried under the same crypto provider', () async {
    final rpc = answererAtPqReady()..maxSendAttempts = 2;
    undelivered = 2;
    undeliveredWith =
        () => SealingSchemeMismatchException('no scheme seals it');

    await rpc.sendResponse(
        requestUnder('pq-provider'), request, AtRpcResp.ack(request: request));

    expect(sent.map((p) => p.cryptoProviderId), ['pq-provider', 'pq-provider']);
  });

  test(
      'When the namespace key is unavailable, notify\'s own fallback decides '
      'whether a response goes with legacy encryption', () async {
    for (final (allowed, ready) in [
      (true, true),
      (true, false),
      (false, true),
      (false, false),
    ]) {
      final what = 'fallback allowed: $allowed, ready: $ready';
      final provider = _NamespaceKeyProvider(ready: ready, hasKey: false);
      final preference = AtClientPreference(posture: PqPosture.pqReady)
        ..allowLegacyCryptoFallback = allowed
        ..crypto = CryptoConfig(
            defaultProviderId: provider.id,
            providers: [provider, _PlainLegacyProvider()]);
      final (rpc, notified) = await answererOverNotificationService(preference);

      await rpc.sendResponse(requestUnder('pq-provider'), request,
          AtRpcResp.ack(request: request));

      if (allowed) {
        expect(notified, [contains('sealed-with-legacy')],
            reason: '$what: notify sends it with legacy encryption itself');
        expect(provider.writesPrepared, 1,
            reason: '$what: at the first attempt, with no retry');
      } else {
        expect(notified, isEmpty, reason: '$what: nothing is sent');
        expect(provider.writesPrepared, 2,
            reason: '$what: each attempt asked for the same crypto provider');
      }
    }
  });

  test('a call goes out under the provider it is given', () async {
    final preference = configuredFor(['default-provider']);
    rpcWith(preference);
    final client = AtRpcClient(
        serverAtsign: '@bob',
        atClient: atClient,
        baseNameSpace: 'testing',
        domainNameSpace: 'schemes');

    unawaited(client.call({'q': 2}, cryptoProviderId: 'chosen').then((_) {},
        onError: (_) {}));
    await Future<void>.delayed(Duration(milliseconds: 50));

    expect(sent.map((p) => p.cryptoProviderId), ['chosen']);
  });
}
