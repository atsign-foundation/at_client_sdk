import 'dart:convert';
import 'dart:io';

import 'package:at_client_cli/src/commands/auth_cli.dart' show wrappedMain;
import 'package:at_client_cli/src/register/onboarding_util.dart';
import 'package:test/test.dart';

import 'fake_terminal.dart';

/// Whether a registrar client accepts a certificate it cannot verify, observed
/// over TLS against a registrar on the loopback interface whose certificate no
/// trust store holds, so nothing reaches my.atsign.com.
///
/// A request the registrar's handler served is the observable of a handshake
/// that was accepted; a handshake error, of one that was refused.
///
/// Catalogue: features/at_client_cli/at_activate_argument_checks.feature
void main() {
  late Directory certs;
  late HttpServer registrar;
  var served = 0;

  /// The registrar's address as a request names it.
  String authority() => '127.0.0.1:${registrar.port}';

  setUpAll(() async {
    certs = Directory.systemTemp.createTempSync('registrar_bad_certificate_');
    final made = await Process.run('openssl', [
      'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', //
      '-subj', '/CN=127.0.0.1',
      '-addext', 'subjectAltName=IP:127.0.0.1',
      // NOTE: macOS verifies through the system, which refuses a self-signed
      // certificate that names no server use.
      '-addext', 'extendedKeyUsage=serverAuth',
      '-addext', 'keyUsage=digitalSignature,keyEncipherment,keyCertSign',
      '-keyout', '${certs.path}/key.pem',
      '-out', '${certs.path}/cert.pem',
    ]);
    expect(made.exitCode, 0,
        reason: 'openssl made no test certificate: ${made.stderr}');
    // NOTE: the certificate is deliberately not added to the default
    // SecurityContext's trusted certificates.
    registrar = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        SecurityContext()
          ..useCertificateChain('${certs.path}/cert.pem')
          ..usePrivateKey('${certs.path}/key.pem'));
    registrar.listen((request) async {
      served++;
      await utf8.decoder.bind(request).join();
      request.response
        ..statusCode = HttpStatus.badRequest
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'message': 'refused by the loopback registrar'}));
      await request.response.close();
    }, onError: (_) {});
  });

  tearDownAll(() async {
    await registrar.close(force: true);
    certs.deleteSync(recursive: true);
  });

  setUp(() => served = 0);

  /// Both of the registrar client's request verbs, each asked of [util]: the
  /// client is built again for each POST and kept for the GETs.
  Map<String, Future<int> Function(OnboardingUtil util)> requests() => {
        'GET': (util) async =>
            (await util.getRequest(authority(), '/probe')).statusCode,
        'POST': (util) async =>
            (await util.postRequest(authority(), '/probe', {})).statusCode,
      };

  group('Given a registrar whose certificate no trust store holds', () {
    for (final MapEntry(key: verb, value: request) in requests().entries) {
      test(
          'when a $verb goes through a client that did not ask to accept a '
          'bad certificate, then the handshake is refused and no request '
          'reaches the registrar', () async {
        await expectLater(
            request(OnboardingUtil(null)),
            throwsA(isA<HandshakeException>().having((e) => '$e', 'message',
                contains('CERTIFICATE_VERIFY_FAILED'))));

        expect(served, 0,
            reason: 'the handshake failed before the handler was reached');
      });

      test(
          'when a $verb goes through a client that asked to accept a bad '
          'certificate, then the request reaches the registrar', () async {
        final status =
            await request(OnboardingUtil(null, allowBadCertificates: true));

        expect(served, 1,
            reason: 'the control: the registrar serves a request that '
                'completes the handshake');
        expect(status, HttpStatus.badRequest,
            reason: 'the client read the registrar\'s answer');
      });
    }
  });

  group(
      'a bad registrar certificate is accepted only by the run that asks for '
      'it', () {
    late Directory home;

    setUp(() => home = Directory.systemTemp.createTempSync('onboard_'));
    tearDown(() => home.deleteSync(recursive: true));

    /// at_activate onboard of `@newborn` run through `wrappedMain` against the
    /// loopback registrar, with [extra] on its command line.
    Future<({int code, String out, String err})> onboard(
        [List<String> extra = const []]) async {
      final out = CapturedOutput();
      final err = CapturedOutput();
      final code = await IOOverrides.runZoned(
          () => wrappedMain([
                'onboard', '-a', '@newborn', '-k', '${home.path}/new.atKeys', //
                '-r', '127.0.0.1:1', '-y',
                '--registrarUrl', authority(),
                ...extra,
              ], program: 'at_activate', programVersion: null),
          stdin: () => FakeStdin(),
          stdout: () => out,
          stderr: () => err);
      return (code: code, out: out.text, err: err.text);
    }

    test(
        'an onboard naming --allow-bad-registrar-certs reaches the '
        'registrar', () async {
      final run = await onboard(['--allow-bad-registrar-certs']);

      expect(served, 1,
          reason: 'the registrar was asked once, to send the verification '
              'code');
      expect('${run.out}${run.err}',
          contains('refused by the loopback registrar'),
          reason: 'the control: the run read the registrar\'s answer');
      expect('${run.out}${run.err}', isNot(contains('HandshakeException')));
    });

    test(
        'an onboard not naming it refuses the certificate, and no request '
        'reaches the registrar', () async {
      final run = await onboard();

      expect(served, 0,
          reason: 'the handshake failed before the handler was reached');
      expect('${run.out}${run.err}', contains('CERTIFICATE_VERIFY_FAILED'),
          reason: 'the run ended on the refused handshake, not on something '
              'earlier');
      expect(run.code, isNot(0));
    });
  });
}
