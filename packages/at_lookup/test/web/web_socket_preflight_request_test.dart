@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:at_commons/at_commons.dart';
import 'package:at_lookup/src/web/web_socket_transport_factory.dart';
import 'package:test/test.dart';

/// A recorded call of the stubbed `window.fetch`.
class _FetchCall {
  final String url;
  final Map<String, String?> options;
  final bool hasSignal;

  _FetchCall(this.url, this.options, this.hasSignal);
}

void main() {
  late JSAny? realFetch;
  late List<_FetchCall> fetches;

  setUp(() {
    fetches = [];
    realFetch = globalContext['fetch'];
    globalContext['fetch'] = (JSAny? url, JSObject? init) {
      String? option(String name) => (init?[name] as JSString?)?.toDart;
      fetches.add(_FetchCall(
          (url as JSString).toDart,
          {
            for (final name in ['method', 'mode', 'credentials', 'cache'])
              name: option(name)
          },
          init?.hasProperty('signal'.toJS).toDart ?? false));
      return Future<JSAny?>.value(null).toJS;
    }.toJS;
  });

  tearDown(() => globalContext['fetch'] = realFetch);

  /// Connects to a port nothing listens on, with a budget short enough to end
  /// the test quickly; the connect itself is expected to fail.
  Future<void> failingConnect(String scheme) => expectLater(
      WebSocketTransportFactory(scheme: scheme).connect('127.0.0.1', '1',
          timeout: const Duration(milliseconds: 400)),
      throwsA(isA<SecondaryConnectException>()));

  // Scenario: a wss connect sends one pre-flight fetch with fixed options
  group('Given a browser transport factory for wss', () {
    test(
        'when its connect runs, then exactly one fetch of the https origin is '
        'sent: GET, no-cors, credentials omit, cache no-store, with no signal',
        () async {
      await failingConnect('wss');

      expect(fetches, hasLength(1));
      final call = fetches.single;
      expect(call.url, 'https://127.0.0.1:1/');
      expect(call.options, {
        'method': 'GET',
        'mode': 'no-cors',
        'credentials': 'omit',
        'cache': 'no-store',
      });
      expect(call.hasSignal, isFalse);
    });
  });

  // Scenario: a ws connect sends no pre-flight fetch
  group('Given a browser transport factory for ws', () {
    test('when its connect runs, then no fetch is sent', () async {
      await failingConnect('ws');

      expect(fetches, isEmpty);
    });
  });
}
