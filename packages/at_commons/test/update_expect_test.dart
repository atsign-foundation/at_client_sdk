import 'package:at_commons/at_commons.dart';
import 'package:test/test.dart';

void main() {
  group('Given an UpdateExpect', () {
    for (var version in [-1, 1000000000000000]) {
      test('when the version is $version, then it throws ArgumentError', () {
        expect(() => UpdateExpect.version(version), throwsArgumentError);
      });
    }

    test('when printed, then none prints none and a version prints its digits',
        () {
      expect('${const UpdateExpect.none()}', r'UpdateExpect{none}');
      expect('${UpdateExpect.version(0)}', r'UpdateExpect{0}');
      expect('${UpdateExpect.version(3)}', r'UpdateExpect{3}');
      expect('${UpdateExpect.version(999999999999999)}',
          r'UpdateExpect{999999999999999}');
    });
  });
}
