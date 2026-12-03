import 'dart:convert';

import 'package:at_client/at_client_io.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_client/src/manager/monitor.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    hide AtNotification;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'support/lookup_fakes.dart';
import 'test_utils/fake_at_server.dart';
import 'test_utils/mocks.dart';
import 'test_utils/test_crypto_provider.dart';
import 'test_utils/transport.dart';

class _KeyStore extends Mock
    implements AtKeyValueStore<String, AtData, AtMetaData?> {}

class _LocalSecondary extends Mock implements LocalSecondary {
  @override
  AtKeyValueStore<String, AtData, AtMetaData?>? keyStore = _KeyStore();
}

class _Client extends Mock implements AtClientImpl {
  @override
  final AtLookUpFactory lookUps = loopbackLookUps();
  @override
  final AtConnection connection = AtConnection(
      atSign: '@alice',
      attempt: (_) async =>
          AtConnectionState.offline(AtConnectionCause.unattempted));
  @override
  SigningAlgoType get signingAlgoType => SigningAlgoType.rsa2048;
  @override
  String? getCurrentAtSign() => '@alice';
  @override
  Atsign get atSign => getCurrentAtSign()!.toAtsign();
  final LocalSecondary local = _LocalSecondary();
  @override
  LocalSecondary? getLocalSecondary() => local;
}

class _Monitor extends Fake implements Monitor {
  @override
  Future<void> close() async {}
  @override
  NotificationListenerState currentState =
      NotificationListenerState.notConnected;
  @override
  NotificationListenerState targetState =
      NotificationListenerState.notConnected;
  @override
  void start() {}
  @override
  Future<void> stop() async {}
}

/// A provider that, before sealing, looks up the recipient's public key
/// through the client's atServer, as sealing to a recipient does.
class _LookingUpProvider extends CipherProvider {
  _LookingUpProvider() : super('looking-up');

  @override
  Future<String> encrypt(
      CryptoContext context, AtKey atKey, String value) async {
    await context.atClient
        .getRemoteSecondary()!
        .executeVerb(PLookupVerbBuilder()
          ..atKey = (AtKey()
            ..key = 'publickey'
            ..sharedBy = atKey.sharedWith));
    return super.encrypt(context, atKey, value);
  }
}

/// What NotificationService.notify reports when the atServer answers the
/// notify: verb with an error: reply, and when something else refuses it.
/// Each notify goes through a real RemoteSecondary whose lookup reads the
/// scripted replies as an atServer connection reads them.
///
/// Catalogue: features/at_client/notify_error_reply.feature
void main() {
  const n1 = "A notify the atServer answers with an error is reported with the "
      "reply's code";
  const n2 = 'An error reply a resend may change is not refused for good';
  const n3 = "A refusal that is not the atServer's reply to the notify is not "
      'reported as one';
  const n4 = 'A notify with no reply, or a reply that names no code, is '
      'reported as before';
  const refusal = 'UnAuthorized client in request : not authorized to notify '
      'key: @bob:phone.wavi@alice';

  final client = _Client();
  final finder = MockSecondaryAddressFinder();
  final monitor = _Monitor();

  setUpAll(() {
    when(() => finder.findSecondary(any()))
        .thenAnswer((_) async => SecondaryAddress('127.0.0.1', 1));
  });

  AtKey phone({String sharedBy = '@alice'}) =>
      (AtKey.shared('phone', namespace: 'wavi', sharedBy: sharedBy)
            ..sharedWith('@bob'))
          .build();

  /// The exception notify's result carries when it goes through [remote],
  /// sealing with [provider].
  Future<AtClientException?> notifyThrough(RemoteSecondary remote,
      {CryptoProvider? provider, AtKey? atKey}) async {
    final sealing = provider ?? CipherProvider();
    when(() => client.getPreferences()).thenAnswer((_) => AtClientPreference()
      ..namespace = 'wavi'
      ..crypto =
          CryptoConfig(defaultProviderId: sealing.id, providers: [sealing]));
    when(() => client.getRemoteSecondary()).thenReturn(remote);
    final service = await NotificationServiceImpl.create(client,
        monitor: monitor, secondaryAddressFinder: finder);
    final result = await service.notify(
        NotificationParams.forUpdate(atKey ?? phone(), value: 'v'),
        checkForFinalDeliveryStatus: false);
    return result.atClientException;
  }

  /// [notifyThrough] a secondary whose lookup answers each command with
  /// [reply], given the command.
  Future<AtClientException?> notifyAnswered(
          Future<String?> Function(String command) reply,
          {CryptoProvider? provider,
          AtKey? atKey}) =>
      notifyThrough(
          RemoteSecondary('@alice', loopbackPreference(),
              atLookUp: ScriptedAtLookUp(reply), lookUps: loopbackLookUps()),
          provider: provider,
          atKey: atKey);

  /// [notifyThrough] a secondary on a real lookup to [server], through a
  /// proxy when [rootDomain] names one.
  Future<AtClientException?> notifyAt(FakeAtServer server,
          {String? rootDomain}) =>
      notifyThrough(RemoteSecondary(
          '@alice',
          loopbackPreference()
            ..rootDomain = rootDomain ?? loopbackPreference().rootDomain,
          lookUps: server.lookUps));

  /// [notifyAnswered] with the notify answered [notifyReply] and any other
  /// command answered as sent.
  Future<AtClientException?> notifyReplied(String? notifyReply,
          {CryptoProvider? provider, AtKey? atKey}) =>
      notifyAnswered(
          (command) async =>
              command.startsWith('notify:') ? notifyReply : 'data:ok',
          provider: provider,
          atKey: atKey);

  test(n1, () async {
    for (final reply in [
      'error:AT0009-$refusal',
      'error:AT0009:$refusal',
      'error:${jsonEncode({
            'errorCode': 'AT0009',
            'errorDescription': refusal
          })}',
    ]) {
      final reported = await notifyReplied(reply);

      expect(reported, isA<AtNotifyErrorReplyException>(), reason: reply);
      reported as AtNotifyErrorReplyException;
      expect(reported.errorCode, 'AT0009', reason: reply);
      expect(reported.isRefusedForGood, isTrue,
          reason: 'a notify the atServer does not authorise is refused for '
              'good: $reply');
      expect(reported.message, refusal,
          reason: "the message is the reply's text: $reply");
    }
  });

  test('$n1, as a real lookup reads the reply', () async {
    final notifies = <String>[];
    final server = FakeAtServer()
      ..answerVerb = (command) {
        if (!command.startsWith('notify:')) return null;
        notifies.add(command);
        return 'error:AT0009-$refusal';
      };

    final reported = await notifyAt(server);

    expect(notifies, hasLength(1),
        reason: 'the control: the notify reached the atServer');
    expect(
        reported,
        isA<AtNotifyErrorReplyException>()
            .having((e) => e.errorCode, 'errorCode', 'AT0009')
            .having((e) => e.isRefusedForGood, 'isRefusedForGood', isTrue)
            .having((e) => e.message, 'message', refusal),
        reason: "the lookup's reading of the atServer's reply to the notify "
            'is what notify reports');
  });

  test(n2, () async {
    final reported = await notifyReplied('error:AT0024-Server is paused');

    expect(reported, isA<AtNotifyErrorReplyException>());
    reported as AtNotifyErrorReplyException;
    expect(reported.errorCode, 'AT0024');
    expect(reported.isRefusedForGood, isFalse,
        reason: 'a paused atServer may answer a resend differently');
  });

  group(n3, () {
    test("its key's sharedBy is another Atsign", () async {
      final reported =
          await notifyReplied('data:ok', atKey: phone(sharedBy: '@carol'));

      expect(reported, isNotNull, reason: 'the control: notify refused it');
      expect(reported, isNot(isA<AtNotifyErrorReplyException>()),
          reason: 'a refusal met while validating is not the reply to the '
              'notify');
    });

    test('a key lookup made while encrypting is answered with error AT0009',
        () async {
      final commands = <String>[];
      final reported = await notifyAnswered((command) async {
        commands.add(command);
        return command.startsWith('plookup:')
            ? 'error:AT0009-$refusal'
            : 'data:ok';
      }, provider: _LookingUpProvider());

      expect(commands, contains(startsWith('plookup:')),
          reason: 'the control: the lookup went to the atServer');
      expect(commands, isNot(contains(startsWith('notify:'))),
          reason: 'the control: the notify was never sent');
      expect(reported, isNotNull);
      expect(reported, isNot(isA<AtNotifyErrorReplyException>()),
          reason: "a lookup's error reply is the reply to another verb, not "
              'to the notify');
    });

    test(
        "a proxy it connects through answers the connection's preamble with "
        'error AT0009', () async {
      final server = FakeAtServer()
        ..answerVerb = (command) =>
            command.startsWith('from:') ? 'error:AT0009-$refusal' : null;

      final reported =
          await notifyAt(server, rootDomain: 'proxy:proxy.example.com');

      expect(server.froms, allOf(isNotEmpty, everyElement('from:@alice\n')),
          reason: 'the control: the proxy refused the preamble');
      expect(server.sockets.expand((s) => s.written),
          isNot(contains(startsWith('notify:'))),
          reason: 'the control: the notify was never sent');
      expect(reported, isNotNull);
      expect(reported, isNot(isA<AtNotifyErrorReplyException>()),
          reason: "a proxy's refusal of the preamble is not the reply to the "
              'notify');
    });
  });

  group(n4, () {
    test('the atServer does not answer in time', () async {
      final reported = await notifyReplied('');

      expect(reported, isNot(isA<AtNotifyErrorReplyException>()),
          reason: 'an empty reply names no code');
      expect(reported?.message, 'Request timed out');
    });

    test('the lookup times out waiting for the reply', () async {
      final timeout = AtTimeoutException('Waited 10000 ms and no response');
      final reported = await notifyAnswered((command) async =>
          throw AtLookUpException('AT0023', '$timeout', cause: timeout));

      expect(reported, isNot(isA<AtNotifyErrorReplyException>()),
          reason: 'a timeout the lookup wraps is not a reply');
      expect(reported?.message, '$timeout');
    });

    test('the atServer answers with an error: reply that names no code',
        () async {
      final reported = await notifyReplied('error:something odd');

      expect(reported, isNot(isA<AtNotifyErrorReplyException>()),
          reason: 'a reply that names no code is reported as before');
      expect(reported?.message, 'Unknown server error: something odd');
    });
  });
}
