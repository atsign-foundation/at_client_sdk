import 'dart:convert';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_functional_test/src/config_util.dart';
import 'package:test/test.dart';

import 'package:at_functional_test/src/at_demo_credentials.dart' as at_demos;
import 'test_utils.dart';

late String atSign;

void main() {
  TestUtils.isolateStorage('atclient_pkam_auth_test');
  String namespace = 'wavi';
  late AtClientManager atClientManager;

  setUpAll(() async {
    atSign = ConfigUtil.getYaml()['atSign']['firstAtSign'];
    atClientManager = await TestUtils.initAtClient(atSign, namespace,
        posture: PqPosture.legacy);
  });

  test('Verify pkam auth', () async {
    final atClient = atClientManager.atClient;
    var fromResponse = await atClient
        .getRemoteSecondary()!
        .executeCommand('from:$atSign\n', auth: true);
    expect(fromResponse!.isNotEmpty, true);
    fromResponse = fromResponse.replaceAll('data:', '');
    var pkamDigest = generatePKAMDigest(atSign, fromResponse);
    var pkamResult = await atClient
        .getRemoteSecondary()!
        .executeCommand('pkam:$pkamDigest\n', auth: true);
    expect(pkamResult, 'data:success');
  });
}

String generatePKAMDigest(String atsign, String challenge) {
  var privateKey = at_demos.pkamPrivateKeyMap[atSign]!;
  privateKey = privateKey.trim();
  challenge = challenge.trim();
  var sign = RsaSignatureAlgo.rsa2048().signBytesSync(
      Uint8List.fromList(utf8.encode(challenge)),
      secretKey: base64Decode(privateKey));
  return base64Encode(sign);
}
