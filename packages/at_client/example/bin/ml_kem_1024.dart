import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_client_examples/example_particulars.dart';
import 'package:at_client_examples/init_example_context.dart'
    show applicationNamespace;

/// How long to wait for start-up to add keys to a namespace key that already
/// exists. An add's lock lasts two minutes plus two seconds for each
/// enrollment and key it conveys, so with fewer than 30 of those the add has
/// published or given up by then.
const Duration addWait = Duration(minutes: 3);

/// Offers ML-KEM-1024 beside X-Wing, and seals as the defaults do.
///
/// Each sender chooses by its own list, so a peer on the default settings
/// still seals to this Atsign under X-Wing, and one that lists ML-KEM-1024
/// first seals under ML-KEM-1024.
AtClientPreference offerBoth() => AtClientPreference(
  posture: PqPosture.pqActive,
  keyEstablishmentAlgorithms: [
    SecretSharingAlgos.xWing,
    SecretSharingAlgos.mlKem1024,
  ],
);

/// Offers and seals under ML-KEM-1024 alone.
///
/// Once this Atsign's key package and namespace keys offer only ML-KEM-1024, a
/// peer that seals only to X-Wing cannot reach it; this client reaches no key
/// that offers only X-Wing.
AtClientPreference mlKem1024Only() => AtClientPreference(
  posture: PqPosture.pqActive,
  keyEstablishmentAlgorithms: [SecretSharingAlgos.mlKem1024],
  sealsToKeyAlgorithms: [SecretSharingAlgos.mlKem1024],
);

/// Starts a client that offers ML-KEM-1024 beside X-Wing, or with
/// `--ml-kem-only` instead of it, then prints the keys its Atsign advertises
/// for the examples' namespace.
///
/// ```bash
/// dart run bin/ml_kem_1024.dart -a @alice
/// dart run bin/ml_kem_1024.dart -a @alice --ml-kem-only
/// ```
Future<void> main(List<String> args) async {
  final parser = CLIBase.createArgsParser(namespace: applicationNamespace)
    ..addFlag(
      'ml-kem-only',
      negatable: false,
      help: 'Offer and seal under ML-KEM-1024 alone, rather than beside X-Wing',
    );
  final bool mlKemOnly;
  final AtClient atClient;
  try {
    mlKemOnly = parser.parse(args)['ml-kem-only'] as bool;
    atClient =
        (await CLIBase.fromCommandLineArgs(
          args,
          parser: parser,
          preference:
              (mlKemOnly ? mlKem1024Only() : offerBoth())
                ..atClientParticulars = exampleParticulars(),
        )).atClient;
  } catch (e) {
    stderr.writeln(parser.usage);
    stderr.writeln();
    stderr.writeln('$e');
    exit(1);
  }
  final atSign = atClient.getCurrentAtSign()!;
  final preference = atClient.getPreferences()!;
  final namespace = preference.namespace!;
  final wanted = preference.keyEstablishmentAlgorithms;

  final reachable = await atClient.ensureReachable(namespace);
  if (!reachable.isReachable) {
    final unknown =
        reachable.outcome == AtReachability.timedOut ||
        reachable.outcome == AtReachability.failed;
    stderr.writeln(
      '${unknown ? 'Could not confirm a namespace key' : 'No namespace key'} '
      'for $atSign in $namespace: ${reachable.outcome.name}'
      '${reachable.error == null ? '' : ' (${reachable.error})'}',
    );
    exit(1);
  }

  final NskeyAdvertisement? advertisement;
  try {
    advertisement = await _awaitOffered(atClient, atSign, namespace, wanted);
  } catch (e) {
    stderr.writeln('Could not read $atSign\'s $namespace key: $e');
    exit(1);
  }

  stdout.writeln('$atSign advertises for $namespace:');
  for (final key in advertisement?.keys ?? const <PackageKey>[]) {
    final status = key.offeredForNewOperations ? 'offered' : 'not offered';
    stdout.writeln('  ${key.alg}  $status  (${key.kid})');
  }
  final missing = [
    for (final algorithm in wanted)
      if (!_offers(advertisement, algorithm)) algorithm,
  ];
  final offersXWing = _offers(advertisement, SecretSharingAlgos.xWing);
  if (missing.isNotEmpty) {
    stdout.writeln(
      'No ${missing.join(' or ')} key after ${addWait.inMinutes} minutes. '
      'Start-up adds one only for an enrollment with a key package of its own '
      'that may write in $namespace, and not while the lock on this namespace '
      'key is held, by any client of $atSign, an earlier run of this one '
      'included, for two minutes or more after it minted or changed the key. '
      'Run this again then, with -v to see why start-up added none.',
    );
  } else if (offersXWing && mlKemOnly) {
    stdout.writeln(
      'The X-Wing key is still offered, so a peer on the default settings '
      'still seals to it. It stops being offered once a client whose '
      'keyEstablishmentAlgorithms omits X-Wing rotates this namespace key, '
      'and stays dropped while no client of $atSign lists X-Wing.',
    );
  } else if (offersXWing) {
    stdout.writeln(
      'A peer on the default settings seals to $atSign under X-Wing, and one '
      'that lists ML-KEM-1024 first seals under ML-KEM-1024.',
    );
  }
  exit(missing.isEmpty ? 0 : 1);
}

/// Whether [advertisement] offers a key under [algorithm] for new sealing.
bool _offers(NskeyAdvertisement? advertisement, String algorithm) =>
    advertisement?.keys.any(
      (key) => key.alg == algorithm && key.offeredForNewOperations,
    ) ??
    false;

/// [atSign]'s published, verified advertisement for [namespace], read once it
/// offers a key under each of [algorithms] or once [addWait] has passed; null
/// when none is published.
///
/// On an Atsign that already has a namespace key, start-up adds the missing
/// keys after `open` returns, so they can land a little later.
Future<NskeyAdvertisement?> _awaitOffered(
  AtClient atClient,
  String atSign,
  String namespace,
  List<String> algorithms,
) async {
  final verifier = ApkamSignedAdvertisedKeys(atClient);
  final waited = Stopwatch()..start();
  var told = false;
  while (true) {
    final advertisement = await _published(
      atClient,
      verifier,
      atSign,
      namespace,
    );
    final missing = [
      for (final algorithm in algorithms)
        if (!_offers(advertisement, algorithm)) algorithm,
    ];
    if (missing.isEmpty || waited.elapsed >= addWait) {
      return advertisement;
    }
    if (!told) {
      stdout.writeln(
        'Waiting up to ${addWait.inMinutes} minutes for start-up to add '
        '${missing.join(' and ')} to $atSign\'s $namespace key.',
      );
      told = true;
    }
    await Future<void>.delayed(const Duration(seconds: 5));
  }
}

/// [atSign]'s advertisement for [namespace] as its atServer holds it, verified
/// as a peer verifies it, or null when none is published.
Future<NskeyAdvertisement?> _published(
  AtClient atClient,
  ApkamSignedAdvertisedKeys verifier,
  String atSign,
  String namespace,
) async {
  final AtValue value;
  try {
    value = await atClient.get(
      nskeyAdvertisementKey(atSign, namespace),
      getRequestOptions:
          GetRequestOptions()
            ..useRemoteAtServer = true
            ..bypassCache = true,
    );
  } on AtKeyNotFoundException {
    return null;
  } on KeyNotFoundException {
    return null;
  }
  final text = value.value;
  return text is String ? verifier.verify(atSign, text) : null;
}
