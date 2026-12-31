import 'dart:io';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client_io.dart';
import 'package:at_client/src/crypto/legacy/legacy_decryption.dart';
import 'package:at_client/src/crypto/legacy/legacy_encryption.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_utils/at_utils.dart' show AtSignLogger, LoggingHandler;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';
import 'test_utils/mocks.dart';
import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/hive_store.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/transport.dart';

void main() {
  String currentAtSign = '@alice';
  String namespace = 'unit.test';

  MockRemoteSecondary mockRemoteSecondary = MockRemoteSecondary();

  late RsaKeyPair encryptionKeyPair;
  late AtClient atClient;

  setUp(() async {
    AtClientPreference atClientPreference = AtClientPreference()
      ..hiveStoragePath = 'test/unit_test_storage/hive';

    encryptionKeyPair = RsaKeyPair.generate();

    atClient = await AtClientImpl.create(
        currentAtSign, namespace, atClientPreference,
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        remoteSecondary: mockRemoteSecondary,
        atKeysIo: await keyfileHolding(currentAtSign,
            encryptionKeyPair: encryptionKeyPair,
            selfEncryptionKey: AESKey.generate(32).key),
        storage: hiveStoreFor(currentAtSign, atClientPreference));
    atClient.syncService = MockSyncService();

    // During decryption, fetches the encryption public key from local keystore.
    // So, store the encryption public key into local secondary keystore.
    await atClient.getLocalSecondary()?.putValue(
        'public:publickey$currentAtSign',
        encryptionKeyPair.atPublicKey.publicKey);
  });

  // NOTE: each test's client is built from keys of its own, so it gets a
  // store of its own too; one test's shared-key copies are unreadable to the
  // next.
  tearDown(() async {
    await atClient.stop();
    Directory('test/unit_test_storage').deleteSync(recursive: true);
  });

  group('Given logging at its most detailed level', () {
    final logs = RecordedLogs();
    late LoggingHandler handler;
    late String level;

    setUpAll(() {
      handler = AtSignLogger.defaultLoggingHandler;
      level = AtSignLogger.root_level;
      logs.installOn(level: 'finest');
    });

    tearDownAll(() {
      AtSignLogger.defaultLoggingHandler = handler;
      AtSignLogger.root_level = level;
    });

    test(
        'when an Atsign reads back a legacy-encrypted value it shared, then '
        'the value is returned and no log record holds its text', () async {
      registerFallbackValue(LLookupVerbBuilder());
      AtKey sharedKey =
          (AtKey.shared('email', namespace: namespace, sharedBy: currentAtSign)
                ..sharedWith('@bob'))
              .build();
      const value = 'distinctive-plaintext-9b4d';

      when(() => mockRemoteSecondary
              .executeVerb(any(that: EncryptedSharedKeyMatcher())))
          .thenAnswer((_) => Future.value('data:null'));
      when(() => mockRemoteSecondary
              .executeVerb(any(that: EncryptionPublicKeyMatcher())))
          .thenAnswer(
              (_) => Future.value(encryptionKeyPair.atPublicKey.publicKey));
      final encryptedValue =
          await SharedKeyEncryption(atClient).encrypt(sharedKey, value);
      logs.records.clear();

      final decryptedValue = await SharedByMeDecryption(atClient)
          .decrypt(sharedKey, encryptedValue);
      AtSignLogger('recorder check').finer('the recorder is listening');

      expect(decryptedValue, value);
      expect(logs.at('FINER'), contains('the recorder is listening'),
          reason: 'the premise: a finer record reaches the recorder');
      expect(logs.records.where((r) => r.message.contains(value)), isEmpty);
    });
  });

  group('A group of tests related to encryption and decryption of shared keys',
      () {
    test(
        'A test to verify encryption and decryption of shared key is successful - with publicKeyHash',
        () async {
      registerFallbackValue(LLookupVerbBuilder());
      AtKey sharedKey =
          (AtKey.shared('email', namespace: namespace, sharedBy: currentAtSign)
                ..sharedWith('@bob'))
              .build();
      String value = 'alice@atsign.com';

      when(() => mockRemoteSecondary
              .executeVerb(any(that: EncryptedSharedKeyMatcher())))
          .thenAnswer((_) => Future.value('data:null'));

      // Returns encryption public key of sharedWith atSign.
      // For unit test, reusing the current AtSign encryptionPublicKey.
      when(() => mockRemoteSecondary
              .executeVerb(any(that: EncryptionPublicKeyMatcher())))
          .thenAnswer(
              (_) => Future.value(encryptionKeyPair.atPublicKey.publicKey));

      // Encryption
      SharedKeyEncryption sharedKeyEncryption = SharedKeyEncryption(atClient);
      String encryptedValue =
          await sharedKeyEncryption.encrypt(sharedKey, value);
      expect(sharedKey.metadata.pubKeyHash?.hash.isNotEmpty, true);
      expect(sharedKey.metadata.pubKeyHash?.hashingAlgo, 'sha512');
      expect(sharedKey.metadata.sharedKeyEnc?.isNotEmpty, true);
      expect(sharedKey.metadata.pubKeyCS?.isNotEmpty, true);

      // Explicitly setting pubKeyCS to null, so that pubKeyHash will only be used
      // during decryption.
      sharedKey.metadata.pubKeyCS = null;
      expect(sharedKey.metadata.pubKeyCS, null);

      // Decryption
      SharedWithMeDecryption sharedKeyDecryption =
          SharedWithMeDecryption(atClient);
      String decryptedValue =
          await sharedKeyDecryption.decrypt(sharedKey, encryptedValue);
      expect(decryptedValue, value);
    });

    test('A test to verify exception is thrown when publicKeyHash mismatch',
        () async {
      registerFallbackValue(LLookupVerbBuilder());
      AtKey sharedKey =
          (AtKey.shared('email', namespace: namespace, sharedBy: currentAtSign)
                ..sharedWith('@bob'))
              .build();
      String value = 'alice@atsign.com';

      when(() => mockRemoteSecondary
              .executeVerb(any(that: EncryptedSharedKeyMatcher())))
          .thenAnswer((_) => Future.value('data:null'));

      // Returns encryption public key of sharedWith atSign.
      // For unit test, reusing the current AtSign encryptionPublicKey.
      when(() => mockRemoteSecondary
              .executeVerb(any(that: EncryptionPublicKeyMatcher())))
          .thenAnswer(
              (_) => Future.value(encryptionKeyPair.atPublicKey.publicKey));

      // Encryption
      SharedKeyEncryption sharedKeyEncryption = SharedKeyEncryption(atClient);
      String encryptedValue =
          await sharedKeyEncryption.encrypt(sharedKey, value);
      expect(sharedKey.metadata.pubKeyHash?.hash.isNotEmpty, true);
      expect(sharedKey.metadata.pubKeyHash?.hashingAlgo, 'sha512');
      expect(sharedKey.metadata.sharedKeyEnc?.isNotEmpty, true);
      expect(sharedKey.metadata.pubKeyCS?.isNotEmpty, true);

      // Explicitly setting pubKeyCS to null, so that pubKeyHash will only be used
      // during decryption.
      sharedKey.metadata.pubKeyCS = null;
      expect(sharedKey.metadata.pubKeyCS, null);
      // Explicitly changing the publicKeyHash value to mimic change in publicKeyHash
      // value.
      sharedKey.metadata.pubKeyHash =
          PublicKeyHash('dummy_hash_value', HashingAlgoType.sha512.name);

      // Decryption
      SharedWithMeDecryption sharedKeyDecryption =
          SharedWithMeDecryption(atClient);
      expect(
          () async =>
              await sharedKeyDecryption.decrypt(sharedKey, encryptedValue),
          throwsA(predicate((dynamic e) =>
              e is AtPublicKeyChangeException &&
              e.message ==
                  'Public key has changed. Cannot decrypt shared key ${sharedKey.toString()}')));
    });
  });
}

class EncryptedSharedKeyMatcher extends Matcher {
  @override
  Description describe(Description description) {
    return description;
  }

  @override
  bool matches(item, Map matchState) {
    return item.atKey.key.startsWith(AtConstants.atEncryptionSharedKey);
  }
}

class EncryptionPublicKeyMatcher extends Matcher {
  @override
  Description describe(Description description) {
    // TODO: implement describe
    throw UnimplementedError();
  }

  @override
  bool matches(item, Map matchState) {
    return item.atKey.key.startsWith('publickey');
  }
}
