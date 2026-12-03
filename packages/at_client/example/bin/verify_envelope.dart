// ignore_for_file: experimental_member_use

import 'dart:convert';
import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_client_examples/example_particulars.dart';
import 'package:at_client_examples/init_example_context.dart';

/// The most envelope text this example reads.
const int maxEnvelopeLength = 64 * 1024;

/// Signs a payload as this client's enrollment, then checks it as a verifier
/// would: once as signed, and once with its payload changed.
void main(List<String> args) async {
  stdout.writeln('Signed envelopes');
  final atClient =
      (await CLIBase.fromCommandLineArgs(
        args,
        parser: CLIBase.createArgsParser(namespace: applicationNamespace),
        preference: AtClientPreference(posture: PqPosture.pqActive)
          ..atClientParticulars = exampleParticulars(),
      )).atClient;
  final signer = AtClientEnvelopeSigner(atClient);

  // NOTE: start-up can have filed a client data signing key it has not yet
  // published at `_apsk`.
  await signer.publishPublicSigningKey();
  final text = await signer.wrapAndSignAndJsonEncode({
    'reading': 21.5,
    'unit': 'C',
  });
  stdout.writeln('-> Signed an envelope of ${text.length} characters');

  final expectedSigner = atClient.atSign.toString();
  stdout.writeln('-> Verifying it as signed');
  await verify(signer, text, expectedSigner);
  stdout.writeln('-> Verifying it with its payload changed');
  await verify(
    signer,
    withPayload(text, {'reading': 99.9, 'unit': 'C'}),
    expectedSigner,
  );
  exit(0);
}

/// Verifies envelope [text] as one [expectedSigner] signed, fetching the
/// `_apsk` of the enrollment it names under that Atsign.
Future<void> verify(
  AtClientEnvelopeSigner fetcher,
  String text,
  String expectedSigner,
) async {
  final SignedEnvelope envelope;
  final PublishedApsk apsk;
  try {
    envelope = SignedEnvelope.parse(text, maxLength: maxEnvelopeLength);
    final enrollmentId = envelope.signerEnrollmentId;
    if (enrollmentId == null) {
      stdout.writeln('    -> Refused: it names no enrollment to check it by');
      return;
    }
    apsk = await fetcher.fetchPublishedApsk(expectedSigner, enrollmentId);
  } on AtException catch (e) {
    stdout.writeln('    -> Refused: ${e.message}');
    return;
  }
  switch (await verifySignedEnvelope(envelope, signer: apsk)) {
    case EnvelopeVerified(issuerConfirmed: true, :final kid, :final algorithm):
      stdout.writeln(
        '    -> Verified with key $kid (${algorithm.name}): '
        '${envelope.payload}',
      );
    case EnvelopeVerified():
      stdout.writeln('    -> Refused: it names no Atsign');
    case EnvelopeRefused(:final refusal, :final reason):
      stdout.writeln('    -> Refused, ${refusal.name}: $reason');
  }
}

/// Envelope [text] with its payload replaced by [payload] and its signatures
/// left as they were.
String withPayload(String text, Object payload) {
  final json = jsonDecode(text) as Map<String, dynamic>;
  json['payload'] = base64Url
      .encode(utf8.encode(jsonEncode(payload)))
      .replaceAll('=', '');
  return jsonEncode(json);
}
