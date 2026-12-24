import 'dart:convert';

import 'package:at_client/at_client_io.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_commons/at_builders.dart'
    show LLookupVerbBuilder, UpdateVerbBuilder, VerbBuilder;
import 'package:at_lookup/at_lookup.dart'
    show AtLookUpException, AtLookUpExceptionUtil;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'fake_enrollment_directory.dart';
import 'support/lookup_fakes.dart';
import 'support/notify_rig.dart';
import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/mocks.dart' show MockSecondaryAddressFinder;
import 'test_utils/recorded_logs.dart';
import 'test_utils/remote_backed_client.dart';
import 'test_utils/test_keypairs.dart';
import 'test_utils/transport.dart';

class _Sharer
    with
        ApkamSigning,
        EnvelopeSigning,
        KeyPackageRegistration,
        PairwiseSecretSharing {
  @override
  final AtClient atClient;

  @override
  final AtSignLogger logger = AtSignLogger('WakeUpBatchSharer');

  @override
  final ({Duration cacheExpiry})? publicKeyCacheSettings = null;

  _Sharer(this.atClient);

  /// The public signing key's publication is not under test, and signing a
  /// public record needs the atSign's encryption keys, which this fixture's
  /// keyfile does not hold.
  @override
  Future publishPublicSigningKey({String? value}) async {}
}

class _OtherNotifications extends Mock implements NotificationService {}

/// A scripted connection that can be stopped, and that wraps a verb's failed
/// send as `AtLookupImpl.executeVerb` does: a stop is rethrown, and any other
/// failure becomes an [AtLookUpException] carrying its code and itself.
class _Connection extends ScriptedAtLookUp {
  _Connection(super.respond);

  @override
  Future<String> executeVerb(VerbBuilder builder) async {
    try {
      return await super.executeVerb(builder);
    } on StoppedException {
      rethrow;
    } on AtLookUpException {
      rethrow;
    } on Exception catch (e) {
      throw AtLookUpException(
          AtLookUpExceptionUtil.getErrorCode(e), e.toString(),
          cause: e);
    }
  }

  @override
  Future<void> stop() async {}
}

/// The atServer a sender's connection ends at: every command it is sent, in
/// order, and the answer each kind of command gets.
class _AtServer {
  final List<String> received = [];

  String updateAnswer = 'data:7';
  String notifyAnswer = 'data:wake-up-id';

  /// Answers a `batch:` given its entries (`{id, command}`).
  String Function(List<Map<String, dynamic>> entries) batchAnswer =
      (entries) => batchReply([
            for (final entry in entries)
              {
                'id': entry['id'],
                'response': {'data': '${10 + (entry['id'] as int)}'}
              }
          ]);

  /// What a lookup of the published signing key is answered with while set.
  String? signingKeyAnswer;

  /// Thrown instead of answering a `batch:` while set.
  Object? batchFailure;

  /// Thrown instead of answering an `update:` while set.
  Object? updateFailure;

  Future<String?> answer(String command) async {
    received.add(command);
    if (command.startsWith('batch:')) {
      if (batchFailure != null) throw batchFailure!;
      final entries =
          (jsonDecode(command.substring('batch:'.length).trim()) as List)
              .cast<Map<String, dynamic>>();
      return batchAnswer(entries);
    }
    if (command.startsWith('update:')) {
      if (updateFailure != null) throw updateFailure!;
      return updateAnswer;
    }
    if (command.startsWith('notify:')) return notifyAnswer;
    if (command.contains('lookup:')) {
      if (command.contains('_apsk') && signingKeyAnswer != null) {
        return signingKeyAnswer;
      }
      return 'error:AT0015-key not found';
    }
    return 'data:ok';
  }

  /// The commands sent to the atServer after the sender was set up, bar the
  /// `info` probe of its features, which a connection with no identity of its
  /// own asks again before every notify.
  List<String> get commands => received.where((c) => c != 'info\n').toList();

  /// The one `batch:` command sent, which the test requires to be one.
  String get batch {
    final batches = commands.where((c) => c.startsWith('batch:')).toList();
    expect(batches, hasLength(1),
        reason: 'the record and its wake-up are sent in one batch: request; '
            'commands sent: $commands');
    return batches.single;
  }
}

String batchReply(List<Map<String, dynamic>> entries) =>
    'data:${jsonEncode(entries)}';

/// What the atServer answers a batch entry it refuses with `AT0009`: the
/// code's fixed description, without the detail a standalone refusal carries.
const batchEntryRefusal = 'UnAuthorized client in request';

/// A sender on a real client whose atServer connection ends at [server], and
/// the recipient key package it addresses.
class _Rig {
  _Rig(this.server, this.sender, this.recipient, this.directory, this.client);

  final _AtServer server;
  final AtClientImpl client;
  final _Sharer sender;
  final KeyPackage recipient;
  final FakeEnrollmentDirectory directory;
}

void main() {
  final logs = RecordedLogs();
  var counter = 0;

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(AtKey());
    registerFallbackValue(NotificationParams.forUpdate(AtKey()));
  });

  setUp(() => logs.records.clear());

  Future<_Rig> rigWith(
      {String? clientNamespace,
      Object? atDirectoryFailure,
      bool batching = true}) async {
    // NOTE: a distinct atSign per rig: a client is cached per atSign, and a
    // second rig on one would be handed the first client and its server.
    final atSign = '@wakeup${counter++}';
    final server = _AtServer();
    final lookUp = _Connection(server.answer);
    final preference = loopbackPreference();
    final remote = RemoteSecondary(atSign, preference,
        atLookUp: lookUp, lookUps: loopbackLookUps());
    final atClient = await AtClientImpl.create(
            atSign, clientNamespace, preference,
            lookUps: loopbackLookUps(),
            secondaryAddressFinder: defaultAtDirectory,
            atKeysIo: keysHoldingApkam(
                atSign, 'enroll-a', pkamKeyPairFor(atSign, 'enroll-a')),
            remoteSecondary: remote,
            storage:
                InMemoryAtClientStorage(atSign: atSign, closedByClient: true))
        as AtClientImpl;
    addTearDown(atClient.stop);
    final SecondaryAddressFinder finder;
    if (atDirectoryFailure == null) {
      finder = defaultAtDirectory;
    } else {
      final failing = MockSecondaryAddressFinder();
      when(() => failing.findSecondary(any()))
          .thenAnswer((_) async => throw atDirectoryFailure);
      finder = failing;
    }
    atClient.notificationService = await NotificationServiceImpl.create(
        atClient,
        monitor: IdleMonitor(),
        secondaryAddressFinder: finder);

    final sender = _Sharer(atClient)
      ..storeWithWakeUp =
          batching ? atClient.pqBootstrap!.sharing.storeWithWakeUp : null
      ..requestAnswerJitter = Duration.zero
      ..loadApkamKeys = () async =>
          PersistedApkamKeys.single(encSeed: base64Encode(List.filled(32, 1)));
    await sender.register();

    final remoteData = <String, String>{};
    final peer = _Sharer(buildRemoteBackedMockClient(
        atSign: atSign, enrollmentId: 'enroll-b', remoteData: remoteData))
      ..requestAnswerJitter = Duration.zero
      ..loadApkamKeys = () async =>
          PersistedApkamKeys.single(encSeed: base64Encode(List.filled(32, 2)));
    final recipient = await peer.register();

    final directory = FakeEnrollmentDirectory()
      ..seed('enroll-b', recipient)
      ..authorize('sshrvd', 'enroll-b');
    sender.directory = directory;

    server.received.clear();
    return _Rig(server, sender, recipient, directory, atClient);
  }

  /// The key name an `update:` command stores, after the metadata fragments.
  String storedName(String updateCommand) =>
      RegExp(r':([0-9a-f-]{36}\.[^ ]*\.__ssenv\.[^ @]*@[a-z0-9]+) ')
          .firstMatch(updateCommand)!
          .group(1)!;

  List<Map<String, dynamic>> entriesOf(String batchCommand) =>
      (jsonDecode(batchCommand.substring('batch:'.length).trim()) as List)
          .cast<Map<String, dynamic>>();

  group('Given a sender whose client namespace is at_activate', () {
    test(
        'when it sends an envelope through sshrvd, then the wake-up\'s key on '
        'the wire is the stored record\'s own name, addressed to its own '
        'Atsign', () async {
      final rig = await rigWith(clientNamespace: 'at_activate');
      await rig.sender.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1});

      final entries = entriesOf(rig.server.batch);
      final name = storedName(entries[0]['command'] as String);
      expect(
          name,
          endsWith(
              '.${rig.recipient.kpid}.__ssenv.sshrvd@${rig.sender.atClient.getCurrentAtSign()!.substring(1)}'),
          reason: 'the record is stored under its own name');
      final wakeUp = entries[1]['command'] as String;
      expect(wakeUp, startsWith('notify:'));
      expect(
          wakeUp, endsWith(':${rig.sender.atClient.getCurrentAtSign()}:$name'),
          reason: 'the wake-up is addressed to the sender\'s own Atsign and '
              'names the record exactly, whatever the sender\'s namespace');
      expect(wakeUp, isNot(contains('at_activate')));
    });
  });

  group('Given a sender with no client namespace', () {
    test(
        'when it sends an envelope through sshrvd, then the wake-up\'s key is '
        'the stored record\'s name', () async {
      final rig = await rigWith();
      await rig.sender.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1});

      final entries = entriesOf(rig.server.batch);
      final name = storedName(entries[0]['command'] as String);
      expect(entries[1]['command'] as String,
          endsWith(':${rig.sender.atClient.getCurrentAtSign()}:$name'));
    });
  });

  group('Given a sender whose client namespace is sshnp', () {
    test(
        'when it asks other enrollments for a key in sshrvd, then the wake-up '
        'for its request ends .__ssenv.sshrvd@<atSign>', () async {
      final rig = await rigWith(clientNamespace: 'sshnp');
      final asked = await rig.sender.requestSecretsFromNamespace('sshrvd');
      expect(asked, 1);

      final entries = entriesOf(rig.server.batch);
      final atSign = rig.sender.atClient.getCurrentAtSign()!;
      expect(
          entries[1]['command'] as String, endsWith('.__ssenv.sshrvd$atSign'));
      expect(entries[1]['command'] as String, isNot(contains('sshnp')));
    });
  });

  group('Given a sender with wake-ups on', () {
    test(
        'when it sends an envelope, then one batch: request goes to the '
        'atServer carrying the record\'s update: first and its wake-up '
        'notify: second, and nothing else is sent for that envelope', () async {
      final rig = await rigWith(clientNamespace: 'at_activate');
      await rig.sender.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1});

      expect(rig.server.commands, hasLength(1),
          reason: 'no separate update: or notify: is sent');
      final entries = entriesOf(rig.server.batch);
      expect(entries.map((e) => e['id']), [1, 2]);
      expect((entries[0]['command'] as String), startsWith('update:'));
      expect((entries[1]['command'] as String), startsWith('notify:'));
      final sent =
          (rig.client.getRemoteSecondary()!.atLookUp as ScriptedAtLookUp)
              .commands
              .where((c) => c.command.startsWith('batch:'));
      expect(sent.single.auth, isTrue,
          reason: 'the batch is sent on the authenticated connection');
    });
  });

  group('Given the atServer stores the record and refuses the wake-up entry',
      () {
    test(
        'when the batch is answered, then the send succeeds and a warning '
        'names the envelope and the refusal', () async {
      final rig = await rigWith(clientNamespace: 'at_activate');
      rig.server.batchAnswer = (entries) => batchReply([
            {
              'id': 1,
              'response': {'data': '11'}
            },
            {
              'id': 2,
              'response': {
                'error_code': 'AT0009',
                'error_message': batchEntryRefusal
              }
            }
          ]);

      await rig.sender.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1});

      final name =
          storedName(entriesOf(rig.server.batch)[0]['command'] as String);
      final warned = logs
          .at('WARNING')
          .where((m) => m.contains(name) && m.contains('AT0009'))
          .toList();
      expect(warned, hasLength(1),
          reason: 'the one warning names the envelope key and the refusal');
      expect(warned.single, contains(batchEntryRefusal));
    });
  });

  group('Given a real client\'s own secret-sharing instance', () {
    test(
        'when it sends an envelope, then one batch: request goes to the '
        'atServer, the record first and its wake-up second', () async {
      final rig = await rigWith(clientNamespace: 'at_activate');
      final sharing = rig.client.pqBootstrap!.sharing
        ..requestAnswerJitter = Duration.zero
        ..loadApkamKeys = () async => PersistedApkamKeys.single(
            encSeed: base64Encode(List.filled(32, 3)));
      // NOTE: answering the lookup of the published signing key with what
      // this instance would publish makes its registration write nothing.
      rig.server.signingKeyAnswer = 'data:${jsonEncode({
            'key': 'public:${sharing.publicSigningKeyUri}',
            'data': await sharing.publicSigningKeyValue,
            'metaData': <String, dynamic>{}
          })}';
      await sharing.register();
      rig.server.received.clear();

      await sharing.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1});

      final entries = entriesOf(rig.server.batch);
      expect(rig.server.commands, hasLength(1));
      expect((entries[0]['command'] as String), startsWith('update:'));
      expect((entries[1]['command'] as String), startsWith('notify:'));
    });
  });

  group('Given a sender whose store and wake-up cannot be batched', () {
    test(
        'when the atServer refuses the wake-up, then the send succeeds and '
        'one warning names the envelope and the refusal', () async {
      final rig =
          await rigWith(clientNamespace: 'at_activate', batching: false);
      rig.server.notifyAnswer = 'error:AT0009-not authorized to notify';

      await rig.sender.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1});

      final commands = rig.server.commands;
      expect(commands.map((c) => c.split(':').first), ['update', 'notify'],
          reason: 'the store and the wake-up are two requests');
      final name = storedName(commands.first);
      final warned = logs
          .at('WARNING')
          .where((m) => m.contains(name) && m.contains('Wake-up'))
          .toList();
      expect(warned, hasLength(1),
          reason: 'the one warning names the envelope key and the refusal');
      expect(warned.single, contains('not authorized to notify'));
    });
  });

  group(
      'Given a sender whose store and wake-up cannot be batched, and an '
      'atServer that accepts both', () {
    test('when it sends an envelope, then no warning is logged', () async {
      final rig =
          await rigWith(clientNamespace: 'at_activate', batching: false);

      await rig.sender.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1});

      expect(rig.server.commands.map((c) => c.split(':').first),
          ['update', 'notify']);
      expect(logs.at('WARNING').where((m) => m.contains('Wake-up')), isEmpty);
    });
  });

  group('Given the wake-up cannot be built', () {
    test(
        'when the envelope is sent, then the record is stored alone in the '
        'batch and a warning names the envelope', () async {
      final rig = await rigWith(
          clientNamespace: 'at_activate',
          atDirectoryFailure:
              SecondaryNotFoundException('no atServer for the atSign'));

      await rig.sender.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1});

      final entries = entriesOf(rig.server.batch);
      expect(entries, hasLength(1));
      expect(entries.single['command'] as String, startsWith('update:'));
      final name = storedName(entries.single['command'] as String);
      final warned = logs.at('WARNING').where((m) => m.contains(name)).toList();
      expect(warned, hasLength(1));
      expect(warned.single, contains('no atServer for the atSign'));
    });
  });

  group('Given the wake-up cannot be built and the atServer refuses the record',
      () {
    test(
        'when the envelope is sent, then the send fails and no warning says '
        'the envelope is stored', () async {
      final rig = await rigWith(
          clientNamespace: 'at_activate',
          atDirectoryFailure:
              SecondaryNotFoundException('no atServer for the atSign'));
      rig.server.batchAnswer = (entries) => batchReply([
            {
              'id': 1,
              'response': {
                'error_code': 'AT0009',
                'error_message': batchEntryRefusal
              }
            }
          ]);

      await expectLater(
          rig.sender.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1}),
          throwsA(isA<AtException>()));

      expect(entriesOf(rig.server.batch), hasLength(1));
      expect(logs.at('WARNING').where((m) => m.contains('envelope is stored')),
          isEmpty);
    });
  });

  group(
      'Given an envelope that fits the client\'s maxDataSize but whose batch '
      'does not', () {
    test(
        'when it is sent, then the record is stored and the wake-up is sent '
        'as two requests', () async {
      final rig = await rigWith(clientNamespace: 'at_activate');
      await rig.sender.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1});
      final update = entriesOf(rig.server.batch)[0]['command'] as String;
      final valueLength = update.substring(update.indexOf(' ') + 1).length;
      rig.client.getPreferences()!.maxDataSize = valueLength + 50;
      rig.server.received.clear();

      await rig.sender.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1});

      expect(rig.server.commands.map((c) => c.split(':').first),
          ['update', 'notify']);
    });
  });

  group('Given a client whose notification service is not the SDK\'s', () {
    test(
        'when its own secret-sharing instance sends an envelope, then the '
        'record is stored and the wake-up is sent through that service',
        () async {
      final rig = await rigWith(clientNamespace: 'at_activate');
      final other = _OtherNotifications();
      when(() =>
              other.notify(any(),
                  waitForFinalDeliveryStatus:
                      any(named: 'waitForFinalDeliveryStatus'),
                  checkForFinalDeliveryStatus:
                      any(named: 'checkForFinalDeliveryStatus'),
                  encryptValue: any(named: 'encryptValue')))
          .thenAnswer((_) async => NotificationResult());
      rig.client.notificationService = other;
      rig.server.received.clear();

      await rig.sender.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1});

      expect(rig.server.commands.map((c) => c.split(':').first), ['update'],
          reason: 'no batch: the record is stored on its own');
      final sent = verify(() => other.notify(captureAny(),
          waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
          checkForFinalDeliveryStatus:
              any(named: 'checkForFinalDeliveryStatus'),
          encryptValue: any(named: 'encryptValue'))).captured;
      expect(sent, hasLength(1));
      expect((sent.single as NotificationParams).atKey.key,
          contains('.${rig.recipient.kpid}.__ssenv'));
    });
  });

  group('Given the atServer refuses the record entry', () {
    // NOTE: AT0015 is the one code whose type the client keeps distinct from
    // AtClientException, so it shows the entry's code decides the type.
    for (final (:code, :description) in [
      (code: 'AT0009', description: batchEntryRefusal),
      (code: 'AT0015', description: 'Key not found'),
    ]) {
      test(
          'when the batch is answered, then the send fails with that entry\'s '
          'error, whatever the wake-up entry answered ($code)', () async {
        final rig = await rigWith(clientNamespace: 'at_activate');

        Object? standalone;
        rig.server.updateAnswer = 'error:$code-$description : detail';
        try {
          await rig.sender.atClient.put(
              AtKey()
                ..key = 'probe.sshrvd'
                ..sharedBy = rig.sender.atClient.getCurrentAtSign(),
              'v',
              putRequestOptions: PutRequestOptions()
                ..shouldEncrypt = false
                ..useRemoteAtServer = true);
        } on Object catch (e) {
          standalone = e;
        }
        expect(standalone, isNotNull, reason: 'the control put is refused');
        rig.server
          ..updateAnswer = 'data:7'
          ..received.clear();

        rig.server.batchAnswer = (entries) => batchReply([
              {
                'id': 1,
                'response': {'error_code': code, 'error_message': description}
              },
              {
                'id': 2,
                'response': {'data': '12'}
              }
            ]);

        Object? thrown;
        try {
          await rig.sender.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1});
        } on Object catch (e) {
          thrown = e;
        }
        expect(thrown, isNotNull);
        expect(thrown.runtimeType, standalone.runtimeType,
            reason: 'the type a standalone refused put raises');
        expect('$thrown', contains(description));
      });
    }
  });

  group('Given the atServer\'s answer names no entry for the record', () {
    test(
        'when the batch is answered, then the send fails, as it cannot tell '
        'the record was stored', () async {
      final rig = await rigWith(clientNamespace: 'at_activate');
      rig.server.batchAnswer = (entries) => batchReply([
            {
              'id': 2,
              'response': {'data': '12'}
            }
          ]);

      await expectLater(
          rig.sender.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1}),
          throwsA(isA<AtException>().having((e) => e.message, 'message',
              contains('batch reply cannot be read'))));
    });
  });

  group('Given the connection fails before any reply', () {
    for (final dropped in [
      SecondaryConnectException('the connection dropped'),
      ConnectionInvalidException('the connection dropped'),
    ]) {
      test(
          'when the envelope is sent, then the send fails as a failed store '
          'does (${dropped.runtimeType})', () async {
        final rig = await rigWith(clientNamespace: 'at_activate');

        Object? standalone;
        rig.server.updateFailure = dropped;
        try {
          await rig.sender.atClient.put(
              AtKey()
                ..key = 'probe.sshrvd'
                ..sharedBy = rig.sender.atClient.getCurrentAtSign(),
              'v',
              putRequestOptions: PutRequestOptions()
                ..shouldEncrypt = false
                ..useRemoteAtServer = true);
        } on Object catch (e) {
          standalone = e;
        }
        expect(standalone, isNotNull, reason: 'the control put fails');
        rig.server
          ..updateFailure = null
          ..batchFailure = dropped
          ..received.clear();

        Object? thrown;
        try {
          await rig.sender.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1});
        } on Object catch (e) {
          thrown = e;
        }
        expect(thrown, isNotNull);
        expect(thrown.runtimeType, standalone.runtimeType);
        expect('$thrown', contains('the connection dropped'));
      });
    }
  });

  group('Given a sender with wake-ups turned off', () {
    test(
        'when it sends an envelope, then the record is stored on the atServer '
        'and no wake-up is sent', () async {
      final rig = await rigWith(clientNamespace: 'at_activate');
      rig.sender.sendWakeUpNotification = false;

      await rig.sender.sendEnvelope(rig.recipient, 'sshrvd', {'a': 1});

      expect(rig.server.commands, hasLength(1));
      expect(rig.server.commands.single, startsWith('update:'));
      expect(rig.server.commands.single,
          contains('.${rig.recipient.kpid}.__ssenv.sshrvd@'));
    });
  });

  group('Given RemoteSecondary.executeBatch', () {
    late _AtServer server;
    late RemoteSecondary remote;

    setUp(() {
      server = _AtServer();
      remote = RemoteSecondary('@batcher', loopbackPreference(),
          atLookUp: ScriptedAtLookUp(server.answer),
          lookUps: loopbackLookUps());
    });

    LLookupVerbBuilder llookup(String name) =>
        LLookupVerbBuilder()..atKey = AtKey.fromString('$name.wavi@batcher');

    test(
        'when an entry answers neither data nor an error, then its answer is '
        'not an error', () async {
      server.batchAnswer = (entries) => batchReply([
            {'id': 1, 'response': <String, dynamic>{}}
          ]);

      final answers = await remote.executeBatch([llookup('phone')]);

      expect(answers.single.response!.isError, isFalse);
      expect(server.received.single, startsWith('batch:['),
          reason: 'a caller that asks for no flag sends none');
    });

    test(
        'when the reply leaves an entry out, then it throws because the batch\'s '
        'reply cannot be read', () async {
      server.batchAnswer = (entries) => batchReply([
            {
              'id': 1,
              'response': {'data': '1'}
            }
          ]);

      await expectLater(
          remote.executeBatch([llookup('phone'), llookup('email')]),
          throwsA(isA<InvalidResponseException>().having(
              (e) => e.message,
              'message',
              startsWith('batch reply cannot be read'))));
    });

    test(
        'when the lookup returns no reply, then it throws '
        'InvalidResponseException', () async {
      final unanswered = RemoteSecondary('@batcher', loopbackPreference(),
          atLookUp: ScriptedAtLookUp((_) async => null),
          lookUps: loopbackLookUps());

      await expectLater(unanswered.executeBatch([llookup('phone')]),
          throwsA(isA<InvalidResponseException>()));
    });

    test(
        'when a command\'s value holds a line feed, then the command sent holds '
        'no ~NL~', () async {
      await remote.executeBatch([
        UpdateVerbBuilder()
          ..atKey = AtKey.fromString('phone.wavi@batcher')
          ..value = 'one\ntwo'
          ..omitMetadata = true
      ]);

      final sent = server.received.single;
      expect(sent, isNot(contains('~NL~')));
      expect(
          sent,
          'batch:'
          r'[{"id":1,"command":"update:phone.wavi@batcher one\ntwo"}]'
          '\n');
    });
  });
}
