import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/src/service/sync_service_impl.dart';
import 'package:at_functional_test/src/config_util.dart';
import 'package:at_functional_test/src/sync_progress_listener.dart';
import 'package:at_functional_test/src/sync_service.dart';
import 'package:test/test.dart';

import 'test_utils.dart';

/// A record's times, against a real atServer: sync pushes the ones the device
/// stored, and pulling the write back changes none of them.
void main() {
  TestUtils.isolateStorage('sync_carries_times_test');
  final runId = DateTime.now().microsecondsSinceEpoch;
  const namespace = 'wavi';
  const lifetime = Duration(hours: 1);
  const startDelay = Duration(seconds: 2);
  late String atSign;
  late AtClient client;

  Future<void> sync(String label) => FunctionalTestSyncService.getInstance()
      .syncData(syncSvc: client.syncService, label: label);

  setUpAll(() async {
    atSign = ConfigUtil.getYaml()['atSign']['firstAtSign'];
    client = (await TestUtils.initAtClient(atSign, namespace,
            posture: PqPosture.legacy))
        .atClient;
    await sync('setUp');
  });

  AtKey selfKey(String name) =>
      AtKey.self('$name$runId', namespace: namespace, sharedBy: atSign).build();

  AtKey timedKey(String name) => selfKey(name)
    ..metadata.ttl = lifetime.inMilliseconds
    ..metadata.ttb = startDelay.inMilliseconds;

  void deleteAfterwards(String name) => addTearDown(() async {
        await client.delete(selfKey(name));
        await sync('delete $name');
      });

  int? millis(Object? time) => switch (time) {
        null => null,
        DateTime() => time.millisecondsSinceEpoch,
        _ => DateTime.parse(time as String).millisecondsSinceEpoch,
      };

  /// The four times local storage holds for [key].
  Future<Map<String, int?>> onDevice(AtKey key) async {
    final held = (await client.getLocalSecondary()!.keyStore!.getMeta('$key'))!;
    return {
      'createdAt': millis(held.createdAt),
      'updatedAt': millis(held.updatedAt),
      'availableAt': millis(held.availableAt),
      'expiresAt': millis(held.expiresAt),
    };
  }

  /// The four times the atServer answers for [key].
  Future<Map<String, int?>> onAtServer(AtKey key) async {
    final answer = await client
        .getRemoteSecondary()!
        .executeCommand('llookup:meta:$key\n', auth: true);
    final held = jsonDecode(answer!.replaceFirst('data:', '')) as Map;
    return {
      for (final time in ['createdAt', 'updatedAt', 'availableAt', 'expiresAt'])
        time: millis(held[time]),
    };
  }

  /// Puts [name] with a lifetime and a start delay while no sync service is
  /// running, waits past the start, then starts one and answers the times the
  /// device stored before it ran.
  Future<Map<String, int?>> putAndLetItWait(String name,
      {SyncProgressListener? listener}) async {
    await (client.syncService as SyncServiceImpl).close();
    final Map<String, int?> written;
    try {
      await client.put(timedKey(name), 'the value');
      written = await onDevice(selfKey(name));
      await Future<void>.delayed(startDelay + const Duration(seconds: 1));
    } finally {
      client.syncService = await SyncServiceImpl.create(client);
      if (listener != null) client.syncService.addProgressListener(listener);
    }
    return written;
  }

  test(
      'A write that waited to sync reaches the atServer with the times it was '
      'given', () async {
    deleteAfterwards('waited');

    final written = await putAndLetItWait('waited');
    expect(written.values, everyElement(isNotNull),
        reason: 'the premise: the device stored all four times');
    await sync('push');

    expect(await onAtServer(selfKey('waited')), written);
  });

  test('A device\'s own write is unchanged by its pull-back', () async {
    deleteAfterwards('pulledback');
    final key = selfKey('pulledback');
    final deleted = <DataEvent>[];
    final events = client.dataEvents.listen((event) {
      if (event is DataDeleted && '${event.key}' == '$key') deleted.add(event);
    });
    addTearDown(events.cancel);
    final progress = MySyncProgressListener(true);
    final pulled = <KeyInfo>[];
    progress.streamController.stream.listen((round) => pulled.addAll([
          for (final info in round.keyInfoList ?? <KeyInfo>[])
            if (info.syncDirection == SyncDirection.remoteToLocal &&
                info.key == '$key')
              info
        ]));

    final written = await putAndLetItWait('pulledback', listener: progress);
    await sync('push');
    for (var round = 0; round < 2 && pulled.isEmpty; round++) {
      await sync('pull back $round');
    }
    await client.pendingEmissions;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    client.syncService.removeProgressListener(progress);

    expect(pulled, isNotEmpty,
        reason: 'the premise: the device pulled its own write back');
    expect(await onDevice(key), written);
    expect((await client.get(selfKey('pulledback'))).value, 'the value');
    expect(deleted, isEmpty);
  });

  test('Removing an expiry reaches the atServer', () async {
    deleteAfterwards('kept');
    final key = selfKey('kept');
    await client.put(
        selfKey('kept')..metadata.ttl = lifetime.inMilliseconds, 'the value');
    await sync('expiring');
    expect((await onAtServer(key))['expiresAt'], isNotNull,
        reason: 'the control: the atServer holds an expiry to remove');

    await client.put(selfKey('kept')..metadata.neverExpire(), 'a new value');
    await sync('never expiring');

    expect((await onAtServer(key))['expiresAt'], isNull);
  });
}
