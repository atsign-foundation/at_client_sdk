import 'dart:convert';

import 'package:at_client/at_client_io.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_client/src/service/notify_refusal.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'support/lookup_fakes.dart';
import 'support/notify_rig.dart';
import 'test_utils/fake_at_server.dart';
import 'test_utils/mocks.dart';
import 'test_utils/test_crypto_provider.dart';
import 'test_utils/transport.dart';
import 'test_utils/virtual_timers.dart';

/// A client of [AtClientBindings], to drive its `notify`.
class _Bound with AtClientBindings {
  @override
  final AtClient atClient;
  @override
  final AtSignLogger logger = AtSignLogger('notify_error_reply_test');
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

/// A provider whose sealing is refused with what [refusal] makes.
class _RefusingProvider extends CipherProvider {
  _RefusingProvider(this.refusal) : super('refusing');

  final AtClientException Function() refusal;

  @override
  Future<String> encrypt(CryptoContext context, AtKey atKey, String value) =>
      throw refusal();
}

/// A provider that declines every key.
class _Selective extends CipherProvider implements HandlesSelectively {
  _Selective() : super('selective');

  @override
  bool canHandle(AtKey atKey) => false;
}

/// One of each refusal notify meets while sealing, by its type's name.
final sealingRefusals = <String, AtClientException Function()>{
  'LegacyEncryptionRefusedException': () =>
      LegacyEncryptionRefusedException('phone.wavi', 'no namespace key'),
  'CryptoProviderNotRegistered': () =>
      CryptoProviderNotRegistered('no provider is registered for "pq-1"'),
  'NamespaceKeyUnavailableException': () =>
      NamespaceKeyUnavailableException('@bob', 'wavi'),
  'ContentKeyFilingRefusedException': () => ContentKeyFilingRefusedException(
      '@bob', 'wavi', 'no grant lets this enrollment file it'),
};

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
  const n5 = 'An AT0015 reply to a notify is reported as before and with its '
      'code';
  const e1 = 'executeVerb with a notify throws what 4.1.0 threw for a coded '
      'reply';
  const e2 = 'notify reports the typed reply that executeVerb does not throw';
  const x4 = 'A notify answered with any other code is polled for, as before';
  const x1 = 'A notify the atServer refuses before storing it asks for no '
      'final status';
  const x2 = "A notify this client's validation refuses asks for no final "
      'status';
  const x3 = 'A notify the poll finds delivered carries no exception';
  const o1 = "A notify whose recipient's atDirectory lookup fails is still "
      'asked about';
  const o2 = 'A notify to a recipient that is not a well-formed Atsign asks '
      'for no final status';
  const s1 = 'A notify refused while sealing asks for no final status';
  const s2 = 'A notify refused while sealing is not reported as a connection '
      'failure';
  const s3 = 'A notify whose sealed value is longer than maxDataSize asks for '
      'no final status';
  const d1 = 'A notify no scheme can seal asks for no final status';
  const d2 = 'A sealing failure an unreachable atServer can cause is still '
      'asked about';
  const refusal = 'UnAuthorized client in request : not authorized to notify '
      'key: @bob:phone.wavi@alice';

  final client = NotifyingClient();
  final finder = MockSecondaryAddressFinder();
  final monitor = IdleMonitor();

  setUpAll(() {
    when(() => finder.findSecondary(any()))
        .thenAnswer((_) async => SecondaryAddress('127.0.0.1', 1));
  });

  AtKey phone({String sharedBy = '@alice'}) =>
      (AtKey.shared('phone', namespace: 'wavi', sharedBy: sharedBy)
            ..sharedWith('@bob'))
          .build();

  /// The result notify returns when it goes through [remote], sealing [value]
  /// with [provider], asking for the final status as [poll] and [wait] say and
  /// handing failures to [onError].
  Future<NotificationResult> notifyResult(RemoteSecondary remote,
      {CryptoProvider? provider,
      List<CryptoProvider> alongside = const [],
      String? cryptoProviderId,
      AtKey? atKey,
      String value = 'v',
      int? maxDataSize,
      bool poll = false,
      bool wait = true,
      void Function(NotificationResult)? onError}) async {
    final sealing = provider ?? CipherProvider();
    final defaults = AtClientPreference();
    when(() => client.getPreferences()).thenAnswer((_) => AtClientPreference()
      ..namespace = 'wavi'
      ..maxDataSize = maxDataSize ?? defaults.maxDataSize
      ..crypto = CryptoConfig(
          defaultProviderId: sealing.id, providers: [sealing, ...alongside]));
    when(() => client.getRemoteSecondary()).thenReturn(remote);
    final service = await NotificationServiceImpl.create(client,
        monitor: monitor, secondaryAddressFinder: finder);
    return service.notify(
        NotificationParams.forUpdate(atKey ?? phone(),
            value: value, cryptoProviderId: cryptoProviderId),
        checkForFinalDeliveryStatus: poll,
        waitForFinalDeliveryStatus: wait,
        onError: onError);
  }

  /// The exception [notifyResult] carries, asking for no final status.
  Future<AtClientException?> notifyThrough(RemoteSecondary remote,
          {CryptoProvider? provider, AtKey? atKey}) async =>
      (await notifyResult(remote, provider: provider, atKey: atKey))
          .atClientException;

  /// A secondary whose lookup answers each command with [reply].
  RemoteSecondary scripted(Future<String?> Function(String command) reply) =>
      RemoteSecondary('@alice', loopbackPreference(),
          atLookUp: ScriptedAtLookUp(reply), lookUps: loopbackLookUps());

  /// [notifyThrough] a secondary whose lookup answers each command with
  /// [reply], given the command.
  Future<AtClientException?> notifyAnswered(
          Future<String?> Function(String command) reply,
          {CryptoProvider? provider,
          AtKey? atKey}) =>
      notifyThrough(scripted(reply), provider: provider, atKey: atKey);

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

  test('$n1: a reply naming AT0014 is reported with that code', () async {
    final server = FakeAtServer()
      ..answerVerb = (command) =>
          command.startsWith('notify:') ? 'error:AT0014-odd text' : null;

    final reported = await notifyAt(server);

    expect(
        reported,
        isA<AtNotifyErrorReplyException>()
            .having((e) => e.errorCode, 'errorCode', 'AT0014')
            .having((e) => e.isRefusedForGood, 'isRefusedForGood', isFalse),
        reason: 'a reply naming AT0014 names a code, so it is the reply to '
            'the notify');
  });

  test(n2, () async {
    final reported = await notifyReplied('error:AT0024-Server is paused');

    expect(reported, isA<AtNotifyErrorReplyException>());
    reported as AtNotifyErrorReplyException;
    expect(reported.errorCode, 'AT0024');
    expect(reported.isRefusedForGood, isFalse,
        reason: 'a paused atServer may answer a resend differently');
  });

  group(n5, () {
    /// Checks that [reported] is both the 4.1.0 type and the typed reply.
    void expectBoth(AtClientException? reported) {
      expect(reported, isA<AtKeyNotFoundException>(),
          reason: 'an AT0015 reply is an AtKeyNotFoundException, as in 4.1.0');
      expect(
          reported,
          isA<AtNotifyErrorReplyException>()
              .having((e) => e.errorCode, 'errorCode', 'AT0015')
              .having((e) => e.isRefusedForGood, 'isRefusedForGood', isFalse)
              .having((e) => e.message, 'message', 'key not found'),
          reason: 'and the typed reply carrying its code');
    }

    test('directly', () async {
      expectBoth(await notifyReplied('error:AT0015-key not found'));
    });

    test('through AtClientBindings.notify', () async {
      when(() => client.isStopped).thenReturn(false);
      when(() => client.getPreferences()).thenAnswer((_) => AtClientPreference()
        ..namespace = 'wavi'
        ..crypto = CryptoConfig(
            defaultProviderId: CipherProvider().id,
            providers: [CipherProvider()]));
      when(() => client.getRemoteSecondary()).thenReturn(scripted(
          (command) async => command.startsWith('notify:')
              ? 'error:AT0015-key not found'
              : 'data:ok'));
      final service = await NotificationServiceImpl.create(client,
          monitor: monitor, secondaryAddressFinder: finder);
      when(() => client.notificationService).thenReturn(service);

      final result = await _Bound(client).notify(phone(), 'v',
          checkForFinalDeliveryStatus: false,
          waitForFinalDeliveryStatus: false,
          ttln: const Duration(minutes: 1));

      expectBoth(result.atClientException);
    });
  });

  group(e1, () {
    for (final (code, thrown) in [
      ('AT0009', UnAuthorizedException),
      ('AT0015', KeyNotFoundException),
      ('AT0003', InvalidSyntaxException),
      ('AT0005', BufferOverFlowException),
      ('AT0010', InternalServerError),
      ('AT0011', InternalServerException),
      ('AT0021', SecondaryConnectException),
      ('AT0023', AtTimeoutException),
      ('AT0024', ServerIsPausedException),
      ('AT0028', AtThrottleLimitExceeded),
      ('AT0031', AtEnrollmentRevokeException),
      ('AT0401', UnAuthenticatedException),
      ('AT0014', AtException),
    ]) {
      test('$code: $thrown', () async {
        final remote = scripted((command) async =>
            command.startsWith('notify:') ? 'error:$code-the text' : 'data:ok');

        await expectLater(
            remote.executeVerb(NotifyVerbBuilder()
              ..useAtKeyToString = true
              ..atKey = phone()
              ..value = 'v'),
            throwsA(isA<AtException>()
                .having((e) => e.runtimeType, 'runtimeType', thrown)
                .having((e) => e.message, 'message', 'the text')),
            reason: 'executeVerb with a notify throws $thrown for $code, as '
                'in 4.1.0, and not an AtNotifyErrorReplyException');
      });
    }
  });

  test(e2, () async {
    final remote = scripted((command) async => command.startsWith('notify:')
        ? 'error:AT0024-Server is paused'
        : 'data:ok');

    final reported = await notifyThrough(remote);
    await expectLater(
        remote.executeVerb(NotifyVerbBuilder()
          ..useAtKeyToString = true
          ..atKey = phone()
          ..value = 'v'),
        throwsA(isA<ServerIsPausedException>()),
        reason: 'executeVerb throws ServerIsPausedException');

    expect(
        reported,
        isA<AtNotifyErrorReplyException>()
            .having((e) => e.errorCode, 'errorCode', 'AT0024'),
        reason: "notify's result carries the typed reply");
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

    test(
        'a lookup an app supplies throws a plain AtLookUpException with code '
        'AT0009 and no cause', () async {
      final reported = await notifyAnswered((command) async =>
          command.startsWith('notify:')
              ? throw AtLookUpException('AT0009', refusal)
              : 'data:ok');

      expect(reported, isNotNull, reason: 'the control: notify refused it');
      expect(reported, isNot(isA<AtNotifyErrorReplyException>()),
          reason: 'only an exception the lookup marks as the reply is the '
              "atServer's reply to the notify");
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

  /// The calls to `notify:status` the client makes from now on, each
  /// answered by [answer].
  List<String> statusAnswers(Future<String> Function() answer) {
    final asked = <String>[];
    when(() => client.notifyStatus(any())).thenAnswer((i) {
      asked.add(i.positionalArguments.single as String);
      return answer();
    });
    return asked;
  }

  /// The first pause [clock] holds for [sent], or null when [sent] completes
  /// without one.
  Future<VirtualTimer?> firstPause(
      VirtualTimers clock, Future<NotificationResult> sent) async {
    await Future.any([clock.next(), sent.then((_) {}, onError: (_) {})]);
    return clock.held.firstOrNull;
  }

  /// What the notify [send] makes on [clock] ends with, once its poll has
  /// paused, asked, and left nothing that could ask again.
  Future<NotificationResult> polledOnce(
      VirtualTimers clock, Future<NotificationResult> Function() send) async {
    final sent = clock.run(send);
    final pause = await firstPause(clock, sent);
    expect(pause?.duration, NotificationServiceImpl.statusPause(0),
        reason: 'the poll pauses before it asks');
    pause!.fire();
    await pumpEventQueue();
    expect(clock.held.where((timer) => timer.isActive), isEmpty,
        reason: 'nothing is left that could ask again');
    // NOTE: awaited last, as a poll still pausing would never complete it.
    return sent;
  }

  /// What the notify [send] makes returns, having begun no poll.
  Future<NotificationResult> neverPolled(
      Future<NotificationResult> Function() send) async {
    final clock = VirtualTimers();
    final sent = clock.run(send);
    await firstPause(clock, sent);
    await pumpEventQueue();
    expect(clock.held, isEmpty,
        reason: 'no pause was begun, so nothing is left that could ask');
    // NOTE: awaited last, as a poll still pausing would never complete it.
    return sent;
  }

  group(x1, () {
    for (final code in ['AT0009', 'AT0003', 'AT0401']) {
      for (final wait in [true, false]) {
        test('$code, waitForFinalDeliveryStatus $wait', () async {
          final asked = statusAnswers(() async =>
              throw AtClientException.message('the status call failed'));
          final errors = <NotificationResult>[];

          final result = await neverPolled(() => notifyResult(
              scripted((command) async => command.startsWith('notify:')
                  ? 'error:$code-$refusal'
                  : 'data:ok'),
              poll: true,
              wait: wait,
              onError: errors.add));

          expect(asked, isEmpty,
              reason: 'a notify the atServer answered with $code is not '
                  'asked about');
          expect(
              result.atClientException,
              isA<AtNotifyErrorReplyException>()
                  .having((e) => e.errorCode, 'errorCode', code),
              reason: 'nothing replaces the reply in the result');
          expect(errors, hasLength(1), reason: 'onError is called once');
        });
      }
    }

    test('the control: a notify the atServer takes is asked about', () async {
      final asked = statusAnswers(() async => 'data:delivered');

      final result = await polledOnce(
          VirtualTimers(),
          () =>
              notifyResult(scripted((command) async => 'data:ok'), poll: true));

      expect(asked, hasLength(1), reason: 'a sent notify is still polled');
      expect(result.notificationStatusEnum, NotificationStatusEnum.delivered);
    });

    test(
        'the control: an atServer unreachable while sealing is still reported '
        'by the poll', () async {
      final asked = statusAnswers(
          () async => throw SecondaryConnectException('unreachable'));

      await expectLater(
          polledOnce(
              VirtualTimers(),
              () => notifyResult(
                  scripted((command) async =>
                      throw SecondaryConnectException('unreachable')),
                  provider: _LookingUpProvider(),
                  poll: true)),
          throwsA(isA<SecondaryConnectException>()),
          reason: 'a failure that is not the reply to the notify still '
              'reaches the caller through the poll');
      expect(asked, hasLength(1));
    });
  });

  group(x4, () {
    for (final code in ['AT0024', 'AT0010', 'AT0015', 'AT0021']) {
      for (final wait in [true, false]) {
        test('$code, waitForFinalDeliveryStatus $wait', () async {
          final asked = statusAnswers(() async => 'data:null');
          final clock = VirtualTimers();

          final result = await polledOnce(
              clock,
              () => notifyResult(
                  scripted((command) async => command.startsWith('notify:')
                      ? 'error:$code-some text'
                      : 'data:ok'),
                  poll: true,
                  wait: wait));

          expect(asked, hasLength(1),
              reason: 'a notify answered with $code is asked about, as in '
                  '4.1.0');
          expect(clock.now, lessThan(const Duration(milliseconds: 800)),
              reason: 'it is asked about within 800 ms');
          expect(
              result.atClientException,
              isA<AtNotifyErrorReplyException>()
                  .having((e) => e.errorCode, 'errorCode', code),
              reason: 'the poll not finding it delivered, the result carries '
                  'the reply');
        });
      }
    }
  });

  group(x2, () {
    for (final wait in [true, false]) {
      test('waitForFinalDeliveryStatus $wait', () async {
        final asked = statusAnswers(() async =>
            throw AtClientException.message('the status call failed'));
        final commands = <String>[];
        final errors = <NotificationResult>[];

        final remote = scripted((command) async {
          commands.add(command);
          return 'data:ok';
        });

        final result = await neverPolled(() => notifyResult(remote,
            atKey: phone(sharedBy: '@carol'),
            poll: true,
            wait: wait,
            onError: errors.add));

        expect(commands, isNot(contains(startsWith('notify:'))),
            reason: 'the control: the notify was never sent');
        expect(asked, isEmpty,
            reason: 'a notify refused before anything was sent is not asked '
                'about');
        expect(result.atClientException?.message,
            contains('not authorized to send notification as @alice'),
            reason: 'the result carries the refusal');
        expect(errors, hasLength(1), reason: 'onError is called once');
      });
    }

    test(
        "the refusal keeps the plain exception's message, intent, scenario "
        'and trace', () {
      final refusal = UnAuthorizedException('@carol is not authorized')
        ..intent = Intent.notifyData
        ..exceptionScenario = ExceptionScenario.invalidValueProvided
        ..stack(AtChainedException(Intent.validateAtSign,
            ExceptionScenario.invalidValueProvided, 'validating @carol'));
      final plain = AtExceptionManager.createException(refusal);

      final typed = NotifyRequestRefusedException(refusal);

      expect(typed.message, plain.message);
      expect(typed.intent, plain.intent);
      expect(typed.exceptionScenario, plain.exceptionScenario);
      expect(typed.getTraceMessage(), plain.getTraceMessage());
      expect(typed.getTraceMessage(), contains('validating @carol'),
          reason: 'the control: the trace carries the chained step');
    });
  });

  group(o1, () {
    for (final failure in <AtException Function()>[
      () => AtTimeoutException('AtLookup.findAtServer for bob timed out'),
      () => AtConnectException('findAtServer for bob : refused'),
      () => SecondaryNotFoundException('No entry in atDirectory for bob'),
    ]) {
      test(
          'an atDirectory lookup of the recipient failing with '
          '${failure().runtimeType}, the atServer unreachable', () async {
        when(() => finder.findSecondary(any())).thenAnswer((_) async {
          throw failure();
        });
        addTearDown(() => when(() => finder.findSecondary(any()))
            .thenAnswer((_) async => SecondaryAddress('127.0.0.1', 1)));
        final asked = statusAnswers(
            () async => throw SecondaryConnectException('unreachable'));
        final errors = <NotificationResult>[];

        await expectLater(
            polledOnce(
                VirtualTimers(),
                () => notifyResult(
                    scripted((command) async =>
                        throw SecondaryConnectException('unreachable')),
                    poll: true,
                    onError: errors.add)),
            throwsA(isA<SecondaryConnectException>()),
            reason: 'the poll runs and its connection failure is thrown, as '
                'in 4.1.0');
        expect(asked, hasLength(1), reason: 'the notify is asked about');
        expect(errors, hasLength(1),
            reason: 'the control: the lookup failure was reported');
      });
    }
  });

  group(o2, () {
    for (final MapEntry(key: recipient, value: why) in {
      '@bob@carol': AtMessage.moreThanOneAt.text,
      '@${'b' * 56}': AtMessage.tooLong.text,
    }.entries) {
      for (final wait in [true, false]) {
        test('$recipient, waitForFinalDeliveryStatus $wait', () async {
          final asked = statusAnswers(
              () async => throw SecondaryConnectException('unreachable'));
          final commands = <String>[];
          final errors = <NotificationResult>[];

          final remote = scripted((command) async {
            commands.add(command);
            throw SecondaryConnectException('unreachable');
          });
          final atKey =
              (AtKey.shared('phone', namespace: 'wavi', sharedBy: '@alice')
                    ..sharedWith(recipient))
                  .build();

          final result = await neverPolled(() => notifyResult(remote,
              atKey: atKey, poll: true, wait: wait, onError: errors.add));

          expect(commands, isNot(contains(startsWith('notify:'))),
              reason: 'the control: the notify was never sent');
          expect(asked, isEmpty,
              reason: 'a notify to a malformed recipient is not asked about');
          expect(result.atClientException, isA<NotifyRequestRefusedException>(),
              reason: 'the result carries the refusal');
          expect(result.atClientException?.message,
              InvalidAtSignException(why).message,
              reason: 'the message it carried before');
          expect(errors, hasLength(1), reason: 'onError is called once');
        });
      }
    }
  });

  /// A secondary that records each command sent in [commands] and answers it
  /// as sent.
  RemoteSecondary recording(List<String> commands) => scripted((command) async {
        commands.add(command);
        return 'data:ok';
      });

  group(s1, () {
    for (final MapEntry(key: kind, value: makeRefusal)
        in sealingRefusals.entries) {
      for (final wait in [true, false]) {
        test('$kind, waitForFinalDeliveryStatus $wait', () async {
          final asked = statusAnswers(() async =>
              throw AtClientException.message('the status call failed'));
          final commands = <String>[];
          final errors = <NotificationResult>[];

          final result = await neverPolled(() => notifyResult(
              recording(commands),
              provider: _RefusingProvider(makeRefusal),
              poll: true,
              wait: wait,
              onError: errors.add));

          expect(commands, isNot(contains(startsWith('notify:'))),
              reason: 'the control: the notify was never sent');
          expect(asked, isEmpty,
              reason: 'a notify refused while sealing is not asked about');
          expect(result.atClientException, isA<AtClientException>(),
              reason: 'the result carries the refusal');
          expect(result.atClientException.runtimeType.toString(), kind,
              reason: 'nothing replaces the refusal in the result');
          expect(errors, hasLength(1), reason: 'onError is called once');
        });
      }
    }
  });

  group(s2, () {
    for (final MapEntry(key: kind, value: makeRefusal)
        in sealingRefusals.entries) {
      test(kind, () async {
        final asked = statusAnswers(
            () async => throw SecondaryConnectException('unreachable'));

        final result = await notifyResult(
            scripted((command) async =>
                throw SecondaryConnectException('unreachable')),
            provider: _RefusingProvider(makeRefusal),
            poll: true);

        expect(result.atClientException.runtimeType.toString(), kind,
            reason: 'a notify refused while sealing returns its refusal and '
                'throws nothing');
        expect(asked, isEmpty);
      });
    }
  });

  group(d1, () {
    /// A secondary whose atServer cannot be reached, recording each command
    /// in [commands].
    RemoteSecondary unreachable(List<String> commands) =>
        scripted((command) async {
          commands.add(command);
          throw SecondaryConnectException('unreachable');
        });

    final unsealable = <String,
        Future<NotificationResult> Function(
            RemoteSecondary, bool, void Function(NotificationResult))>{
      'the crypto provider its caller named cannot handle the key':
          (remote, wait, onError) => notifyResult(remote,
              alongside: [_Selective()],
              cryptoProviderId: 'selective',
              poll: true,
              wait: wait,
              onError: onError),
      'the recipient advertises no key under an algorithm this client seals '
          'to': (remote, wait, onError) => notifyResult(remote,
          provider: _RefusingProvider(() => SealingSchemeMismatchException(
              '@bob:wavi advertises x-wing and this client will seal to '
              'ml-kem-1024 - no algorithm in common')),
          poll: true,
          wait: wait,
          onError: onError),
    };
    for (final MapEntry(key: why, value: send) in unsealable.entries) {
      for (final wait in [true, false]) {
        test('$why, waitForFinalDeliveryStatus $wait', () async {
          final asked = statusAnswers(
              () async => throw SecondaryConnectException('unreachable'));
          final commands = <String>[];
          final errors = <NotificationResult>[];

          final result = await neverPolled(
              () => send(unreachable(commands), wait, errors.add));

          expect(commands, isNot(contains(startsWith('notify:'))),
              reason: 'the control: the notify was never sent');
          expect(asked, isEmpty,
              reason: 'a notify no scheme can seal is not asked about');
          expect(result.atClientException, isA<AtEncryptionException>(),
              reason: 'the result carries the AtEncryptionException it '
                  'carried before');
          expect(errors, hasLength(1), reason: 'onError is called once');
        });
      }
    }

    test('the message is the one it had before', () async {
      final result = await notifyResult(unreachable([]),
          alongside: [_Selective()], cryptoProviderId: 'selective');

      expect(
          result.atClientException?.message,
          'Crypto provider "selective" cannot handle phone — it was requested '
          'explicitly, so no fallback was applied.');
    });
  });

  group(d2, () {
    final mayClear = <String, AtClientException Function()>{
      'the private key is not yet held': () =>
          NskeyPrivateNotHeldException('@alice', 'wavi', 'kid-1'),
      "the recipient's public key could not be fetched": () =>
          AtPublicKeyNotFoundException('Failed to fetch public key of @bob'),
    };
    for (final MapEntry(key: why, value: failure) in mayClear.entries) {
      test(why, () async {
        final asked = statusAnswers(
            () async => throw SecondaryConnectException('unreachable'));
        final commands = <String>[];
        final remote = scripted((command) async {
          commands.add(command);
          throw SecondaryConnectException('unreachable');
        });

        await expectLater(
            polledOnce(
                VirtualTimers(),
                () => notifyResult(remote,
                    provider: _RefusingProvider(failure), poll: true)),
            throwsA(isA<SecondaryConnectException>()),
            reason: 'notify throws the connection failure, as before');
        expect(commands, isNot(contains(startsWith('notify:'))),
            reason: 'the control: the notify was never sent');
        expect(asked, hasLength(1), reason: 'the final status is asked for');
      });
    }
  });

  group(s3, () {
    for (final wait in [true, false]) {
      test('waitForFinalDeliveryStatus $wait', () async {
        final asked = statusAnswers(() async =>
            throw AtClientException.message('the status call failed'));
        final commands = <String>[];
        final errors = <NotificationResult>[];

        final result = await neverPolled(() => notifyResult(recording(commands),
            value: 'a value of more than four',
            maxDataSize: 4,
            poll: true,
            wait: wait,
            onError: errors.add));

        expect(commands, isNot(contains(startsWith('notify:'))),
            reason: 'the control: the notify was never sent');
        expect(asked, isEmpty,
            reason: 'a value too long to send is not asked about');
        expect(result.atClientException?.message,
            contains('exceeds the maximum allowed length'),
            reason: 'the result says the value is too long');
        expect(errors, hasLength(1), reason: 'onError is called once');
      });
    }

    test('the control: a value within maxDataSize is sent and asked about',
        () async {
      final asked = statusAnswers(() async => 'data:delivered');
      final commands = <String>[];

      final result = await polledOnce(
          VirtualTimers(),
          () => notifyResult(recording(commands),
              value: 'four', maxDataSize: 400, poll: true));

      expect(commands, contains(startsWith('notify:')));
      expect(asked, hasLength(1));
      expect(result.notificationStatusEnum, NotificationStatusEnum.delivered);
    });
  });

  group(x3, () {
    /// A secondary whose atServer takes the notify but whose reply to it is
    /// lost, recording each `notify:` sent in [notifies].
    RemoteSecondary replyLost(List<String> notifies) =>
        scripted((command) async {
          if (!command.startsWith('notify:')) return 'data:ok';
          notifies.add(command);
          return '';
        });

    test('notify called directly', () async {
      final asked = statusAnswers(() async => 'data:delivered');
      final notifies = <String>[];

      final result = await polledOnce(
          VirtualTimers(), () => notifyResult(replyLost(notifies), poll: true));

      expect(notifies, hasLength(1),
          reason: 'the control: the notify was sent');
      expect(asked, hasLength(1), reason: 'the control: the poll asked');
      expect(result.notificationStatusEnum, NotificationStatusEnum.delivered);
      expect(result.atClientException, isNull,
          reason: 'a notify the poll finds delivered carries no exception');
    });

    test('the control: a lost reply the poll does not find delivered',
        () async {
      statusAnswers(() async => 'data:null');

      final result = await polledOnce(
          VirtualTimers(), () => notifyResult(replyLost([]), poll: true));

      expect(result.notificationStatusEnum, NotificationStatusEnum.undelivered);
      expect(result.atClientException?.message, 'Request timed out',
          reason: 'the send failed and nothing says it was delivered');
    });
  });
}
