import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/pq_startup_gates.dart';
import 'package:test/test.dart';

import 'test_utils/fake_at_server.dart';
import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/mocks.dart';

/// An in-memory store that records when its backend is closed.
class _RecordingStorage extends InMemoryAtClientStorage {
  _RecordingStorage(String atSign)
      : super(atSign: atSign, closedByClient: true);

  bool closed = false;

  @override
  Future<void> closeBackend() async {
    closed = true;
    await super.closeBackend();
  }
}

/// Catalogue: features/at_client/two_builds_one_principal.feature
void main() {
  const me = '@alice';

  test('Two builds for one principal started together leave one live client',
      () async {
    final server = FakeAtServer(atSign: me);
    final atKeysIo = await keyfileHolding(me,
        encryptionKeyPair: RsaKeyPair.generate(),
        selfEncryptionKey: AESKey.generate(32).key);
    final stores = [_RecordingStorage(me), _RecordingStorage(me)];
    final lookUps = [
      for (var i = 0; i < 2; i++)
        server.lookUps(
            atSign: me,
            rootDomain: AtRootDomain('127.0.0.1', 64),
            authenticator: null,
            secondaryAddressFinder: server.addressFinder)
    ];
    for (final lookUp in lookUps) {
      await lookUp.executeCommand('noop:0\n');
    }
    expect(server.sockets.map((s) => s.isOpen), [true, true],
        reason: 'the control: each build is handed a connected lookup');
    Future<Object> build(int i) => buildAtClient(
            atSign: me,
            namespace: 'wavi',
            preference: AtClientPreference(
                posture: PqPosture.legacy,
                pqStartupGates: const PqStartupGates.inert())
              ..namespace = 'wavi'
              ..rootDomain = '127.0.0.1'
              ..monitorAutoStart = false,
            secondaryAddressFinder: server.addressFinder,
            atKeysIo: atKeysIo,
            atLookUp: lookUps[i],
            lookUps: server.lookUps,
            storage: stores[i],
            syncServiceBuilder: (_) => MockSyncService())
        .then<Object>((client) => client, onError: (Object e) => e);
    addTearDown(() async {
      for (final client in AtClientImpl.atClientInstanceMap.values.toList()) {
        await (client as AtClient).stop();
      }
      AtClientImpl.atClientInstanceMap.clear();
    });

    final outcomes = await Future.wait([build(0), build(1)]);

    final built = outcomes.whereType<AtClient>().toList();
    final refused = outcomes.whereType<StateError>().toList();
    expect(built, hasLength(1), reason: 'one build returns its client');
    expect(refused, hasLength(1), reason: 'the other build is refused');
    expect(refused.single.message, contains('is already live'));
    final won = outcomes.indexOf(built.single);
    final lost = outcomes.indexOf(refused.single);
    final winner = stores[won];
    final loser = stores[lost];
    expect(built.single.isStopped, isFalse,
        reason: 'the client returned is live');
    expect(AtClientImpl.atClientInstanceMap.values, [same(built.single)],
        reason: 'the one client filed is the one returned');
    expect(winner.isHeldBy(built.single), isTrue,
        reason: 'the control: the returned client holds its own storage');
    expect(winner.closed, isFalse);
    expect(loser.closed, isTrue,
        reason: 'the refused build released and closed its storage');
    expect(AtClientImpl.liveClientOn(loser.location), isNull,
        reason: 'no live client holds the refused build\'s storage');
    expect(server.sockets[lost].isOpen, isFalse,
        reason: 'the refused build closed its connection');
    expect(server.sockets[won].isOpen, isTrue,
        reason: 'the control: the returned client keeps its connection');
  });
}
