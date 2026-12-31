import 'package:at_client/at_client.dart';
import 'package:at_functional_test/src/config_util.dart';
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

import 'test_utils.dart';

void main() {
  TestUtils.isolateStorage('enrollments_fetch_absent_live_test');
  late AtClient atClient;

  setUpAll(() async {
    final atSign = ConfigUtil.getYaml()['atSign']['firstAtSign'];
    final manager = await TestUtils.initAtClient(atSign, 'wavi',
        posture: PqPosture.legacy);
    atClient = manager.atClient;
  });

  test(
      'Given an enrollment id the atServer holds no record of, when a client '
      'fetches it, then fetch throws KeyNotFoundException', () async {
    await expectLater(atClient.enrollments.fetch(Uuid().v4()),
        throwsA(isA<KeyNotFoundException>()));
  });
}
