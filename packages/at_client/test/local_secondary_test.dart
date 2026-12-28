import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client_io.dart';
import 'package:at_client/memory.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_client/src/storage/memory/memory_at_key_value_store.dart';
import 'package:at_client/src/util/encryption_util.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart';
import 'package:at_persistence_secondary_server/hive.dart';
import 'package:hive/hive.dart';
import 'package:test/test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:at_lookup/at_lookup.dart' show AtLookUpException;

import 'test_utils/mocks.dart';
import 'test_utils/test_utils.dart';
import 'test_utils/hive_store.dart';
import 'test_utils/local_secondary_over.dart';
import 'test_utils/memory_sync_queue.dart';
import 'test_utils/no_keys.dart';
import 'test_utils/transport.dart';

class MockSecondaryKeyStore extends Mock
    implements AtKeyValueStore<String, AtData, AtMetaData?> {
  static const String hiddenKey1 = 'public:__location.wavi@alice';
  static const String hiddenKey2 = '_profilePic.wavi@alice';
  static const String nonHiddenKey1 = 'public:nickname.wavi@alice';
  static const String nonHiddenKey2 = 'some.self.key.wavi@alice';
  static const String otherWaviHiddenKey = 'public:__location.other_wavi@alice';
  static const String waviOtherHiddenKey = 'public:__location.wavi_other@alice';
  static const String otherWaviOtherHiddenKey =
      'public:__location.other_wavi_other@alice';
  static const String otherWaviNonHiddenKey =
      'public:nickname.other_wavi@alice';
  static const String waviOtherNonHiddenKey =
      'public:nickname.wavi_other@alice';
  static const String otherWaviOtherNonHiddenKey =
      'public:nickname.other_wavi_other@alice';
  static const List<String> keysInKeyStore = [
    nonHiddenKey1,
    hiddenKey1,
    otherWaviHiddenKey,
    nonHiddenKey2,
    hiddenKey2,
    otherWaviNonHiddenKey,
    waviOtherHiddenKey,
    otherWaviOtherHiddenKey,
    waviOtherNonHiddenKey,
    otherWaviOtherNonHiddenKey
  ];

  @override
  Future<Stream<String>> getKeys({String? regex}) async {
    if (regex != null) {
      RegExp re = RegExp(regex);
      return Stream.fromIterable(
          keysInKeyStore.where((key) => key.contains(re)));
    }
    return Stream.fromIterable(keysInKeyStore);
  }

  // The scan tests only exercise getKeys; reads (used incidentally by the
  // key-material read during AtClientImpl.create) resolve to null.
  @override
  Future<AtData?> get(String key) async => null;

  @override
  Future<AtMetaData?> getMeta(String key) async => null;

  // No TTL/TTB entries — the expiry/availability timer surfaces the
  // AtClient bootstrap consults are all no-ops.
  @override
  Future<DateTime?> nextExpiresAt() async => null;

  @override
  Future<DateTime?> nextAvailableAt({DateTime? asOf}) async => null;

  @override
  Future<Stream<String>> peekNewlyAvailable(
          {required DateTime since, DateTime? asOf, int? limit}) async =>
      const Stream.empty();
}

/// An in-memory storage whose keystore is [_keyStore], so a client built on
/// it reads exactly what that keystore answers.
class _MockKeyStoreStorage extends InMemoryAtClientStorage {
  _MockKeyStoreStorage(this._keyStore, {required super.atSign})
      : super(closedByClient: true);

  final AtKeyValueStore<String, AtData, AtMetaData?> _keyStore;

  @override
  AtKeyValueStore<String, AtData, AtMetaData?> get keyStore => _keyStore;
}

class MockAtClientImpl extends Mock implements AtClientImpl {
  // NOTE: the same erasure: an unstubbed `lookUps` answers null into a
  // non-nullable function type, and the services read it off the impl.
  @override
  final AtLookUpFactory lookUps = loopbackLookUps();
  // NOTE: `implements` erases the concrete getter AtClientImpl carries, and an
  // unstubbed mocktail getter answers null, which the runtime refuses for the
  // non-nullable AtConnection; a Monitor built from this mock reads it.
  @override
  final AtConnection connection = AtConnection(
      atSign: '@alice',
      attempt: (_) async =>
          AtConnectionState.offline(AtConnectionCause.unattempted));
  @override
  SigningAlgoType get signingAlgoType => SigningAlgoType.rsa2048;
}

void main() {
  var storageDir = '${Directory.current.path}/test/hive';

  final String atSign = '@alice';

  group('A group of local secondary get keys test', () {
    setUp(() async {
      AtClientImpl.atClientInstanceMap.remove(atSign);
      await setupLocalStorage(storageDir, atSign);
    });
    tearDown(() async {
      // NOTE: the instance map is keyed (atSign, enrollmentId), so an enrolled
      // client is filed separately and holds its storage location until it is
      // stopped.
      for (final client
          in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
        await (client as AtClientImpl).stop();
      }
      AtClientImpl.atClientInstanceMap.remove(atSign);
      await tearDownLocalStorage(storageDir);
    });

    test('test get private key', () async {
      final preference = AtClientPreference()
        ..syncRegex = '.wavi'
        ..hiveStoragePath = 'test/hive';
      AtClient atClient = await AtClientImpl.create(atSign, 'wavi', preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, preference));
      atClient.syncService = MockSyncService();
      final localSecondary = localSecondaryOver(atClient,
          syncQueue: memorySyncQueue(),
          keyStore: atClient.getLocalSecondary()!.keyStore);
      final pkamPrivateKey = RsaKeyPair.generate().atPrivateKey.privateKey;
      final success = await localSecondary.putValue(
          AtConstants.atPkamPrivateKey, pkamPrivateKey);
      expect(success, true);
      expect(await localSecondary.getPkamPrivateKey(), pkamPrivateKey);
    });

    test('test get public key', () async {
      final preference = AtClientPreference()
        ..syncRegex = '.wavi'
        ..hiveStoragePath = 'test/hive';
      AtClient atClient = await AtClientImpl.create(atSign, 'wavi', preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, preference));
      atClient.syncService = MockSyncService();
      final localSecondary = localSecondaryOver(atClient,
          syncQueue: memorySyncQueue(),
          keyStore: atClient.getLocalSecondary()!.keyStore);
      final pkamPublicKey = RsaKeyPair.generate().atPublicKey.publicKey;
      final success = await localSecondary.putValue(
          AtConstants.atPkamPublicKey, pkamPublicKey);
      expect(success, true);
      expect(await localSecondary.getPkamPublicKey(), pkamPublicKey);
    });

    test('test get encryption private key', () async {
      final preference = AtClientPreference()
        ..syncRegex = '.wavi'
        ..hiveStoragePath = 'test/hive';
      AtClient atClient = await AtClientImpl.create(atSign, 'wavi', preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, preference));
      atClient.syncService = MockSyncService();
      final localSecondary = localSecondaryOver(atClient,
          syncQueue: memorySyncQueue(),
          keyStore: atClient.getLocalSecondary()!.keyStore);
      final encryptionPrivateKey =
          RsaKeyPair.generate().atPrivateKey.privateKey;
      final success = await localSecondary.putValue(
          AtConstants.atEncryptionPrivateKey, encryptionPrivateKey);
      expect(success, true);
      expect(
          await localSecondary.getEncryptionPrivateKey(), encryptionPrivateKey);
    });

    test('test get encryption public key', () async {
      final preference = AtClientPreference()
        ..syncRegex = '.wavi'
        ..hiveStoragePath = 'test/hive';
      AtClient atClient = await AtClientImpl.create(atSign, 'wavi', preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, preference));
      atClient.syncService = MockSyncService();
      final localSecondary = localSecondaryOver(atClient,
          syncQueue: memorySyncQueue(),
          keyStore: atClient.getLocalSecondary()!.keyStore);
      final encryptionPublicKey = RsaKeyPair.generate().atPublicKey.publicKey;
      final success = await localSecondary.putValue(
          '${AtConstants.atEncryptionPublicKey}$atSign', encryptionPublicKey);
      expect(success, true);
      expect(await localSecondary.getEncryptionPublicKey(atSign),
          encryptionPublicKey);
    });

    test('test get self encryption key', () async {
      final preference = AtClientPreference()
        ..syncRegex = '.wavi'
        ..hiveStoragePath = 'test/hive';
      AtClient atClient = await AtClientImpl.create(atSign, 'wavi', preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, preference));
      atClient.syncService = MockSyncService();
      final localSecondary = localSecondaryOver(atClient,
          syncQueue: memorySyncQueue(),
          keyStore: atClient.getLocalSecondary()!.keyStore);
      final selfEncryptionKey = EncryptionUtil.generateAESKey();
      final success = await localSecondary.putValue(
          AtConstants.atEncryptionSelfKey, selfEncryptionKey);
      expect(success, true);
      expect(await localSecondary.getEncryptionSelfKey(), selfEncryptionKey);
    });
  });

  /// Catalogue: features/at_client/local_store_refuses_expect.feature
  group('The local store refuses an update that expects:', () {
    const name = 'phone.wavi@alice';
    late MemoryAtKeyValueStore keyStore;
    late LocalSecondary local;

    setUp(() {
      final atClient = MockAtClient();
      when(() => atClient.getCurrentAtSign()).thenReturn(atSign);
      when(() => atClient.enrollmentId).thenReturn(null);
      when(() => atClient.syncService).thenReturn(MockSyncService());
      keyStore = MemoryAtKeyValueStore(atSign);
      local = LocalSecondary(atClient,
          syncQueue: memorySyncQueue(), keyStore: keyStore);
    });
    tearDown(() async => await keyStore.close());

    UpdateVerbBuilder phone(String value) => UpdateVerbBuilder()
      ..atKey = AtKey.fromString(name)
      ..value = value;

    test(
        'A local store refuses an update that expects no record, and stores '
        'nothing', () async {
      await expectLater(
          local.executeVerb(phone('123')..expect = const UpdateExpect.none()),
          throwsArgumentError);
      expect(await keyStore.exists(name), isFalse);
    });

    test(
        'A local store refuses an update that expects a version, and leaves '
        'the record as it was', () async {
      await local.executeVerb(phone('123'));
      final before = (await keyStore.get(name))!.toJson();

      await expectLater(
          local.executeVerb(phone('456')..expect = UpdateExpect.version(0)),
          throwsArgumentError);
      expect((await keyStore.get(name))!.toJson(), before);
    });

    test('putIfAbsent refuses an update that expects, and stores nothing',
        () async {
      await expectLater(
          local.putIfAbsent(phone('123')..expect = const UpdateExpect.none()),
          throwsArgumentError);
      expect(await keyStore.exists(name), isFalse);
    });
  });

  group('A group of local secondary execute verb tests', () {
    setUp(() async => await setupLocalStorage(storageDir, atSign));
    tearDown(() async {
      // NOTE: the instance map is keyed (atSign, enrollmentId), so an enrolled
      // client is filed separately and holds its storage location until it is
      // stopped.
      for (final client
          in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
        await (client as AtClientImpl).stop();
      }
      await tearDownLocalStorage(storageDir);
    });

    test('test update verb builder', () async {
      final preference = AtClientPreference()
        ..syncRegex = '.wavi'
        ..hiveStoragePath = 'test/hive';
      AtClient atClient = await AtClientImpl.create(atSign, 'wavi', preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, preference));
      atClient.syncService = MockSyncService();
      final localSecondary = localSecondaryOver(atClient,
          syncQueue: memorySyncQueue(),
          keyStore: atClient.getLocalSecondary()!.keyStore);
      final verbBuilder = UpdateVerbBuilder()
        ..atKey = (AtKey()
          ..key = 'email'
          ..sharedBy = atSign
          ..metadata = (Metadata()..isPublic = true))
        ..value = 'alice@gmail.com';
      final executeResult = await localSecondary.executeVerb(verbBuilder);
      expect(executeResult, isNotNull);
      expect(executeResult!.startsWith('data:'), true);
    });

    test('test update verb builder max key length check', () async {
      final preference = AtClientPreference()
        ..syncRegex = '.wavi'
        ..hiveStoragePath = 'test/hive';
      AtClient atClient = await AtClientImpl.create(atSign, 'wavi', preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, preference));
      atClient.syncService = MockSyncService();
      final localSecondary = localSecondaryOver(atClient,
          syncQueue: memorySyncQueue(),
          keyStore: atClient.getLocalSecondary()!.keyStore);
      var key = TestUtils.createRandomString(250);
      final verbBuilder = UpdateVerbBuilder()
        ..atKey = (AtKey()
          ..key = key
          ..sharedBy = atSign
          ..metadata = (Metadata()..isPublic = true))
        ..value = 'alice@gmail.com';
      expect(
          () async => await localSecondary.executeVerb(verbBuilder),
          throwsA(predicate((dynamic e) =>
              e is DataStoreException &&
              e.message ==
                  'key length ${'public:'.length + key.length + atSign.length} is greater than max allowed 248 chars')));
    });

    test('test update verb builder max key length check for cached key',
        () async {
      final preference = AtClientPreference()
        ..syncRegex = '.wavi'
        ..hiveStoragePath = 'test/hive';
      AtClient atClient = await AtClientImpl.create(atSign, 'wavi', preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, preference));
      atClient.syncService = MockSyncService();
      final localSecondary = localSecondaryOver(atClient,
          syncQueue: memorySyncQueue(),
          keyStore: atClient.getLocalSecondary()!.keyStore);
      var key = TestUtils.createRandomString(250);
      final verbBuilder = UpdateVerbBuilder()
        ..atKey = (AtKey()
          ..key = key
          ..sharedBy = atSign
          ..metadata = (Metadata()
            ..isCached = true
            ..isPublic = true))
        ..value = 'alice@gmail.com';
      expect(
          () async => await localSecondary.executeVerb(verbBuilder),
          throwsA(predicate((dynamic e) =>
              e is DataStoreException &&
              e.message ==
                  'key length ${'cached:'.length + 'public:'.length + key.length + atSign.length} is greater than max allowed 255 chars')));
    });

    test('test llookup verb builder', () async {
      final preference = AtClientPreference()
        ..syncRegex = '.wavi'
        ..hiveStoragePath = 'test/hive';
      AtClient atClient = await AtClientImpl.create(atSign, 'wavi', preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, preference));
      atClient.syncService = MockSyncService();
      final localSecondary = localSecondaryOver(atClient,
          syncQueue: memorySyncQueue(),
          keyStore: atClient.getLocalSecondary()!.keyStore);
      final verbBuilder = UpdateVerbBuilder()
        ..atKey = (AtKey()
          ..key = 'email'
          ..sharedBy = atSign
          ..metadata = (Metadata()..isPublic = true))
        ..value = 'alice@gmail.com';
      await localSecondary.executeVerb(verbBuilder);
      final llookupVerbBuilder = LLookupVerbBuilder()
        ..atKey = (AtKey()
          ..key = 'email'
          ..sharedBy = atSign
          ..metadata = (Metadata()..isPublic = true));
      final llookupResult =
          await localSecondary.executeVerb(llookupVerbBuilder);
      expect(llookupResult, 'data:alice@gmail.com');
    });

    test('test delete verb builder', () async {
      final preference = AtClientPreference()
        ..syncRegex = '.wavi'
        ..hiveStoragePath = 'test/hive';
      AtClient atClient = await AtClientImpl.create(atSign, 'wavi', preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, preference));
      atClient.syncService = MockSyncService();
      final localSecondary = localSecondaryOver(atClient,
          syncQueue: memorySyncQueue(),
          keyStore: atClient.getLocalSecondary()!.keyStore);
      final verbBuilder = UpdateVerbBuilder()
        ..atKey = (AtKey()
          ..key = 'email'
          ..sharedBy = atSign
          ..metadata = (Metadata()..isPublic = true))
        ..value = 'alice@gmail.com';
      await localSecondary.executeVerb(verbBuilder);
      final deleteVerbBuilder = DeleteVerbBuilder()
        ..atKey = (AtKey()
          ..key = 'email'
          ..sharedBy = atSign
          ..metadata = (Metadata()..isPublic = true));
      await localSecondary.executeVerb(deleteVerbBuilder);
      final llookupVerbBuilder = LLookupVerbBuilder()
        ..atKey = (AtKey()
          ..key = 'email'
          ..sharedBy = atSign
          ..metadata = (Metadata()..isPublic = true));
      expect(localSecondary.executeVerb(llookupVerbBuilder),
          throwsA(isA<KeyNotFoundException>()));
    });

    test('test scan verb builder', () async {
      final preference = AtClientPreference()
        ..syncRegex = '.wavi'
        ..hiveStoragePath = 'test/hive';
      AtClient atClient = await AtClientImpl.create(atSign, 'wavi', preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, preference));
      atClient.syncService = MockSyncService();
      final localSecondary = localSecondaryOver(atClient,
          syncQueue: memorySyncQueue(),
          keyStore: atClient.getLocalSecondary()!.keyStore);
      final verbBuilder_1 = UpdateVerbBuilder()
        ..atKey = (AtKey()
          ..key = 'email'
          ..sharedBy = atSign
          ..metadata = (Metadata()..isPublic = true))
        ..value = 'alice@gmail.com';
      await localSecondary.executeVerb(verbBuilder_1);
      final verbBuilder_2 = UpdateVerbBuilder()
        ..atKey = (AtKey()
          ..key = 'phone'
          ..sharedBy = atSign)
        ..value = '+101-202-303';
      await localSecondary.executeVerb(verbBuilder_2);
      final scanVerbBuilder = ScanVerbBuilder();
      final scanResult = await localSecondary.executeVerb(scanVerbBuilder);
      final scanJson = jsonDecode(scanResult!);
      print(scanJson);
      expect(scanJson.contains('phone$atSign'), true);
      expect(scanJson.contains('public:email$atSign'), true);
    });
  });

  group('writesInProgress tracker', () {
    setUp(() async => await setupLocalStorage(storageDir, atSign));
    tearDown(() async {
      // NOTE: the instance map is keyed (atSign, enrollmentId), so an enrolled
      // client is filed separately and holds its storage location until it is
      // stopped.
      for (final client
          in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
        await (client as AtClientImpl).stop();
      }
      await tearDownLocalStorage(storageDir);
    });

    /// Builds a fresh LocalSecondary against the test Hive store. Each
    /// test gets its own AtClient instance (atClientInstanceMap is
    /// cleared in the outer setUp).
    Future<LocalSecondary> buildLocalSecondary() async {
      AtClientImpl.atClientInstanceMap.remove(atSign);
      final preference = AtClientPreference()
        ..syncRegex = '.wavi'
        ..hiveStoragePath = 'test/hive';
      final atClient = await AtClientImpl.create(atSign, 'wavi', preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: hiveStoreFor(atSign, preference));
      atClient.syncService = MockSyncService();
      return localSecondaryOver(atClient,
          syncQueue: memorySyncQueue(),
          keyStore: atClient.getLocalSecondary()!.keyStore);
    }

    UpdateVerbBuilder updateBuilderFor(String keyName) => UpdateVerbBuilder()
      ..atKey = (AtKey()
        ..key = keyName
        ..sharedBy = atSign
        ..metadata = (Metadata()..isPublic = true))
      ..value = 'v';

    test('starts empty', () async {
      final localSecondary = await buildLocalSecondary();
      expect(localSecondary.writesInProgressForTest, isEmpty);
    });

    test('cleared after a successful update', () async {
      final localSecondary = await buildLocalSecondary();
      await localSecondary.executeVerb(updateBuilderFor('email'));
      expect(localSecondary.writesInProgressForTest, isEmpty);
      expect(localSecondary.isWriteInProgress('public:email$atSign'), false);
    });

    test('cleared after an update that throws (finally branch fires)',
        () async {
      // Trigger the max-key-length DataStoreException path inside
      // _update to exercise the catch-then-rethrow; the in-progress
      // tracker must still empty out in `finally`.
      final localSecondary = await buildLocalSecondary();
      final tooLongKey = TestUtils.createRandomString(250);
      final builder = UpdateVerbBuilder()
        ..atKey = (AtKey()
          ..key = tooLongKey
          ..sharedBy = atSign
          ..metadata = (Metadata()..isPublic = true))
        ..value = 'v';
      await expectLater(() async => await localSecondary.executeVerb(builder),
          throwsA(isA<DataStoreException>()));
      expect(localSecondary.writesInProgressForTest, isEmpty);
    });

    test('cleared after a delete', () async {
      final localSecondary = await buildLocalSecondary();
      await localSecondary.executeVerb(updateBuilderFor('email'));
      final deleteBuilder = DeleteVerbBuilder()
        ..atKey = (AtKey()
          ..key = 'email'
          ..sharedBy = atSign
          ..metadata = (Metadata()..isPublic = true));
      await localSecondary.executeVerb(deleteBuilder);
      expect(localSecondary.writesInProgressForTest, isEmpty);
    });

    test('snapshot getter returns an unmodifiable view', () async {
      final localSecondary = await buildLocalSecondary();
      final snapshot = localSecondary.writesInProgressForTest;
      expect(() => snapshot.add('xxx'), throwsUnsupportedError);
    });
  });

  group('A group of tests to validate getKeys and getAtKeys', () {
    late AtKeyValueStore<String, AtData, AtMetaData?> mockSecondaryKeyStore;
    late LocalSecondary localSecondary;
    late AtClient atClient;
    final String namespace = 'validate_get_keys';
    final preference = AtClientPreference()..syncRegex = '.$namespace';
    setUp(() async {
      AtClientImpl.atClientInstanceMap.remove(atSign);

      mockSecondaryKeyStore = MockSecondaryKeyStore();
      atClient = await AtClientImpl.create(atSign, namespace, preference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          storage: _MockKeyStoreStorage(mockSecondaryKeyStore, atSign: atSign));
      localSecondary = localSecondaryOver(atClient,
          syncQueue: memorySyncQueue(), keyStore: mockSecondaryKeyStore);
    });

    tearDown(() async {
      await atClient.stop();
      AtClientImpl.atClientInstanceMap.remove(atSign);
    });

    test('LocalSecondary scan, showHiddenKeys:true, regex:<actualDot>wavi@',
        () async {
      var response = await localSecondary.executeVerb(ScanVerbBuilder()
        ..showHiddenKeys = true
        ..regex = '\\.wavi@');
      expect(response?.contains(MockSecondaryKeyStore.hiddenKey1), true);
      expect(response?.contains(MockSecondaryKeyStore.hiddenKey2), true);
      expect(response?.contains(MockSecondaryKeyStore.nonHiddenKey1), true);
      expect(response?.contains(MockSecondaryKeyStore.nonHiddenKey2), true);
      expect(
          response?.contains(MockSecondaryKeyStore.otherWaviHiddenKey), false);
      expect(
          response?.contains(MockSecondaryKeyStore.waviOtherHiddenKey), false);
      expect(response?.contains(MockSecondaryKeyStore.otherWaviOtherHiddenKey),
          false);
      expect(response?.contains(MockSecondaryKeyStore.otherWaviNonHiddenKey),
          false);
      expect(response?.contains(MockSecondaryKeyStore.waviOtherNonHiddenKey),
          false);
      expect(
          response?.contains(MockSecondaryKeyStore.otherWaviOtherNonHiddenKey),
          false);
    });

    test('getKeys, showHiddenKeys:true, regex:<actualDot>wavi@', () async {
      List<String> response =
          await atClient.getKeys(showHiddenKeys: true, regex: '\\.wavi@');
      expect(response.contains(MockSecondaryKeyStore.hiddenKey1), true);
      expect(response.contains(MockSecondaryKeyStore.hiddenKey2), true);
      expect(response.contains(MockSecondaryKeyStore.nonHiddenKey1), true);
      expect(response.contains(MockSecondaryKeyStore.nonHiddenKey2), true);
      expect(
          response.contains(MockSecondaryKeyStore.otherWaviHiddenKey), false);
      expect(
          response.contains(MockSecondaryKeyStore.waviOtherHiddenKey), false);
      expect(response.contains(MockSecondaryKeyStore.otherWaviOtherHiddenKey),
          false);
      expect(response.contains(MockSecondaryKeyStore.otherWaviNonHiddenKey),
          false);
      expect(response.contains(MockSecondaryKeyStore.waviOtherNonHiddenKey),
          false);
      expect(
          response.contains(MockSecondaryKeyStore.otherWaviOtherNonHiddenKey),
          false);
    });

    // We'll test getAtKeys (which calls getKeys, which calls LocalSecondary scan)
    // with multiple regex variants to verify regex is being processed correctly
    test('getAtKeys, showHiddenKeys:true, regex:<actualDot>wavi@', () async {
      List<AtKey> response =
          await atClient.getAtKeys(showHiddenKeys: true, regex: '\\.wavi@');
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey1)),
          true);
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey2)),
          true);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey1)),
          true);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey2)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviOtherHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviNonHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherNonHiddenKey)),
          false);
      expect(
          response.contains(AtKey.fromString(
              MockSecondaryKeyStore.otherWaviOtherNonHiddenKey)),
          false);
    });

    test('getAtKeys, showHiddenKeys:true, regex:<regexDot>wavi@', () async {
      List<AtKey> response =
          await atClient.getAtKeys(showHiddenKeys: true, regex: '.wavi@');
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey1)),
          true);
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey2)),
          true);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey1)),
          true);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey2)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviHiddenKey)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviOtherHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviNonHiddenKey)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherNonHiddenKey)),
          false);
      expect(
          response.contains(AtKey.fromString(
              MockSecondaryKeyStore.otherWaviOtherNonHiddenKey)),
          false);
    });

    test('getAtKeys, showHiddenKeys:true, regex:<actualDot>wavi', () async {
      List<AtKey> response =
          await atClient.getAtKeys(showHiddenKeys: true, regex: '\\.wavi');
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey1)),
          true);
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey2)),
          true);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey1)),
          true);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey2)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherHiddenKey)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviOtherHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviNonHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherNonHiddenKey)),
          true);
      expect(
          response.contains(AtKey.fromString(
              MockSecondaryKeyStore.otherWaviOtherNonHiddenKey)),
          false);
    });

    test('getAtKeys, showHiddenKeys:true, regex:<regexDot>wavi', () async {
      List<AtKey> response =
          await atClient.getAtKeys(showHiddenKeys: true, regex: '.wavi');
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey1)),
          true);
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey2)),
          true);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey1)),
          true);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey2)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviHiddenKey)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherHiddenKey)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviOtherHiddenKey)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviNonHiddenKey)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherNonHiddenKey)),
          true);
      expect(
          response.contains(AtKey.fromString(
              MockSecondaryKeyStore.otherWaviOtherNonHiddenKey)),
          true);
    });

    test('LocalSecondary scan, showHiddenKeys:false, regex:<actualDot>wavi@',
        () async {
      var response = await localSecondary.executeVerb(ScanVerbBuilder()
        ..showHiddenKeys = false
        ..regex = '\\.wavi@');
      expect(response?.contains(MockSecondaryKeyStore.hiddenKey1), false);
      expect(response?.contains(MockSecondaryKeyStore.hiddenKey2), false);
      expect(response?.contains(MockSecondaryKeyStore.nonHiddenKey1), true);
      expect(response?.contains(MockSecondaryKeyStore.nonHiddenKey2), true);
      expect(
          response?.contains(MockSecondaryKeyStore.otherWaviHiddenKey), false);
      expect(
          response?.contains(MockSecondaryKeyStore.waviOtherHiddenKey), false);
      expect(response?.contains(MockSecondaryKeyStore.otherWaviOtherHiddenKey),
          false);
      expect(response?.contains(MockSecondaryKeyStore.otherWaviNonHiddenKey),
          false);
      expect(response?.contains(MockSecondaryKeyStore.waviOtherNonHiddenKey),
          false);
      expect(
          response?.contains(MockSecondaryKeyStore.otherWaviOtherNonHiddenKey),
          false);
    });

    test('getKeys, showHiddenKeys:false, regex:<actualDot>wavi@', () async {
      List<String> response =
          await atClient.getKeys(showHiddenKeys: false, regex: '\\.wavi@');
      expect(response.contains(MockSecondaryKeyStore.hiddenKey1), false);
      expect(response.contains(MockSecondaryKeyStore.hiddenKey2), false);
      expect(response.contains(MockSecondaryKeyStore.nonHiddenKey1), true);
      expect(response.contains(MockSecondaryKeyStore.nonHiddenKey2), true);
      expect(
          response.contains(MockSecondaryKeyStore.otherWaviHiddenKey), false);
      expect(
          response.contains(MockSecondaryKeyStore.waviOtherHiddenKey), false);
      expect(response.contains(MockSecondaryKeyStore.otherWaviOtherHiddenKey),
          false);
      expect(response.contains(MockSecondaryKeyStore.otherWaviNonHiddenKey),
          false);
      expect(response.contains(MockSecondaryKeyStore.waviOtherNonHiddenKey),
          false);
      expect(
          response.contains(MockSecondaryKeyStore.otherWaviOtherNonHiddenKey),
          false);
    });

    test('getAtKeys, showHiddenKeys:false, regex:<actualDot>wavi@', () async {
      List<AtKey> response =
          await atClient.getAtKeys(showHiddenKeys: false, regex: '\\.wavi@');
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey1)),
          false);
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey2)),
          false);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey1)),
          true);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey2)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviOtherHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviNonHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherNonHiddenKey)),
          false);
      expect(
          response.contains(AtKey.fromString(
              MockSecondaryKeyStore.otherWaviOtherNonHiddenKey)),
          false);
    });

    test('getAtKeys, showHiddenKeys:false, regex:<regexDot>wavi@', () async {
      List<AtKey> response =
          await atClient.getAtKeys(showHiddenKeys: false, regex: '.wavi@');
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey1)),
          false);
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey2)),
          false);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey1)),
          true);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey2)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviOtherHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviNonHiddenKey)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherNonHiddenKey)),
          false);
      expect(
          response.contains(AtKey.fromString(
              MockSecondaryKeyStore.otherWaviOtherNonHiddenKey)),
          false);
    });

    test('getAtKeys, showHiddenKeys:false, regex:<actualDot>wavi', () async {
      List<AtKey> response =
          await atClient.getAtKeys(showHiddenKeys: false, regex: '\\.wavi');
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey1)),
          false);
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey2)),
          false);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey1)),
          true);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey2)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviOtherHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviNonHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherNonHiddenKey)),
          true);
      expect(
          response.contains(AtKey.fromString(
              MockSecondaryKeyStore.otherWaviOtherNonHiddenKey)),
          false);
    });

    test('getAtKeys, showHiddenKeys:false, regex:<regexDot>wavi', () async {
      List<AtKey> response =
          await atClient.getAtKeys(showHiddenKeys: false, regex: '.wavi');
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey1)),
          false);
      expect(
          response.contains(AtKey.fromString(MockSecondaryKeyStore.hiddenKey2)),
          false);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey1)),
          true);
      expect(
          response
              .contains(AtKey.fromString(MockSecondaryKeyStore.nonHiddenKey2)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviOtherHiddenKey)),
          false);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.otherWaviNonHiddenKey)),
          true);
      expect(
          response.contains(
              AtKey.fromString(MockSecondaryKeyStore.waviOtherNonHiddenKey)),
          true);
      expect(
          response.contains(AtKey.fromString(
              MockSecondaryKeyStore.otherWaviOtherNonHiddenKey)),
          true);
    });
  });

  /// The enrollment record is read from the keys store, or fetched from the
  /// atServer when the keys store records no grants, and kept for its
  /// enrollment id.
  group('fetching the enrollment record', () {
    late MockRemoteSecondary remote;

    // NOTE: the instance map is keyed by atSign, so without this eviction
    // `AtClientImpl.create` hands back an earlier group's client — with that
    // group's remote secondary and its memoised enrollment, so every stub
    // below would be measuring the wrong object.
    setUp(() async {
      AtClientImpl.atClientInstanceMap.remove(atSign);
      await setupLocalStorage(storageDir, atSign);
    });
    tearDown(() async {
      // NOTE: a client keeps its storage location claimed until it is stopped,
      // so dropping the map entry alone is not enough.
      for (final client
          in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
        await (client as AtClientImpl).stop();
      }
      await tearDownLocalStorage(storageDir);
    });

    Future<AtClient> client({String? enrollmentId, AtKeysIo? keys}) async {
      remote = MockRemoteSecondary();
      final c = await AtClientImpl.create(
          atSign, 'wavi', AtClientPreference()..hiveStoragePath = 'test/hive',
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: keys ?? noKeysFor(atSign),
          remoteSecondary: remote,
          storage: hiveStoreAt(atSign, 'test/hive'));
      c.syncService = MockSyncService();
      c.enrollmentId = enrollmentId;
      return c;
    }

    test('a client with no enrollment id has no record to fetch', () async {
      final c = await client();
      expect(await c.getLocalSecondary()!.getEnrollmentDetails(), isNull);
      verifyNever(() => remote.executeCommand(any(), auth: any(named: 'auth')));
    });

    test('the fetched record is parsed, and fetched only once', () async {
      final c = await client(enrollmentId: 'e-1');
      when(() =>
          remote.executeCommand('enroll:fetch:{"enrollmentId":"e-1"}\n',
              auth: true)).thenAnswer((_) async => 'data:${jsonEncode({
                'appName': 'buzz',
                'deviceName': 'pixel',
                'namespace': {'buzz': 'rw'},
                'status': 'approved',
              })}');

      final first = await c.getLocalSecondary()!.getEnrollmentDetails();
      expect(first!.appName, 'buzz');
      expect(first.namespace, {'buzz': 'rw'});
      expect(first.status, 'approved',
          reason: 'the verb answers with it and this parse is hand-written, so '
              'it drops whatever it is not told to keep');

      await c.getLocalSecondary()!.getEnrollmentDetails();
      verify(() => remote.executeCommand(any(), auth: true)).called(1);
    });

    test('a failed fetch names the enrollment and the cause', () async {
      final c = await client(enrollmentId: 'e-2');
      when(() => remote.executeCommand(any(), auth: true))
          .thenThrow(AtLookUpException('AT0014', 'the atServer said no'));

      await expectLater(
          () => c.getLocalSecondary()!.getEnrollmentDetails(),
          throwsA(isA<AtKeyNotFoundException>()
              .having((e) => e.message, 'message', contains('e-2'))
              .having((e) => e.message, 'message',
                  contains('the atServer said no'))));
    });

    String recordGranting(Map<String, String> grants) => 'data:${jsonEncode({
              'appName': 'buzz',
              'deviceName': 'pixel',
              'namespace': grants,
              'status': 'approved',
            })}';

    test('callers arriving before the fetch answers share that one fetch',
        () async {
      final c = await client(enrollmentId: 'e-3');
      final answer = Completer<String?>();
      when(() => remote.executeCommand(any(), auth: true))
          .thenAnswer((_) => answer.future);
      final local = c.getLocalSecondary()!;

      final asked = [for (var i = 0; i < 3; i++) local.getEnrollmentDetails()];
      answer.complete(recordGranting({'buzz': 'rw'}));
      final records = await Future.wait(asked);

      verify(() => remote.executeCommand(any(), auth: true)).called(1);
      expect([for (final r in records) r!.namespace],
          everyElement({'buzz': 'rw'}));
    });

    test('a failed fetch is not kept: the next caller asks the atServer again',
        () async {
      final c = await client(enrollmentId: 'e-4');
      var calls = 0;
      when(() => remote.executeCommand(any(), auth: true))
          .thenAnswer((_) async {
        if (++calls == 1) {
          throw AtLookUpException('AT0014', 'the atServer said no');
        }
        return recordGranting({'buzz': 'rw'});
      });
      final local = c.getLocalSecondary()!;

      await expectLater(
          local.getEnrollmentDetails(), throwsA(isA<AtKeyNotFoundException>()));
      expect((await local.getEnrollmentDetails())!.namespace, {'buzz': 'rw'});
      expect(calls, 2);
    });

    test(
        'a record local storage answers while the atServer is unreachable is '
        'not kept: the next caller asks the atServer again', () async {
      final c = await client(enrollmentId: 'e-5');
      final local = c.getLocalSecondary()!;
      await local.putValue(
          'local:e-5$atSign',
          jsonEncode({
            'namespace': {'buzz': 'r'}
          }));
      var calls = 0;
      when(() => remote.executeCommand(any(), auth: true))
          .thenAnswer((_) async {
        if (++calls == 1) {
          throw SecondaryConnectException('atServer unreachable');
        }
        return recordGranting({'buzz': 'rw'});
      });

      expect((await local.getEnrollmentDetails())!.namespace, {'buzz': 'r'},
          reason: 'the control: the offline answer came from local storage');
      expect((await local.getEnrollmentDetails())!.namespace, {'buzz': 'rw'});
      expect(calls, 2);
    });

    test(
        'while the atServer is unreachable, the write check judges by the '
        'grants local storage answers', () async {
      final c = await client(enrollmentId: 'e-6');
      final local = c.getLocalSecondary()!;
      await local.putValue(
          'local:e-6$atSign',
          jsonEncode({
            'namespace': {'buzz': 'rw'}
          }));
      when(() => remote.executeCommand(any(), auth: true))
          .thenThrow(SecondaryConnectException('atServer unreachable'));

      expect(
          await local.isEnrollmentAuthorizedForOperation(
              'x.buzz$atSign', UpdateVerbBuilder()),
          isTrue,
          reason: 'the control: a key the recorded grant covers');
      expect(
          await local.isEnrollmentAuthorizedForOperation(
              'x.other$atSign', UpdateVerbBuilder()),
          isFalse,
          reason: 'a key no recorded grant covers is refused');
    });

    /// A keys store recording [grants] for [enrollmentId], named buzz on
    /// pixel.
    AtKeysIo recording(String enrollmentId, Map<String, String> grants) =>
        InMemoryAtKeysIo.holding(
            atSign,
            AtKeys()
              ..recordEnrollmentSnapshot(enrollmentId,
                  namespaces: grants, appName: 'buzz', deviceName: 'pixel'));

    test('The enrollment record read from the keys store says approved',
        () async {
      final c = await client(
          enrollmentId: 'e-7', keys: recording('e-7', {'sshnp': 'rw'}));

      final record = await c.getLocalSecondary()!.getEnrollmentDetails();

      expect(record!.namespace, {'sshnp': 'rw'});
      expect(record.appName, 'buzz');
      expect(record.deviceName, 'pixel');
      expect(record.status, 'approved');
      verifyNever(() => remote.executeCommand(any(), auth: any(named: 'auth')));
    });

    test('The record kept for one enrollment is not given for another',
        () async {
      final c = await client(enrollmentId: 'e-1');
      when(() => remote.executeCommand('enroll:fetch:{"enrollmentId":"e-1"}\n',
          auth: true)).thenAnswer((_) async => recordGranting({'sshnp': 'rw'}));
      when(() => remote.executeCommand('enroll:fetch:{"enrollmentId":"e-2"}\n',
          auth: true)).thenAnswer((_) async => recordGranting({'sshrvd': 'r'}));
      final local = c.getLocalSecondary()!;
      expect((await local.getEnrollmentDetails())!.namespace, {'sshnp': 'rw'},
          reason: 'the control: the record for e-1 is read and kept');

      c.enrollmentId = 'e-2';

      expect((await local.getEnrollmentDetails())!.namespace, {'sshrvd': 'r'});
      verify(() => remote.executeCommand(
          'enroll:fetch:{"enrollmentId":"e-2"}\n',
          auth: true)).called(1);
    });

    test(
        'when the enrollment id changes while a fetch is still to answer, '
        'then the new id gets its own record', () async {
      final c = await client(enrollmentId: 'e-1');
      final first = Completer<String?>();
      final second = Completer<String?>();
      when(() => remote.executeCommand('enroll:fetch:{"enrollmentId":"e-1"}\n',
          auth: true)).thenAnswer((_) => first.future);
      when(() => remote.executeCommand('enroll:fetch:{"enrollmentId":"e-2"}\n',
          auth: true)).thenAnswer((_) => second.future);
      final local = c.getLocalSecondary()!;

      final forE1 = local.getEnrollmentDetails();
      c.enrollmentId = 'e-2';
      final forE2 = local.getEnrollmentDetails();
      first.complete(recordGranting({'sshnp': 'rw'}));
      expect((await forE1)!.namespace, {'sshnp': 'rw'},
          reason: 'the control: the fetch for e-1 answers while e-2 waits');
      final againForE2 = local.getEnrollmentDetails();
      second.complete(recordGranting({'sshrvd': 'r'}));

      for (final read in [forE2, againForE2]) {
        expect((await read)!.namespace, {'sshrvd': 'r'},
            reason: 'the answer for e-1 is not kept for e-2');
      }
      verify(() => remote.executeCommand(
          'enroll:fetch:{"enrollmentId":"e-2"}\n',
          auth: true)).called(1);
    });

    test('a keys store that cannot be read sends the read to the atServer',
        () async {
      final keys = _ClosableAtKeysIo();
      await keys.write(atSign, AtKeys());
      final c = await client(enrollmentId: 'e-9', keys: keys);
      keys.closed = true;
      when(() => remote.executeCommand(any(), auth: true))
          .thenAnswer((_) async => recordGranting({'buzz': 'rw'}));

      expect((await c.getLocalSecondary()!.getEnrollmentDetails())!.namespace,
          {'buzz': 'rw'});
    });

    test(
        'A revoked enrollment whose keys store records its grants still '
        'writes locally', () async {
      Future<String?> put(AtClient c) =>
          c.getLocalSecondary()!.executeVerb(UpdateVerbBuilder()
            ..atKey = AtKey.fromString('x.sshnp$atSign')
            ..value = 'written');
      void refuseAsRevoked() =>
          when(() => remote.executeCommand(any(), auth: true))
              .thenThrow(UnAuthorizedException('AT0027: Apkam Access Revoked'));

      final unrecorded = await client(enrollmentId: 'e-8');
      refuseAsRevoked();
      await expectLater(put(unrecorded), throwsA(isA<Exception>()),
          reason: 'the control: with no grants recorded, the fetch is '
              'refused and the put throws');
      await (unrecorded as AtClientImpl).stop();
      AtClientImpl.atClientInstanceMap.remove(atSign);
      await tearDownLocalStorage(storageDir);

      final c = await client(
          enrollmentId: 'e-8', keys: recording('e-8', {'sshnp': 'rw'}));
      refuseAsRevoked();

      expect(await put(c), isNotNull);
      verifyNever(() => remote.executeCommand(any(), auth: any(named: 'auth')));
    });
  });
}

// The AtClient owns its commit-log-free persistence bundle, created
// by `AtClientImpl.create`. Tests build their own client, so setup only needs to evict
// any cached instance so storage is reopened fresh.
Future<void> setupLocalStorage(String storageDir, String atSign) async {
  AtClientImpl.atClientInstanceMap.remove(atSign);
}

Future<void> tearDownLocalStorage(String storageDir) async {
  try {
    // Close every Hive box BEFORE deleting storage (open file handles).
    // Both registries: `Hive.close()` reaches only the package-global
    // instance, while the keystore's boxes live on a per-path `HiveInstances`
    // instance and would stay open over the deleted directory, so the next
    // test would read this one's values back out of the cached box.
    await HiveInstances.closeAll();
    await Hive.close();

    var isExists = await Directory(storageDir).exists();
    if (isExists) {
      Directory(storageDir).deleteSync(recursive: true);
    }
  } catch (e, st) {
    print('local_secondary_test.dart: exception / error in tearDown: $e, $st');
  }
}

/// A keys store that, once [closed], throws on a read as a closed store does.
class _ClosableAtKeysIo extends InMemoryAtKeysIo {
  var closed = false;

  @override
  FutureOr<AtKeys> read(String atsign) => closed
      ? throw StateError('this key store is closed')
      : super.read(atsign);
}
