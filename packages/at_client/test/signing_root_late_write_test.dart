/// Catalogue: features/at_client/signing_root_late_write.feature
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:at_auth/at_auth.dart';
import 'package:at_chops/at_chops.dart'
    show MlDsa65PureDartAlgo, SigningAlgoType;
import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart' show AtClientSecretSharing;
import 'package:at_client/src/client/pq_client_bootstrap.dart';
import 'package:at_client/src/client/pq_startup_gates.dart';
import 'package:at_client/src/client/remote_secondary.dart' show atExceptionOf;
import 'package:at_client/src/crypto/nskey/nskey_records.dart'
    show pqSigningRootMintLockRecordName;
import 'package:at_client/src/secret_sharing/pairwise_secret_sharing.dart'
    show PairwiseSecretSharing;
import 'package:at_client/src/secret_sharing/secret_store.dart' show Secret;
import 'package:at_client/src/service/enrollment_privilege_resolver.dart';
import 'package:at_client/src/service/enrollment_service_impl.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/link_fixtures.dart';
import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/remote_backed_client.dart';
import 'test_utils/test_keypairs.dart';

const _atSign = '@alice';
const _rootUri = 'public:${PqSigningRoot.recordName}$_atSign';
const _fullyPrivileged = {'*': 'rw', '__manage': 'rw'};
const _scoped = {'buzz': 'rw'};

/// The start-up steps that read, file, publish or sign with the root.
const _rootSteps = PqStartupGates(
  collectConveyedKeys: false,
  startEnvelopeListener: false,
  mintInUseSigningKeys: false,
  reconcileKeyPackage: false,
  seedNamespaceKeys: false,
  requestMissingPrivates: false,
  reconcileEnrollmentSnapshot: false,
  askOnReadMiss: false,
);

const _orders = [
  ['A', 'B', 'C'],
  ['A', 'C', 'B'],
  ['B', 'A', 'C'],
  ['B', 'C', 'A'],
  ['C', 'A', 'B'],
  ['C', 'B', 'A'],
];

/// How the atServer answers a root publish.
enum _Reply { success, none, refused }

/// A read that timed out after the command may have been sent, in the shape
/// [PqSigningRoot] receives it.
Object _noReply() {
  final cause = AtTimeoutException(
      'Waited for 30000 millis. No response after 2026-12-21 00:00:00.000');
  return atExceptionOf(AtLookUpException(
      AtLookUpExceptionUtil.getErrorCode(cause), cause.toString(),
      cause: cause));
}

Object _refused() => atExceptionOf(
    AtLookUpException.errorReply('AT0011', 'Internal server exception'));

String _kidOf(String record) =>
    apskSigningKeys(jsonDecode(record) as Map<String, dynamic>).single.kid;

/// The atServer the enrollments share. A root write that gets no reply is
/// held until [land] applies it; asks for the root private nobody could
/// answer wait in [unanswered].
class _AtServer {
  final Map<String, String> data = {};
  final Map<String, Metadata> meta = {};
  final Map<String, String> pending = {};
  final Map<String, Map<String, Object?>> approved = {};
  final List<_Enrollment> enrollments = [];
  final List<_Enrollment> unanswered = [];
  bool lockHeld = false;
  int rootWrites = 0;
  late final _Enrollment observer;

  _Enrollment operator [](String id) =>
      enrollments.firstWhere((e) => e.id == id);

  void land(String id) {
    final value = pending.remove(id);
    if (value != null) data[_rootUri] = value;
  }

  List<ApskSigningKey> get roots => data[_rootUri] == null
      ? const []
      : apskSigningKeys(jsonDecode(data[_rootUri]!) as Map<String, dynamic>);

  String? get activeRootKid =>
      roots.where((r) => r.offeredForNewOperations).firstOrNull?.kid;

  void advertise(List<({Uint8List pub, KeyEntryStatus status})> entries) {
    data[_rootUri] = jsonEncode(apskAdvertisement(keys: [
      for (final e in entries)
        ApskSigningKey.forPublicKey(
            alg: PqSigningRoot.rootKeyAlgo,
            pub: base64Encode(e.pub),
            status: e.status)
    ]));
  }

  /// Every key of every enrollment whose chain does not walk to the root the
  /// record advertises, as an observer reading public records sees it.
  Future<List<String>> unanchoredKeys() async {
    final chain = PqSigningChain(observer.client);
    final verifier = AtClientSecretSharing.forClient(observer.client);
    final broken = <String>[];
    for (final e in enrollments) {
      final record = await chain.readRecord(e.eid);
      if (record == null || record.keys.isEmpty) {
        broken.add('${e.id}: no keys');
        continue;
      }
      for (final key in record.keys) {
        final walk = await chain.walkFrom(verifier, record, key);
        if (walk.verdict != ChainVerdict.anchored) {
          broken.add('${e.id}/${key.kid}: ${walk.verdict.name} ${walk.reason}');
        }
      }
    }
    return broken;
  }

  /// The pull, modelled rather than run through request envelopes: a fully
  /// privileged enrollment that holds no root private after its start asks,
  /// and a started holder answers from the store its start primed, filed
  /// through [PqSigningRoot.file]; an ask nobody can answer yet is answered by
  /// the next holder to start.
  Future<void> pullsAfterStartOf(_Enrollment started) async {
    if (!started.fullyPrivileged) return;
    final primed = started.primed;
    if (primed != null) {
      for (final asker in unanswered.toList()) {
        if (await asker.root.file(_atSign, primed)) unanswered.remove(asker);
      }
    }
    if (await started.root.privateHalf(_atSign) != null) return;
    for (final holder in enrollments) {
      if (holder == started || !holder.fullyPrivileged) continue;
      final answer = holder.primed;
      if (answer != null && await started.root.file(_atSign, answer)) return;
    }
    unanswered.add(started);
  }
}

class _Enrollment {
  _Enrollment(this.id, this.server, {required this.fullyPrivileged}) {
    client = buildRemoteBackedMockClient(
        atSign: _atSign,
        enrollmentId: eid,
        remoteData: server.data,
        remoteMetadata: server.meta);
    final remote = client.getRemoteSecondary()!;
    when(() => remote.executeVerb(any(that: isA<UpdateVerbBuilder>())))
        .thenAnswer(_update);
    when(() => remote.executeCommand(any(that: startsWith('enroll:listns')),
        auth: any(named: 'auth'))).thenAnswer((_) async => 'data:[]');
    final service = EnrollmentServiceImpl(client, AtEnrollment.create());
    when(() => client.enrollmentService).thenReturn(service);
    privilege = EnrollmentRecordPrivilegeResolver(client,
        listEnrollments: service.fetchEnrollmentRequests);
  }

  final String id;
  final _AtServer server;
  final bool fullyPrivileged;
  late final MockAtClient client;
  late final EnrollmentRecordPrivilegeResolver privilege;
  _Reply reply = _Reply.success;
  Completer<void>? sent;
  Completer<void>? holdReply;
  String? lastRootWrite;
  PqClientBootstrap? lastStart;

  String get eid => 'enroll-${id.toLowerCase()}';

  WrittenAtKeysIo get keysIo => client.atKeysIo! as WrittenAtKeysIo;

  PqSigningRoot get root => PqSigningRoot(client,
      keysIo: keysIo, fullyPrivilegedRoster: () async => const []);

  /// The root private this enrollment's last start primed for answering pulls.
  Secret? get primed => lastStart?.sharing.secretStore
      .getSecret('wavi', PqSigningRoot.secretName);

  Future<String> _update(Invocation inv) async {
    final builder = inv.positionalArguments[0] as UpdateVerbBuilder;
    if (builder.atKey.key == pqSigningRootMintLockRecordName) {
      if (server.lockHeld) {
        throw AtException('Immutable records may not be updated');
      }
      server.lockHeld = true;
      return 'data:1';
    }
    if (builder.atKey.key != PqSigningRoot.recordName) return 'data:1';
    server.rootWrites++;
    lastRootWrite = builder.value as String;
    switch (reply) {
      case _Reply.success:
        server.data[_rootUri] = builder.value as String;
        return 'data:1';
      case _Reply.none:
        server.pending[id] = builder.value as String;
        sent?.complete();
        final hold = holdReply;
        if (hold != null) await hold.future;
        throw _noReply();
      case _Reply.refused:
        throw _refused();
    }
  }

  /// A start of this enrollment's client, the mint lock having expired since
  /// anything took it.
  Future<void> start() async {
    server.lockHeld = false;
    final bootstrap = PqClientBootstrap(client,
        keysIo: keysIo,
        privilege: privilege,
        sweepUnanchoredEnrollments: () =>
            EnrollmentServiceImpl(client, AtEnrollment.create())
                .sweepUnanchoredEnrollments(),
        gates: _rootSteps);
    await bootstrap.startup();
    lastStart = bootstrap;
    await server.pullsAfterStartOf(this);
  }

  /// Mints and publishes this enrollment's own root, then links every other
  /// enrollment's keys under it.
  Future<void> mintsAndLinks() async {
    server.lockHeld = false;
    expect(await root.mintIfAbsent(isFullyPrivileged: true), isNotNull,
        reason: 'the premise: $id publishes its own root');
    await EnrollmentServiceImpl(client, AtEnrollment.create())
        .sweepUnanchoredEnrollments();
  }

  /// The kid a root link this enrollment signs names, or null when it signs
  /// no root link.
  Future<String?> rootLinkKid() async {
    final voucher = await PqSigningChain(client).voucher(
        AtClientSecretSharing.forClient(client),
        isFullyPrivileged: privilege.isFullyPrivileged,
        keysIo: keysIo);
    if (voucher == null || !voucher.isRoot) return null;
    final link = await voucher.sign({
      'v': PqSigningChain.linkVersion,
      'enrollmentId': eid,
      'kid': 'probe-$id',
      'alg': 'mldsa65',
      'pub': 'probe',
    });
    return link[PqSigningChain.rootLinkKidField] as String?;
  }

  /// The kids of the root public halves this keyfile files beside an active
  /// root private.
  Future<Set<String>> activeRootKids() async {
    final keys = await keysIo.read(_atSign);
    return {
      for (final m in keys.atSignKeys)
        if (AtKeys.isRoleKeyId(m.keyId, PqSigningRoot.keyIdRole) &&
            m.role == CryptographicMaterialRole.publicVerification &&
            keys
                    .getAtSignKey(
                        m.keyId, CryptographicMaterialRole.privateSigning)
                    ?.status ==
                CryptographicMaterialStatus.active)
          publicKeyKid(Uint8List.fromList(m.bytes.bytes))
    };
  }

  /// How many root privates this keyfile holds, whatever their status.
  Future<int> rootPrivateCount() async => (await keysIo.read(_atSign))
      .atSignKeys
      .where((m) =>
          AtKeys.isRoleKeyId(m.keyId, PqSigningRoot.keyIdRole) &&
          m.role == CryptographicMaterialRole.privateSigning)
      .length;

  /// Files [pair] in a fresh root slot and marks it [status].
  Future<void> holdRoot(({Uint8List publicKey, Uint8List secretKey}) pair,
      {required CryptographicMaterialStatus status, bool public = true}) async {
    await keysIo.update(_atSign.toAtsign(), (keys) {
      final slot =
          '${PqSigningRoot.keyIdPrefixFor(PqSigningRoot.rootKeyAlgoToken)}'
          '${keys.nextAtSignGeneration(PqSigningRoot.keyIdRole, PqSigningRoot.rootKeyAlgoToken)}';
      final createdAt = DateTime.now().toUtc();
      keys.addKey(CryptographicMaterial(
          keyId: slot,
          role: CryptographicMaterialRole.privateSigning,
          algorithm: PqSigningRoot.rootKeyAlgoToken,
          bytes: AtBytes(pair.secretKey),
          createdAt: createdAt));
      if (public) {
        keys.addKey(CryptographicMaterial(
            keyId: slot,
            role: CryptographicMaterialRole.publicVerification,
            algorithm: PqSigningRoot.rootKeyAlgoToken,
            bytes: AtBytes(pair.publicKey),
            createdAt: createdAt));
      }
      if (status != CryptographicMaterialStatus.active) {
        keys.retireAtSignKey(slot, to: status);
      }
      return true;
    });
  }

  /// The status of every root private this keyfile holds with [private]'s
  /// bytes.
  Future<List<CryptographicMaterialStatus>> statusesOf(
          Uint8List private) async =>
      [
        for (final m in (await keysIo.read(_atSign)).atSignKeys)
          if (m.role == CryptographicMaterialRole.privateSigning &&
              _same(m.bytes.bytes, private))
            m.status
      ];
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// An atSign whose enrollments are named by [ids]: `C` is not fully
/// privileged, every other one is. Each holds an ML-DSA-65 client data signing
/// key and advertises it, and no root is published.
Future<_AtServer> _atSignWith(List<String> ids) async {
  final server = _AtServer();
  for (final id in ids) {
    server.enrollments.add(_Enrollment(id, server, fullyPrivileged: id != 'C'));
  }
  server.observer = _Enrollment('O', server, fullyPrivileged: false);
  for (final e in server.enrollments) {
    await withSigningKey(e.client, alg: SigningAlgoType.mldsa65);
    server.approved[e.eid] = {
      'appName': 'buzz',
      'deviceName': e.id,
      'namespace': e.fullyPrivileged ? _fullyPrivileged : _scoped,
      'apkamPublicKey': pkamKeyPairFor(_atSign, e.eid).atPublicKey.publicKey,
    };
  }
  final listed = 'data:${jsonEncode({
        for (final entry in server.approved.entries)
          '${entry.key}.new.enrollments.__manage$_atSign': {
            'status': 'approved',
            ...entry.value,
          }
      })}';
  for (final e in [...server.enrollments, server.observer]) {
    final remote = e.client.getRemoteSecondary()!;
    when(() => remote.executeCommand(
        any(
            that: allOf(
                startsWith('enroll:list'), isNot(startsWith('enroll:listns')))),
        auth: any(named: 'auth'))).thenAnswer((_) async => listed);
  }
  return server;
}

/// Records the root private requests a client sends, sending none.
class _RecordingSharing extends Fake implements PairwiseSecretSharing {
  final List<String> requests = [];

  @override
  Future<int> requestSecretsFromNamespace(
    String namespace, {
    List<String>? names,
    String? namePrefix,
    Set<String> excludeEnrollmentIds = const {},
  }) async {
    requests.add(namespace);
    return 1;
  }
}

void main() {
  final logs = RecordedLogs();

  /// How many warnings so far say a root private was filed again.
  int filedAgain() =>
      logs.at('WARNING').where((m) => m.startsWith('Filed again')).length;

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(AtKey());
    registerFallbackValue(FakeUpdateVerbBuilder());
  });

  test('A publish with no reply that lands later is adopted at the next start',
      () async {
    final s = await _atSignWith(['A']);
    final a = s['A'];
    a.reply = _Reply.none;

    expect(await a.root.mintIfAbsent(isFullyPrivileged: true), isNull,
        reason: 'the premise: the publish got no reply');
    expect(s.roots, isEmpty,
        reason: 'the premise: reading the record back finds no root');
    final minted = _kidOf(s.pending['A']!);
    s.land('A');
    a.reply = _Reply.success;
    await a.start();

    expect(await a.rootLinkKid(), minted,
        reason: 'the record advertises the root this client minted, so this '
            'client holds its private and signs root links with it');
    final held = await a.root.privateHalf(_atSign);
    expect(held, isNotNull);
    expect(a.primed?.value, base64Encode(held!),
        reason: 'the start primes the private for answering the atSign\'s '
            'other fully privileged enrollments');
  });

  test(
      'A publish with no reply that never lands is published again at the '
      'next start', () async {
    final s = await _atSignWith(['A']);
    final a = s['A'];
    a.reply = _Reply.none;
    expect(await a.root.mintIfAbsent(isFullyPrivileged: true), isNull);
    final kept = _kidOf(s.pending.remove('A')!);
    a.reply = _Reply.success;

    await a.start();

    expect(s.activeRootKid, kept,
        reason: 'the start publishes the root it kept, not a fresh one');
    expect(await a.rootPrivateCount(), 1, reason: 'nothing new is minted');
    expect(await a.rootLinkKid(), kept);
  });

  for (final (title, readBackSeesB) in [
    (
      'A late write over another client\'s root ends with every enrollment on '
          'the advertised root',
      false
    ),
    (
      'A client that saw another root sets its pair aside until the record '
          'decides',
      true
    ),
  ]) {
    test(title, () async {
      for (final order in _orders) {
        final s = await _atSignWith(['A', 'B', 'C']);
        final (a, b) = (s['A'], s['B']);
        a.reply = _Reply.none;
        if (readBackSeesB) {
          a.sent = Completer<void>();
          a.holdReply = Completer<void>();
          final aMint = a.root.mintIfAbsent(isFullyPrivileged: true);
          await a.sent!.future;
          await b.mintsAndLinks();
          a.holdReply!.complete();
          expect(await aMint, isNull);
          expect(await a.root.privateHalf(_atSign), isNull,
              reason: 'the premise: A\'s read-back found B\'s root');
        } else {
          expect(await a.root.mintIfAbsent(isFullyPrivileged: true), isNull);
          await b.mintsAndLinks();
        }
        final rootA = _kidOf(s.pending['A']!);
        final rootB = s.activeRootKid;
        expect(await s.unanchoredKeys(), isEmpty,
            reason: 'the premise: B linked every key under its own root');
        a.reply = _Reply.success;
        s.land('A');
        expect(s.activeRootKid, rootA);

        for (final id in order) {
          await s[id].start();
        }

        final started = order.join(', ');
        expect(await a.rootLinkKid(), rootA,
            reason: 'started $started: A signs root links with A\'s root');
        expect(await b.rootLinkKid(), rootA,
            reason: 'started $started: B signs root links with A\'s root, '
                'its private having reached B by the modelled pull between '
                'enrollments');
        expect(await b.activeRootKids(), isNot(contains(rootB)),
            reason: 'started $started: B no longer holds its own root as '
                'active');
        expect(await s.unanchoredKeys(), isEmpty,
            reason: 'started $started: every key walks to A\'s root, with the '
                'pull between enrollments modelled');
      }
    });
  }

  test(
      'A late write over another client\'s root ends with every enrollment on '
      'the advertised root: B\'s private reaches A before A\'s write lands',
      () async {
    final s = await _atSignWith(['A', 'B']);
    final (a, b) = (s['A'], s['B']);
    final aPackage = await AtClientSecretSharing.forClient(a.client).register();
    await AtClientSecretSharing.forClient(b.client).register();
    a.reply = _Reply.none;
    await a.start();
    final rootA = _kidOf(s.pending['A']!);
    final keptA = (await a.root.privateHalf(_atSign))!;
    expect(await a.statusesOf(keptA), [CryptographicMaterialStatus.active],
        reason: 'the premise: A\'s publish got no reply and A keeps its pair');

    s.lockHeld = false;
    expect(
        await PqSigningRoot(b.client,
                keysIo: b.keysIo, fullyPrivilegedRoster: () async => [aPackage])
            .mintIfAbsent(isFullyPrivileged: true),
        isNotNull,
        reason: 'the premise: B publishes its own root and pushes its private '
            'to A');
    expect(await AtClientSecretSharing.forClient(a.client).sweepOnce(),
        greaterThan(0),
        reason: 'the premise: A, still running, sweeps the envelope B pushed');
    expect(await a.statusesOf(keptA), [CryptographicMaterialStatus.retired],
        reason: 'the premise: filing B\'s private marks A\'s pair retired');

    s.land('A');
    a.reply = _Reply.success;
    await a.start();

    expect(await a.rootLinkKid(), rootA,
        reason: 'the record lists A\'s root as active, so A files its retired '
            'pair again and signs root links with it');
  });

  test(
      'A root private the record advertises is adopted again, even when no '
      'active root private is held', () async {
    for (final namespace in ['wavi', null]) {
      final named = namespace == null ? 'no namespace' : 'namespace $namespace';
      final s = await _atSignWith(['A']);
      final a = s['A'];
      a.client.getPreferences().namespace = namespace;
      final pair = await MlDsa65PureDartAlgo().generateKeyPair();
      await a.holdRoot(pair, status: CryptographicMaterialStatus.dead);
      s.advertise([(pub: pair.publicKey, status: KeyEntryStatus.active)]);
      expect(await a.root.privateHalf(_atSign), isNull,
          reason: 'the premise: no active root private is held');
      final warnedBefore = filedAgain();

      await a.start();

      expect(await a.statusesOf(pair.secretKey),
          contains(CryptographicMaterialStatus.active),
          reason: 'with $named, the record lists it as active, so the keyfile '
              'files it again');
      expect(await a.rootLinkKid(), s.activeRootKid, reason: 'with $named');
      expect(filedAgain(), warnedBefore + 1,
          reason: 'with $named, the start says it filed the private again');

      final held = await a.statusesOf(pair.secretKey);
      await a.start();

      expect(await a.statusesOf(pair.secretKey), held,
          reason: 'with $named, a later start files nothing again');
      expect(await a.root.reconcileHeldPrivate(_atSign), isFalse,
          reason: 'with $named, and reconciling reports no change');
      expect(filedAgain(), warnedBefore + 1,
          reason: 'with $named, and says nothing about filing again');
    }
  });

  test(
      'A root private the record does not list as active is never adopted '
      'again', () async {
    for (final listed in ['as retired', 'not at all']) {
      final s = await _atSignWith(['A']);
      final a = s['A'];
      final dead = await MlDsa65PureDartAlgo().generateKeyPair();
      final active = await MlDsa65PureDartAlgo().generateKeyPair();
      await a.holdRoot(dead, status: CryptographicMaterialStatus.dead);
      s.advertise([
        (pub: active.publicKey, status: KeyEntryStatus.active),
        if (listed == 'as retired')
          (pub: dead.publicKey, status: KeyEntryStatus.retired),
      ]);

      await a.start();

      expect(await a.statusesOf(dead.secretKey),
          [CryptographicMaterialStatus.dead],
          reason: 'the record lists it $listed, so it stays dead');
      expect(await a.root.signingKey(_atSign), isNull,
          reason: 'listed $listed: the client signs with no root');
    }
  });

  test('A client never signs with a root the record does not advertise',
      () async {
    for (final (given, filedPublic, listedRetired) in [
      ('its public half filed beside it', true, false),
      ('no public half filed beside it', false, false),
      ('the record listing it as retired', true, true),
    ]) {
      final s = await _atSignWith(['A']);
      final a = s['A'];
      final held = await MlDsa65PureDartAlgo().generateKeyPair();
      final advertised = await MlDsa65PureDartAlgo().generateKeyPair();
      await a.holdRoot(held,
          status: CryptographicMaterialStatus.active, public: filedPublic);
      s.advertise([
        (pub: advertised.publicKey, status: KeyEntryStatus.active),
        if (listedRetired)
          (pub: held.publicKey, status: KeyEntryStatus.retired),
      ]);

      expect(await a.root.signingKey(_atSign), isNull,
          reason: 'with $given, the held private matches no active entry');
    }
  });

  test('A client that cannot read the record signs with no root', () async {
    for (final (cause, breakRead) in [
      (
        'a record that is not valid JSON',
        (_AtServer s, _Enrollment a) => s.data[_rootUri] = '{"keys": ['
      ),
      (
        'a read that gets no reply',
        (_AtServer s, _Enrollment a) => when(() => a.client.get(
                any(that: predicate((k) => '$k' == _rootUri)),
                getRequestOptions: any(named: 'getRequestOptions')))
            .thenThrow(_noReply())
      ),
    ]) {
      final s = await _atSignWith(['A']);
      final a = s['A'];
      final pair = await MlDsa65PureDartAlgo().generateKeyPair();
      await a.holdRoot(pair, status: CryptographicMaterialStatus.active);
      s.advertise([(pub: pair.publicKey, status: KeyEntryStatus.active)]);
      breakRead(s, a);
      await expectLater(
          PqSigningRoot.publishedRoots(a.client, _atSign), throwsA(anything),
          reason: 'the premise: with $cause, reading the record fails');

      expect(await a.root.signingKey(_atSign), isNull,
          reason: 'with $cause, nothing is signed with the root until the '
              'record can be read');
      final asks = _RecordingSharing();
      expect(
          await a.root.requestPrivateIfAbsent(
              isFullyPrivileged: () async => true,
              sharing: asks,
              namespace: 'wavi'),
          0);
      expect(asks.requests, isEmpty,
          reason: 'with $cause, the client still holds the root private, so '
              'it asks no other enrollment for it');
    }
  });

  test(
      'A publish the atServer refuses is tried again with the same pair '
      '(control)', () async {
    final s = await _atSignWith(['A']);
    final a = s['A'];
    a.reply = _Reply.refused;
    expect(await a.root.mintIfAbsent(isFullyPrivileged: true), isNull);
    final tried = _kidOf(a.lastRootWrite!);
    a.reply = _Reply.success;

    await a.start();

    expect(s.activeRootKid, tried,
        reason: 'the start publishes the pair it kept, not a fresh one');
    expect(await a.rootPrivateCount(), 1, reason: 'nothing new is minted');
  });

  test('A publish that succeeds is used at once (control)', () async {
    final s = await _atSignWith(['A', 'B']);
    final (a, b) = (s['A'], s['B']);
    await AtClientSecretSharing.forClient(a.client).register();
    final bSharing = AtClientSecretSharing.forClient(b.client);
    final bPackage = await bSharing.register();

    final minted = await PqSigningRoot(a.client,
            keysIo: a.keysIo, fullyPrivilegedRoster: () async => [bPackage])
        .mintIfAbsent(isFullyPrivileged: true);

    expect(minted, isNotNull);
    expect(await a.rootLinkKid(), s.activeRootKid);
    expect(await bSharing.sweepOnce(), greaterThan(0));
    expect(
        bSharing.secretStore.getSecret('wavi', PqSigningRoot.secretName)?.value,
        base64Encode((await a.root.privateHalf(_atSign))!),
        reason: 'the other fully privileged enrollment is sent the private');
  });

  test('Two clients that mint together publish one root (control)', () async {
    final s = await _atSignWith(['A', 'B']);
    final (a, b) = (s['A'], s['B']);

    await Future.wait([
      a.root.mintIfAbsent(isFullyPrivileged: true),
      b.root.mintIfAbsent(isFullyPrivileged: true),
    ]);
    await a.start();
    await b.start();

    expect(s.rootWrites, 1, reason: 'exactly one root is published');
    expect(await a.rootLinkKid(), s.activeRootKid);
    expect(await b.rootLinkKid(), s.activeRootKid);
  });
}
