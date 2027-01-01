import 'dart:io';

import 'package:at_demo_data/at_demo_data.dart'
    show allAtsigns, apkamAtsigns;
import 'package:at_lookup/at_lookup_io.dart'
    show CacheableSecondaryAddressFinder;
import 'package:test/test.dart';

import 'check_test_env.dart';
import 'test/utils/virtualenv_ports.dart';

void main() {
  String atsign = '@sitaram🛠';
  int atsignPort = virtualenvSecondaryPort(25017);
  String rootServer = 'vip.ve.atsign.zone';

  SecureSocket secureSocket;

  test('checking for test environment readiness', () async {
    secureSocket = await secureSocketConnection(rootServer, atsignPort);
    print('connection established');
    socketListener(secureSocket);
    String response = '';
    print('waiting for up to 2 minutes for signing_publickey$atsign');

    // NOTE: the loop is bounded, so whatever it exits with must be asserted
    // below — without that, an early exit leaves this test green on a
    // virtualenv that never came up.
    const int maxTries = 40;
    int attempt = 0;
    while (
        (response.isEmpty || response == 'data:null\n') && attempt < maxTries) {
      if (attempt > 0) await Future<void>.delayed(const Duration(seconds: 3));
      attempt++;
      secureSocket.write('lookup:signing_publickey$atsign\n');
      response = await read();
    }
    await secureSocket.close();

    expect(response, isNotEmpty,
        reason: '$atsign never served its signing public key, so the '
            'virtualenv is not up. A test failure after this is the '
            'environment, not the product — do not read it as one.');
    expect(response, isNot('data:null\n'),
        reason: 'the atServer answered but holds no signing public key for '
            '$atsign, which the image is meant to ship');
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('every demo Atsign can be reached', () async {
    final finder =
        CacheableSecondaryAddressFinder(rootServer, virtualenvRootPort);
    final deadline = DateTime.now().add(const Duration(minutes: 2));
    // NOTE: allAtsigns also lists 'anonymous', which is no atSign.
    for (final demo in [...allAtsigns, ...apkamAtsigns]) {
      if (demo.startsWith('@')) await _reach(finder, demo, deadline);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}

/// Returns once the atDirectory lists [atSign] and its atServer accepts a
/// connection, and fails the test, naming [atSign], if [deadline] passes first.
Future<void> _reach(CacheableSecondaryAddressFinder finder, String atSign,
    DateTime deadline) async {
  while (true) {
    try {
      final address = await finder.findSecondary(atSign,
          timeout: const Duration(seconds: 5));
      final socket = await SecureSocket.connect(address.host, address.port,
          timeout: const Duration(seconds: 5));
      socket.destroy();
      return;
    } on Exception catch (e) {
      if (DateTime.now().isAfter(deadline)) {
        fail('$atSign could not be reached within 2 minutes, so the '
            'virtualenv is not up. Last error: $e');
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }
}
