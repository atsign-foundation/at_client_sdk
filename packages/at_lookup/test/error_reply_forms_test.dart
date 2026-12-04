import 'dart:async';
import 'dart:convert';

import 'package:at_commons/at_builders.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'at_lookup_test_utils.dart';
import 'fake_at_server_transport.dart';

/// Catalogue: features/at_lookup/error_reply_forms.feature
void main() {
  late FakeAtServerTransportFactory transports;
  late MockSecondaryAddressFinder addressFinder;

  setUp(() {
    transports = FakeAtServerTransportFactory();
    addressFinder = MockSecondaryAddressFinder();
    when(() => addressFinder.findSecondary('@alice'))
        .thenAnswer((_) async => SecondaryAddress('127.0.0.1', 12345));
  });

  /// What an authenticated `llookup:` throws when the atServer answers it
  /// with [reply], framed as an atServer frames it: the reply's line, then
  /// the prompt for the next command.
  Future<Object> thrownFor(String reply) async {
    final atLookup = AtLookUp.withTransport(
      atSign: '@alice',
      rootDomain: const AtRootDomain('127.0.0.1', 64),
      authenticator: (_) async => true,
      secondaryAddressFinder: addressFinder,
      transport: AtLookupTransport(transportFactory: transports),
    );
    final llookup = LLookupVerbBuilder()
      ..atKey = (AtKey()
        ..key = 'phone'
        ..sharedBy = '@alice');
    final opened = transports.created.length;
    final verb = atLookup
        .executeVerb(llookup)
        .then<Object?>((_) => null, onError: (Object e) => e);
    for (var i = 0;
        i < 100 &&
            (transports.created.length == opened ||
                !transports.last.written.contains('llookup:phone@alice\n'));
        i++) {
      await Future.delayed(const Duration(milliseconds: 10));
    }
    expect(transports.created, hasLength(opened + 1),
        reason: 'the control: this lookup opened its own connection');
    expect(transports.last.written, ['llookup:phone@alice\n'],
        reason: 'the control: the verb reached the atServer');
    await transports.last.serverSends('$reply\n@alice@');
    final thrown = await verb.timeout(const Duration(seconds: 5));
    await atLookup.close();
    return thrown ?? fail('the verb answered $reply succeeded');
  }

  test('A colon-form reply is read as its code', () async {
    const replies = {
      'error:AT0027:The enrollment id: '
          '9821c174-cd2a-4a96-b3a9-ea4eb8e13db9 is revoked': (
        'AT0027',
        'The enrollment id: 9821c174-cd2a-4a96-b3a9-ea4eb8e13db9 '
            'is revoked'
      ),
      'error:AT0028:enrollment_id: abc is expired or invalid': (
        'AT0028',
        'enrollment_id: abc is expired or invalid'
      ),
    };
    for (final MapEntry(key: reply, value: (code, text)) in replies.entries) {
      expect(
          await thrownFor(reply),
          isA<AtLookUpException>()
              .having((e) => e.errorCode, 'errorCode', code)
              .having((e) => e.errorMessage, 'errorMessage', text),
          reason: 'the code and the text after the colon of $reply');
    }
  });

  test('A dash-form or JSON reply is read as its code', () async {
    final replies = [
      'error:AT0015-key not found',
      'error:${jsonEncode({
            'errorCode': 'AT0015',
            'errorDescription': 'key not found'
          })}',
    ];
    for (final reply in replies) {
      expect(
          await thrownFor(reply),
          isA<AtLookUpException>()
              .having((e) => e.errorCode, 'errorCode', 'AT0015')
              .having((e) => e.errorMessage, 'errorMessage', 'key not found'),
          reason: 'the code and text of $reply');
    }
  });

  test('A reply with no code at its head is an unknown error', () async {
    const bodies = [
      'no route to the atServer',
      'no route - try again',
      'Exception: AT0015-key not found',
    ];
    for (final body in bodies) {
      expect(
          await thrownFor('error:$body'),
          isA<AtLookUpException>()
              .having((e) => e.errorCode, 'errorCode', 'AT0014')
              .having((e) => e.errorMessage, 'errorMessage', contains(body)),
          reason: 'error:$body names no code at its head');
    }
  });

  group('errorResponseException', () {
    test('reads a code followed by nothing as that code, with no text', () {
      expect(
          errorResponseException('error:AT0015'),
          isA<AtLookUpException>()
              .having((e) => e.errorCode, 'errorCode', 'AT0015')
              .having((e) => e.errorMessage, 'errorMessage', ''));
    });

    test('reads a JSON object with a string errorCode and no description', () {
      expect(
          errorResponseException('error:{"errorCode":"AT0015"}'),
          isA<AtLookUpException>()
              .having((e) => e.errorCode, 'errorCode', 'AT0015')
              .having((e) => e.errorMessage, 'errorMessage', ''));
    });

    const unknown = {
      'an empty body': '',
      'a dash with no code before it': '-key not found',
      'a code of five digits': 'AT00151-key not found',
      'a code in lower case': 'at0015-key not found',
      'a code with a space before it': ' AT0015-key not found',
      'a code followed by neither dash nor colon': 'AT0015 key not found',
      'JSON that is not an object': '["AT0015","key not found"]',
      'a JSON string': '"AT0015-key not found"',
      'a JSON object with no errorCode': '{"errorDescription":"key not found"}',
      'a JSON object whose errorCode is not a string':
          '{"errorCode":15,"errorDescription":"key not found"}',
      'a JSON object whose errorCode is a list': '{"errorCode":["AT0015"]}',
      'a JSON object naming a code only in its description':
          '{"errorDescription":"AT0015 key not found"}',
      'a JSON object with a number for errorCode and a code in its '
              'description':
          '{"errorCode":15,"errorDescription":"AT0015"}',
      'a code that does not lead the body': 'Exception: AT0015-key not found',
      'malformed JSON': '{"errorCode":"AT0015",',
      'JSON followed by other text':
          '{"errorCode":"AT0015","errorDescription":"x"} trailing',
    };
    unknown.forEach((shape, body) {
      test('reads $shape as AT0014, holding the body', () {
        expect(
            errorResponseException('error:$body'),
            isA<AtLookUpException>()
                .having((e) => e.errorCode, 'errorCode', 'AT0014')
                .having((e) => e.errorMessage, 'errorMessage', contains(body)));
      });
    });

    group('Given a body that names no code', () {
      unknown.forEach((shape, body) {
        test('when it is $shape, then errorResponseCode reads none', () {
          expect(errorResponseCode('error:$body'), isNull);
        });
      });
    });

    test("A reply's code and the exception a lookup throws for it agree", () {
      const replies = {
        'error:AT0027:enrollment_id: e-1 is revoked': 'AT0027',
        'error:AT0015-key not found': 'AT0015',
        'error:AT0015': 'AT0015',
        'error:{"errorCode":"AT0401","errorDescription":"refused"}': 'AT0401',
        'error:{"errorCode":"AT0015"}': 'AT0015',
        'error:{"errorCode":"AT0027","errorDescription":"was error:AT0401"}':
            'AT0027',
      };
      replies.forEach((reply, code) {
        expect(errorResponseCode(reply), code, reason: reply);
        expect(errorResponseException(reply).errorCode, code, reason: reply);
      });
      const namesNone = 'error:Exception: pkam authentication failed';
      expect(errorResponseCode(namesNone), isNull);
      expect(errorResponseException(namesNone).errorCode, 'AT0014');
    });

    test(
        'A code is read only where a dash, a colon or the end of the reply '
        'follows it', () {
      expect(errorResponseCode('error:AT00271-x'), isNull);
      expect(errorResponseCode('error:AT0027 enrollment revoked'), isNull);
      expect(errorResponseCode('error:AT0027'), 'AT0027');
    });

    test('A JSON reply is read whole', () {
      for (final reply in [
        'error:{"errorCode":"AT0015","errorDescription":"x"} trailing',
        'error:{"errorCode":"AT0015"',
        'error:{"errorDescription":"AT0015 key not found"}',
        'error:{"errorCode":15,"errorDescription":"AT0015"}',
      ]) {
        expect(errorResponseCode(reply), isNull, reason: reply);
      }
    });

    test(
        'Given a reply that is not an error: reply, when errorResponseCode '
        'reads it, then it reads none', () {
      for (final reply in [
        'data:AT0015-key not found',
        'AT0015-key not found',
        ' error:AT0015-key not found',
      ]) {
        expect(errorResponseCode(reply), isNull, reason: reply);
      }
    });
  });

  test(
      'Given an authenticator that throws, when executeVerb wraps what it '
      'threw, then the wrapper keeps it as its cause', () async {
    final refusal = UnAuthenticatedException(
        'Failed connecting to @alice. error:AT0027:enrollment_id: e-1 is '
        'revoked');
    final atLookup = AtLookUp.withTransport(
      atSign: '@alice',
      rootDomain: const AtRootDomain('127.0.0.1', 64),
      authenticator: (_) async => throw refusal,
      secondaryAddressFinder: addressFinder,
      transport: AtLookupTransport(transportFactory: transports),
    );
    addTearDown(atLookup.close);

    await expectLater(
        atLookup.executeVerb(LLookupVerbBuilder()
          ..atKey = (AtKey()
            ..key = 'phone'
            ..sharedBy = '@alice')),
        throwsA(isA<AtLookUpException>()
            .having((e) => e.errorCode, 'errorCode', 'AT0401')
            .having((e) => e.cause, 'cause', same(refusal))));
  });

  test(
      'Given an authenticator that throws a subtype of '
      'UnAuthenticatedException, when executeVerb wraps it, then the wrapper '
      'carries the code of a failed authentication', () async {
    final refusal = _RefusalWithCode('Failed connecting to @alice. '
        'error:AT0027:enrollment_id: e-1 is revoked');
    final atLookup = AtLookUp.withTransport(
      atSign: '@alice',
      rootDomain: const AtRootDomain('127.0.0.1', 64),
      authenticator: (_) async => throw refusal,
      secondaryAddressFinder: addressFinder,
      transport: AtLookupTransport(transportFactory: transports),
    );
    addTearDown(atLookup.close);

    await expectLater(
        atLookup.executeVerb(LLookupVerbBuilder()
          ..atKey = (AtKey()
            ..key = 'phone'
            ..sharedBy = '@alice')),
        throwsA(isA<AtLookUpException>()
            .having((e) => e.errorCode, 'errorCode', 'AT0401')
            .having((e) => e.cause, 'cause', same(refusal))));
  });

  test(
      'Given an authenticator whose connection is lost, when executeVerb wraps '
      'the ConnectionInvalidException, then the wrapper keeps it as its cause',
      () async {
    final lost = ConnectionInvalidException('the connection was closed');
    final atLookup = AtLookUp.withTransport(
      atSign: '@alice',
      rootDomain: const AtRootDomain('127.0.0.1', 64),
      authenticator: (_) async => throw lost,
      secondaryAddressFinder: addressFinder,
      transport: AtLookupTransport(transportFactory: transports),
    );
    addTearDown(atLookup.close);

    await expectLater(
        atLookup.executeVerb(LLookupVerbBuilder()
          ..atKey = (AtKey()
            ..key = 'phone'
            ..sharedBy = '@alice')),
        throwsA(isA<AtLookUpException>()
            .having((e) => e.cause, 'cause', same(lost))));
  });

  group('isErrorReply', () {
    const m1 = "The atServer's error reply to a command is marked as an error "
        'reply';
    const m2 = 'No reply, or a reply that names no code, is not marked as an '
        'error reply';
    const m3 = "A refusal met before the command's reply is not marked as the "
        'reply';
    final llookup = LLookupVerbBuilder()
      ..atKey = (AtKey()
        ..key = 'phone'
        ..sharedBy = '@alice');
    final runs = <String, Future<Object?> Function(AtLookupMuxable)>{
      'executeVerb': (lookUp) => lookUp.executeVerb(llookup),
      'executeCommand': (lookUp) =>
          lookUp.executeCommand('llookup:phone@alice\n', auth: true),
    };

    /// A lookup at [root], as `@alice`, that authenticates with
    /// [authenticator].
    AtLookupMuxable lookUpAt(
            {String root = '127.0.0.1', AtAuthenticator? authenticator}) =>
        AtLookUp.withTransport(
          atSign: '@alice',
          rootDomain: AtRootDomain(root, 64),
          authenticator: authenticator ?? (_) async => true,
          secondaryAddressFinder: addressFinder,
          transport: AtLookupTransport(transportFactory: transports),
        );

    /// What [run] throws on [lookUp] once the atServer has answered the
    /// first line written with [reply], closed the connection when [reply]
    /// is null, or, when [silent], sent nothing.
    Future<Object> thrownBy(
        Future<Object?> Function(AtLookupMuxable) run, String? reply,
        {AtLookupMuxable? lookUp, bool silent = false}) async {
      final atLookup = lookUp ?? lookUpAt();
      final opened = transports.created.length;
      final outcome =
          run(atLookup).then<Object?>((_) => null, onError: (Object e) => e);
      for (var i = 0;
          i < 100 &&
              (transports.created.length == opened ||
                  transports.last.written.isEmpty);
          i++) {
        await Future.delayed(const Duration(milliseconds: 10));
      }
      expect(transports.last.written, isNotEmpty,
          reason: 'the control: a line reached the atServer');
      if (silent) {
      } else if (reply == null) {
        await transports.last.serverCloses();
      } else {
        await transports.last.serverSends('$reply\n@alice@');
      }
      final thrown = await outcome.timeout(const Duration(seconds: 10));
      await atLookup.close();
      return thrown ?? fail('the command answered $reply succeeded');
    }

    final marked = isA<AtLookUpException>()
        .having((e) => e.isErrorReply, 'isErrorReply', isTrue);

    /// What each way of running a command throws when the atServer does not
    /// answer in time.
    final timedOut = <String, Matcher>{
      'executeVerb': isA<AtLookUpException>()
          .having((e) => e.errorCode, 'errorCode', 'AT0023')
          .having((e) => e.cause, 'cause', isA<AtTimeoutException>()),
      'executeCommand': isA<AtTimeoutException>(),
    };

    test(m1, () async {
      for (final reply in [
        'error:AT0009-not authorised',
        'error:AT0009:not authorised',
        'error:${jsonEncode({
              'errorCode': 'AT0009',
              'errorDescription': 'not authorised'
            })}',
      ]) {
        for (final MapEntry(key: how, value: run) in runs.entries) {
          expect(
              await thrownBy(run, reply),
              isA<AtLookUpException>()
                  .having((e) => e.errorCode, 'errorCode', 'AT0009')
                  .having(
                      (e) => e.errorMessage, 'errorMessage', 'not authorised')
                  .having((e) => e.cause, 'cause', isNull)
                  .having((e) => e.isErrorReply, 'isErrorReply', isTrue),
              reason: 'the reply to the command, $reply, is marked, '
                  'through $how');
        }
      }
    });

    group(m2, () {
      test('an empty result, through executeVerb', () async {
        final lookUp = lookUpAt();
        addTearDown(lookUp.close);

        final thrown = await lookUp
            .executeVerb(MonitorVerbBuilder())
            .then<Object?>((_) => null, onError: (Object e) => e);

        expect(
            thrown,
            isA<AtLookUpException>()
                .having((e) => e.errorCode, 'errorCode', 'AT0014')
                .having(
                    (e) => e.errorMessage, 'errorMessage', 'Request timed out'),
            reason: 'the control: a verb executeVerb sends nothing for has '
                'an empty result');
        expect(thrown, isNot(marked),
            reason: 'an empty result is not a reply naming a code');
      });

      for (final MapEntry(key: how, value: run) in runs.entries) {
        test('an error: reply that names no code, through $how', () async {
          expect(
              await thrownBy(run, 'error:no route to the atServer'),
              isA<AtLookUpException>()
                  .having((e) => e.errorCode, 'errorCode', 'AT0014')
                  .having((e) => e.isErrorReply, 'isErrorReply', isFalse),
              reason: 'a reply naming no code is not marked');
        });

        test('a line that is not a reply, through $how', () async {
          expect(
              await thrownBy(run, 'not a reply'),
              isA<AtLookUpException>()
                  .having((e) => e.errorCode, 'errorCode', 'AT0014')
                  .having((e) => e.errorMessage, 'errorMessage',
                      endsWith('Unexpected response found'))
                  .having((e) => e.isErrorReply, 'isErrorReply', isFalse),
              reason: 'a stray line is not marked');
        });

        test('no reply in time, through $how', () async {
          final previous = AtNetworkTimeouts.defaultTimeout;
          AtNetworkTimeouts.defaultTimeout = const Duration(milliseconds: 200);
          addTearDown(() => AtNetworkTimeouts.defaultTimeout = previous);

          final thrown = await thrownBy(run, null, silent: true);

          expect(thrown, timedOut[how]!,
              reason: 'the control: the wait timed out');
          expect(thrown, isNot(marked), reason: 'a timeout is not a reply');
        });
      }
    });

    group(m3, () {
      for (final MapEntry(key: how, value: run) in runs.entries) {
        test("a proxy's refusal of the from: preamble, through $how", () async {
          final thrown = await thrownBy(run, 'error:AT0009-not authorised',
              lookUp: lookUpAt(root: 'proxy:proxy.example.com'));

          expect(transports.last.written, ['from:@alice\n'],
              reason: 'the control: the refusal answered the preamble');
          expect(thrown, isNot(marked),
              reason: "a proxy's refusal of the preamble is not the reply "
                  'to the command');
        });

        test('a refused authenticator, through $how', () async {
          final lookUp = lookUpAt(
              authenticator: (_) async =>
                  throw UnAuthenticatedException('error:AT0009-refused'));
          addTearDown(lookUp.close);

          final thrown = await run(lookUp)
              .then<Object?>((_) => null, onError: (Object e) => e);

          expect(thrown, isNotNull, reason: 'the control: it was refused');
          expect(thrown, isNot(marked),
              reason: "an authenticator's refusal is not the reply to the "
                  'command');
        });

        test('a connection lost before the reply, through $how', () async {
          expect(await thrownBy(run, null), isNot(marked),
              reason: 'a lost connection is not a reply');
        });
      }
    });
  });
}

class _RefusalWithCode extends UnAuthenticatedException {
  _RefusalWithCode(super.message);
}
