import 'dart:typed_data';

import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/src/crypto/nskey/nskey_seeding.dart';
import 'package:at_commons/at_builders.dart' show UpdateVerbBuilder;
import 'package:at_lookup/at_lookup.dart' show AtLookUpException;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';
import 'fake_enrollment_directory.dart';
import 'test_utils/get_failures.dart';
import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/test_keypairs.dart';

class MockAtClient extends Mock implements AtClient {}

/// A stand-in [Secret], registered as mocktail's fallback value so `any()`
/// can match one.
class FakeSecret extends Fake implements Secret {}

/// Which namespaces a client seeds at start.
void main() {
  const atSign = '@alice';
  final logs = RecordedLogs();

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(AtKey());
    registerFallbackValue(FakeSecret());
    registerFallbackValue(FakeUpdateVerbBuilder());
  });

  /// A key package for the enrollment a fixture mints or rotates as, which
  /// is what lets it mint at all.
  late KeyPackage listedPackage;
  setUpAll(() async {
    final kem = SecretSharingAlgos.kemFor(SecretSharingAlgos.xWing)!;
    final pair = await kem.keyPairFromSeed(kem.newSeed());
    listedPackage = KeyPackage(
        enrollmentId: 'listed',
        createdAt: DateTime.utc(2026),
        keys: [
          PackageKey.fromBytes(
              use: SecretSharingAlgos.useEnc,
              alg: SecretSharingAlgos.xWing,
              pub: pair.publicKey)
        ]);
  });

  NskeySeeding seeding(
      {String? enrollmentId,
      String? preferenceNamespace,
      Map<String, dynamic>? enrollmentNamespaces}) {
    final atClient = MockAtClient();
    final secondary = MockRemoteSecondary();
    final lookUp = MockAtLookUp();
    when(() => atClient.getCurrentAtSign()).thenReturn(atSign);
    when(() => atClient.getRemoteSecondary()).thenReturn(secondary);
    when(() => secondary.atLookUp).thenReturn(lookUp);
    when(() => atClient.enrollmentId).thenReturn(enrollmentId);
    when(() => atClient.getPreferences())
        .thenReturn(AtClientPreference()..namespace = preferenceNamespace);

    final enrollmentService = MockEnrollmentService();
    when(() => atClient.enrollmentService).thenReturn(enrollmentService);
    when(() => enrollmentService.fetchEnrollmentRequests(
            enrollmentListParams: any(named: 'enrollmentListParams')))
        .thenAnswer((_) async => [
              Enrollment()
                ..enrollmentId = enrollmentId
                ..namespace = enrollmentNamespaces
            ]);

    return NskeySeeding(
        atClient: atClient, ring: PublishedNskeyKeyRing(atClient));
  }

  /// Seeding wired against a ring that answers with [published], so the
  /// question the policy is asked can be observed without a live atServer.
  ({NskeySeeding seeding, List<NskeyRotationContext> asked}) withPublished(
      NskeyAdvertisement? published,
      {bool answer = false,
      bool throws = false}) {
    final atClient = MockAtClient();
    when(() => atClient.getCurrentAtSign()).thenReturn(atSign);
    final asked = <NskeyRotationContext>[];
    return (
      seeding: NskeySeeding(
        atClient: atClient,
        ring: _RingAnswering(atClient, published),
        rotationPolicy: (ns) {
          asked.add(ns);
          if (throws) throw StateError('the application\'s policy blew up');
          return answer;
        },
      ),
      asked: asked,
    );
  }

  test('nothing published is a cold start, and the policy is not asked',
      () async {
    final w = withPublished(null, answer: true);

    expect(
        await w.seeding.rotateIfPolicyAsks(atSign, 'app_1.my_apps'), isFalse);
    expect(w.asked, isEmpty);
  });

  group('Given a published record that cannot be read', () {
    NskeySeeding over(Exception failure, List<NskeyRotationContext> asked) {
      final atClient = MockAtClient();
      when(() => atClient.getCurrentAtSign()).thenReturn(atSign);
      return NskeySeeding(
        atClient: atClient,
        ring: _RingUnreadable(atClient, failure),
        rotationPolicy: (ns) {
          asked.add(ns);
          return true;
        },
      );
    }

    test(
        'when the atServer is unreachable, then the policy is not asked and '
        'nothing is rotated', () async {
      final asked = <NskeyRotationContext>[];
      final seeding =
          over(SecondaryConnectException('atServer unreachable'), asked);

      expect(
          await seeding.rotateIfPolicyAsks(atSign, 'app_1.my_apps'), isFalse);
      expect(asked, isEmpty);
    });

    test(
        'when the read loses its connection as AtClient.get throws it, then '
        'a warning is logged and nothing is rotated', () async {
      final atClient = MockAtClient();
      when(() => atClient.getCurrentAtSign()).thenReturn(atSign);
      final lost =
          await thrownByGetFor(ConnectionInvalidException(connectionWentAway));
      when(() => atClient.get(any(),
          getRequestOptions: any(named: 'getRequestOptions'))).thenThrow(lost);
      final asked = <NskeyRotationContext>[];
      final seeding = NskeySeeding(
        atClient: atClient,
        ring: PublishedNskeyKeyRing(atClient),
        rotationPolicy: (ns) {
          asked.add(ns);
          return true;
        },
      );
      final before = logs.records.length;

      expect(
          await seeding.rotateIfPolicyAsks(atSign, 'app_1.my_apps'), isFalse);
      expect(asked, isEmpty);
      expect(
          logs.records.skip(before).where((r) =>
              r.level == 'WARNING' &&
              r.message.startsWith('Could not read the published nskey for '
                  '$atSign:app_1.my_apps') &&
              r.message.contains(connectionWentAway)),
          hasLength(1));
    });

    test('when the client stops, then the stop ends the question', () async {
      final seeding = over(StoppedException('stopped'), []);

      await expectLater(seeding.rotateIfPolicyAsks(atSign, 'app_1.my_apps'),
          throwsA(isA<StoppedException>()));
    });
  });

  test('a published generation is put to the policy, with its own dates',
      () async {
    final minted = DateTime.utc(2026, 2, 3, 4, 5, 6);
    final w = withPublished(NskeyAdvertisement.single(
      publicKey: Uint8List.fromList(List<int>.filled(1216, 7)),
      alg: SecretSharingAlgos.xWing,
      createdAt: minted,
    ));

    expect(
        await w.seeding.rotateIfPolicyAsks(atSign, 'app_1.my_apps'), isFalse);

    expect(w.asked, hasLength(1));
    expect(w.asked.single.namespace, 'app_1.my_apps',
        reason: 'the namespace, so an application can answer differently for '
            'different ones — which is the whole reason this is a closure and '
            'not a duration');
    expect(w.asked.single.createdAt, minted,
        reason: 'the advertisement\'s own minted-at, not this device\'s '
            'clock: every enrollment of this atSign reads the same record and '
            'must reach the same answer');
    expect(w.asked.single.nskeyKid, isNotEmpty);
  });

  test('a yes with no substrate to convey over rotates nothing', () async {
    final w = withPublished(
        NskeyAdvertisement.single(
          publicKey: Uint8List.fromList(List<int>.filled(1216, 7)),
          alg: SecretSharingAlgos.xWing,
          createdAt: DateTime.utc(2020),
        ),
        answer: true);

    expect(await w.seeding.rotateIfPolicyAsks(atSign, 'app_1.my_apps'), isFalse,
        reason: 'asked and answered yes, and still nothing rotated: this '
            'seeding has neither sharing nor filing');
    expect(w.asked, hasLength(1),
        reason: 'the control — the policy WAS consulted, so the false above '
            'is the missing substrate and not a question never put');
  });

  test('a policy that throws rotates nothing, and does not fail the caller',
      () async {
    final w = withPublished(
        NskeyAdvertisement.single(
          publicKey: Uint8List.fromList(List<int>.filled(1216, 7)),
          alg: SecretSharingAlgos.xWing,
          createdAt: DateTime.utc(2020),
        ),
        throws: true);

    expect(await w.seeding.rotateIfPolicyAsks(atSign, 'app_1.my_apps'), isFalse,
        reason: 'the throw is swallowed and reported as "did not rotate", '
            'rather than propagating into whatever write asked');
    expect(w.asked, hasLength(1),
        reason: 'the control: the policy really was consulted, so the false '
            'above is the exception being caught and not a question never '
            'put');
  });

  test('with no policy named, a generation is replaced once it is a year old',
      () async {
    final seeding = NskeySeeding(
        atClient: MockAtClient(), ring: PublishedNskeyKeyRing(MockAtClient()));
    final now = DateTime.utc(2026, 10, 13);
    NskeyRotationContext aged(Duration age) => NskeyRotationContext(
        namespace: 'app_1.my_apps',
        nskeyKid: 'kid',
        createdAt: now.subtract(age),
        now: now);

    expect(
        await seeding.rotationPolicy(aged(const Duration(days: 365))), isTrue,
        reason: 'NskeySeeding\'s own default replaces a generation once it is '
            'a year old. The SDK names its policy explicitly, so this default '
            'is what every other caller that builds a seeding gets');
    expect(
        await seeding.rotationPolicy(aged(const Duration(days: 364))), isFalse,
        reason: 'the control: a day short of a year is kept, so the yes above '
            'is the one-year bound and not a policy that always says yes');
  });

  test('a legacy client seeds the one namespace it can name', () async {
    final s = seeding(preferenceNamespace: 'wavi');

    expect(await s.authorisedNamespaces(), {'wavi'},
        reason: 'a legacy client can name no enrollment, so its preference '
            'namespace is the only list it has — and such clients are most of '
            'the fleet during the rollout, so this is where seeding coverage '
            'actually comes from');
  });

  test('a legacy client with no namespace seeds nothing', () async {
    expect(await seeding().authorisedNamespaces(), isEmpty);
  });

  test('an enrolled client seeds the namespaces its enrollment grants',
      () async {
    final s = seeding(
        enrollmentId: 'enroll-a',
        enrollmentNamespaces: {'wavi': 'rw', 'buzz': 'r'});

    expect(await s.authorisedNamespaces(), {'wavi', 'buzz'},
        reason: 'read access still needs the key — reading the data requires '
            'it');
  });

  test('seeding follows the posture, and the shipped default does not seed',
      () async {
    expect(AtClientPreference().seedNamespaceKeys, isFalse,
        reason: 'the shipped default is the legacy posture, which publishes no '
            'discoverable record at all');
    expect(AtClientPreference(posture: PqPosture.pqReady).seedNamespaceKeys,
        isTrue,
        reason: 'and pqReady is where it turns on: a client is READY when it '
            'holds the keys a peer needs before anyone writes post-quantum '
            'to it');
    expect(AtClientPreference(posture: PqPosture.legacy).seedNamespaceKeys,
        isFalse,
        reason: 'a client asked to behave as though it were built before any '
            'of this must not publish a discoverable record');
  });

  test('a wildcard enrollment seeds the namespace the app runs in', () async {
    final s = seeding(
        enrollmentId: 'enroll-priv',
        preferenceNamespace: 'buzz',
        enrollmentNamespaces: {'*': 'rw', '__manage': 'rw', 'wavi': 'rw'});
    expect(await s.authorisedNamespaces(), {'wavi', 'buzz'},
        reason: '"every namespace" is not a list that can be minted, so a '
            'wildcard grant seeds the preference namespace — exactly as the '
            'atSign\'s own credential does — beside any namespace named '
            'outright; __manage is not an app namespace');
  });
  test('a root enrollment granted only the wildcard seeds like the atSign',
      () async {
    final s = seeding(
        enrollmentId: 'enroll-root',
        preferenceNamespace: 'buzz',
        enrollmentNamespaces: {'*': 'rw', '__manage': 'rw'});
    expect(await s.authorisedNamespaces(), {'buzz'},
        reason: 'a root enrollment is the atSign\'s own privilege under '
            'another name; seeding nothing left such an atSign unreachable');
  });
  test('primary is the atSign\'s own credential and seeds the same way',
      () async {
    final s = seeding(enrollmentId: 'primary', preferenceNamespace: 'wavi');
    expect(await s.authorisedNamespaces(), {'wavi'});
  });
  test('it seeds the namespace the client had when seeding was built',
      () async {
    final s = seeding(enrollmentId: 'primary', preferenceNamespace: 'sshnp');
    s.atClient.getPreferences()!.namespace = 'device1.sshnp';
    expect(await s.authorisedNamespaces(), {'sshnp'},
        reason: 'the startup seeds unawaited, so an app that points the '
            'client at a narrower namespace once it is built would otherwise '
            'publish a key there instead');
  });

  group('the rotation question follows the route that asked to seed', () {
    /// The generation a sibling publishes mid-route. Dated far enough back
    /// that any policy with an opinion about age would say replace it, so a
    /// zero ask count is the question not being put rather than a policy
    /// declining to answer.
    NskeyAdvertisement sibling() => NskeyAdvertisement.single(
          publicKey: Uint8List.fromList(List<int>.filled(1216, 7)),
          alg: SecretSharingAlgos.xWing,
          createdAt: DateTime.utc(2020),
        );

    ({NskeySeeding seeding, List<NskeyRotationContext> asked}) wired() {
      final atClient = MockAtClient();
      when(() => atClient.getCurrentAtSign()).thenReturn(atSign);
      final asked = <NskeyRotationContext>[];
      return (
        seeding: NskeySeeding(
          atClient: atClient,
          ring: _RingPublishingLate(atClient, sibling()),
          rotationPolicy: (context) {
            asked.add(context);
            return true;
          },
        ),
        asked: asked,
      );
    }

    int readsBy(NskeySeeding seeding) =>
        (seeding.ring as _RingPublishingLate).reads;

    /// `AtClient.ensureReachable`'s branches, in its order: the namespace
    /// check that costs nothing, its own read of what is published, and then
    /// the seed with the argument that route passes.
    Future<void> reachabilityRoute(NskeySeeding seeding, String ns) async {
      if (!NskeySeeding.isSeedable(ns)) return;
      if (await seeding.ring.publishedAdvertisement(atSign, ns) != null) return;
      await seeding.seedNamespace(atSign, ns, askRotationPolicy: false);
    }

    test('a sibling publishing mid-route does not become a rotation', () async {
      final w = wired();

      await reachabilityRoute(w.seeding, 'app_1.my_apps');

      expect(readsBy(w.seeding), 2,
          reason: 'both reads happened — the route\'s own and '
              'seedNamespace\'s — so the second landed on the published '
              'branch and adopted the sibling\'s generation rather than '
              'minting past it');
      expect(w.asked, isEmpty,
          reason: 'the rotation lever belongs to the startup sweep and to the '
              'conveyance of a content key. A call whose whole question is '
              'whether a peer can seal here must not spend an atSign\'s '
              'namespace key because of who won a race in its window');
    });

    test('the startup route still puts it, on the parameter\'s default',
        () async {
      final w = wired();
      expect(
          await w.seeding.ring.publishedAdvertisement(atSign, 'app_1.my_apps'),
          isNull,
          reason: 'the ring\'s cold answer, consumed so that this arm and the '
              'one above differ ONLY in the argument passed — both reach '
              'seedNamespace with the same generation published');

      await w.seeding.seedNamespace(atSign, 'app_1.my_apps');

      expect(w.asked, hasLength(1));
      expect(w.asked.single.namespace, 'app_1.my_apps',
          reason: 'the question really was put, about the namespace asked '
              'for — so the zero above is this route declining to put it and '
              'not a fixture that could never have recorded one');
    });

    test('seedNamespace refuses a namespace that can never hold a key',
        () async {
      final w = wired();

      await expectLater(w.seeding.seedNamespace(atSign, '__manage'),
          throwsA(isA<ArgumentError>()));

      expect(readsBy(w.seeding), 0,
          reason: 'refused from the argument alone, which is what lets '
              'ensureReachable answer notAuthorised without a round trip');
      expect(NskeySeeding.isSeedable('app_1.my_apps'), isTrue,
          reason: 'the control: an ordinary namespace is not refused, so the '
              'throw above is `__manage` and not a predicate that says no to '
              'everything');
    });
  });

  group('a revocation the revoker could not finish rotates at the next start',
      () {
    const ns = 'my_apps';
    final generation = NskeyAdvertisement.single(
      publicKey: Uint8List.fromList(List<int>.filled(1216, 7)),
      alg: SecretSharingAlgos.xWing,
      createdAt: DateTime.utc(2026, 1, 1),
    );
    final successor = NskeyAdvertisement.single(
      publicKey: Uint8List.fromList(List<int>.filled(1216, 11)),
      alg: SecretSharingAlgos.xWing,
      createdAt: DateTime.utc(2026, 5, 5),
    );

    /// Seeding whose namespace answer, published record and record stamp are
    /// all dictated. [revokedAt] is what the atServer reports for the
    /// namespace; [stamp] is what it reports for the advertisement record.
    ({
      NskeySeeding seeding,
      _RingRotating ring,
      FakeEnrollmentDirectory directory,
      List<NskeyRotationContext> asked,
    }) revocable({
      DateTime? revokedAt,
      DateTime? stamp,
      bool published = true,
      NskeyAdvertisement? current,
      bool unreadable = false,
      String? enrollmentId = 'enroll-a',
      bool policy = false,
    }) {
      final base = seeding(
          enrollmentId: enrollmentId,
          preferenceNamespace: ns,
          enrollmentNamespaces: {ns: 'rw'});
      final self = enrollmentId ?? 'primary';
      final directory = FakeEnrollmentDirectory()
        ..authorize(ns, self)
        ..seed(self, listedPackage);
      if (revokedAt != null) {
        directory.authorize(ns, 'enroll-b');
        directory.revoke('enroll-b', at: revokedAt);
      }
      if (unreadable) directory.unreadableNamespaces.add(ns);

      final sharing = MockSharing();
      when(() => sharing.directory).thenReturn(directory);
      when(() => sharing.enrollmentId).thenReturn(self);
      when(() => sharing.secretStore).thenReturn(SecretStore());
      when(() => sharing.pushSecretToNamespaceMembers(any(),
              excludeEnrollmentIds: any(named: 'excludeEnrollmentIds')))
          .thenAnswer((_) async => 1);

      final asked = <NskeyRotationContext>[];
      final ring = _RingRotating(
          base.atClient,
          published
              ? (advertisement: current ?? generation, updatedAt: stamp)
              : null,
          successor);
      return (
        seeding: NskeySeeding(
          atClient: base.atClient,
          ring: ring,
          sharing: sharing,
          privateFiling:
              _SeededFiling(keysIo: InMemoryAtKeysIo(), atSign: atSign),
          rotationPolicy: (context) {
            asked.add(context);
            return policy;
          },
        ),
        ring: ring,
        directory: directory,
        asked: asked,
      );
    }

    test('a revocation later than the generation replaces it, unasked',
        () async {
      final w = revocable(
          stamp: DateTime.utc(2026, 2, 1), revokedAt: DateTime.utc(2026, 3, 1));

      expect(await w.seeding.rotateIfRevoked(atSign, ns), isTrue);

      expect(w.ring.rotations, [ns]);
      expect(w.asked, isEmpty,
          reason: 'unconditional, and this fixture\'s policy answers NO: a '
              'revocation is an obligation, while the lever it would have '
              'asked governs discretionary rotation and its shipped default '
              'declines. Asking would leave the mechanism inert for everyone '
              'who has not opted in');
    });

    test('a rotation for a revocation is handed the generation it decided on',
        () async {
      final w = revocable(
          stamp: DateTime.utc(2026, 2, 1), revokedAt: DateTime.utc(2026, 3, 1));

      expect(await w.seeding.rotateIfRevoked(atSign, ns), isTrue);

      expect(w.ring.decidedOn.single, same(generation),
          reason: 'A rotation whose key was replaced while it waited stands '
              'down: the generation the revocation was judged against is the '
              'one the rotation stands down unless it still finds');
    });

    test(
        'a rotation the policy asks for is handed the generation it decided on',
        () async {
      final w = revocable(policy: true);

      expect(await w.seeding.rotateIfPolicyAsks(atSign, ns), isTrue);

      expect(w.asked.single.nskeyKid, generation.nskeyKid,
          reason: 'the control: the policy was asked about this generation');
      expect(w.ring.decidedOn.single, same(generation),
          reason: 'A rotation whose key was replaced while it waited stands '
              'down: the generation the policy said yes to is the one the '
              'rotation stands down unless it still finds');
    });

    test('a revocation the published generation already answers does not',
        () async {
      final w = revocable(
          stamp: DateTime.utc(2026, 4, 1), revokedAt: DateTime.utc(2026, 3, 1));

      expect(await w.seeding.rotateIfRevoked(atSign, ns), isFalse);
      expect(w.ring.rotations, isEmpty);
    });

    test('no revocation does not even read what is published', () async {
      final w = revocable();

      expect(await w.seeding.rotateIfRevoked(atSign, ns), isFalse);
      expect(w.ring.reads, 0,
          reason: 'the namespace answer is asked first and settles it, so the '
              'common case — nothing was ever revoked — costs one round trip '
              'rather than two');
      expect(w.directory.lastRevokedAtQueries, [ns],
          reason: 'and it really did ask, so the zero above is a short circuit '
              'rather than a fixture that asked nothing');
    });

    group('and a generation this keyfile records as owing a rotation', () {
      Future<void> owe(NskeySeeding seeding, NskeyAdvertisement owing) async {
        final filing = seeding.privateFiling!;
        await (filing.keysIo as InMemoryAtKeysIo).write(atSign, AtKeys());
        await filing.store(
            namespace: ns,
            nskeyKid: owing.nskeyKid,
            seed: NskeySeed(Uint8List.fromList(List<int>.filled(32, 3))));
        expect(
            await filing.markRotationOwed(
                ns, [owing.nskeyKid], DateTime.utc(2026, 3, 1)),
            isTrue);
      }

      test(
          'when its record stamp is later than the revocation, then it is '
          'rotated, unasked', () async {
        final w = revocable(
            stamp: DateTime.utc(2026, 4, 1),
            revokedAt: DateTime.utc(2026, 3, 1));
        await owe(w.seeding, generation);

        expect(await w.seeding.rotateIfRevoked(atSign, ns), isTrue);
        expect(w.ring.rotations, [ns],
            reason: 'the stamps alone say nothing is owed, which is the '
                'control below; the record is what rotates it');
        expect(w.asked, isEmpty);
      });

      test(
          'when its successor is what is published, then nothing more '
          'rotates', () async {
        final w = revocable(
            current: successor,
            stamp: DateTime.utc(2026, 4, 1),
            revokedAt: DateTime.utc(2026, 3, 1));
        await owe(w.seeding, generation);

        expect(await w.seeding.rotateIfRevoked(atSign, ns), isFalse);
        expect(w.ring.rotations, isEmpty,
            reason: 'the record belongs to the generation it was made for, '
                'and that one is no longer published');
      });
    });

    test('an unreadable namespace answer rotates nothing', () async {
      final w = revocable(unreadable: true, stamp: DateTime.utc(2026, 2, 1));

      expect(await w.seeding.rotateIfRevoked(atSign, ns), isFalse);
      expect(w.ring.rotations, isEmpty);
    });

    test('a record whose stamp cannot be read rotates anyway', () async {
      final w = revocable(stamp: null, revokedAt: DateTime.utc(2026, 3, 1));

      expect(await w.seeding.rotateIfRevoked(atSign, ns), isTrue);
      expect(w.ring.rotations, [ns]);
    });

    test('nothing published is a cold start rather than a rotation', () async {
      final w =
          revocable(published: false, revokedAt: DateTime.utc(2026, 3, 1));

      expect(await w.seeding.rotateIfRevoked(atSign, ns), isFalse);
      expect(w.ring.rotations, isEmpty,
          reason: 'the mint that follows produces a generation no earlier '
              'revocation can be later than, and rotating nothing is what a '
              'ring with nothing published refuses anyway');
    });

    for (final credential in [null, EnrollmentConstants.primaryEnrollmentId]) {
      test(
          'a client running as the atSign\'s own credential (${credential ?? 'no id'}) never asks',
          () async {
        final w = revocable(
            enrollmentId: credential,
            stamp: DateTime.utc(2026, 2, 1),
            revokedAt: DateTime.utc(2026, 3, 1));

        expect(await w.seeding.rotateIfRevoked(atSign, ns), isFalse);
        expect(w.directory.lastRevokedAtQueries, isEmpty);
        expect(w.ring.rotations, isEmpty);
      });
    }

    test('seed() rotates instead of seeding the namespace', () async {
      final w = revocable(
          stamp: DateTime.utc(2026, 2, 1), revokedAt: DateTime.utc(2026, 3, 1));

      expect(await w.seeding.seed(), {ns},
          reason: 'a namespace this start published fresh material for, which '
              'is what the returned set names');
      expect(w.ring.rotations, [ns]);
      expect(w.ring.reads, 1,
          reason: 'the rotation ends the namespace\'s turn: a second read '
              'would be seedNamespace running behind it, putting the policy a '
              'question about a generation minted seconds earlier');
    });
  });

  group('an add conveys only what it newly minted — UC-G2.6 c4', () {
    /// A substrate whose roster lists [enrollmentId] in [namespace] with a key
    /// package, which is what lets an add mint at all.
    Future<MockSharing> listing(String enrollmentId, String namespace) async {
      final kem = SecretSharingAlgos.kemFor(SecretSharingAlgos.xWing)!;
      final pair = await kem.keyPairFromSeed(kem.newSeed());
      final directory = FakeEnrollmentDirectory()
        ..authorize(namespace, enrollmentId)
        ..seed(
            enrollmentId,
            KeyPackage(
                enrollmentId: enrollmentId,
                createdAt: DateTime.utc(2026),
                keys: [
                  PackageKey.fromBytes(
                      use: SecretSharingAlgos.useEnc,
                      alg: SecretSharingAlgos.xWing,
                      pub: pair.publicKey)
                ]));
      final sharing = MockSharing();
      when(() => sharing.directory).thenReturn(directory);
      when(() => sharing.enrollmentId).thenReturn(enrollmentId);
      when(() => sharing.secretStore).thenReturn(SecretStore());
      when(() => sharing.pushSecretToNamespaceMembers(any(),
              excludeEnrollmentIds: any(named: 'excludeEnrollmentIds')))
          .thenAnswer((_) async => 0);
      return sharing;
    }

    Future<NskeyAdvertisement> advertisement(List<String> algos,
        {DateTime? createdAt}) async {
      final keys = <PackageKey>[];
      for (final algo in algos) {
        final kem = SecretSharingAlgos.kemFor(algo)!;
        final pair = await kem.keyPairFromSeed(kem.newSeed());
        keys.add(PackageKey.fromBytes(
            use: SecretSharingAlgos.useEnc, alg: algo, pub: pair.publicKey));
      }
      return NskeyAdvertisement(
          v: nskeyAdvertisementVersion,
          createdAt: createdAt ?? DateTime.now().toUtc(),
          keys: keys);
    }

    test('exactly the new kid, and not the one already there', () async {
      final current = await advertisement([SecretSharingAlgos.xWing]);
      final widened = NskeyAdvertisement(
          v: nskeyAdvertisementVersion,
          // An add joins the CURRENT generation, so createdAt is carried.
          createdAt: current.createdAt,
          keys: [
            ...current.keys,
            (await advertisement([SecretSharingAlgos.mlKem1024])).keys.single,
          ]);

      final base =
          seeding(enrollmentId: 'enroll-a', preferenceNamespace: 'my_apps');
      final filing =
          _CountingFiling(keysIo: InMemoryAtKeysIo(), atSign: atSign);
      await NskeySeeding(
        atClient: base.atClient,
        ring: _RingAdding(base.atClient, current, widened),
        sharing: await listing('enroll-a', 'my_apps'),
        privateFiling: filing,
      ).seedNamespace(atSign, 'my_apps');

      final newKid = widened.keys
          .firstWhere((k) => k.alg == SecretSharingAlgos.mlKem1024)
          .kid;
      expect(filing.readFor, [newKid],
          reason: 'ONE conveyance, for the kid this add minted. The other '
              'entry was in the generation before the add, so every '
              'authorised enrollment was conveyed it when it was minted — '
              're-sending it is work and noise, and the clause says neither '
              'more nor fewer');
    });

    test('and nothing at all when the add added nothing', () async {
      final current = await advertisement([SecretSharingAlgos.xWing]);
      final base =
          seeding(enrollmentId: 'enroll-a', preferenceNamespace: 'my_apps');
      final filing =
          _CountingFiling(keysIo: InMemoryAtKeysIo(), atSign: atSign);

      await NskeySeeding(
        atClient: base.atClient,
        ring: _RingAdding(base.atClient, current, current),
        sharing: await listing('enroll-a', 'my_apps'),
        privateFiling: filing,
      ).seedNamespace(atSign, 'my_apps');

      expect(filing.readFor, isEmpty,
          reason: 'an add that found nothing missing returns the generation '
              'unchanged, and conveying then would re-send what the fleet '
              'already holds');
    });
  });

  group(
      'Given an enrollment granted only read access to a namespace whose key '
      'is over a year old', () {
    const readOnly = 'buzz';
    const writable = 'wavi';

    /// A start of enrollment `enroll-r`, granted [readOnly] to read and
    /// [writable] to write, where both namespaces publish a generation 400
    /// days old and the policy is the yearly default. The atServer refuses
    /// the mint lock in [readOnly] as an unauthorised write and in [writable]
    /// as already held, so nothing is minted either way.
    ({NskeySeeding seeding, List<String> asked, List<String> lockTakes})
        started() {
      final atClient = MockAtClient();
      final secondary = MockRemoteSecondary();
      when(() => atClient.getCurrentAtSign()).thenReturn(atSign);
      when(() => atClient.enrollmentId).thenReturn('enroll-r');
      when(() => atClient.getPreferences()).thenReturn(AtClientPreference(
          keyEstablishmentAlgorithms: const [SecretSharingAlgos.xWing]));
      when(() => atClient.getRemoteSecondary()).thenReturn(secondary);
      final apkam = pkamKeyPairFor(atSign, 'enroll-r');
      when(() => atClient.atKeysIo).thenReturn(InMemoryAtKeysIo.holding(
          atSign,
          AtKeys.legacy(
              apkamPublicKey: apkam.atPublicKey.publicKey,
              apkamPrivateKey: apkam.atPrivateKey.privateKey,
              enrollmentId: 'enroll-r')));
      final service = MockEnrollmentService();
      when(() => atClient.enrollmentService).thenReturn(service);
      when(() => service.fetchEnrollmentRequests(
              enrollmentListParams: any(named: 'enrollmentListParams')))
          .thenAnswer((_) async => [
                Enrollment()
                  ..enrollmentId = 'enroll-r'
                  ..namespace = {writable: 'rw', readOnly: 'r'}
              ]);

      final lockTakes = <String>[];
      when(() => secondary.executeVerb(any())).thenAnswer((inv) async {
        final builder = inv.positionalArguments[0];
        if (builder is! UpdateVerbBuilder ||
            builder.atKey.key != '_nskeylock') {
          throw UnimplementedError(
              'this fixture answers the mint lock only, not $builder');
        }
        final namespace = builder.atKey.namespace!;
        lockTakes.add(namespace);
        if (namespace == readOnly) {
          throw AtLookUpException(
              'AT0009',
              'Connection with enrollment ID enroll-r is not authorized to '
                  'update key: ${builder.atKey}');
        }
        throw IllegalStateException('Immutable records may not be updated');
      });

      final sharing = MockSharing();
      when(() => sharing.directory).thenReturn(FakeEnrollmentDirectory()
        ..authorize(writable, 'enroll-r')
        ..seed('enroll-r', listedPackage));
      when(() => sharing.enrollmentId).thenReturn('enroll-r');
      when(() => sharing.secretStore).thenReturn(SecretStore());

      final asked = <String>[];
      return (
        seeding: NskeySeeding(
          atClient: atClient,
          ring: _RingAnswering(
              atClient,
              NskeyAdvertisement.single(
                publicKey: Uint8List.fromList(List<int>.filled(1216, 7)),
                alg: SecretSharingAlgos.xWing,
                createdAt:
                    DateTime.now().toUtc().subtract(const Duration(days: 400)),
              )),
          sharing: sharing,
          privateFiling:
              NskeyPrivateFiling(keysIo: InMemoryAtKeysIo(), atSign: atSign),
          rotationPolicy: (context) {
            asked.add(context.namespace);
            return rotateNskeyAfterOneYear(context);
          },
        ),
        asked: asked,
        lockTakes: lockTakes,
      );
    }

    test(
        'when it starts, then it neither asks the rotation policy nor tries to '
        'take the mint lock for that namespace', () async {
      final w = started();

      await w.seeding.seed();

      expect(w.asked, isNot(contains(readOnly)),
          reason: 'an enrollment that may only read $readOnly cannot write the '
              'successor it would be asking about, so the question is not put');
      expect(w.lockTakes, isNot(contains(readOnly)),
          reason: 'and no mint lock is attempted there: the atServer refuses '
              'the write at every start');
      expect(w.asked, [writable],
          reason: 'the control: in the same start the policy is asked about '
              'the namespace this enrollment may write, and answers yes, so '
              'the absence above is the read-only grant and not a fixture '
              'that never asks');
      expect(w.lockTakes, [writable],
          reason: 'and that yes reaches the mint lock, so the absence above is '
              'not a rotation that could never reach it');
    });
  });

  group(
      'Given enrollment E2 granted `app`, and @alice holding namespace keys '
      'for `app` and `chat.app`', () {
    const e2 = 'enroll-b';
    const e3 = 'enroll-c';
    final generation = NskeyAdvertisement.single(
      publicKey: Uint8List.fromList(List<int>.filled(1216, 7)),
      alg: SecretSharingAlgos.xWing,
      createdAt: DateTime.utc(2026, 1, 1),
    );
    final successor = NskeyAdvertisement.single(
      publicKey: Uint8List.fromList(List<int>.filled(1216, 11)),
      alg: SecretSharingAlgos.xWing,
      createdAt: DateTime.utc(2026, 5, 5),
    );

    test(
        'when E3, granted `app`, starts after the revocation, then it rotates '
        '`chat.app` as well as `app` where neither has moved since', () async {
      final base =
          seeding(enrollmentId: e3, enrollmentNamespaces: {'app': 'rw'});
      final directory = _GrantCoveringDirectory()
        ..listed = e3
        ..listedPackage = listedPackage
        ..revoked[e2] = (
          grants: const {'app': 'rw'},
          at: DateTime.utc(2026, 3, 1),
        );
      final sharing = MockSharing();
      when(() => sharing.directory).thenReturn(directory);
      when(() => sharing.enrollmentId).thenReturn(e3);
      when(() => sharing.secretStore).thenReturn(SecretStore());
      when(() => sharing.pushSecretToNamespaceMembers(any(),
              excludeEnrollmentIds: any(named: 'excludeEnrollmentIds')))
          .thenAnswer((_) async => 1);

      final io = InMemoryAtKeysIo();
      await io.write(atSign, AtKeys());
      final filing = _SeededFiling(keysIo: io, atSign: atSign);
      for (final namespace in ['app', 'chat.app', 'chatapp']) {
        expect(
            await filing.store(
                namespace: namespace,
                nskeyKid: 'held',
                seed: NskeySeed(Uint8List.fromList(List<int>.filled(32, 3)))),
            isTrue);
      }
      final ring = _RingRotating(
          base.atClient,
          (advertisement: generation, updatedAt: DateTime.utc(2026, 2, 1)),
          successor);

      final minted = await NskeySeeding(
        atClient: base.atClient,
        ring: ring,
        sharing: sharing,
        privateFiling: filing,
        rotationPolicy: (_) => false,
      ).seed();

      expect(ring.rotations, unorderedEquals(['app', 'chat.app']),
          reason: 'a grant on `app` covers `chat.app`, so the atServer reports '
              'E2\'s revocation for both, and both generations were stamped '
              'before it: each is rotated once');
      expect(minted, {'app', 'chat.app'});
      expect(directory.lastRevokedAtQueries, isNot(contains('chatapp')),
          reason: 'the control: `chatapp` ends in `app` without the dot, so '
              'the grant does not cover it and a key held there is not asked '
              'about — the walk above follows the grants, not every key held');
    });
  });
}

/// An [EnrollmentDirectory] that reports a revocation for every namespace the
/// revoked enrollment's grants give access to, as the atServer does: the
/// namespace itself, any namespace it is a dot-suffix of, and `*` where no
/// such grant applies.
class _GrantCoveringDirectory implements EnrollmentDirectory {
  /// The revoked enrollments, by id, with their grants and revocation moment.
  final Map<String, ({Map<String, String> grants, DateTime at})> revoked = {};

  /// Every namespace [lastRevokedAt] was asked about, in call order.
  final List<String> lastRevokedAtQueries = [];

  /// The enrollment every roster lists, with [listedPackage], so it may mint.
  String? listed;
  KeyPackage? listedPackage;

  @override
  Future<List<NamespaceMember>> listForNamespace(String namespace,
          {Set<String> excludeEnrollmentIds = const {}}) async =>
      [
        if (listed case final id?)
          NamespaceMember(
              enrollmentId: id, access: 'rw', keyPackage: listedPackage)
      ];

  @override
  Future<DateTime?> lastRevokedAt(String namespace) async {
    lastRevokedAtQueries.add(namespace);
    DateTime? latest;
    for (final revocation in revoked.values) {
      if (_accessIn(revocation.grants, namespace) == null) continue;
      if (latest == null || revocation.at.isAfter(latest)) {
        latest = revocation.at;
      }
    }
    return latest;
  }

  static String? _accessIn(Map<String, String> grants, String namespace) {
    for (final MapEntry(key: granted, value: access) in grants.entries) {
      if (granted == '*') continue;
      if (granted == namespace || namespace.endsWith('.$granted')) {
        return access;
      }
    }
    return grants['*'];
  }
}

/// A ring whose published generation and add-result are both dictated, so the
/// test decides exactly what [NskeySeeding] sees before and after the add.
class _RingAdding extends PublishedNskeyKeyRing {
  _RingAdding(super.atClient, this._current, this._widened);

  final NskeyAdvertisement _current;
  final NskeyAdvertisement _widened;

  @override
  Future<({NskeyAdvertisement advertisement, DateTime? updatedAt})?>
      publishedRecord(String owner, String namespace) async =>
          (advertisement: _current, updatedAt: null);

  @override
  List<String> missingKeyAlgorithms(NskeyAdvertisement current) =>
      _widened.keys.length > _current.keys.length ? ['missing'] : const [];

  @override
  Future<NskeyAdvertisement?> add(String namespace,
      {Future<void> Function(List<String> nskeyKids)? conveyFirst,
      Duration? lockTtl}) async {
    final before = {for (final key in _current.keys) key.kid};
    await conveyFirst?.call([
      for (final key in _widened.keys)
        if (!before.contains(key.kid)) key.kid
    ]);
    return _widened;
  }
}

/// Records which generation ids a conveyance was attempted for.
class _CountingFiling extends NskeyPrivateFiling {
  _CountingFiling({required super.keysIo, required super.atSign});

  final List<String> readFor = [];

  @override
  Future<NskeySeed?> readSeed(String namespace, String nskeyKid) async {
    readFor.add(nskeyKid);
    return null;
  }
}

/// A ring that answers nothing on its first read and an advertisement on every
/// read after it — a sibling enrollment publishing in the window between two
/// reads of the same namespace.
class _RingPublishingLate extends PublishedNskeyKeyRing {
  _RingPublishingLate(super.atClient, this._published);

  final NskeyAdvertisement _published;

  int reads = 0;

  @override
  Future<({NskeyAdvertisement advertisement, DateTime? updatedAt})?>
      publishedRecord(String owner, String namespace) async =>
          reads++ == 0 ? null : (advertisement: _published, updatedAt: null);

  @override
  Future<NskeyAdvertisement?> add(String namespace,
          {Future<void> Function(List<String> nskeyKids)? conveyFirst,
          Duration? lockTtl}) async =>
      null;
}

/// A ring that answers [_published] for every namespace, so a test can put the
/// rotation policy a question without a live atServer.
class _RingAnswering extends PublishedNskeyKeyRing {
  _RingAnswering(super.atClient, this._published);

  final NskeyAdvertisement? _published;

  @override
  Future<({NskeyAdvertisement advertisement, DateTime? updatedAt})?>
      publishedRecord(String owner, String namespace) async {
    final published = _published;
    return published == null
        ? null
        : (advertisement: published, updatedAt: null);
  }
}

/// A ring whose published record cannot be read, failing with [_failure].
class _RingUnreadable extends PublishedNskeyKeyRing {
  _RingUnreadable(super.atClient, this._failure);

  final Exception _failure;

  @override
  Future<({NskeyAdvertisement advertisement, DateTime? updatedAt})?>
      publishedRecord(String owner, String namespace) async => throw _failure;
}

/// A ring whose published record — generation and record stamp both — is
/// dictated, and whose rotate records the namespace rather than minting one.
class _RingRotating extends PublishedNskeyKeyRing {
  _RingRotating(super.atClient, this._record, this._successor);

  final ({NskeyAdvertisement advertisement, DateTime? updatedAt})? _record;
  final NskeyAdvertisement _successor;

  final List<String> rotations = [];

  /// The generation each rotation was handed as the one decided on.
  final List<NskeyAdvertisement?> decidedOn = [];

  int reads = 0;

  @override
  Future<({NskeyAdvertisement advertisement, DateTime? updatedAt})?>
      publishedRecord(String owner, String namespace) async {
    reads++;
    return _record;
  }

  @override
  Future<({NskeyAdvertisement rotated, NskeyAdvertisement superseded})> rotate(
      String namespace,
      {Future<void> Function(List<String> nskeyKids)? conveyFirst,
      NskeyAfterPublish? afterPublish,
      Duration? lockTtl,
      NskeyAdvertisement? decidedOn}) async {
    rotations.add(namespace);
    this.decidedOn.add(decidedOn);
    await conveyFirst?.call([for (final key in _successor.keys) key.kid]);
    return (rotated: _successor, superseded: _record!.advertisement);
  }
}

/// Filing that answers every seed read, so a dictated rotation can convey.
class _SeededFiling extends NskeyPrivateFiling {
  _SeededFiling({required super.keysIo, required super.atSign});

  @override
  Future<NskeySeed?> readSeed(String namespace, String nskeyKid) async =>
      NskeySeed(Uint8List.fromList(List<int>.filled(32, 9)));
}

class MockSharing extends Mock implements PairwiseSecretSharing {}
