import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_client_cli/src/commands/auth_cli_args.dart' show expiryIn;
import 'package:test/test.dart';

void main() {
  Duration? parsed(String expiry, {bool zeroIsNever = false}) => expiryIn(
      AuthCliArgs().createEnrollCommandParser().parse(['--expiry=$expiry']),
      zeroIsNever: zeroIsNever);

  Matcher refusal(Object message) => throwsA(
      isA<ArgumentError>().having((e) => e.message, 'message', message));

  group('Given an --expiry', () {
    test('when it is whole milliseconds of 1ms or more, then it is read', () {
      for (final (given, expected) in const [
        (
          '2d,1h,10m,20s,999ms',
          Duration(
              days: 2, hours: 1, minutes: 10, seconds: 20, milliseconds: 999)
        ),
        ('1w', Duration(days: 7)),
        ('5min', Duration(minutes: 5)),
        ('3600s', Duration(hours: 1)),
        ('1ms', Duration(milliseconds: 1)),
        ('1000us', Duration(milliseconds: 1)),
        ('40000d', Duration(days: 40000)),
      ]) {
        expect(parsed(given), expected, reason: given);
        expect(parsed(given, zeroIsNever: true), expected, reason: given);
      }
    });

    test('when it is zero, then it is read only where zero means no expiry',
        () {
      expect(parsed('0s', zeroIsNever: true), Duration.zero);
      expect(() => parsed('0s'),
          refusal('--expiry "0s" must be whole milliseconds, at least 1ms'));
    });

    test('when it is not a duration, then it is refused by name', () {
      for (final given in ['1h,2h', '5', '1.5h', '1h 2h']) {
        expect(() => parsed(given, zeroIsNever: true),
            refusal(contains('"$given" is not a duration')),
            reason: given);
      }
    });

    test(
        'when it is negative, under 1ms or not whole milliseconds, then it '
        'is refused by name', () {
      for (final given in [
        '-1h',
        '-1ms',
        '500us',
        '3us',
        '1500us',
        '-200000000d'
      ]) {
        for (final zeroIsNever in [true, false]) {
          expect(
              () => parsed(given, zeroIsNever: zeroIsNever),
              refusal(startsWith(
                  '--expiry "$given" must be whole milliseconds, at least 1ms')),
              reason: given);
        }
      }
    });

    test('when it is too long to hold, then it is refused as too long', () {
      expect(() => parsed('200000000d'),
          refusal('--expiry "200000000d" is too long'));
    });
  });
}
