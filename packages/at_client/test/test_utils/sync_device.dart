/// A real client and a real sync service over a [SyncedAtServer].
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/sqlite.dart';
import 'package:at_client/src/service/sync_service_impl.dart';
import 'package:at_commons/at_builders.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../write_times/write_times_rig.dart';
import 'hive_store.dart';
import 'mocks.dart';

const day = Duration(days: 1);
const serverValue = 'from the atServer';

/// Each store a device can be opened on, under a directory of its own.
final syncStores = <String, AtClientStorage Function(String directory)>{
  'in-memory': (_) =>
      InMemoryAtClientStorage(atSign: atSign, closedByClient: true),
  'Hive': (directory) => hiveStoreAt(atSign, directory),
  'SQLite': (directory) => SqliteAtClientStorage(
      atSign: atSign,
      dbPath: p.join(directory, 'store.db'),
      closedByClient: true),
};

/// What [SyncDevice] needs registered before it stubs its mocks.
void registerSyncDeviceFallbacks() {
  registerFallbackValue(StatsVerbBuilder());
  registerFallbackValue(AtKey());
}

/// The parameters of an `update` or `update:meta` command.
Map<String, String?> commandParams(String command) {
  final line = command.trim();
  return VerbUtil.getVerbParam(
          line.startsWith('update:meta')
              ? VerbSyntax.update_meta
              : VerbSyntax.update,
          line) ??
      fail('not an update command: $command');
}

/// The times [command] states.
Stated statedBy(String command) {
  final params = commandParams(command);
  DateTime? time(String name) =>
      params[name] == null ? null : DateTime.parse(params[name]!);
  int? millis(String name) =>
      params[name] == null ? null : int.parse(params[name]!);
  return Stated(
      ttl: millis('ttl'),
      ttb: millis('ttb'),
      expiresAt: time('expiresAt'),
      availableAt: time('availableAt'),
      createdAt: time('createdAt'),
      updatedAt: time('updatedAt'));
}

/// The atServer as sync sees it: the commands a push sends it, and the commit
/// entries a pull reads.
class SyncedAtServer {
  final Map<String, Map<String, Object?>> _entries = {};

  /// Every command a push sent, oldest first.
  final List<String> pushed = [];

  int commitId = 0;

  /// How far this atServer's clock is behind the device's.
  Duration behind = Duration.zero;

  /// Holds [key] as another device left it there.
  void holds(AtKey key,
          {Duration? ttl,
          Duration? ttb,
          DateTime? createdAt,
          DateTime? updatedAt,
          DateTime? availableAt,
          DateTime? expiresAt}) =>
      holdsStating(key, {
        if (ttl != null) 'ttl': '${ttl.inMilliseconds}',
        if (ttb != null) 'ttb': '${ttb.inMilliseconds}',
        'createdAt': '${createdAt ?? fromNow(-day)}',
        'updatedAt': '${updatedAt ?? fromNow(-day)}',
        if (availableAt != null) 'availableAt': '$availableAt',
        if (expiresAt != null) 'expiresAt': '$expiresAt',
      });

  /// Holds [key] with an entry whose metadata states [metadata] and no other
  /// time.
  void holdsStating(AtKey key, Map<String, String> metadata) => _commit(
      key.toString(), serverValue, {'isEncrypted': 'false', ...metadata});

  /// The metadata the entry of [key] states.
  Map<String, String> metadataOf(AtKey key) =>
      _entries[key.toString()]!['metadata'] as Map<String, String>;

  /// Applies a pushed `update` or `update:meta` as an atServer does: a time
  /// the command states is stored as stated, one it does not state is counted
  /// from its `ttl` or `ttb` by this atServer's clock, and a command naming
  /// neither leaves what is held.
  int apply(String command) {
    pushed.add(command);
    final params = commandParams(command);
    final name = '${params['atKey']}@${params['atSign']}';
    final held = _entries[name];
    final existing =
        held?['metadata'] as Map<String, String>? ?? <String, String>{};
    final now = fromNow(-behind);
    final stated = statedBy(command);
    final ttl = stated.ttl;
    final ttb = stated.ttb;
    final start = stated.availableAt == null && ttb != null
        ? now.add(Duration(milliseconds: ttb))
        : null;
    final availableAt = stated.availableAt?.toString() ??
        start?.toString() ??
        existing['availableAt'];
    final expiresAt = stated.expiresAt?.toString() ??
        (ttl == null
            ? existing['expiresAt']
            : ttl == 0
                ? null
                : '${(start ?? now).add(Duration(milliseconds: ttl))}');
    return _commit(name, params['value'] ?? held!['value'] as String, {
      for (final field in [
        'ttl',
        'ttb',
        'isEncrypted',
        'ivNonce',
        'encKeyName',
        'encAlgo',
        'appMetadata'
      ])
        if (params[field] != null) field: params[field]!,
      'createdAt':
          stated.createdAt?.toString() ?? existing['createdAt'] ?? '$now',
      'updatedAt': '${stated.updatedAt ?? now}',
      if (availableAt != null) 'availableAt': availableAt,
      if (expiresAt != null) 'expiresAt': expiresAt,
    });
  }

  int _commit(String name, String value, Map<String, String> metadata) {
    _entries[name] = {
      'atKey': name,
      'value': value,
      'metadata': metadata,
      'commitId': ++commitId,
      'operation': '*',
    };
    return commitId;
  }

  List<Map<String, Object?>> _entriesAfter(int from) => [
        for (final entry in _entries.values)
          if ((entry['commitId'] as int) > from) entry
      ];
}

class _Progress extends SyncProgressListener {
  final Completer<SyncProgress> ended = Completer<SyncProgress>();

  @override
  void onSyncProgressEvent(SyncProgress syncProgress) {
    if (syncProgress.syncStatus != SyncStatus.inProgress &&
        !ended.isCompleted) {
      ended.complete(syncProgress);
    }
  }
}

class SyncDevice {
  SyncDevice._(this.rig);

  final Rig rig;
  final SyncedAtServer server = SyncedAtServer();
  late final SyncServiceImpl sync;

  /// The names of the records every pull so far has been sent.
  final List<String> pulled = [];

  /// Opens a device on the store [storageIn] gives, closed and deleted when
  /// the test ends.
  static Future<SyncDevice> open(
      AtClientStorage Function(String directory) storageIn) async {
    final directory = Directory.systemTemp.createTempSync('sync_device');
    addTearDown(() => directory.deleteSync(recursive: true));
    final device =
        SyncDevice._(await Rig.open(storage: storageIn(directory.path)));
    final notifications = MockNotificationService();
    when(() => notifications.subscribe(
            regex: any(named: 'regex'),
            shouldDecrypt: any(named: 'shouldDecrypt')))
        .thenAnswer((_) => const Stream.empty());
    device.rig.client.notificationService = notifications;
    final remote = MockRemoteSecondary();
    when(() => remote.executeVerb(any())).thenAnswer((invocation) async {
      final builder = invocation.positionalArguments.first;
      if (builder is StatsVerbBuilder) {
        return 'data:[{"id":"3","name":"lastCommitID",'
            '"value":"${device.server.commitId}"}]';
      }
      if (builder is SyncVerbBuilder) {
        final entries = device.server._entriesAfter(builder.commitId);
        device.pulled
            .addAll([for (final entry in entries) entry['atKey'] as String]);
        return 'data:${jsonEncode(entries)}';
      }
      return fail('the atServer was sent ${builder.runtimeType}');
    });
    when(() => remote.executeCommand(any(), auth: any(named: 'auth')))
        .thenAnswer((invocation) async {
      final command = invocation.positionalArguments.first as String;
      final requests = jsonDecode(command.substring('batch:'.length)) as List;
      return 'data:${jsonEncode([
            for (final request in requests)
              {
                'id': request['id'],
                'response': {
                  'data':
                      '${device.server.apply(request['command'] as String)}',
                  'isError': false
                }
              }
          ])}';
    });
    device.sync = await SyncServiceImpl.create(device.rig.client,
        remoteSecondary: remote, warmStartSync: false) as SyncServiceImpl;
    addTearDown(device.sync.close);
    return device;
  }

  /// The data events raised for [key] from now on.
  Future<List<DataEvent>> eventsOf(AtKey key) async {
    await rig.client.pendingEmissions;
    final events = <DataEvent>[];
    final subscription = rig.client.dataEvents.listen((event) {
      if (event.key.toString() == key.toString()) events.add(event);
    });
    addTearDown(subscription.cancel);
    return events;
  }

  /// [events], once every event raised so far has reached it.
  Future<List<DataEvent>> settled(List<DataEvent> events) async {
    await rig.client.pendingEmissions;
    await Future<void>.delayed(Duration.zero);
    return events;
  }

  /// Runs one round of sync to its end.
  Future<SyncProgress> round() async {
    final progress = _Progress();
    sync.addProgressListener(progress);
    sync.sync();
    final ended =
        await progress.ended.future.timeout(const Duration(seconds: 5));
    sync.removeProgressListener(progress);
    expect(ended.syncStatus, SyncStatus.success,
        reason: 'the round failed: ${ended.message}');
    return ended;
  }
}
