import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/src/client/request_options.dart'
    show useRemoteAtServerIfSet;
import 'package:at_client/src/signing/envelope_signature.dart'
    show EnvelopeType, SignedEnvelope;
import 'package:at_commons/at_builders.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/mocks.dart';
import 'test_utils/test_keypairs.dart';

const _alice = '@alice';
const _namespace = 'app_1.my_apps';
const _enrollment = 'enroll-alice';

/// An enrollment whose `_apsk` the atServer no longer serves.
const _revoked = 'enroll-revoked';

typedef _Generation = ({String kid, Uint8List seed, String payload});

/// The scenarios of `features/at_client/own_namespace_key_followed.feature`,
/// over a ring wired as the client wires it. What local storage holds and what
/// the atServer publishes are kept apart.
void main() {
  late _Generation k1, k2, k3, unusable, revokedK1, revokedK2;
  late _Client client;

  setUpAll(() async {
    registerFallbackValue(AtKey());
    registerFallbackValue(UpdateVerbBuilder());
    k1 = await _generation();
    k2 = await _generation();
    k3 = await _generation();
    unusable = await _generation(alg: 'a-later-algorithm');
    revokedK1 = await _generation(enrollment: _revoked);
    revokedK2 = await _generation(enrollment: _revoked);
  });

  /// Runs [body] with a client that saved K1 while the atServer published it.
  void scenario(String name, Future<void> Function() body,
          {Duration ttl = const Duration(hours: 1)}) =>
      _scenario(name, () {
        client = _Client(local: k1.payload, published: k1.payload, ttl: ttl);
        addTearDown(client.stop);
        return body();
      });

  scenario('A client that does not sync moves to a new key', () async {
    expect(await client.writesUnder(), k1.kid);

    await client.filePrivate(k2);
    await _wait();
    expect(await client.writesUnder(), k1.kid, reason: 'not published yet');
    client.published = k2.payload;
    await client.settled();

    expect(await client.writesUnder(), k2.kid);
    client.forgetsAllButItsStorage();
    expect(await client.writesUnder(), k2.kid, reason: 'it does not go back');
    expect(client.local, k2.payload);
  });

  scenario(
      'A client that does not sync stays on the current key after a restart',
      () async {
    client.published = k2.payload;

    await client.writesUnder();
    await client.settled();

    expect(await client.writesUnder(), k2.kid);
    client.forgetsAllButItsStorage();
    expect(await client.writesUnder(), k2.kid);
  });

  scenario('A slow check does not undo a later one', () async {
    expect(await client.writesUnder(), k1.kid);
    await client.settled();

    final slow = client.holdNextPublishedRead();
    final first = client.ring.publishedAdvertisement(_alice, _namespace);
    await slow.taken.future;
    client.published = k2.payload;
    await client.ring.publishedAdvertisement(_alice, _namespace);
    slow.release.complete();

    expect((await first)?.nskeyKid, k1.kid, reason: 'the premise');
    expect(await client.writesUnder(), k2.kid);
    expect(client.local, k2.payload);
  });

  scenario('An older copy arriving by sync does not bring the old key back',
      () async {
    client.published = k2.payload;
    await client.writesUnder();
    await client.settled();
    expect(client.local, k2.payload, reason: 'the premise');

    client.syncSaves(k1.payload);
    expect(await client.writesUnder(), k2.kid);
    await client.settled();
    expect(await client.writesUnder(), k2.kid);
    expect(client.savedReads, 1, reason: 'the saved copy is for the start');
  });

  scenario('A new key that is announced and never published changes nothing',
      () async {
    expect(await client.writesUnder(), k1.kid);
    await client.settled();

    await client.filePrivate(k2);
    for (var i = 0; i < 3; i++) {
      await _wait(600);
    }
    final reads = client.publishedReads;
    expect(reads, greaterThan(5), reason: 'the premise: it looked for K2');

    await _wait(200);
    expect(client.publishedReads, reads, reason: 'it has stopped looking');
    expect(await client.writesUnder(), k1.kid);
    expect(client.local, k1.payload);
  });

  scenario('A client offline during the change moves when it is back',
      () async {
    expect(await client.writesUnder(), k1.kid);
    await client.settled();

    client.reachable = false;
    client.published = k2.payload;
    expect(await client.writesUnder(), k1.kid,
        reason: 'a write does not wait for the atServer');

    client.reachable = true;
    // What a client without sync finds when it reads its envelopes again.
    await client.filePrivate(k2);
    await client.settled();
    expect(await client.writesUnder(), k2.kid);
  });

  scenario('A client that hears nothing of the change still moves', () async {
    expect(await client.writesUnder(), k1.kid);
    client.published = k2.payload;
    await _wait(20);
    final before = client.publishedReads;
    await _wait(400);

    expect(client.publishedReads, greaterThan(before));
    expect(await client.writesUnder(), k2.kid,
        reason: 'it asked with no write to prompt it');
  }, ttl: const Duration(milliseconds: 150));

  scenario('a check owed while offline is made once the atServer is back',
      () async {
    expect(await client.writesUnder(), k1.kid);
    await client.settled();
    client.reachable = false;
    client.published = k2.payload;
    client.syncSaves(k2.payload);
    await _wait(100);

    client.reachable = true;
    await client.settled();

    expect(await client.writesUnder(), k2.kid);
  });

  scenario('an answer that cannot be saved stays in use', () async {
    client
      ..published = k2.payload
      ..canSave = false;
    await client.writesUnder();
    await client.settled();
    expect(client.local, k1.payload, reason: 'the premise');

    expect(await client.writesUnder(), k2.kid);
  });

  scenario('a namespace spelt in two cases moves as one', () async {
    await client.ring.publishedAdvertisement(_alice, 'App_1.My_Apps');
    expect(await client.writesUnder(), k1.kid);
    await client.settled();

    client.published = k2.payload;
    client.syncSaves(k2.payload);
    await client.settled();

    expect(await client.writesUnder(), k2.kid);
  });

  scenario(
      'a write is refused once the key is replaced by one this build cannot '
      'use', () async {
    expect(await client.writesUnder(), k1.kid);
    await client.settled();

    client.published = unusable.payload;
    client.syncSaves(unusable.payload);
    await client.settled();

    await expectLater(
        client.writesUnder(), throwsA(isA<AtSigningVerificationException>()));

    client.published = k3.payload;
    expect(await client.writesUnder(), k3.kid,
        reason: 'it asks again, and is not stuck');
  });

  scenario(
      'a saved key whose signer was revoked gives way to the one the atServer '
      'has', () async {
    client
      ..local = revokedK1.payload
      ..published = k2.payload;

    expect(await client.writesUnder(), k2.kid);
    expect(client.local, k2.payload);
  });

  scenario('a key in use stays in use when its own signer is revoked',
      () async {
    expect(await client.writesUnder(), k1.kid);
    await client.settled();
    client.withdrawn.add(k1.payload);

    expect(await client.ring.publishedAdvertisement(_alice, _namespace), isNull,
        reason: 'the premise: it does not verify any more');
    final reads = client.publishedReads;
    for (var i = 0; i < 10; i++) {
      expect(await client.writesUnder(), k1.kid);
      await _wait(5);
    }

    expect(client.publishedReads, reads, reason: 'a write asks nothing');
  });

  scenario(
      'a write is refused once the key is replaced by one whose signer was '
      'revoked', () async {
    expect(await client.writesUnder(), k1.kid);
    await client.settled();
    client.published = revokedK2.payload;
    client.syncSaves(revokedK2.payload);
    await client.settled();

    await expectLater(client.writesUnder(), throwsA(isA<AtClientException>()));

    client.published = k3.payload;
    expect(await client.writesUnder(), k3.kid);
  });

  scenario('a namespace with no key is not asked about again', () async {
    client
      ..local = null
      ..published = null;
    expect(await client.writesUnder(), isNull);
    final reads = client.publishedReads;
    await _wait(400);
    expect(client.publishedReads, reads);
  }, ttl: const Duration(milliseconds: 50));

  scenario(
      'a private that arrives before the first use of the namespace is '
      'followed', () async {
    await client.filePrivate(k2);
    client.published = k2.payload;
    await _wait(50);

    expect(await client.writesUnder(), k2.kid);
    expect(client.local, k2.payload);
  });

  scenario('a write does not wait for an atServer that never answers',
      () async {
    client.holdNextPublishedRead();
    expect(await client.writesUnder(), k1.kid);
    client.holdNextPublishedRead();
    client.syncSaves(k2.payload);

    expect(
        await client.writesUnder().timeout(const Duration(seconds: 2)), k1.kid);
  });

  scenario('a read of the saved copy does not undo an answer', () async {
    final saved = client.holdNextSavedRead();
    final first = client.writesUnder();
    await saved.taken.future;
    client.published = k2.payload;
    await client.ring.publishedAdvertisement(_alice, _namespace);
    saved.release.complete();

    expect(await first, k2.kid);
    expect(await client.writesUnder(), k2.kid);
    expect(client.recordedOffline, _digestOf(k2),
        reason: 'a start with no atServer accepts only the copy it saved');
  });

  scenario(
      'a write while the atServer is out of reach keeps the last key after its '
      '15 minutes', () async {
    expect(await client.writesUnder(), k1.kid);
    await _wait(20);
    client.reachable = false;
    await _wait(200);

    expect(await client.writesUnder(), k1.kid);
    expect(client.savedReads, 1);
  }, ttl: const Duration(milliseconds: 50));

  scenario('a withdrawn advertisement is no longer written to', () async {
    expect(await client.writesUnder(), k1.kid);
    await client.settled();

    client
      ..published = null
      ..syncSaves(null);
    await client.settled();

    expect(await client.writesUnder(), isNull);
  });

  scenario('a change in one namespace asks about no other', () async {
    await client.writesUnder();
    await client.settled();
    final reads = client.publishedReads;

    client.changes
        .add(DataUpdated(nskeyAdvertisementKey(_alice, 'other.my_apps')));
    await _wait(50);

    expect(client.publishedReads, reads);
  });

  scenario('a stopped client asks nothing more', () async {
    await client.writesUnder();
    await client.settled();
    client.stop();
    final reads = client.publishedReads;

    client.syncSaves(k2.payload);
    await client.filePrivate(k2);
    final afterFiling = client.publishedReads;
    await _wait(100);

    expect(client.publishedReads, afterFiling);
    expect(afterFiling - reads, lessThanOrEqualTo(1),
        reason: 'filing a private reads the advertisement once itself');
  });

  scenario('a client stopped while its atServer is out of reach stops asking',
      () async {
    await client.writesUnder();
    await client.settled();
    client.reachable = false;
    client.syncSaves(k2.payload);
    await _wait(100);
    final asking = client.publishedReads;
    await _wait(200);
    expect(client.publishedReads, greaterThan(asking), reason: 'the premise');

    client.stop();
    final reads = client.publishedReads;
    await _wait(300);

    expect(client.publishedReads, reads);
  });
}

/// A test whose timers of a second or more run a thousand times faster, so a
/// minute is 60 ms and 15 minutes are 900. Its own waits are shorter than a
/// second, and run as written.
void _scenario(String name, Future<void> Function() body) => test(
    name,
    () => runZoned(body,
        zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) =>
                parent.createTimer(
                    zone,
                    duration >= const Duration(seconds: 1)
                        ? duration ~/ 1000
                        : duration,
                    callback))));

String _digestOf(_Generation generation) =>
    sha256.convert(utf8.encode(generation.payload)).toString();

Future<void> _wait([int milliseconds = 20]) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

Future<_Generation> _generation(
    {String? alg, String enrollment = _enrollment}) async {
  final kem = SecretSharingAlgos.kemFor(SecretSharingAlgos.xWing)!;
  final seed = kem.newSeed();
  final key = PackageKey.fromBytes(
      use: SecretSharingAlgos.useEnc,
      alg: alg ?? SecretSharingAlgos.xWing,
      pub: (await kem.keyPairFromSeed(seed)).publicKey);
  final signing = MockAtClient();
  final remoteSecondary = MockRemoteSecondary();
  final atLookUp = MockAtLookUp();
  when(() => signing.atKeysIo).thenReturn(
      keysHoldingApkam(_alice, enrollment, pkamKeyPairFor(_alice, enrollment)));
  when(() => signing.getCurrentAtSign()).thenReturn(_alice);
  when(() => signing.getRemoteSecondary()).thenReturn(remoteSecondary);
  when(() => remoteSecondary.atLookUp).thenReturn(atLookUp);
  when(() => signing.enrollmentId).thenReturn(enrollment);
  final payload = await AtClientEnvelopeSigner(signing)
      .wrapAndSignAndJsonEncode(
          NskeyAdvertisement(
              v: nskeyAdvertisementVersion,
              createdAt: DateTime.utc(2026),
              keys: [key]).toPayload(),
          type: EnvelopeType.nskeyRing);
  return (kid: key.kid, seed: seed, payload: payload);
}

/// The client's own verifier, until an advertisement is [withdrawn].
class _Verifier implements AdvertisedKeyVerifier {
  _Verifier(this._inner, this.withdrawn);

  final AdvertisedKeyVerifier _inner;
  final Set<String> withdrawn;

  @override
  Future<NskeyAdvertisement> verify(String owner, String payload) async {
    if (withdrawn.contains(payload)) {
      throw WithdrawnSigningKeyException('its signer was revoked',
          location: 'r.__e');
    }
    return _inner.verify(owner, payload);
  }
}

/// A client of `@alice`, its local storage's copy of the advertisement, and
/// what its atServer publishes.
class _Client {
  _Client(
      {required this.local, required this.published, required Duration ttl}) {
    final atClient = MockAtClient();
    final storage = MockLocalSecondary();
    when(() => atClient.getCurrentAtSign()).thenReturn(_alice);
    when(() => atClient.getLocalSecondary()).thenReturn(storage);
    when(() => atClient.atKeysIo).thenReturn(
        keysHoldingApkam(_alice, null, pkamKeyPairFor(_alice, null)));
    when(() => atClient.get(any())).thenAnswer(_get);
    when(() => atClient.get(any(),
        getRequestOptions: any(named: 'getRequestOptions'))).thenAnswer(_get);
    when(() => storage.executeVerb(any(),
            cameFromServer: any(named: 'cameFromServer')))
        .thenAnswer((invocation) async {
      final builder = invocation.positionalArguments.first;
      if (builder is UpdateVerbBuilder && builder.atKey.key == '__nskey') {
        expect(invocation.namedArguments[#cameFromServer], isTrue,
            reason: 'a queued write would push this copy back later');
        if (!canSave) throw AtException('the disk is full');
        syncSaves(builder.value as String);
      }
      if (builder is UpdateVerbBuilder &&
          builder.atKey.toString().contains('__nskeyverified')) {
        final record =
            SignedEnvelope.fromJson(jsonDecode(builder.value as String) as Map)
                .payload;
        recordedOffline = (record as Map)['sha256'] as String;
      }
      return 'data:1';
    });
    final keysIo = InMemoryAtKeysIo();
    _ready = keysIo.write(_alice, AtKeys());
    _filing = NskeyPrivateFiling.checkedAgainst(() => ring,
        keysIo: keysIo, atSign: _alice);
    ring = PublishedNskeyKeyRing(atClient,
        verifier: _Verifier(ApkamSignedAdvertisedKeys(atClient), withdrawn),
        privateFiling: _filing,
        ownChanges: () => changes.stream,
        advertisementTtl: ttl);
  }

  String? local;
  String? published;
  bool reachable = true;
  bool canSave = true;

  /// The digest of the advertisement this client last recorded verifying.
  String? recordedOffline;

  /// The advertisements whose signer was revoked since they were verified, its
  /// signing key no longer cached.
  final Set<String> withdrawn = {};
  int publishedReads = 0;
  int savedReads = 0;
  final changes = StreamController<DataEvent>.broadcast();
  late final PublishedNskeyKeyRing ring;
  late final NskeyPrivateFiling _filing;
  late final Future<void> _ready;
  ({Completer<void> taken, Completer<void> release})? _hold;
  ({Completer<void> taken, Completer<void> release})? _holdSaved;

  Future<AtValue> _get(Invocation invocation) async {
    final key = invocation.positionalArguments.first as AtKey;
    final options =
        invocation.namedArguments[#getRequestOptions] as GetRequestOptions?;
    final remote = useRemoteAtServerIfSet(options) ?? false;
    final isAdvertisement = key.key == '__nskey';
    if (isAdvertisement) remote ? publishedReads++ : savedReads++;
    if ((remote || !isAdvertisement) && !reachable) {
      throw SecondaryConnectException('unreachable');
    }
    if (!isAdvertisement) {
      if ('$key'.contains(_revoked)) {
        throw AtKeyNotFoundException('$key');
      }
      return AtValue()
        ..value = pkamKeyPairFor(_alice, _enrollment).atPublicKey.publicKey;
    }
    final value = remote ? published : local;
    final hold = remote ? _hold : _holdSaved;
    if (hold != null) {
      remote ? _hold = null : _holdSaved = null;
      hold.taken.complete();
      await hold.release.future;
    }
    if (value == null) throw AtKeyNotFoundException('$key');
    return AtValue()..value = value;
  }

  /// Holds the next read of the atServer once it has taken its answer.
  ({Completer<void> taken, Completer<void> release}) holdNextPublishedRead() =>
      _hold = (taken: Completer<void>(), release: Completer<void>());

  /// Holds the next read of local storage once it has taken its answer.
  ({Completer<void> taken, Completer<void> release}) holdNextSavedRead() =>
      _holdSaved = (taken: Completer<void>(), release: Completer<void>());

  /// The key a write to the namespace would be sealed to now.
  Future<String?> writesUnder() async =>
      (await ring.currentPublic(_alice, _namespace))?.nskeyKid;

  /// Local storage's copy becomes [payload], which it announces under the
  /// name sync gives the record.
  void syncSaves(String? payload) {
    local = payload;
    final key = AtKey.fromString('public:__nskey.$_namespace$_alice');
    changes.add(payload == null ? DataDeleted(key) : DataUpdated(key));
  }

  Future<void> filePrivate(_Generation generation) async {
    await _ready;
    expect(
        await _filing.file(Secret(
            namespace: _namespace,
            name: '${NskeyPrivateFiling.secretNamePrefix}${generation.kid}',
            value: base64Encode(generation.seed))),
        isTrue);
  }

  /// Forgets the advertisement in use, so that the next read is of local
  /// storage's copy, as a restart's is.
  void forgetsAllButItsStorage() => ring.forgetRemote(_alice, _namespace);

  /// Waits out the checks: two scaled minutes with no read of the atServer.
  Future<void> settled() async {
    int before;
    do {
      before = publishedReads;
      await _wait(120);
    } while (publishedReads != before);
  }

  void stop() => ring.stopFollowing();
}
