import 'package:at_commons/at_builders.dart';
import 'package:test/test.dart';

void main() {
  test(
      'Given only the builders library is imported, when an UpdateVerbBuilder is given UpdateExpect.none, then it builds update:expect:none:phone.wavi@alice 123',
      () {
    var builder = UpdateVerbBuilder()
      ..atKey.key = 'phone.wavi'
      ..atKey.sharedBy = '@alice'
      ..value = '123'
      ..omitMetadata = true
      ..expect = const UpdateExpect.none();

    expect(builder.buildCommand(),
        r'update:expect:none:phone.wavi@alice 123' '\n');
  });
}
