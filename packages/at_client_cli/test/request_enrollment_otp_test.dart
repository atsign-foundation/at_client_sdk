import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_client_cli/at_client_cli.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

class _MockAtClient extends Mock implements AtClient {}

class _MockRemoteSecondary extends Mock implements RemoteSecondary {}

/// An atServer that issues `PASSCODE` for every otp request and records what
/// it is sent, reached through a client of `@alice`.
({AtClient client, List<String> sent}) _issuingServer() {
  final client = _MockAtClient();
  final remote = _MockRemoteSecondary();
  final sent = <String>[];
  when(() => client.getCurrentAtSign()).thenReturn('@alice');
  when(() => client.getRemoteSecondary()).thenReturn(remote);
  when(() => remote.executeCommand(any(), auth: any(named: 'auth')))
      .thenAnswer((i) async {
    sent.add(i.positionalArguments.first as String);
    return 'data:PASSCODE';
  });
  return (client: client, sent: sent);
}

void main() {
  group('requestEnrollmentOtp', () {
    for (final expiry in <String?>[null, '']) {
      test('sends no ttl for ${expiry == null ? 'null' : '""'}', () async {
        final server = _issuingServer();

        await requestEnrollmentOtp(server.client, otpExpiry: expiry);

        expect(server.sent, ['otp:get\n']);
      });
    }

    test('sends the ttl in milliseconds for a duration', () async {
      final server = _issuingServer();

      await requestEnrollmentOtp(server.client, otpExpiry: '10m');

      expect(server.sent, ['otp:get:ttl:600000\n']);
    });

    test("returns the passcode's value", () async {
      final server = _issuingServer();

      final passcode =
          await requestEnrollmentOtp(server.client, otpExpiry: '10m');

      expect(passcode, 'PASSCODE');
      expect(server.sent, hasLength(1),
          reason: 'the control: the request was sent');
    });
  });
}
