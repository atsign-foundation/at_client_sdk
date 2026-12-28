import 'package:at_client/at_client.dart';
import 'package:at_client/src/client/at_server_features.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_client/src/transformer/request_transformer/notify_request_transformer.dart';
import 'package:at_lookup/at_lookup.dart' show OutboundConnection;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'support/lookup_fakes.dart';
import 'support/notify_rig.dart';
import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/transport.dart';

class _Connection extends Mock implements OutboundConnection {}

/// A [ScriptedAtLookUp] holding an open connection.
class _ConnectedAtLookUp extends ScriptedAtLookUp {
  _ConnectedAtLookUp(super.respond);

  @override
  final OutboundConnection connection = _Connection();
}

/// What a `notify:` says of its lifetime, sent through both
/// `NotificationService.send` and `NotificationService.notify` over a real
/// RemoteSecondary whose lookup records every command.
///
/// Catalogue: features/at_client/notification_lifetime.feature
void main() {
  const t1 = 'An ephemeral notification states a relative lifetime';
  const t2 = "An ephemeral notification's lifetime is capped at two minutes";
  const t3 = 'An ephemeral notification from a device with a slow clock is the '
      'same command';
  const t4 = 'An ordinary notification states an absolute expiry';
  const t5 = 'A notification is sent without asking the atServer what it '
      'supports';
  const t6 = 'An ephemeral notification whose expiration is zero or negative '
      'lives one millisecond';

  const allFeatures = 'data:{"version":"3.17.0","features":['
      '{"name":"notify.eAtn","status":"GA","description":"x"},'
      '{"name":"notify.eph","status":"GA","description":"x"}]}';

  final finder = MockSecondaryAddressFinder();
  final services = <NotificationServiceImpl>[];
  final logs = RecordedLogs();

  setUpAll(() {
    logs.installOn(level: 'warning');
    when(() => finder.findSecondary(any()))
        .thenAnswer((_) async => SecondaryAddress('127.0.0.1', 1));
  });

  tearDown(() async {
    for (final service in services) {
      await service.stop();
    }
    services.clear();
  });

  /// A client that has just connected, recording in [sent] each command it
  /// sends to its atServer, which answers `info` with its features.
  NotifyingClient connect(List<String> sent) {
    final client = NotifyingClient();
    when(() => client.getPreferences())
        .thenAnswer((_) => AtClientPreference()..namespace = 'wavi');
    when(() => client.getRemoteSecondary()).thenReturn(
        RemoteSecondary('@alice', loopbackPreference(),
            atLookUp: _ConnectedAtLookUp((command) async {
      sent.add(command);
      return command == 'info\n' ? allFeatures : 'data:ok';
    }), lookUps: loopbackLookUps()));
    return client;
  }

  Future<NotificationServiceImpl> serviceOf(NotifyingClient client) async {
    final service = await NotificationServiceImpl.create(client,
        monitor: IdleMonitor(),
        secondaryAddressFinder: finder) as NotificationServiceImpl;
    services.add(service);
    return service;
  }

  NotificationParams params(
          {Duration? expiration, bool ephemeral = false, int? ttr}) =>
      NotificationParams.forUpdate(
          AtKey.fromString('@bob:phone.wavi@alice')..metadata.ttr = ttr,
          value: 'x',
          notificationExpiry: expiration,
          ephemeral: ephemeral);

  /// Sends one unencrypted notification through each public entry, each on a
  /// client that has just connected, answering the commands each one sent.
  Future<Map<String, List<String>>> sendBoth(
      {required Duration expiration, bool ephemeral = false}) async {
    final bySend = <String>[];
    await (await serviceOf(connect(bySend))).send(
        to: '@bob'.toAtsign(),
        idAndNamespace: 'phone.wavi',
        body: 'x',
        shouldEncrypt: false,
        expiration: expiration,
        ephemeral: ephemeral);

    final byNotify = <String>[];
    final result = await (await serviceOf(connect(byNotify))).notify(
        params(expiration: expiration, ephemeral: ephemeral),
        encryptValue: false,
        checkForFinalDeliveryStatus: false);
    expect(result.atClientException, isNull);

    return {'send': bySend, 'notify': byNotify};
  }

  /// The `notify:` among [sent], read by the atServer's grammar for it.
  RegExpMatch notifyIn(List<String> sent) {
    final command = sent.singleWhere((c) => c.startsWith('notify:'));
    final match = RegExp(VerbSyntax.notify).firstMatch(command.trimRight());
    expect(match, isNotNull,
        reason: "the atServer's grammar reads it: $command");
    return match!;
  }

  void expectRelative(Map<String, List<String>> sent, String ttln) {
    sent.forEach((entry, commands) {
      final notify = notifyIn(commands);
      expect(notify.namedGroup('ttln'), ttln, reason: entry);
      expect(notify.namedGroup('ephemeral'), 'eph', reason: entry);
      expect(notify.namedGroup('notificationExpiresAt'), isNull, reason: entry);
    });
  }

  test(t1, () async {
    expectRelative(
        await sendBoth(expiration: const Duration(minutes: 1), ephemeral: true),
        '60000');
  });

  test(t2, () async {
    expectRelative(
        await sendBoth(
            expiration: const Duration(minutes: 15), ephemeral: true),
        '120000');
  });

  test(t6, () async {
    for (final expiration in const [
      Duration.zero,
      Duration(microseconds: 500),
      Duration(seconds: -5),
    ]) {
      // The atServer's grammar holds ttln ahead of eph.
      expectRelative(
          await sendBoth(expiration: expiration, ephemeral: true), '1');
    }
  });

  // NOTE: nothing here can set the device's clock. A command holding no
  // instant is the same whatever that clock reads, so each is pinned whole.
  test(t3, () async {
    final sent =
        await sendBoth(expiration: const Duration(minutes: 1), ephemeral: true);

    String withoutId(String entry) => sent[entry]!
        .singleWhere((c) => c.startsWith('notify:'))
        .replaceFirst(RegExp('^notify:id:[^:]+'), 'notify:id:<id>');

    expect(
        withoutId('send'),
        'notify:id:<id>:notifier:SYSTEM:ttln:60000:eph:isEncrypted:false'
        ':@bob:phone.wavi@alice:x\n');
    expect(
        withoutId('notify'),
        'notify:id:<id>:update:messageType:key:priority:low:strategy:all'
        ':latestN:1:notifier:SYSTEM:ttln:60000:eph:isEncrypted:false'
        ':@bob:phone.wavi@alice:x\n');
  });

  test(t4, () async {
    const lifetime = Duration(hours: 1);
    final before = DateTime.now().toUtc();
    final sent = await sendBoth(expiration: lifetime);
    final after = DateTime.now().toUtc();

    sent.forEach((entry, commands) {
      final notify = notifyIn(commands);
      final expiresAt =
          DateTime.parse(notify.namedGroup('notificationExpiresAt')!);
      expect(expiresAt.isBefore(before.add(lifetime)), isFalse, reason: entry);
      expect(expiresAt.isAfter(after.add(lifetime)), isFalse, reason: entry);
      expect(notify.namedGroup('ttln'), isNull, reason: entry);
      expect(notify.namedGroup('ephemeral'), isNull, reason: entry);
    });
  });

  test(t5, () async {
    for (final ephemeral in [false, true]) {
      final sent = await sendBoth(
          expiration: const Duration(minutes: 1), ephemeral: ephemeral);
      sent.forEach((entry, commands) {
        expect(commands.first, startsWith('notify:'),
            reason: '$entry, ephemeral: $ephemeral');
      });
    }
  });

  test('eph with a ttr is refused before anything is sent', () async {
    final sent = <String>[];
    await expectLater(
        NotificationRequestTransformer(connect(sent))
            .transform(params(ephemeral: true, ttr: 60000)),
        throwsArgumentError);
    expect(sent, isEmpty);
  });

  group('AtServerFeatures', () {
    late MockAtClient client;
    late MockRemoteSecondary remote;
    late int infoAsked;
    late String infoReply;
    late OutboundConnection connection;

    setUp(() {
      client = MockAtClient();
      remote = MockRemoteSecondary();
      infoAsked = 0;
      infoReply = allFeatures;
      when(() => client.getCurrentAtSign()).thenReturn('@alice');
      when(() => client.getRemoteSecondary()).thenReturn(remote);
      connection = _Connection();
      final lookup = MockAtLookUp();
      when(() => remote.atLookUp).thenReturn(lookup);
      when(() => lookup.connection).thenAnswer((_) => connection);
      when(() => remote.executeCommand(any(), auth: any(named: 'auth')))
          .thenAnswer((inv) async {
        final command = inv.positionalArguments[0] as String;
        if (command != 'info\n') {
          throw StateError('unexpected command: $command');
        }
        infoAsked++;
        return infoReply;
      });
    });

    test('asks once per connection and remembers', () async {
      final features = AtServerFeatures(client);
      expect(await features.has('notify.eph'), isTrue);
      expect(await features.has('notify.eAtn'), isTrue);
      expect(await features.has('notify.unlisted'), isFalse);
      expect(infoAsked, 1);
    });

    test('asks again on a new connection, and only then', () async {
      final features = AtServerFeatures(client);
      await features.has('notify.eph');
      infoReply = 'data:{"version":"3.16.5"}';
      expect(await features.has('notify.eph'), isTrue,
          reason: 'the same connection keeps its answer');
      connection = _Connection();
      expect(await features.has('notify.eph'), isFalse,
          reason: 'a new connection can reach an atServer that restarted');
      expect(infoAsked, 2);
    });

    test('a Retired feature is absent, and any other status is present',
        () async {
      infoReply = 'data:{"version":"3.17.0","features":['
          '{"name":"notify.eph","status":"Retired","description":"x"},'
          '{"name":"notify.eAtn","status":"Deprecated","description":"x"}]}';
      final features = AtServerFeatures(client);
      expect(await features.has('notify.eph'), isFalse);
      expect(await features.has('notify.eAtn'), isTrue,
          reason: 'a Deprecated feature still works');
    });

    test('a feature that is not GA warns once per connection', () async {
      infoReply = 'data:{"version":"3.17.0","features":['
          '{"name":"notify.eph","status":"Beta","description":"x"},'
          '{"name":"notify.eAtn","status":"GA","description":"x"}]}';
      final features = AtServerFeatures(client);
      logs.records.clear();
      await features.has('notify.eph');
      await features.has('notify.eph');
      await features.has('notify.eAtn');
      expect(logs.at('WARNING').where((m) => m.contains('notify.eph')),
          hasLength(1));
      expect(
          logs.at('WARNING').where((m) => m.contains('notify.eAtn')), isEmpty,
          reason: 'the control: a GA feature warns nothing');

      connection = _Connection();
      await features.has('notify.eph');
      expect(logs.at('WARNING').where((m) => m.contains('notify.eph')),
          hasLength(2),
          reason: 'a new connection is a new answer, and warns again');
    });

    test('an answer it cannot read is no features, and is asked again',
        () async {
      infoReply = 'data:not json';
      final features = AtServerFeatures(client);
      expect(await features.has('notify.eph'), isFalse);
      infoReply = allFeatures;
      expect(await features.has('notify.eph'), isTrue,
          reason: 'nothing unreadable is kept');
      expect(infoAsked, 2);
      when(() => remote.executeCommand(any(), auth: any(named: 'auth')))
          .thenThrow(StateError('offline'));
      expect(await AtServerFeatures(client).has('notify.eph'), isFalse);
    });
  });
}
