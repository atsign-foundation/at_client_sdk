import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_client/src/crypto/sealing_scheme_mismatch.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_commons/at_builders.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'support/lookup_fakes.dart';
import 'support/notify_rig.dart';
import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/test_crypto_provider.dart';
import 'test_utils/transport.dart';

/// A client of [AtClientBindings], to drive its `notify`.
class _Bound with AtClientBindings {
  @override
  final AtClient atClient;
  @override
  final AtSignLogger logger = AtSignLogger('bindings_notify_test');
  _Bound(this.atClient);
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

/// A provider that declines every key.
class _Selective extends CipherProvider implements HandlesSelectively {
  _Selective() : super('selective');

  @override
  bool canHandle(AtKey atKey) => false;
}

/// A notification service that counts the calls to its notify before
/// handing each to [inner].
class _Counting extends Fake implements NotificationService {
  _Counting(this.inner);

  final NotificationService inner;
  int calls = 0;

  @override
  Future<NotificationResult> notify(NotificationParams notificationParams,
      {bool waitForFinalDeliveryStatus = true,
      bool checkForFinalDeliveryStatus = true,
      bool encryptValue = true,
      Function(NotificationResult)? onSuccess,
      Function(NotificationResult)? onError,
      Function(NotificationResult)? onSentToSecondary}) {
    calls++;
    return inner.notify(notificationParams,
        waitForFinalDeliveryStatus: waitForFinalDeliveryStatus,
        checkForFinalDeliveryStatus: checkForFinalDeliveryStatus,
        encryptValue: encryptValue,
        onSuccess: onSuccess,
        onError: onError,
        onSentToSecondary: onSentToSecondary);
  }
}

/// How many times AtClientBindings.notify sends a notification whose every
/// try fails, by what the failure is.
///
/// Catalogue: features/at_client/bindings_notify.feature, and the
/// AtClientBindings arm of "A notify the poll finds delivered carries no
/// exception" in features/at_client/notify_error_reply.feature.
void main() {
  const b1 = 'A notify the atServer refuses for good is sent once';
  const b2 = 'An error reply a resend may change is sent again';
  const b3 = 'Any other failed notify is sent again up to maxTries';
  const b4 = 'A notify refused while sealing is tried once';
  const b6 = 'A notification still queued when notify stops asking is not '
      'sent again';
  const b5 = 'A notify whose sealed value is longer than maxDataSize is tried '
      'once';
  const d1 = 'A notify no scheme can seal is tried once';
  const d2 = 'A sealing failure that may clear is still tried maxTries times';
  const v1 = 'A notify validation refuses for what its key names is tried '
      'once';
  const v2 = 'A notify whose recipient the atDirectory cannot answer for is '
      'still tried maxTries times';
  const v3 = 'A key lookup answered AT0009 while sealing does not end the '
      'tries';
  final logs = RecordedLogs();

  setUpAll(() {
    logs.installOn(level: 'warning');
    registerFallbackValue(NotificationParams.forUpdate(AtKey()));
  });

  setUp(logs.records.clear);

  final atKey = (AtKey.shared('phone', namespace: 'wavi', sharedBy: '@alice')
        ..sharedWith('@bob'))
      .build();

  /// Calls notify on a client whose every send's result carries the next
  /// exception [failure] makes, with [maxTries] when given, and returns the
  /// result and every exception handed out, in order.
  Future<(NotificationResult, List<AtClientException>)> notifyFailing(
      AtClientException Function() failure,
      {int? maxTries}) async {
    final client = MockAtClient();
    final notifications = MockNotificationService();
    when(() => client.notificationService).thenReturn(notifications);
    when(() => client.isStopped).thenReturn(false);
    final failures = <AtClientException>[];
    when(() => notifications.notify(any(),
        checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
        waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
        onSuccess: any(named: 'onSuccess'),
        onError: any(named: 'onError'))).thenAnswer((_) async {
      final made = failure();
      failures.add(made);
      return NotificationResult()..atClientException = made;
    });
    final bound = _Bound(client);
    final result = maxTries == null
        ? await bound.notify(atKey, 'v',
            checkForFinalDeliveryStatus: false,
            waitForFinalDeliveryStatus: false,
            ttln: const Duration(minutes: 1))
        : await bound.notify(atKey, 'v',
            checkForFinalDeliveryStatus: false,
            waitForFinalDeliveryStatus: false,
            ttln: const Duration(minutes: 1),
            maxTries: maxTries);
    return (result, failures);
  }

  test(b1, () async {
    final (result, sent) = await notifyFailing(() =>
        AtNotifyErrorReplyException('not authorised', errorCode: 'AT0009'));

    expect(sent, hasLength(1),
        reason: 'a notify the atServer refuses for good is sent once');
    expect(result.atClientException, same(sent.single));
    expect(
        logs.at('WARNING').where((m) => m.contains('phone')),
        [
          allOf(contains('the atServer refused it'), contains('not sent again'))
        ],
        reason: 'one warning says the atServer refused it and it was not sent '
            'again');
  });

  group(b4, () {
    final refusals = <AtClientException Function()>[
      () => LegacyEncryptionRefusedException('phone.wavi', 'no namespace key'),
      () => CryptoProviderNotRegistered('no provider is registered for "pq-1"'),
      () => NamespaceKeyUnavailableException('@bob', 'wavi'),
      () => ContentKeyFilingRefusedException(
          '@bob', 'wavi', 'no grant lets this enrollment file it'),
    ];
    for (final refusal in refusals) {
      test('${refusal().runtimeType}', () async {
        final (result, sent) = await notifyFailing(refusal);

        expect(sent, hasLength(1),
            reason: 'a notify refused while sealing is tried once');
        expect(result.atClientException, same(sent.single));
        expect(logs.at('WARNING').where((m) => m.contains('phone')),
            [allOf(contains('notify refused it'), contains('not sent again'))],
            reason: 'one warning says notify refused it and it was not sent '
                'again');
      });
    }
  });

  /// Calls notify through a real notification service that seals [value] with
  /// [provider], or the one [cryptoProviderId] names among it and
  /// [alongside], under [maxDataSize], whose atServer answers each command
  /// with [reply] and whose atDirectory answers with [directory]; returns the
  /// result, the calls to notify and the commands sent. Given
  /// [stopAskingAfter], the caller waits for the final status, every
  /// notify:status is answered queued, and the poll stops asking after it.
  Future<(NotificationResult, int, List<String>)> notifyThroughService(
      {required CryptoProvider provider,
      required String value,
      List<CryptoProvider> alongside = const [],
      String? cryptoProviderId,
      AtKey? key,
      int? maxDataSize,
      Future<SecondaryAddress> Function()? directory,
      Future<String?> Function(String command)? reply,
      Duration? stopAskingAfter}) async {
    final client = NotifyingClient();
    final finder = MockSecondaryAddressFinder();
    when(() => finder.findSecondary(any())).thenAnswer((_) => directory == null
        ? Future.value(SecondaryAddress('127.0.0.1', 1))
        : directory());
    final defaults = AtClientPreference();
    when(() => client.getPreferences()).thenAnswer((_) => AtClientPreference()
      ..namespace = 'wavi'
      ..maxDataSize = maxDataSize ?? defaults.maxDataSize
      ..crypto = CryptoConfig(
          defaultProviderId: provider.id, providers: [provider, ...alongside]));
    final commands = <String>[];
    when(() => client.getRemoteSecondary()).thenReturn(
        RemoteSecondary('@alice', loopbackPreference(),
            atLookUp: ScriptedAtLookUp((command) async {
      commands.add(command);
      return reply == null ? 'data:ok' : reply(command);
    }), lookUps: loopbackLookUps()));
    when(() => client.isStopped).thenReturn(false);
    final impl = await NotificationServiceImpl.create(client,
        monitor: IdleMonitor(),
        secondaryAddressFinder: finder) as NotificationServiceImpl;
    if (stopAskingAfter != null) {
      impl.finalStatusWaitLimit = stopAskingAfter;
      when(() => client.notifyStatus(any()))
          .thenAnswer((_) async => 'data:queued');
    }
    final service = _Counting(impl);
    when(() => client.notificationService).thenReturn(service);

    final result = await _Bound(client).notify(key ?? atKey, value,
        checkForFinalDeliveryStatus: stopAskingAfter != null,
        waitForFinalDeliveryStatus: stopAskingAfter != null,
        ttln: const Duration(minutes: 1),
        cryptoProviderId: cryptoProviderId);
    return (result, service.calls, commands);
  }

  /// Expects one warning naming `phone` that says notify refused it and it
  /// was not sent again.
  void expectRefusedOnce() => expect(
      logs.at('WARNING').where((m) => m.contains('phone')),
      [allOf(contains('notify refused it'), contains('not sent again'))],
      reason: 'one warning says notify refused it and it was not sent again');

  group(d1, () {
    test('the crypto provider it names cannot handle the key', () async {
      final (result, calls, commands) = await notifyThroughService(
          provider: CipherProvider(),
          alongside: [_Selective()],
          cryptoProviderId: 'selective',
          value: 'v');

      expect(calls, 1, reason: 'the same provider declines the same key again');
      expect(commands, isNot(contains(startsWith('notify:'))),
          reason: 'the control: no notify: was sent');
      expect(result.atClientException, isA<AtEncryptionException>(),
          reason: 'the AtEncryptionException it carried before');
      expectRefusedOnce();
    });

    test('the recipient advertises no key under an algorithm it seals to',
        () async {
      final (result, sent) = await notifyFailing(() =>
          SealingSchemeMismatchException('@bob:wavi advertises x-wing and '
              'this client will seal to ml-kem-1024 - no algorithm in '
              'common'));

      expect(sent, hasLength(1));
      expect(result.atClientException, same(sent.single));
      expectRefusedOnce();
    });
  });

  group(d2, () {
    for (final failure in <AtClientException Function()>[
      () => NskeyPrivateNotHeldException('@alice', 'wavi', 'kid-1'),
      () => AtPublicKeyNotFoundException('Failed to fetch public key of @bob'),
    ]) {
      test('${failure().runtimeType}', () async {
        final (result, sent) = await notifyFailing(failure);

        expect(sent, hasLength(3),
            reason: '${failure().runtimeType} may clear on a resend');
        expect(result.atClientException, same(sent.last));
      });
    }
  });

  group(v1, () {
    for (final (why, key, message) in [
      (
        'a sharedBy that names another Atsign',
        (AtKey.shared('phone', namespace: 'wavi', sharedBy: '@carol')
              ..sharedWith('@bob'))
            .build(),
        '@carol is not authorized to send notification as @alice'
      ),
      (
        'a key name the key validator does not take',
        (AtKey.shared('pho#ne', namespace: 'wavi', sharedBy: '@alice')
              ..sharedWith('@bob'))
            .build(),
        '@bob:pho#ne.wavi@alice is not a valid key'
      ),
    ]) {
      test(why, () async {
        final (result, calls, commands) = await notifyThroughService(
            provider: CipherProvider(), key: key, value: 'v');

        expect(calls, 1, reason: 'validation refuses the same key again');
        expect(commands, isNot(contains(startsWith('notify:'))),
            reason: 'the control: no notify: was sent');
        expect(result.atClientException, isA<AtClientException>());
        expect(result.atClientException?.message, message,
            reason: 'the message it had before');
        expect(
            logs
                .at('WARNING')
                .where((m) => m.contains('phone') || m.contains('pho#ne')),
            [allOf(contains('notify refused it'), contains('not sent again'))],
            reason: 'one warning says notify refused it and it was not sent '
                'again');
      });
    }

    test('a recipient that is not a well-formed Atsign', () async {
      final (result, calls, commands) = await notifyThroughService(
          provider: CipherProvider(),
          key: (AtKey.shared('phone', namespace: 'wavi', sharedBy: '@alice')
                ..sharedWith('@bob@carol'))
              .build(),
          value: 'v');

      expect(calls, 1, reason: 'validation refuses the same recipient again');
      expect(commands, isNot(contains(startsWith('notify:'))),
          reason: 'the control: no notify: was sent');
      expect(result.atClientException, isA<AtClientException>());
      expect(result.atClientException?.message,
          InvalidAtSignException(AtMessage.moreThanOneAt.text).message,
          reason: 'the message it had before');
      expect(logs.at('WARNING').where((m) => m.contains('phone')),
          [allOf(contains('notify refused it'), contains('not sent again'))],
          reason: 'one warning says notify refused it and it was not sent '
              'again');
    });

    test('a key name with whitespace', () async {
      final (result, calls, _) = await notifyThroughService(
          provider: CipherProvider(),
          key: (AtKey.shared('pho ne', namespace: 'wavi', sharedBy: '@alice')
                ..sharedWith('@bob'))
              .build(),
          value: 'v');

      expect(calls, 1);
      expect(result.atClientException, isA<AtKeyException>(),
          reason: 'an AtKeyException, as before');
    });
  });

  group(v2, () {
    for (final failure in <AtException Function()>[
      () => AtTimeoutException('AtLookup.findAtServer for bob timed out'),
      () => AtConnectException('findAtServer for bob : refused'),
      () => SecondaryNotFoundException('No entry in atDirectory for bob'),
    ]) {
      test('${failure().runtimeType}', () async {
        final (result, calls, _) = await notifyThroughService(
            provider: CipherProvider(),
            value: 'v',
            directory: () async => throw failure());

        expect(calls, 3,
            reason: 'an atDirectory lookup that ${failure().runtimeType} '
                'may answer on a resend');
        expect(result.atClientException.runtimeType.toString(),
            'AtClientException',
            reason: 'a plain AtClientException, as before');
      });
    }
  });

  test(v3, () async {
    final (result, calls, commands) = await notifyThroughService(
        provider: _LookingUpProvider(),
        value: 'v',
        reply: (command) async => command.startsWith('plookup:')
            ? 'error:AT0009-UnAuthorized client in request'
            : 'data:ok');

    expect(commands.where((c) => c.startsWith('plookup:')), hasLength(3),
        reason: 'the control: each try looked the key up');
    expect(calls, 3,
        reason: "another Atsign's atServer chooses the code a key lookup "
            'comes back with, and cannot end the tries with it');
    expect(result.atClientException.runtimeType.toString(), 'AtClientException',
        reason: 'the plain AtClientException it was before');
  });

  test(b5, () async {
    final (result, calls, commands) = await notifyThroughService(
        provider: CipherProvider(),
        value: 'a value of more than four',
        maxDataSize: 4);

    expect(calls, 1, reason: 'a value too long to send is tried once');
    expect(commands, isNot(contains(startsWith('notify:'))),
        reason: 'the control: no notify: was sent');
    expect(result.atClientException?.message,
        contains('exceeds the maximum allowed length'));
    expect(logs.at('WARNING').where((m) => m.contains('phone')),
        [allOf(contains('notify refused it'), contains('not sent again'))],
        reason: 'one warning says notify refused it and it was not sent '
            'again');
  });

  test(
      'the control: a key lookup answered with the code of a value too large '
      'is tried maxTries times', () async {
    final provider = _LookingUpProvider();
    final (result, calls, commands) = await notifyThroughService(
        provider: provider,
        value: 'v',
        reply: (command) async => command.startsWith('plookup:')
            ? 'error:AT0005-The length of value exceeds the maximum allowed '
                'length'
            : 'data:ok');

    expect(result.atClientException, isNotNull,
        reason: 'the control: the lookup failed');
    expect(calls, 3,
        reason: "another Atsign's atServer cannot make a lookup's error pass "
            'for a value too large');
    expect(commands.where((c) => c.startsWith('plookup:')), hasLength(3));
  });

  test(b6, () async {
    final (result, calls, commands) = await notifyThroughService(
        provider: CipherProvider(),
        value: 'v',
        stopAskingAfter: const Duration(seconds: 1));

    expect(commands.where((c) => c.startsWith('notify:')), hasLength(1),
        reason: 'a notification still queued when notify stops asking is '
            'sent 1 time');
    expect(calls, 1, reason: 'notify is called once');
    expect(result.atClientException?.message, contains('was not known'),
        reason: 'the result returned says the final status was not known');
    expect(logs.at('WARNING').where((m) => m.contains('phone')),
        [allOf(contains('may still be delivered'), contains('not sent again'))],
        reason: 'one warning says it may still be delivered and was not sent '
            'again');
  });

  test(b2, () async {
    final (result, sent) = await notifyFailing(() =>
        AtNotifyErrorReplyException('Server is paused', errorCode: 'AT0024'));

    expect(sent, hasLength(3),
        reason: 'a paused atServer may answer a resend differently');
    expect(result.atClientException, same(sent.last));
  });

  test(b3, () async {
    final (result, sent) = await notifyFailing(
        () => AtClientException.message('Request timed out'),
        maxTries: 2);

    expect(sent, hasLength(2), reason: 'a timeout is sent maxTries times');
    expect(result.atClientException, same(sent.last));
  });

  group('A notify the poll finds delivered carries no exception', () {
    /// The `notify:` commands AtClientBindings.notify sends, asking for the
    /// final status, through a real notification service whose atServer
    /// takes each notify but whose reply is lost, and whose status call
    /// answers [status]; with the result it returns.
    Future<(NotificationResult, List<String>)> notifyReplyLost(
        String status) async {
      final client = NotifyingClient();
      final finder = MockSecondaryAddressFinder();
      when(() => finder.findSecondary(any()))
          .thenAnswer((_) async => SecondaryAddress('127.0.0.1', 1));
      final sealing = CipherProvider();
      when(() => client.getPreferences()).thenAnswer((_) => AtClientPreference()
        ..namespace = 'wavi'
        ..crypto =
            CryptoConfig(defaultProviderId: sealing.id, providers: [sealing]));
      final notifies = <String>[];
      when(() => client.getRemoteSecondary()).thenReturn(
          RemoteSecondary('@alice', loopbackPreference(),
              atLookUp: ScriptedAtLookUp((command) async {
        if (!command.startsWith('notify:')) return 'data:ok';
        notifies.add(command);
        return '';
      }), lookUps: loopbackLookUps()));
      when(() => client.notifyStatus(any())).thenAnswer((_) async => status);
      when(() => client.isStopped).thenReturn(false);
      final service = await NotificationServiceImpl.create(client,
          monitor: IdleMonitor(), secondaryAddressFinder: finder);
      when(() => client.notificationService).thenReturn(service);

      final result = await _Bound(client).notify(atKey, 'v',
          checkForFinalDeliveryStatus: true,
          waitForFinalDeliveryStatus: true,
          ttln: const Duration(minutes: 1));
      return (result, notifies);
    }

    test('through AtClientBindings.notify', () async {
      final (result, notifies) = await notifyReplyLost('data:delivered');

      expect(notifies, hasLength(1),
          reason: 'a notify the poll finds delivered is sent once');
      expect(result.notificationStatusEnum, NotificationStatusEnum.delivered);
      expect(result.atClientException, isNull);
    });

    test('the control: a lost reply the poll does not find delivered',
        () async {
      final (result, notifies) = await notifyReplyLost('data:null');

      expect(notifies, hasLength(3),
          reason: 'a send nothing says was delivered is sent maxTries times');
      expect(result.atClientException, isNotNull);
    });
  });
}
