/// Catalogue: features/at_client/sync_pull_keeps_times.feature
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

import 'test_utils/hive_store.dart';
import 'test_utils/mocks.dart';
import 'write_times/write_times_rig.dart';

const day = Duration(days: 1);
const serverValue = 'from the atServer';

void main() {
  AtSignLogger.root_level = 'shout';
  setUpAll(() {
    registerFallbackValue(StatsVerbBuilder());
    registerFallbackValue(AtKey());
  });

  final stores = <String, AtClientStorage Function(String directory)>{
    'in-memory': (_) =>
        InMemoryAtClientStorage(atSign: atSign, closedByClient: true),
    'Hive': (directory) => hiveStoreAt(atSign, directory),
    'SQLite': (directory) => SqliteAtClientStorage(
        atSign: atSign,
        dbPath: p.join(directory, 'store.db'),
        closedByClient: true),
  };

  for (final MapEntry(key: store, value: storageIn) in stores.entries) {
    group(store, () {
      late _Device device;

      setUp(() async {
        final directory = Directory.systemTemp.createTempSync('pull_times');
        addTearDown(() => directory.deleteSync(recursive: true));
        device = await _Device.open(storageIn(directory.path));
      });

      test('A pulled record keeps the atServer\'s times', () async {
        final createdAt = fromNow(-day * 2);
        final updatedAt = fromNow(-day);
        final availableAt = fromNow(-hour);
        final expiresAt = fromNow(day);
        final key = deviceWrite.key('k');
        device.server.holds(key,
            ttl: day * 7,
            ttb: const Duration(seconds: 30),
            createdAt: createdAt,
            updatedAt: updatedAt,
            availableAt: availableAt,
            expiresAt: expiresAt);

        await device.round();

        final stored = await device.rig.stored(key);
        expect((
          stored.createdAt,
          stored.updatedAt,
          stored.availableAt,
          stored.expiresAt
        ), (
          createdAt,
          updatedAt,
          availableAt,
          expiresAt
        ),
            reason: 'the device holds the times the entry states; it holds '
                '$stored');
      });

      test('A record that is already available is not hidden again', () async {
        final key = deviceWrite.key('k');
        device.server.holds(key,
            ttb: const Duration(seconds: 30),
            availableAt: fromNow(-const Duration(minutes: 30)));

        await device.round();

        expect((await device.rig.client.get(key)).value, serverValue);
      });

      test('A pulled copy expires when the atServer\'s does', () async {
        final expiresAt = fromNow(const Duration(minutes: 1));
        final key = deviceWrite.key('k');
        device.server.holds(key, ttl: hour, expiresAt: expiresAt);

        await device.round();

        expect((await device.rig.stored(key)).expiresAt, expiresAt);
      });

      test('A device\'s own write, pulled back, is not taken away', () async {
        const startDelay = Duration(milliseconds: 200);
        final client = device.rig.client;
        final deleted = <AtKey>[];
        final events = client.dataEvents.listen((event) {
          if (event is DataDeleted) deleted.add(event.key);
        });
        addTearDown(events.cancel);
        final key = deviceWrite.key('k')
          ..metadata.ttb = startDelay.inMilliseconds;
        await device.rig.put(deviceWrite, key);
        await device.round();
        expect(device.server.pushed, hasLength(1),
            reason: 'the premise: the write was pushed');
        await Future<void>.delayed(startDelay * 2);
        expect((await client.get(deviceWrite.key('k'))).value, 'the value',
            reason: 'the premise: k is available on the device');
        expect(device.pulled, isNot(contains(key.toString())),
            reason: 'the premise: k has not been pulled back yet');

        await device.round();
        await client.pendingEmissions;
        await Future<void>.delayed(Duration.zero);

        expect(device.pulled, contains(key.toString()),
            reason: 'the premise: the round pulled k back');
        expect((await client.get(deviceWrite.key('k'))).value, 'the value');
        expect(deleted.map((deletedKey) => deletedKey.toString()),
            isNot(contains(key.toString())));
      });

      test('Editing a pulled record does not lengthen its life', () async {
        final left = day * 6;
        final key = deviceWrite.key('k');
        device.server.holds(key, ttl: day * 7, expiresAt: fromNow(left));
        await device.round();
        expect((await device.rig.client.get(key)).value, serverValue,
            reason: 'the premise: the device pulled k');

        await device.rig.put(deviceWrite, key, 'a new value');
        await device.round();

        final ttl =
            RegExp(r':ttl:(\d+)').firstMatch(device.server.pushed.single);
        expect(
            int.parse(ttl![1]!),
            inInclusiveRange((left - const Duration(minutes: 1)).inMilliseconds,
                left.inMilliseconds),
            reason: 'the push states what is left of the record\'s life');
      });

      test('Control: a pull replaces, it does not keep', () async {
        final held =
            Held(ttl: (day * 7).inMilliseconds, expiresAt: fromNow(day));
        final key = deviceWrite.key('k');
        await device.rig.seed(deviceWrite, 'k', held);
        expect((await device.rig.stored(key)).expiresAt, held.expiresAt,
            reason: 'the premise: the device\'s k expires');
        device.server.holds(key);

        await device.round();

        expect((await device.rig.client.get(key)).value, serverValue,
            reason: 'the premise: the device pulled k');
        expect((await device.rig.stored(key)).expiresAt, isNull);
      });

      test('A pulled record with no start delay is available at once',
          () async {
        final client = device.rig.client;
        final key = deviceWrite.key('k');
        final held = deviceWrite.key('held');
        await device.rig.seed(deviceWrite, 'held', Held());
        await client.pendingEmissions;
        final deleted = <AtKey>[];
        final events = client.dataEvents.listen((event) {
          if (event is DataDeleted) deleted.add(event.key);
        });
        addTearDown(events.cancel);
        final ahead = fromNow(const Duration(seconds: 2));
        for (final pulled in [key, held]) {
          device.server.holds(pulled, ttb: Duration.zero, availableAt: ahead);
        }

        await device.round();
        await client.pendingEmissions;
        await Future<void>.delayed(Duration.zero);

        for (final name in ['k', 'held']) {
          expect((await client.get(deviceWrite.key(name))).value, serverValue,
              reason: '$name is available at once');
          expect((await device.rig.stored(deviceWrite.key(name))).availableAt,
              isNull,
              reason: '$name has no start delay');
        }
        expect(deleted, isEmpty);
      });

      test('A time that does not parse is ignored', () async {
        final expiry = deviceWrite.key('expiry');
        final start = deviceWrite.key('start');
        device.server.holdsStating(expiry,
            {'ttl': '${hour.inMilliseconds}', 'expiresAt': 'not a time'});
        device.server.holdsStating(start, {'availableAt': 'null'});

        final pull = await Call.of(device.round);

        for (final name in ['expiry', 'start']) {
          expect((await device.rig.client.get(deviceWrite.key(name))).value,
              serverValue,
              reason: '$name is stored with its value');
        }
        expect((await device.rig.stored(expiry)).expiresAt, pull.instant(hour),
            reason: 'the ttl counts from the pull');
        expect((await device.rig.stored(start)).availableAt, isNull);
      });

      test('An entry with a ttl and no expiresAt counts from the pull',
          () async {
        final key = deviceWrite.key('k');
        device.server.holdsStating(key, {'ttl': '${hour.inMilliseconds}'});

        final pull = await Call.of(device.round);

        expect((await device.rig.stored(key)).expiresAt, pull.instant(hour));
      });

      test('A pulled entry that has already expired is not stored', () async {
        final key = deviceWrite.key('k');
        final events = await device.eventsOf(key);
        device.server.holds(key,
            ttl: hour, expiresAt: fromNow(-const Duration(minutes: 1)));

        await device.round();

        final local = device.rig.client.getLocalSecondary()!;
        expect(await local.keyStore!.exists(key.toString()), isFalse);
        await expectLater(device.rig.client.get(deviceWrite.key('k')),
            throwsA(isA<AtKeyNotFoundException>()));
        expect(await device.settled(events), isEmpty);
        expect(await local.peekSyncQueue(), isEmpty);
      });

      test('A pulled entry that has already expired removes the device\'s copy',
          () async {
        final key = deviceWrite.key('k');
        await device.rig.seed(deviceWrite, 'k', Held(expiresAt: fromNow(day)));
        final events = await device.eventsOf(key);
        device.server.holds(key,
            ttl: hour, expiresAt: fromNow(-const Duration(minutes: 1)));

        await device.round();

        final local = device.rig.client.getLocalSecondary()!;
        expect(await local.keyStore!.exists(key.toString()), isFalse);
        expect(
            (await device.settled(events)).map((event) =>
                (event.runtimeType, event is DataDeleted && event.wasExpired)),
            [(DataDeleted, true)]);
        expect(await local.peekSyncQueue(), isEmpty);
      });

      test('Control: a pulled entry that has not yet expired is stored',
          () async {
        final expiresAt = fromNow(const Duration(minutes: 1));
        final key = deviceWrite.key('k');
        final events = await device.eventsOf(key);
        device.server.holds(key, ttl: hour, expiresAt: expiresAt);

        await device.round();

        expect((await device.rig.stored(key)).expiresAt, expiresAt);
        expect((await device.rig.client.get(deviceWrite.key('k'))).value,
            serverValue);
        expect((await device.settled(events)).map((event) => event.runtimeType),
            [DataUpdated]);
      });
    });
  }
}

/// The atServer as sync sees it: the commit entries a pull reads, and the
/// commands a push sends it.
class _AtServer {
  final Map<String, Map<String, Object?>> _entries = {};

  /// Every command a push sent, oldest first.
  final List<String> pushed = [];

  int commitId = 0;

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

  /// Applies a pushed `update`, counting its ttl and ttb from now.
  int apply(String command) {
    pushed.add(command);
    final params = VerbUtil.getVerbParam(VerbSyntax.update, command.trim())!;
    final now = fromNow(Duration.zero);
    DateTime? after(DateTime from, String field) {
      final millis = int.tryParse(params[field] ?? '') ?? 0;
      return millis == 0 ? null : from.add(Duration(milliseconds: millis));
    }

    final availableAt = after(now, 'ttb');
    final expiresAt = after(availableAt ?? now, 'ttl');
    return _commit('${params['atKey']}@${params['atSign']}', params['value']!, {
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
      'createdAt': '$now',
      'updatedAt': '$now',
      if (availableAt != null) 'availableAt': '$availableAt',
      if (expiresAt != null) 'expiresAt': '$expiresAt',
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

  List<Map<String, Object?>> entriesAfter(int from) => [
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

/// A real client and a real sync service over an [_AtServer].
class _Device {
  _Device(this.rig);

  final Rig rig;
  final _AtServer server = _AtServer();
  late final SyncServiceImpl sync;

  /// The names of the records every pull so far has been sent.
  final List<String> pulled = [];

  static Future<_Device> open(AtClientStorage storage) async {
    final device = _Device(await Rig.open(storage: storage));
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
        final entries = device.server.entriesAfter(builder.commitId);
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
  Future<void> round() async {
    final progress = _Progress();
    sync.addProgressListener(progress);
    sync.sync();
    final ended =
        await progress.ended.future.timeout(const Duration(seconds: 5));
    sync.removeProgressListener(progress);
    expect(ended.syncStatus, SyncStatus.success,
        reason: 'the round failed: ${ended.message}');
  }
}
