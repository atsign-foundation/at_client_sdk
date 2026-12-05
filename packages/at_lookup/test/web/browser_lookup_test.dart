@TestOn('browser')
library;

import 'dart:async';

import 'package:at_commons/at_commons.dart';
import 'package:at_lookup/at_lookup_web.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'answered_paths.dart';

/// Catalogue: features/at_lookup/transports.feature
///
/// Over `ws` and plain HTTP: that [webSocketLookUps] uses `wss` and an
/// HTTPS atDirectory is `web_socket_lookups_test.dart`'s.
void main() {
  /// Spawns [server], which sends its port.
  Future<(StreamChannel, int)> spawn(String server) async {
    final channel = spawnHybridUri(server);
    final port = Completer<int>();
    channel.stream.listen((event) => port.complete((event as num).toInt()));
    return (channel, await port.future);
  }

  group('against an atDirectory and its atServer', () {
    late StreamChannel channel;
    late int port;

    Future<List<String>> answered() => answeredPaths(port);

    setUpAll(() async {
      (channel, port) = await spawn('atserver_fake.dart');
    });

    tearDownAll(() => channel.sink.close());

    tearDown(() async => expect(await answered(), isEmpty,
        reason: 'each test names every request it makes'));

    AtLookupMuxable lookUpFor(String atSign) => AtLookUp.withTransport(
        atSign: atSign,
        rootDomain: AtRootDomain('127.0.0.1', port),
        authenticator: null,
        transport: webSocketTransport(scheme: 'ws'),
        secondaryAddressFinder: HttpsSecondaryAddressFinder('127.0.0.1',
            port: port, scheme: 'http'));

    test(
        'A browser lookup finds its atServer through the atDirectory\'s '
        'HTTPS face', () async {
      final lookUp = lookUpFor('@alice');
      addTearDown(lookUp.stop);

      expect(await lookUp.executeCommand('scan\n'), 'data:ok:scan');

      expect(await answered(), ['/@alice', '/ws'],
          reason: 'it asked the atDirectory, then opened /ws at the host '
              'and port the answer named, and ran the command there');
    });

    test('A browser lookup asks for the atSign in canonical form', () async {
      final lookUp = lookUpFor('@Alice');
      addTearDown(lookUp.stop);

      await lookUp.executeCommand('scan\n');

      expect(await answered(), ['/@alice', '/ws']);
    });
  });

  test('A WebSocket connect that never opens gives up', () async {
    final (channel, port) = await spawn('silent_server.dart');
    addTearDown(() => channel.sink.close());
    final lookUp = AtLookUp.withTransport(
        atSign: '@alice',
        rootDomain: const AtRootDomain('127.0.0.1', 64),
        authenticator: null,
        transport: webSocketTransport(scheme: 'ws'),
        secondaryAddressFinder: FixedSecondaryAddressFinder('127.0.0.1', port));
    addTearDown(lookUp.stop);

    await expectLater(
        lookUp.executeCommand('scan\n'),
        throwsA(isA<SecondaryConnectException>().having(
            (e) => e.message,
            'message',
            allOf(
                contains('no answer within'), contains('after 3 attempts')))));
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('with no timeout, the network default bounds the wait', () async {
    final previous = AtNetworkTimeouts.defaultTimeout;
    AtNetworkTimeouts.defaultTimeout = const Duration(milliseconds: 300);
    addTearDown(() => AtNetworkTimeouts.defaultTimeout = previous);
    final (channel, port) = await spawn('silent_server.dart');
    addTearDown(() => channel.sink.close());

    await expectLater(
        const WebSocketTransportFactory(scheme: 'ws')
            .connect('127.0.0.1', '$port'),
        throwsA(isA<SecondaryConnectException>().having((e) => e.message,
            'message', contains('no answer within 0:00:00.300000'))));
  }, timeout: const Timeout(Duration(seconds: 10)));
}
