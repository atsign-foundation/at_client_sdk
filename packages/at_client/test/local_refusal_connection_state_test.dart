import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/pq_startup_gates.dart';
import 'package:test/test.dart';

import 'test_utils/fake_at_server.dart';
import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/mocks.dart';

/// Catalogue: features/at_client/local_refusal_connection_state.feature
void main() {
  const me = '@alice';

  test(
      'A remote call refused before anything is sent leaves the connection '
      'state as it was', () async {
    final server = FakeAtServer(atSign: me)..refuseConnects = 1 << 30;
    final client = await buildAtClient(
        atSign: me,
        namespace: 'wavi',
        preference: AtClientPreference(
            posture: PqPosture.legacy,
            pqStartupGates: const PqStartupGates.inert())
          ..namespace = 'wavi'
          ..rootDomain = '127.0.0.1'
          ..monitorAutoStart = false,
        secondaryAddressFinder: server.addressFinder,
        atKeysIo: await keyfileHolding(me,
            encryptionKeyPair: RsaKeyPair.generate(),
            selfEncryptionKey: AESKey.generate(32).key),
        lookUps: server.lookUps,
        storage: InMemoryAtClientStorage(atSign: me, closedByClient: true),
        syncServiceBuilder: (_) => MockSyncService()) as AtClientImpl;
    addTearDown(() async {
      await client.stop();
      AtClientImpl.atClientInstanceMap.clear();
    });
    await client.pqBootstrap?.startupComplete;
    final changes = <AtConnectionState>[];
    client.connection.changes.listen(changes.add);
    final before = client.connection.current;
    expect(before.isOffline, isTrue,
        reason: 'the control: this client has not reached its atServer');
    expect(await client.hasBeenOnline(), isFalse,
        reason: 'the control: no marker is stored yet');

    final thrown = await client
        .delete(
            AtKey()
              ..key = 'pho\nne'
              ..namespace = 'wavi'
              ..sharedBy = me,
            deleteRequestOptions: DeleteRequestOptions()
              ..useRemoteAtServer = true)
        .then<Object?>((_) => null, onError: (Object e) => e);
    await pumpEventQueue();

    expect(thrown, isNotNull,
        reason: 'the control: the call is refused for its line feed');
    expect(server.connectCount, 0,
        reason: 'the control: nothing was sent, and no connection was made');
    expect(client.connection.current.outcome, before.outcome,
        reason: 'the connection state is unchanged');
    expect(changes.where((s) => s.outcome == AtConnectionOutcome.online),
        isEmpty,
        reason: 'the client is never reported online');
    expect(await client.hasBeenOnline(), isFalse,
        reason: 'no "has been online" marker is stored');
  });
}
