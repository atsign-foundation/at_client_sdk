import 'dart:typed_data' show Uint8List;

import 'package:at_client/at_client.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'support/lookup_fakes.dart';
import 'test_utils/mocks.dart';
import 'test_utils/transport.dart';

const _bob = '@bob';

/// Most specific first, as a share asks them.
const _levels = ['notes.todos.demos', 'todos.demos', 'demos'];

/// Takes any payload as an advertisement, recording each one it is given.
class _Verifier implements AdvertisedKeyVerifier {
  final List<String> verified = [];

  @override
  Future<NskeyAdvertisement> verify(String owner, String payload) async {
    verified.add(payload);
    return NskeyAdvertisement.single(
        publicKey: Uint8List.fromList([1, 2, 3]),
        alg: SecretSharingAlgos.xWing);
  }
}

void main() {
  late _Verifier verifier;
  late List<String> sent;
  late List<String> missed;

  /// What the atServer answers the next `batch:` with.
  late String Function() reply;

  setUp(() {
    verifier = _Verifier();
    sent = [];
    missed = [];
  });

  PublishedNskeyKeyRing ring({Duration ttl = const Duration(minutes: 15)}) {
    final client = MockAtClient();
    final remote = RemoteSecondary('@alice', loopbackPreference(),
        atLookUp: ScriptedAtLookUp((command) async {
      sent.add(command);
      return reply();
    }), lookUps: loopbackLookUps());
    when(() => client.getCurrentAtSign()).thenReturn('@alice');
    when(() => client.getRemoteSecondary()).thenReturn(remote);
    return PublishedNskeyKeyRing(client,
        verifier: verifier, advertisementTtl: ttl);
  }

  Future<({String namespace, NskeyAdvertisement advertisement})?> ask(
          PublishedNskeyKeyRing ring, List<String> namespaces) =>
      ring.mostSpecificPublic(_bob, namespaces, missed: missed.add);

  Matcher failsSaying(String message) =>
      throwsA(isA<AtException>().having((e) => e.message, 'message', message));

  test(
      "Given a namespace-key ring, when the reply leaves one lookup out, then "
      "every namespace's read fails", () async {
    reply = () => r'data:['
        r'{"id":1,"response":{"data":"{\"data\":\"bobs notes key\"}"}},'
        r'{"id":2,"response":{"error_code":"AT0015","error_message":"none"}}]';

    await expectLater(
        ask(ring(), _levels),
        throwsA(isA<InvalidResponseException>().having(
            (e) => e.message,
            'message',
            startsWith('batch reply cannot be read'))));
    expect(verifier.verified, isEmpty,
        reason: 'the key that was answered is not read');
    expect(missed, isEmpty);
    expect(sent, [
      'batch:['
          '{"id":1,"command":'
          '"plookup:bypassCache:true:all:__nskey.notes.todos.demos@bob"},'
          '{"id":2,"command":'
          '"plookup:bypassCache:true:all:__nskey.todos.demos@bob"},'
          '{"id":3,"command":'
          '"plookup:bypassCache:true:all:__nskey.demos@bob"}]\n'
    ]);
  });

  test(
      'Given a namespace-key ring, when the batch of lookups cannot be read, '
      "then every namespace's read fails", () async {
    reply = () => 'data:{"id":1}';

    for (var i = 0; i < _levels.length; i++) {
      await expectLater(
          ask(ring(), _levels.sublist(i)),
          throwsA(isA<InvalidResponseException>().having(
              (e) => e.message,
              'message',
              startsWith('batch reply cannot be read'))),
          reason: '${_levels[i]} is not read as having no key');
    }
    expect(missed, isEmpty);
  });

  test(
      'Given a namespace-key ring, when a lookup is answered with no data and '
      "no error, then that namespace's read fails saying so", () async {
    reply = () => 'data:[{"id":1,"response":{}}]';

    await expectLater(
        ask(ring(), ['todos.demos']),
        failsSaying("the lookup of @bob's namespace key at todos.demos was "
            'answered with no data'));
    expect(missed, isEmpty);
  });

  test(
      'Given a namespace-key ring, when a lookup is answered with an error '
      "code, then that namespace's read fails with that code's exception",
      () async {
    reply = () => 'data:[{"id":1,"response":'
        '{"error_code":"AT0011","error_message":"the store failed"}}]';

    await expectLater(
        ask(ring(), ['todos.demos']),
        throwsA(isA<InternalServerException>()
            .having((e) => e.message, 'message', 'the store failed')));
  });

  test(
      'Given a namespace-key ring, when a lookup is answered with an error '
      "code and no message, then that namespace's read fails with that code's "
      'exception', () async {
    reply = () => 'data:[{"id":1,"response":{"error_code":"AT0011"}}]';

    await expectLater(
        ask(ring(), ['todos.demos']),
        throwsA(isA<InternalServerException>()
            .having((e) => e.message, 'message', 'AT0011')));
    expect(missed, isEmpty);
  });

  test(
      "Given a namespace-key ring, when a lookup's data is not JSON, then that "
      "namespace's read fails as one answered with no data", () async {
    reply = () => 'data:[{"id":1,"response":{"data":"bobs todos key"}}]';

    await expectLater(
        ask(ring(), ['todos.demos']),
        failsSaying("the lookup of @bob's namespace key at todos.demos was "
            'answered with no data'));
    expect(missed, isEmpty);
  });

  test(
      "Given a namespace-key ring, when a lookup's data decodes to something "
      "other than a record holding text, then that namespace's read fails as "
      'one answered with no data', () async {
    for (final answered in [
      r'data:[{"id":1,"response":{"data":"[\"bobs todos key\"]"}}]',
      r'data:[{"id":1,"response":{"data":"{\"data\":7}"}}]',
    ]) {
      reply = () => answered;

      await expectLater(
          ask(ring(), ['todos.demos']),
          failsSaying("the lookup of @bob's namespace key at todos.demos was "
              'answered with no data'),
          reason: answered);
    }
    expect(missed, isEmpty);
    expect(verifier.verified, isEmpty);
  });

  test(
      'Given a namespace-key ring, when the client stops during the batch of '
      'lookups, then the stop is thrown and no cached key stands in', () async {
    reply = () => r'data:['
        r'{"id":1,"response":{"data":"{\"data\":\"bobs todos key\"}"}}]';
    final stopping = ring(ttl: Duration.zero);
    expect((await ask(stopping, ['todos.demos']))?.namespace, 'todos.demos');
    reply = () => throw StoppedException('the client has stopped');

    await expectLater(
        ask(stopping, ['todos.demos']), throwsA(isA<StoppedException>()));
    expect(sent, hasLength(2), reason: 'the second ask reached the atServer');
  });
}
