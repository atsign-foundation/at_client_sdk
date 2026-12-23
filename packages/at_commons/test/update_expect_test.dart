import 'package:at_commons/at_commons.dart';
import 'package:test/test.dart';

void main() {
  group('Given an UpdateExpect', () {
    for (var version in [-1, 1000000000000000]) {
      test('when the version is $version, then it throws ArgumentError', () {
        expect(() => UpdateExpect.version(version), throwsArgumentError);
      });
    }

    test(
        'when written for the wire, then none is none and a version is its digits',
        () {
      expect(const UpdateExpect.none().toWire(), r'none');
      expect(UpdateExpect.version(0).toWire(), r'0');
      expect(UpdateExpect.version(3).toWire(), r'3');
      expect(
          UpdateExpect.version(999999999999999).toWire(), r'999999999999999');
    });
  });
}
