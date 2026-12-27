import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:at_auth/at_auth.dart';
import 'package:at_client/at_client_io.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/pq_startup_gates.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_client/src/response/response.dart';
import 'package:at_client/src/service/enrollment_service_impl.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/mocks.dart';
import 'test_utils/test_utils.dart';
import 'test_utils/hive_store.dart';
import 'test_utils/no_keys.dart';
import 'test_utils/transport.dart';

/// Stops and drops every cached client for [atSign], including those filed
/// under `atSign|enrollmentId`.
///
/// Dropping an entry releases nothing on its own, so each client is stopped
/// before it goes.
Future<void> _dropCachedClients(String atSign) async {
  final keys = AtClientImpl.atClientInstanceMap.keys
      .whereType<String>()
      .where((key) => key == atSign || key.startsWith('$atSign|'))
      .toList();
  for (final key in keys) {
    await (AtClientImpl.atClientInstanceMap[key] as AtClientImpl?)?.stop();
    AtClientImpl.atClientInstanceMap.remove(key);
  }
}

void main() {
  tearDown(() async {
    for (final c
        in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
      await c.stop();
    }
  });

  /// A self-retrofit changes the enrollment a client authenticates as while the
  /// old id keeps existing, so a caller still holding it has to reach the
  /// client that superseded it.
  group('a superseded enrollment id', () {
    const atSign = '@alice';
    AtClientPreference pref() =>
        AtClientPreference()..hiveStoragePath = 'test/hive';

    setUp(() async {
      await _dropCachedClients(atSign);
      AtClientImpl.supersededInstanceKeys.clear();
    });
    tearDown(() async {
      await _dropCachedClients(atSign);
      AtClientImpl.supersededInstanceKeys.clear();
    });

    test('resolves to the client that superseded it', () async {
      final storage = hiveStoreFor(atSign, pref());
      final settled = await AtClientImpl.create(atSign, 'wavi', pref(),
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          enrollmentId: 'enroll-new',
          storage: storage);
      AtClientImpl.supersededInstanceKeys['$atSign|enroll-old'] =
          '$atSign|enroll-new';

      final again = await AtClientImpl.create(atSign, 'wavi', pref(),
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          enrollmentId: 'enroll-old',
          storage: storage);

      expect(identical(again, settled), isTrue,
          reason: 'naming the id captured BEFORE a retrofit must reach the '
              'client that retrofitted, not build a second one for the same '
              'enrollment — a second connection, a second _init and a second '
              'startup tail taking the same mint locks, filed over the first');
      expect(
          AtClientImpl.atClientInstanceMap.keys
              .where((k) => k is String && k.startsWith('$atSign|')),
          hasLength(1),
          reason: 'and one enrollment must still be one cache entry');
    });

    test('with no supersession recorded, the two are different clients',
        () async {
      // NOTE: two clients live at the same moment need separate storage — one
      // location holds one.
      final first = await AtClientImpl.create(atSign, 'wavi', pref(),
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          enrollmentId: 'enroll-new',
          storage:
              InMemoryAtClientStorage(atSign: atSign, closedByClient: true));
      final other = await AtClientImpl.create(atSign, 'wavi', pref(),
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          enrollmentId: 'enroll-old',
          storage:
              InMemoryAtClientStorage(atSign: atSign, closedByClient: true));

      expect(identical(other, first), isFalse,
          reason: 'two enrollment ids with nothing linking them are two '
              'principals, which is what the cache key exists to keep apart');
    });

    test('a supersession pointing at nothing leaves the caller where it was',
        () async {
      AtClientImpl.supersededInstanceKeys['$atSign|enroll-old'] =
          '$atSign|evicted';

      final built = await AtClientImpl.create(atSign, 'wavi', pref(),
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          enrollmentId: 'enroll-old',
          storage: hiveStoreFor(atSign, pref()));

      expect((built as AtClientImpl).enrollmentId, 'enroll-old');
      expect(AtClientImpl.atClientInstanceMap.containsKey('$atSign|enroll-old'),
          isTrue,
          reason: 'it built and filed under what was asked for, rather than '
              'following a supersession whose target has been evicted');
    });
  });

  group('A group of at client impl create tests', () {
    final String atSign = '@alice';
    setUp(() async {
      await _dropCachedClients(atSign);
      AtClientManager.getInstance().removeAllChangeListeners();
    });
    tearDown(() async {
      for (final c
          in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
        await c.stop();
      }
      await _dropCachedClients(atSign);
      AtClientManager.getInstance().removeAllChangeListeners();
    });

    test('test current atsign', () async {
      final preference = AtClientPreference()
        ..syncRegex = '.wavi'
        ..hiveStoragePath = 'test/hive';
      AtClient atClient = await AtClientImpl.create(atSign, 'wavi', preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, preference));
      expect(atClient.getCurrentAtSign(), atSign);
    });
    test('test current atsign - backward compatibility', () async {
      final preference = AtClientPreference()
        ..syncRegex = '.wavi'
        ..hiveStoragePath = 'test/hive';
      AtClient atClient = await AtClientImpl.create(atSign, 'wavi', preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, preference));
      expect(atClient.getCurrentAtSign(), atSign);
    });
    test('test preference', () async {
      final preference = AtClientPreference()
        ..syncRegex = '.wavi'
        ..hiveStoragePath = 'test/hive';
      AtClient atClient = await AtClientImpl.create(atSign, 'wavi', preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, preference));
      expect(atClient.getPreferences()!.syncRegex, '.wavi');
    });
  });

  group('A group of tests on switch atSign event', () {
    String atSign = '@alice';
    String namespace = 'wavi';
    AtClientPreference atClientPreference = AtClientPreference()
      ..hiveStoragePath = 'test/hive';

    setUp(() async {
      await _dropCachedClients(atSign);
      AtClientManager.getInstance().removeAllChangeListeners();
    });

    tearDown(() async {
      for (final c
          in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
        await c.stop();
      }
      await _dropCachedClients(atSign);
      AtClientManager.getInstance().removeAllChangeListeners();
    });

    Future<AtClient> build(String atSign) => buildAtClient(
        atSign: atSign,
        namespace: namespace,
        preference: atClientPreference,
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        atKeysIo: noKeysFor(atSign),
        storage: hiveStoreFor(atSign, atClientPreference));

    test('A test to verify change', () async {
      final atClientManager = AtClientManager.getInstance();
      atClientManager.use(await build(atSign));

      expect(atClientManager.getChangeListenersSize(), 0);
      atClientManager.use(await build('@bob'));
      expect(atClientManager.getChangeListenersSize(), 0);
    });

    test(
        'A test to verify switch atSign event when switching between same atSign',
        () async {
      final atClientManager = AtClientManager.getInstance();
      final client = await build(atSign);
      atClientManager.use(client);

      expect(atClientManager.getChangeListenersSize(), 0);
      atClientManager.use(client);
      atClientManager.use(client);
      atClientManager.use(client);
      atClientManager.use(client);
      expect(atClientManager.getChangeListenersSize(), 0);
    });

    test('A test to verify atSigns switched multiple times', () async {
      final atClientManager = AtClientManager.getInstance();
      final alice = await build('@alice');
      final bob = await build('@bob');
      final emoji = await build('@emoji');
      atClientManager.use(alice);
      atClientManager.use(bob);
      atClientManager.use(alice);
      atClientManager.use(bob);
      atClientManager.use(emoji);
      atClientManager.use(bob);

      expect(atClientManager.getChangeListenersSize(), 0,
          reason: 'the clients and their services register no change '
              'listeners, however often the current client changes');
      expect(atClientManager.atClient, same(bob));
    });

    test('A test to verify atSigns switched between three different atSign',
        () async {
      final atClientManager = AtClientManager.getInstance();
      atClientManager.use(await build('@alice'));
      atClientManager.use(await build('@bob'));
      final emoji = await build('@emoji');
      atClientManager.use(emoji);

      expect(atClientManager.getChangeListenersSize(), 0,
          reason: 'the clients and their services register no change '
              'listeners, however often the current client changes');
      expect(atClientManager.atClient, same(emoji));
    });
  });

  group('AtClientImpl.ensureLowerCase() functionality checks', () {
    late AtClientImpl client;
    AtClientPreference pref = AtClientPreference()
      ..hiveStoragePath = 'test/hive';
    test('Test AtClientImpl.ensureLowerCase() on an AtKey with no namespace',
        () async {
      AtKey key = AtKey()
        ..key = 'dummy'
        ..sharedBy = '@sender'
        ..sharedWith = '@receiver';

      client = await buildAtClient(
          atSign: '@sender',
          preference: pref,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor('@sender'),
          storage: hiveStoreFor('@sender', pref)) as AtClientImpl;

      //AtClientImpl.ensureLowerCase() has a void return type
      //this test is only to ensure that when this method is run
      //with an AtKey with namespace 'null', it does not throw an exception
      expect(client.ensureLowerCase(key), null);
      //this test is considered to be passing when the method does not throw
      // an exception/error while executing
    });

    test(
        'Test for AtClientImpl.ensureLowerCase() on an AtKey with upper case chars in namespace',
        () async {
      AtKey key = AtKey()
        ..key = 'lowercase'
        ..namespace = 'cAsEsEnSiTiVe'
        ..sharedBy = '@sender'
        ..sharedWith = '@receiver';

      //AtClientImpl.ensureLowerCase() has a void return type
      expect(client.ensureLowerCase(key), null); //errorless execution test
      expect(key.namespace,
          'casesensitive'); //namespace should be converted to lower case
    });

    test(
        'Test AtClientImpl.ensureLowerCase() on an AtKey with upper case chars in key and namespace',
        () async {
      AtKey key = AtKey()
        ..key = 'uPpErCasE'
        ..namespace = 'cAsEsEnSiTiVe'
        ..sharedBy = '@sender'
        ..sharedWith = '@receiver';

      //AtClientImpl.ensureLowerCase() has a void return type
      expect(client.ensureLowerCase(key), null); //errorless execution test
      expect(key.namespace,
          'casesensitive'); //namespace should be converted to lower case
      expect(key.key, 'uppercase'); //key should be converted to lower case
    });
  });

  group('A group of tests related to apkam/enrollments', () {
    AtClientPreference pref = AtClientPreference()
      ..hiveStoragePath = 'test/hive';
    test(
        'A test to verify enrollmentId is set in atClient after calling buildAtClient',
        () async {
      final testEnrollmentId = 'abc123';
      final atClient = await buildAtClient(
          atSign: '@alice',
          namespace: 'wavi',
          preference: pref,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor('@alice'),
          enrollmentId: testEnrollmentId,
          storage: hiveStoreFor('@alice', pref));
      expect(atClient.enrollmentId, testEnrollmentId);
    });

    MockRemoteSecondary mockRemoteSecondary = MockRemoteSecondary();

    test('verify behaviour of fetchEnrollmentRequests()', () async {
      String currentAtsign = '@apkam';
      String enrollKey1 =
          '0acdeb4d-1a2e-43e4-93bd-378f1d366ea7.new.enrollments.__manage$currentAtsign';
      String enrollValue1 =
          '{"appName":"buzz","deviceName":"pixel","namespace":{"buzz":"rw"}}';
      String enrollKey2 =
          '9beefa26-3384-4f10-81a6-0deaa4332669.new.enrollments.__manage$currentAtsign';
      String enrollValue2 =
          '{"appName":"buzz","deviceName":"pixel","namespace":{"buzz":"rw"}}';
      String enrollKey3 =
          'a6bbef17-c7bf-46f4-a172-1ed7b3b443bc.new.enrollments.__manage$currentAtsign';
      String enrollValue3 =
          '{"appName":"buzz","deviceName":"pixel","namespace":{"buzz":"rw"}}';
      when(() =>
          mockRemoteSecondary.executeCommand('enroll:list\n',
              auth: true)).thenAnswer((_) => Future.value('data:{"$enrollKey1":'
          '$enrollValue1,"$enrollKey2":$enrollValue2,"$enrollKey3":$enrollValue3}'));

      AtClient? client = await AtClientImpl.create(currentAtsign, 'buzz', pref,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(currentAtsign),
          remoteSecondary: mockRemoteSecondary,
          storage: hiveStoreFor(currentAtsign, pref));
      client.enrollmentService =
          EnrollmentServiceImpl(client, AtEnrollment.create());
      AtClientImpl? clientImpl = client as AtClientImpl;

      List<Enrollment> requests =
          await clientImpl.enrollmentService!.fetchEnrollmentRequests();
      expect(requests.length, 3);
      expect(requests[0].enrollmentId,
          enrollKey1.substring(0, enrollKey1.indexOf('.')));
      expect(requests[0].appName, jsonDecode(enrollValue1)['appName']);
      expect(requests[0].deviceName, jsonDecode(enrollValue1)['deviceName']);
      expect(requests[0].namespace, jsonDecode(enrollValue1)['namespace']);

      expect(requests[1].enrollmentId,
          enrollKey2.substring(0, enrollKey1.indexOf('.')));
      expect(requests[1].appName, jsonDecode(enrollValue2)['appName']);
      expect(requests[1].deviceName, jsonDecode(enrollValue2)['deviceName']);
      expect(requests[1].namespace, jsonDecode(enrollValue2)['namespace']);

      expect(requests[2].enrollmentId,
          enrollKey3.substring(0, enrollKey1.indexOf('.')));
      expect(requests[2].appName, jsonDecode(enrollValue3)['appName']);
      expect(requests[2].deviceName, jsonDecode(enrollValue3)['deviceName']);
      expect(requests[2].namespace, jsonDecode(enrollValue3)['namespace']);
    });
  });

  group('A group of tests related to set SPP', () {
    String atSign = '@alice';
    RemoteSecondary mockRemoteSecondary = MockRemoteSecondary();
    test(
        'A test to verify exception is thrown when SPP contains special characters',
        () async {
      String invalidSPP = 'abc#12';
      final atClient = await buildAtClient(
          atSign: atSign,
          namespace: 'wavi',
          preference: AtClientPreference()..hiveStoragePath = 'test/hive',
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreAt(atSign, 'test/hive'));
      expect(
          () async => await atClient.setSPP(invalidSPP),
          throwsA(predicate((dynamic e) =>
              e is AtClientException &&
              e.message == '$invalidSPP is not a valid SPP')));
    });

    test(
        'A test to verify exception is thrown when SPP exceeds the character length',
        () async {
      String invalidSPP = 'abc1234';
      AtClientPreference pref = AtClientPreference()
        ..hiveStoragePath = 'test/hive';
      final atClient = await buildAtClient(
          atSign: atSign,
          namespace: 'wavi',
          preference: pref,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, pref));
      expect(
          () async => await atClient.setSPP(invalidSPP),
          throwsA(predicate((dynamic e) =>
              e is AtClientException &&
              e.message == '$invalidSPP should be 6 characters')));
    });

    test('A test to verify SPP is created successfully', () async {
      AtClientPreference pref = AtClientPreference()
        ..hiveStoragePath = 'test/hive';
      AtClient atClient = await AtClientImpl.create(atSign, 'wavi', pref,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          remoteSecondary: mockRemoteSecondary,
          storage: hiveStoreFor(atSign, pref));

      when(() => mockRemoteSecondary.executeCommand(
          any(that: startsWith('otp:put:ABC123')),
          auth: true)).thenAnswer((_) async => await Future.value('data:ok'));

      AtResponse atResponse =
          await atClient.setSPP('ABC123', expiry: AtClient.defaultSppExpiry);
      expect(atResponse.response, 'ok');
    });
    tearDown(() async {
      await _dropCachedClients(atSign);
    });
  });
  group('A group of test to validate max length of a key', () {
    MockRemoteSecondary mockRemoteSecondary = MockRemoteSecondary();
    test('test max length for put method', () async {
      AtClientPreference pref = AtClientPreference()
        ..hiveStoragePath = 'test/hive';
      AtClient? client = await AtClientImpl.create('@alice', 'buzz', pref,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor('@alice'),
          remoteSecondary: mockRemoteSecondary,
          storage: hiveStoreFor('@alice', pref));
      var key = TestUtils.createRandomString(250);
      var atKey = AtKey.fromString('$key@alice');

      expect(
          () async => await client.put(atKey, 'hello'),
          throwsA(predicate((dynamic e) =>
              e is AtClientException &&
              e.message ==
                  'Key length exceeds maximum permissible length of 248 characters')));
    });
  });

  group('a reused AtKey put without encryption', () {
    final remote = MockRemoteSecondary();
    setUp(() async {
      await _dropCachedClients('@alice');
      registerFallbackValue(FakeLookupVerbBuilder());
      when(() => remote.executeVerb(any()))
          .thenAnswer((_) => Future.value('data:1'));
    });
    tearDown(() async {
      await _dropCachedClients('@alice');
    });

    test('is written with none of the encryption an earlier put left on it',
        () async {
      final client = await AtClientImpl.create(
        '@alice',
        'buzz',
        AtClientPreference()..hiveStoragePath = 'test/hive',
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        remoteSecondary: remote,
        atKeysIo: await typedKeyfile('@alice'),
        storage: hiveStoreAt('@alice', 'test/hive'),
      );
      final atKey = (AtKey.shared('phone',
              namespace: 'buzz', sharedBy: '@alice')
            ..sharedWith('@bob'))
          .build()
        ..metadata.isEncrypted = true
        ..metadata.ivNonce = 'ivFromAnEarlierPut'
        ..metadata.appMetadata = AppMetadata(providerId: 'earlier-provider');

      await client.put(atKey, 'plain',
          putRequestOptions: PutRequestOptions()
            ..shouldEncrypt = false
            ..useRemoteAtServer = true);

      final sent = verify(() => remote.executeVerb(captureAny())).captured;
      final update = sent.whereType<UpdateVerbBuilder>().single;
      expect(update.value, 'plain');
      expect(update.atKey.metadata.isEncrypted, isFalse,
          reason: 'a plaintext record marked encrypted is read back through '
              'a decryption it never had');
      expect(update.atKey.metadata.ivNonce, isNull);
      expect(update.atKey.metadata.appMetadata, isNull);
    });

    test('keeps the metadata a value its caller encrypted was sealed under',
        () async {
      final client = await AtClientImpl.create(
        '@alice',
        'buzz',
        AtClientPreference()..hiveStoragePath = 'test/hive',
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        remoteSecondary: remote,
        atKeysIo: await typedKeyfile('@alice'),
        storage: hiveStoreAt('@alice', 'test/hive'),
      );
      final atKey =
          (AtKey.shared('phone', namespace: 'buzz', sharedBy: '@alice')
                ..sharedWith('@bob'))
              .build()
            ..metadata.isEncrypted = true
            ..metadata.ivNonce = 'ivItWasSealedUnder'
            ..metadata.appMetadata = AppMetadata(
                providerId: 'sealing-provider',
                additional: {'destination': '@bob'});

      await client.put(atKey, 'sealed',
          putRequestOptions: PutRequestOptions()
            ..shouldEncrypt = false
            ..alreadyEncrypted = true
            ..useRemoteAtServer = true);

      final sent = verify(() => remote.executeVerb(captureAny())).captured;
      final metadata =
          sent.whereType<UpdateVerbBuilder>().single.atKey.metadata;
      expect(metadata.isEncrypted, isTrue,
          reason: 'a reader decrypts only a value flagged encrypted');
      expect(metadata.ivNonce, 'ivItWasSealedUnder');
      expect(metadata.appMetadata?.providerId, 'sealing-provider',
          reason: 'the provider id routes the decrypt, and the content key '
              'sibling copy names its recipient in the same record');
      expect(metadata.appMetadata?.additional, {'destination': '@bob'});
    });
  });

  group(
      'A group of tests to validate AtClient registers providers in CryptoRegistry',
      () {
    MockRemoteSecondary mockRemoteSecondary = MockRemoteSecondary();
    MockLocalSecondary mockLocalSecondary = MockLocalSecondary();
    setUp(() async {
      await _dropCachedClients('@alice');
      registerFallbackValue(FakeLookupVerbBuilder());
      when(() => mockLocalSecondary.executeVerb(any()))
          .thenAnswer((_) => Future.value('yuh'));
      when(() => mockRemoteSecondary.executeVerb(any()))
          .thenAnswer((_) => Future.value('yuh'));
    });
    test('defaults to the legacy crypto config when none is configured',
        () async {
      AtClientPreference preferences = AtClientPreference()
        ..hiveStoragePath = 'test/hive';
      AtClient ac = await AtClientImpl.create(
        '@alice',
        'buzz',
        preferences,
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        remoteSecondary: mockRemoteSecondary,
        atKeysIo: await typedKeyfile('@alice'),
        storage: hiveStoreFor('@alice', preferences),
      );
      // No crypto config => the legacy default. The built-in legacy provider
      // is the runtime's fallback, so it is intentionally not in the config
      // list.
      final config = CryptoConfig.forClient(ac);
      expect(config.defaultProviderId, 'legacy');
      expect(config.lookup('legacy'), isNull);
      expect(config.lookup('bubblesort'), isNull);

      // NOTE: resolving into the preference would hand the next atSign built
      // from the same preference object whatever this one resolved.
      expect(ac.getPreferences()?.crypto, same(const CryptoConfig.eraDefault()),
          reason: 'the SDK resolves the default; it does not write it back — '
              'the preference still holds the untouched marker');
    });

    test(
        'the default posture keeps writes on the legacy provider in the adopted era set',
        () async {
      // NOTE: a bare preference is `PqPosture.pqReady`, not legacy — pqReady
      // reads post-quantum records and legacy does not, so this arm covers the
      // default posture and not the legacy one.
      AtClientPreference preferences = AtClientPreference()
        ..hiveStoragePath = 'test/hive';
      AtClient ac = await AtClientImpl.create(
        '@alice',
        'buzz',
        preferences,
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        remoteSecondary: mockRemoteSecondary,
        atKeysIo: await typedKeyfile('@alice'),
        storage: hiveStoreFor('@alice', preferences),
      );

      final config = CryptoConfig.eraDefaultFor(ac)!;
      expect(config.defaultProviderId, legacyCryptoProviderId,
          reason: 'the 3.x default writes with the legacy provider');
      expect(config.lookup(symmetricAesGcmCryptoProviderId), isNull,
          reason: 'the default posture registers no post-quantum provider, so '
              'a record sent by a later peer does not open here');
      final ready = await AtClientImpl.create(
        '@ready',
        'buzz',
        AtClientPreference(posture: PqPosture.pqReady)
          ..hiveStoragePath = 'test/hive',
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        remoteSecondary: mockRemoteSecondary,
        atKeysIo: await typedKeyfile('@ready'),
        storage: hiveStoreAt('@ready', 'test/hive'),
      );
      expect(
          CryptoConfig.eraDefaultFor(ready)!
              .lookup(symmetricAesGcmCryptoProviderId),
          isNotNull,
          reason: 'the control: a stage that configures the providers still '
              'resolves them, so the row above is about the DEFAULT and not '
              'about a build that dropped them everywhere');
    });

    test('the legacy posture advertises no key package and asks for nothing',
        () async {
      // NOTE: advertising a key package this posture cannot use is the harmful
      // half — a peer seals to it and the record comes back refused.
      AtClientPreference preferences =
          AtClientPreference(posture: PqPosture.legacy)
            ..hiveStoragePath = 'test/hive';
      AtClient ac = await AtClientImpl.create('@alice', 'buzz', preferences,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          remoteSecondary: mockRemoteSecondary,
          atKeysIo: await typedKeyfile('@alice'),
          storage: hiveStoreFor('@alice', preferences));

      final gates = (ac as AtClientImpl).pqBootstrap!.gates;
      // Every gate, listed rather than sampled: this client does nothing at
      // all, and a sample would let a step back in unnoticed.
      expect([
        gates.hydrateHeldSecrets,
        gates.collectConveyedKeys,
        gates.startEnvelopeListener,
        gates.mintInUseSigningKeys,
        gates.refreshOwnLinks,
        gates.reconcileKeyPackage,
        gates.seedNamespaceKeys,
        gates.requestRootPrivate,
        gates.requestMissingPrivates,
        gates.anchorOwnKeys,
        gates.sweepUnanchoredEnrollments,
        gates.reconcileEnrollmentSnapshot,
        gates.askOnReadMiss,
      ], everyElement(isFalse),
          reason: 'a posture configuring no post-quantum providers is the arm '
              'the rollout is debugged against; anything it does is something '
              'a comparison against it cannot attribute');
      expect(gates.collectConveyedKeys, isFalse,
          reason: 'the collect step files conveyed material into the keyfile '
              'and publishes _apsk through register(); this client can open '
              'none of what it would file');
      expect(gates.startEnvelopeListener, isFalse,
          reason: 'a sweep timer, a sync listener and a notification '
              'subscription, watching an address no peer can learn');
      expect(gates.reconcileEnrollmentSnapshot, isFalse,
          reason: 'not a wire write, but a write to the user\'s credential '
              'file, which the ruling forbids just as squarely');
    });

    // NOTE: a gate declared with an initialiser, as nullable, or beside
    // another in one declaration is still a gate, so each of those shapes is
    // read too.
    List<String> gateFields() =>
        RegExp(r'^  final bool\?? ([^;]+);', multiLine: true)
            .allMatches(File.fromUri(Isolate.resolvePackageUriSync(Uri.parse(
                    'package:at_client/src/client/pq_startup_gates.dart'))!)
                .readAsStringSync())
            .expand((m) => m.group(1)!.split(','))
            .map((declared) => RegExp(r'\w+').firstMatch(declared)!.group(0)!)
            .toList();

    test('every gate on PqStartupGates is covered by the inert arm above', () {
      final fields = gateFields();
      expect(fields, isNotEmpty,
          reason: 'if this finds nothing the count below proves nothing');
      expect(fields, hasLength(13),
          reason: 'PqStartupGates gained or lost a gate. Add it to the inert '
              'arm above and to PqStartupGates.inert(), then move this number '
              '— the gates are: ${fields.join(', ')}');
    });

    test(
        'given a set with one gate off, when it is printed, compared and '
        'hashed, then it names that gate alone, differs from the default and '
        'from every other such set, and equals one built alike, for every '
        'gate field', () {
      final fields = gateFields();
      expect(fields, isNotEmpty,
          reason: 'if this finds nothing the loop below proves nothing');
      PqStartupGates oneOff(String field) {
        try {
          return Function.apply(
              PqStartupGates.new, const [], {Symbol(field): false});
        } on NoSuchMethodError {
          fail('no constructor parameter sets the gate $field');
        }
      }

      for (final field in fields) {
        final gates = oneOff(field);
        expect('$gates', 'every step but $field',
            reason: 'a gate missing from the list that ==, hashCode and '
                'toString read, or listed under another gate\'s name, is '
                'ignored by all three');
        expect(gates, isNot(const PqStartupGates()),
            reason: '== must see $field off');
        expect(gates, oneOff(field),
            reason: '== is by value, so two sets built alike are equal');
        expect(gates.hashCode, oneOff(field).hashCode,
            reason: 'equal sets must hash alike');
        for (final other in fields.where((other) => other != field)) {
          expect(gates, isNot(oneOff(other)),
              reason: '== must tell $field off from $other off');
        }
      }
    });

    test(
        'given every gate off, when the set is printed, then it names every '
        'gate field in declaration order', () {
      final fields = gateFields();
      expect(fields, isNotEmpty,
          reason: 'if this finds nothing the comparison below proves nothing');
      expect(const PqStartupGates.inert().toString(),
          'every step but ${fields.join(', ')}',
          reason: 'toString promises declaration order');
    });

    test('given every gate on, when the set is printed, then it says so', () {
      expect(const PqStartupGates().toString(), 'every step');
    });

    test('a configuring posture leaves both steps on', () async {
      AtClientPreference preferences =
          AtClientPreference(posture: PqPosture.pqReady)
            ..hiveStoragePath = 'test/hive';
      AtClient ac = await AtClientImpl.create('@bob', 'buzz', preferences,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          remoteSecondary: mockRemoteSecondary,
          atKeysIo: await typedKeyfile('@bob'),
          storage: hiveStoreFor('@bob', preferences));

      final gates = (ac as AtClientImpl).pqBootstrap!.gates;
      expect([
        gates.hydrateHeldSecrets,
        gates.collectConveyedKeys,
        gates.startEnvelopeListener,
        gates.mintInUseSigningKeys,
        gates.refreshOwnLinks,
        gates.reconcileKeyPackage,
        gates.seedNamespaceKeys,
        gates.requestRootPrivate,
        gates.requestMissingPrivates,
        gates.anchorOwnKeys,
        gates.sweepUnanchoredEnrollments,
        gates.reconcileEnrollmentSnapshot,
        gates.askOnReadMiss,
      ], everyElement(isTrue),
          reason: 'without this the row above passes just as well for a build '
              'that switched the startup off for every posture');
    });

    test('the legacy posture configures no post-quantum providers', () async {
      AtClientPreference preferences =
          AtClientPreference(posture: PqPosture.legacy)
            ..hiveStoragePath = 'test/hive';
      AtClient ac = await AtClientImpl.create(
        '@alice',
        'buzz',
        preferences,
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        remoteSecondary: mockRemoteSecondary,
        atKeysIo: await typedKeyfile('@alice'),
        storage: hiveStoreFor('@alice', preferences),
      );

      final config = CryptoConfig.eraDefaultFor(ac)!;
      expect(config.defaultProviderId, legacyCryptoProviderId);
      expect(config.lookup(symmetricAesGcmCryptoProviderId), isNull,
          reason: 'the axis that makes this stage a stand-in for a '
              'pre-capability build rather than a conservatively configured '
              'current one');
      expect(config.lookup(nskeyCryptoProviderId), isNull,
          reason: 'and the conveyance provider with it — half a set would let '
              'a record resolve one hop and fail at the next');
    });

    test('the pqActive posture makes PQ writes the adopted era default',
        () async {
      AtClientPreference preferences =
          AtClientPreference(posture: PqPosture.pqActive)
            ..hiveStoragePath = 'test/hive';
      AtClient ac = await AtClientImpl.create(
        '@alice',
        'buzz',
        preferences,
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        remoteSecondary: mockRemoteSecondary,
        atKeysIo: await typedKeyfile('@alice'),
        storage: hiveStoreFor('@alice', preferences),
      );

      final config = CryptoConfig.eraDefaultFor(ac)!;
      expect(config.defaultProviderId, symmetricAesGcmCryptoProviderId,
          reason: 'the 4.0 posture: new data goes out under the nskey data '
              'path, not the legacy provider');
      expect(config.lookup(nskeyCryptoProviderId), isNotNull);
      expect(ac.getPreferences()?.crypto, same(const CryptoConfig.eraDefault()),
          reason: 'the posture moves the era, not the app\'s preference — an '
              'app-named crypto config would still win');
    });

    test('registers configured crypto providers during at_client creation',
        () async {
      final provider = _RecordingCryptoProvider('test-provider');
      AtClientPreference preferences = AtClientPreference()
        ..hiveStoragePath = 'test/hive'
        ..crypto = CryptoConfig(
          defaultProviderId: 'test-provider',
          providers: [provider],
        );

      AtClient ac = await AtClientImpl.create(
        '@alice',
        'buzz',
        preferences,
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        remoteSecondary: mockRemoteSecondary,
        atKeysIo: await typedKeyfile('@alice'),
        storage: hiveStoreFor('@alice', preferences),
      );

      expect(CryptoConfig.forClient(ac).lookup('test-provider'),
          isA<CryptoProvider>());
    });

    test('throws when configured default crypto provider is not registered',
        () async {
      AtClientPreference preferences = AtClientPreference()
        ..hiveStoragePath = 'test/hive'
        ..crypto = const CryptoConfig(
          defaultProviderId: 'missing-provider',
        );

      final keysIo = await typedKeyfile('@alice');
      await expectLater(
        () => AtClientImpl.create(
          '@alice',
          'buzz',
          preferences,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          remoteSecondary: mockRemoteSecondary,
          atKeysIo: keysIo,
          storage: hiveStoreFor('@alice', preferences),
        ),
        throwsA(isA<CryptoProviderNotRegistered>()),
      );
    });

    test(
        'adopts the new crypto config when a cached AtClient is re-used with '
        'an updated preference', () async {
      // First creation registers only the legacy provider.
      final storage = hiveStoreAt('@alice', 'test/hive');
      AtClient ac1 = await AtClientImpl.create(
        '@alice',
        'buzz',
        AtClientPreference()
          ..hiveStoragePath = 'test/hive'
          ..crypto = const CryptoConfig(defaultProviderId: 'legacy'),
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        remoteSecondary: mockRemoteSecondary,
        atKeysIo: await typedKeyfile('@alice'),
        storage: storage,
      );
      expect(CryptoConfig.forClient(ac1).lookup('late-provider'), isNull);

      // Re-creating the same atSign re-uses the cached instance; the new
      // preference's crypto config is adopted onto it (no rebuild).
      final provider = _RecordingCryptoProvider('late-provider');
      AtClient ac2 = await AtClientImpl.create(
        '@alice',
        'buzz',
        AtClientPreference()
          ..hiveStoragePath = 'test/hive'
          ..crypto = CryptoConfig(
            defaultProviderId: 'legacy',
            providers: [provider],
          ),
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        remoteSecondary: mockRemoteSecondary,
        atKeysIo: await typedKeyfile('@alice'),
        storage: storage,
      );

      expect(identical(ac1, ac2), true);
      expect(CryptoConfig.forClient(ac2).lookup('late-provider'),
          isA<CryptoProvider>());
    });

    test('stores the injected atKeysIo', () async {
      final keysIo = await typedKeyfile('@alice');
      AtClient ac = await AtClientImpl.create(
        '@alice',
        'buzz',
        AtClientPreference()..hiveStoragePath = 'test/hive',
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        remoteSecondary: mockRemoteSecondary,
        atKeysIo: keysIo,
        storage: hiveStoreAt('@alice', 'test/hive'),
      );

      expect(identical(ac.atKeysIo, keysIo), true);
    });

    test(
        'cached re-use retains the original atKeysIo (no adoption, unlike '
        'crypto config)', () async {
      final firstKeysIo = await typedKeyfile('@alice');
      final storage = hiveStoreAt('@alice', 'test/hive');
      AtClient ac1 = await AtClientImpl.create(
        '@alice',
        'buzz',
        AtClientPreference()..hiveStoragePath = 'test/hive',
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        remoteSecondary: mockRemoteSecondary,
        atKeysIo: firstKeysIo,
        storage: storage,
      );

      AtClient ac2 = await AtClientImpl.create(
        '@alice',
        'buzz',
        AtClientPreference()..hiveStoragePath = 'test/hive',
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        remoteSecondary: mockRemoteSecondary,
        atKeysIo: await typedKeyfile('@alice'),
        storage: storage,
      );

      expect(identical(ac1, ac2), true);
      expect(identical(ac2.atKeysIo, firstKeysIo), true);
    });
  });
}

class _RecordingCryptoProvider extends CryptoProvider {
  @override
  final String id;

  _RecordingCryptoProvider(this.id);

  @override
  Future<String> encrypt(
      CryptoContext context, AtKey atKey, String value) async {
    atKey.metadata.appMetadata = AppMetadata(providerId: id);
    atKey.metadata.isEncrypted = true;
    return value;
  }

  @override
  Future<String> decrypt(
      CryptoContext context, AtKey atKey, String value) async {
    return value;
  }
}
