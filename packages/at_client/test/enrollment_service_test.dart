import 'dart:convert';
import 'dart:io';

import 'package:at_auth/at_auth.dart';
import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client_io.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_client/src/util/encryption_util.dart';
import 'package:at_client/at_client_mixins.dart' show KeyPackageStatus;
import 'package:at_client/src/enroll/enrollment_conveyance.dart';
import 'package:at_client/src/service/enrollment_service_impl.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_demo_data/at_demo_data.dart' as demo;
import 'package:at_lookup/at_lookup.dart' show AtLookUp;
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart';
import 'package:at_persistence_secondary_server/hive.dart';
import 'package:hive/hive.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/hive_store.dart';
import 'test_utils/local_secondary_over.dart';
import 'test_utils/memory_sync_queue.dart';
import 'test_utils/no_keys.dart';
import 'test_utils/transport.dart';

/// Records the decision at_client hands down to at_auth, which is where the
/// choice between minting a symmetric key and passing the enrollee's own one
/// through becomes observable.
class RecordingAtEnrollment extends Mock implements AtEnrollment {
  final List<EnrollmentRequestDecision> approvals = [];

  @override
  Future<AtEnrollmentResponse> approve(
      EnrollmentRequestDecision decision, AtLookUp atLookUp,
      {required ApproverKeyMaterial approverKeys}) async {
    approvals.add(decision);
    return AtEnrollmentResponse(
        decision.enrollmentId, EnrollmentStatus.approved);
  }
}

/// Conveys nothing, so a test observes the approval decision alone.
class _NoConveyance implements EnrollmentConveyance {
  @override
  Future<void> conveyMintedApkamSymmetricKey(
      Enrollment pending, String apkamSymmetricKey) async {}

  @override
  Future<KeyPackageStatus> conveySecretsTo(Enrollment enrollment) async =>
      KeyPackageStatus.absent;

  @override
  Future<int> sweepUnanchoredEnrollments() async => 0;
}

void main() {
  String currentAtSign = '@alice';
  String sharedWithAtSign = '@bob';
  late AtClient atClient;
  late RsaKeyPair encryptionKeyPair;
  late String selfEncryptionKey;
  MockRemoteSecondary mockRemoteSecondary = MockRemoteSecondary();
  String enrollmentId = 'abc123';

  setUpAll(() async {
    encryptionKeyPair = RsaKeyPair.generate();
    selfEncryptionKey = AESKey.generate(32).key;
    atClient = await AtClientImpl.create(currentAtSign, 'wavi',
        AtClientPreference()..hiveStoragePath = 'test/hive',
        lookUps: loopbackLookUps(),
        secondaryAddressFinder: defaultAtDirectory,
        enrollmentId: enrollmentId,
        atKeysIo: await keyfileHolding(currentAtSign,
            encryptionKeyPair: encryptionKeyPair,
            selfEncryptionKey: selfEncryptionKey,
            enrollmentId: enrollmentId,
            apkamKeyPair: RsaKeyPair.generate()),
        remoteSecondary: mockRemoteSecondary,
        storage: hiveStoreAt(currentAtSign, 'test/hive'));
    atClient.syncService = MockSyncService();

    when(() => mockRemoteSecondary
        .executeCommand('enroll:fetch:{"enrollmentId":"$enrollmentId"}\n',
            auth: true)).thenAnswer((_) async => 'data:${jsonEncode({
              'appName': 'wavi',
              'deviceName': 'iphone',
              'namespace': {'wavi': 'rw'},
            })}');

    final encryptedSelfKey = EncryptionUtil.encryptKey(
        selfEncryptionKey, encryptionKeyPair.atPublicKey.publicKey);

    // Store "currentAtSign" encrypted symmetric key : shared_key.bob@alice
    await atClient.getLocalSecondary()?.keyStore?.put(
        'shared_key.bob$currentAtSign', AtData()..data = encryptedSelfKey);

    // Store the "sharedWith" atsign's encrypted shared key: @bob:shared_key@alice
    await atClient.getLocalSecondary()?.keyStore?.put(
        '$sharedWithAtSign:shared_key$currentAtSign',
        AtData()..data = encryptedSelfKey);
    // Store the "sharedWith" atSign's encryption public key cached in current atSign
    await atClient.getLocalSecondary()?.keyStore?.put(
        'cached:public:publickey$sharedWithAtSign',
        AtData()..data = encryptionKeyPair.atPublicKey.publicKey);

    // Store cached shared_key
    await atClient.getLocalSecondary()?.keyStore?.put(
        'cached:@alice:shared_key@bob', AtData()..data = encryptedSelfKey);

    // Store cached shared_key
    await atClient.getLocalSecondary()?.keyStore?.put('public:publickey@alice',
        AtData()..data = encryptionKeyPair.atPublicKey.publicKey);
  });

  // NOTE: test/hive is shared with other files, so what this file leaves there
  // becomes the store a later test opens.
  tearDownAll(() async {
    for (final client
        in List<AtClient>.from(AtClientImpl.atClientInstanceMap.values)) {
      await (client as AtClientImpl).stop();
    }
    await HiveInstances.closeAll();
    await Hive.close();
    final dir = Directory('test/hive');
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  group('A group of tests related to apkam/enrollments', () {
    test(
        'A test to verify enrollmentId is set in atClient after calling buildAtClient',
        () async {
      var pref = AtClientPreference()..hiveStoragePath = "test/hive";
      // NOTE: a distinct atSign — setUpAll's client is live as @alice under
      // this enrollment, and buildAtClient refuses a second.
      final atClient = await buildAtClient(
          atSign: '@enrolledbuild',
          namespace: 'wavi',
          preference: pref,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor('@enrolledbuild'),
          enrollmentId: enrollmentId,
          storage: hiveStoreFor('@enrolledbuild', pref));
      expect(atClient.enrollmentId, enrollmentId);
      await atClient.stop();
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
      String enrollListCommand = (EnrollVerbBuilder()
            ..operation = EnrollOperationEnum.list)
          .buildCommand();
      when(() =>
          mockRemoteSecondary.executeCommand(enrollListCommand,
              auth: true)).thenAnswer((_) => Future.value('data:{"$enrollKey1":'
          '$enrollValue1,"$enrollKey2":$enrollValue2,"$enrollKey3":$enrollValue3}'));
      AtClientPreference pref = AtClientPreference()
        ..hiveStoragePath = 'test/hive';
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

    test('fetchEnrollmentRequests carries the enrollment\'s status', () async {
      const currentAtsign = '@apkamstatus';
      const enrollKey =
          'abcdef02-1a2e-43e4-93bd-378f1d366ea7.new.enrollments.__manage$currentAtsign';
      const enrollValue = '{"appName":"buzz","deviceName":"pixel",'
          '"namespace":{"buzz":"rw"},"status":"revoked"}';
      final listCommand = (EnrollVerbBuilder()
            ..operation = EnrollOperationEnum.list)
          .buildCommand();
      final secondary = MockRemoteSecondary();
      when(() => secondary.executeCommand(listCommand, auth: true))
          .thenAnswer((_) async => 'data:{"$enrollKey":$enrollValue}');

      final client = await AtClientImpl.create(currentAtsign, 'buzz',
          AtClientPreference()..hiveStoragePath = 'test/hive',
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(currentAtsign),
          remoteSecondary: secondary,
          storage: hiveStoreAt(currentAtsign, 'test/hive'));
      client.enrollmentService =
          EnrollmentServiceImpl(client, AtEnrollment.create());

      final request =
          (await client.enrollmentService!.fetchEnrollmentRequests()).single;

      expect(request.status, 'revoked');
      expect(request.appName, 'buzz',
          reason: 'the control: the rest of the record parsed, so the status '
              'above is the field arriving rather than the whole response');
    });

    test('fetchEnrollmentRequests carries the advertised key package',
        () async {
      // NOTE: a distinct atSign — AtClientImpl.create caches per atSign, so
      // reusing one another test already built would hand back that test's
      // client and its mock secondary, and this stub would never fire.
      const currentAtsign = '@apkammeta';
      const enrollKey =
          'abcdef01-1a2e-43e4-93bd-378f1d366ea7.new.enrollments.__manage$currentAtsign';
      const enrollValue = '{"appName":"buzz","deviceName":"pixel",'
          '"namespace":{"buzz":"rw"},'
          '"metadata":{"keyPackage":{"opaqueToTheClient":true}}}';
      // The unfiltered command: this test calls `fetchEnrollmentRequests()`
      // directly with no params, not through `approve`, whose two reads each
      // carry a status filter.
      final listCommand = (EnrollVerbBuilder()
            ..operation = EnrollOperationEnum.list)
          .buildCommand();
      final secondary = MockRemoteSecondary();
      when(() => secondary.executeCommand(listCommand, auth: true))
          .thenAnswer((_) async => 'data:{"$enrollKey":$enrollValue}');

      final client = await AtClientImpl.create(currentAtsign, 'buzz',
          AtClientPreference()..hiveStoragePath = 'test/hive',
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(currentAtsign),
          remoteSecondary: secondary,
          storage: hiveStoreAt(currentAtsign, 'test/hive'));
      client.enrollmentService =
          EnrollmentServiceImpl(client, AtEnrollment.create());

      final request =
          (await client.enrollmentService!.fetchEnrollmentRequests()).single;

      expect(request.metadata?['keyPackage'], isNotNull,
          reason: 'an approver reads the encapsulation target from here — the '
              'metadata is only ever written by the request that creates the '
              'record, so there is nowhere else to read it from');
      // NOTE: the stub is deliberately not shaped like a real key package —
      // this asserts pass-through of an opaque map, and a stub that mimicked
      // the envelope would read as documentation of its shape.
      expect((request.metadata!['keyPackage'] as Map)['opaqueToTheClient'],
          isTrue);
    });

    /// What an approving app passes in on the RSA path: the wrapped key it
    /// read off the enrollment notification. `AtBytes` holds base64.
    final callerSuppliedKey = base64Encode(utf8.encode('from-the-enrollee'));

    /// Drives `approve` against a pending record and returns the decision that
    /// reached at_auth.
    ///
    /// The two reads are stubbed with different records, the pending one on
    /// the pre-approval read and a metadata-less one afterwards, and the
    /// conveyance does nothing, so the assertion is about the minting decision
    /// alone.
    Future<EnrollmentRequestDecision> decisionFor(
        String atSign, String pendingValue) async {
      final enrollKey =
          'abcdef01-1a2e-43e4-93bd-378f1d366ea7.new.enrollments.__manage$atSign';
      final commands = approveListCommands();
      final secondary = MockRemoteSecondary();
      final lookUp = MockAtLookUp();
      when(() => secondary.atLookUp).thenReturn(lookUp);
      when(() => secondary.executeCommand(commands.first, auth: true))
          .thenAnswer((_) async => 'data:{"$enrollKey":$pendingValue}');
      when(() => secondary.executeCommand(commands.last, auth: true))
          .thenAnswer((_) async =>
              'data:{"$enrollKey":{"appName":"buzz","deviceName":"pixel",'
              '"namespace":{"buzz":"rw"}}}');

      // NOTE: the posture is named rather than defaulted — the arm where the
      // approver mints and seals a key needs post-quantum providers, which a
      // posture configuring none refuses outright.
      final client = await AtClientImpl.create(
          atSign,
          'buzz',
          AtClientPreference(posture: PqPosture.pqReady)
            ..hiveStoragePath = 'test/hive',
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(atSign),
          remoteSecondary: secondary,
          storage: hiveStoreAt(atSign, 'test/hive'));

      // Approval seals the approver's own encryption private key and
      // self-encryption key for the enrollee, so a client that holds neither
      // refuses before it decides anything. This one is built with no key
      // source, which leaves the keystore - the last of the local secondary's
      // three tiers - as where it reads them.
      final store = client.getLocalSecondary()!.keyStore!;
      await store.put(AtConstants.atEncryptionPrivateKey,
          AtData()..data = demo.encryptionPrivateKeyMap['@alice🛠']);
      await store.put(AtConstants.atEncryptionSelfKey,
          AtData()..data = demo.aesKeyMap['@alice🛠']);

      final enrollment = RecordingAtEnrollment();
      await EnrollmentServiceImpl(client, enrollment,
              conveyance: _NoConveyance())
          .approve(EnrollmentRequestDecision.approved(
              enrollmentId: 'abcdef01-1a2e-43e4-93bd-378f1d366ea7',
              apkamSymmetricKey: AtBytes.fromString(callerSuppliedKey),
              atSign: atSign));
      return enrollment.approvals.single;
    }

    test('an enrollment that sent no wrapped key gets a minted one', () async {
      final decision = await decisionFor(
          '@apkamminted',
          '{"appName":"buzz","deviceName":"pixel",'
              '"namespace":{"buzz":"rw"},'
              '"metadata":{"keyPackage":{"opaqueToTheClient":true}}}');

      expect(decision.mintedApkamSymmetricKey, isNotNull,
          reason: 'the absent wrapped key is the whole signal that this '
              'enrollee expects the approver to mint one — it is only visible '
              'on the record the enrollee wrote, which is why the read '
              'happens before the approval');
      expect(decision.encryptedAPKAMSymmetricKey, isEmpty,
          reason: 'there is nothing to RSA-decrypt on this path');
    });

    test('an enrollment that sent a wrapped key keeps it', () async {
      final decision = await decisionFor(
          '@apkamwrapped',
          '{"appName":"buzz","deviceName":"pixel",'
              '"namespace":{"buzz":"rw"},'
              '"encryptedAPKAMSymmetricKey":"rsa-wrapped",'
              '"metadata":{"keyPackage":{"opaqueToTheClient":true}}}');

      expect(decision.mintedApkamSymmetricKey, isNull,
          reason: 'this enrollee advertised a key package for secret '
              'conveyance but generated its own symmetric key, so minting a '
              'second one would leave it unable to unwrap anything');
      expect(decision.encryptedAPKAMSymmetricKey, callerSuppliedKey,
          reason: "the caller's own decision must pass through untouched");
    });

    test(
        'verify behaviour of fetchEnrollmentRequests() with enrollmentStatusFilter: [pending, approved]',
        () async {
      String currentAtsign = '@apkam1234';
      String enrollKey1 =
          '0acdeb4d-1a2e-43e4-93bd-random123.new.enrollments.__manage$currentAtsign';
      String enrollValue1 =
          '{"appName":"unit_test","deviceName":"testDevice","namespace":{"random_namespace":"rw"}}';
      String enrollKey2 =
          '9beefa26-3384-4f10-81a6-random234.new.enrollments.__manage$currentAtsign';
      String enrollValue2 =
          '{"appName":"unit_test","deviceName":"testDevice","namespace":{"random_namespace":"rw"}}';
      when(() =>
          mockRemoteSecondary.executeCommand(
              'enroll:list:{"enrollmentStatusFilter":["pending","approved"]}\n',
              auth: true)).thenAnswer((_) => Future.value('data:{"$enrollKey1":'
          '$enrollValue1,"$enrollKey2":$enrollValue2}'));

      EnrollmentListRequestParam listRequestParam = EnrollmentListRequestParam()
        ..enrollmentListFilter = [
          EnrollmentStatus.pending,
          EnrollmentStatus.approved
        ];
      AtClientPreference pref = AtClientPreference()
        ..hiveStoragePath = 'test/hive';
      AtClient? client = await AtClientImpl.create(
          currentAtsign, 'random_namespace', pref,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(currentAtsign),
          remoteSecondary: mockRemoteSecondary,
          storage: hiveStoreFor(currentAtsign, pref));
      client.enrollmentService =
          EnrollmentServiceImpl(client, AtEnrollment.create());
      AtClientImpl? clientImpl = client as AtClientImpl;

      List<Enrollment> requests = await clientImpl.enrollmentService!
          .fetchEnrollmentRequests(enrollmentListParams: listRequestParam);
      expect(requests.length, 2);
      expect(requests[0].enrollmentId,
          enrollKey1.substring(0, enrollKey1.indexOf('.')));
      expect(requests[0].appName, jsonDecode(enrollValue1)['appName']);
      expect(requests[0].deviceName, jsonDecode(enrollValue1)['deviceName']);
      expect(requests[0].namespace, jsonDecode(enrollValue1)['namespace']);

      expect(requests[1].enrollmentId,
          enrollKey2.substring(0, enrollKey2.indexOf('.')));
      expect(requests[1].appName, jsonDecode(enrollValue2)['appName']);
      expect(requests[1].deviceName, jsonDecode(enrollValue2)['deviceName']);
      expect(requests[1].namespace, jsonDecode(enrollValue2)['namespace']);
      await client.stop();
    });

    test(
        'verify behaviour of fetchEnrollmentRequests() with enrollmentStatusFilter: [approved]',
        () async {
      String currentAtsign = '@apkam1234';
      String enrollKey1 =
          '0acdeb4d-1a2e-43e4-93bd-randomabc.new.enrollments.__manage$currentAtsign';
      String enrollValue1 =
          '{"appName":"unit_test","deviceName":"testDevice","namespace":{"random_namespace":"rw"}}';
      String enrollKey2 =
          '9beefa26-3384-4f10-81a6-randomcde.new.enrollments.__manage$currentAtsign';
      String enrollValue2 =
          '{"appName":"unit_test","deviceName":"testDevice","namespace":{"random_namespace":"rw"}}';
      when(() =>
          mockRemoteSecondary.executeCommand(
              'enroll:list:{"enrollmentStatusFilter":["approved"]}\n',
              auth: true)).thenAnswer((_) => Future.value('data:{"$enrollKey1":'
          '$enrollValue1,"$enrollKey2":$enrollValue2}'));

      EnrollmentListRequestParam listRequestParam = EnrollmentListRequestParam()
        ..enrollmentListFilter = [EnrollmentStatus.approved];
      AtClientPreference pref = AtClientPreference()
        ..hiveStoragePath = 'test/hive';
      AtClient? client = await AtClientImpl.create(
          currentAtsign, 'random_namespace_1', pref,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: defaultAtDirectory,
          atKeysIo: noKeysFor(currentAtsign),
          remoteSecondary: mockRemoteSecondary,
          storage: hiveStoreFor(currentAtsign, pref));
      client.enrollmentService =
          EnrollmentServiceImpl(client, AtEnrollment.create());
      AtClientImpl? clientImpl = client as AtClientImpl;

      List<Enrollment> requests = await clientImpl.enrollmentService!
          .fetchEnrollmentRequests(enrollmentListParams: listRequestParam);
      expect(requests.length, 2);
      expect(requests[0].enrollmentId,
          enrollKey1.substring(0, enrollKey1.indexOf('.')));
      expect(requests[0].appName, jsonDecode(enrollValue1)['appName']);
      expect(requests[0].deviceName, jsonDecode(enrollValue1)['deviceName']);
      expect(requests[0].namespace, jsonDecode(enrollValue1)['namespace']);

      expect(requests[1].enrollmentId,
          enrollKey2.substring(0, enrollKey2.indexOf('.')));
      expect(requests[1].appName, jsonDecode(enrollValue2)['appName']);
      expect(requests[1].deviceName, jsonDecode(enrollValue2)['deviceName']);
      expect(requests[1].namespace, jsonDecode(enrollValue2)['namespace']);
    });
  });

  group(
      'A group of tests related to put operation when authenticated with apkam',
      () {
    test(
        'A test to verify put operation is successful for the authorized namespace',
        () async {
      AtKey atKey =
          (AtKey.shared('phone')..sharedWith(sharedWithAtSign)).build();
      bool putResponse = await atClient.put(atKey, '1234');
      expect(putResponse, true);
    });

    test(
        'A test to verify get operation is successful for the authorized namespace',
        () async {
      final encryptedValue =
          EncryptionUtil.encryptValue('1234', selfEncryptionKey);
      FakeLookupVerbBuilder fakeLookupVerbBuilder = FakeLookupVerbBuilder();
      registerFallbackValue(fakeLookupVerbBuilder);
      when(() => mockRemoteSecondary.executeVerb(any(that: LookupKeyMatcher())))
          .thenAnswer((_) => Future.value('data:${jsonEncode({
                    'data': encryptedValue,
                    'key': '$currentAtSign:phone.wavi$sharedWithAtSign'
                  })}'));
      AtKey atKey = AtKey()
        ..key = 'phone'
        ..sharedBy = sharedWithAtSign
        ..namespace = 'wavi';
      AtValue atValue = await atClient.get(atKey);
      expect(atValue.value, '1234');
    });
  });

  group(
      'A group of tests related to enrollment authorization with read allowed',
      () {
    test('test llookup on cached:@bob:shared_key@alice', () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "rw"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          'cached:@bob:shared_key@alice', LLookupVerbBuilder());
      expect(authorized, true);
    });

    test('test llookup on cached public key', () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "rw"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          'cached:public:phone.fubar@alice', LLookupVerbBuilder());
      expect(authorized, true);
    });

    test(
        'test get on shared key with read-write access with unauthorized namespace',
        () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "rw"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          '@bob:phone.unauth@alice', LookupVerbBuilder());
      expect(authorized, false);
    });

    test('test get on shared key with read access with enrolled namespace',
        () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "r"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          '@bob:phone.fubar@alice', LookupVerbBuilder());
      expect(authorized, true);
    });

    test('test scan on shared key with read access with unauthorized namespace',
        () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "r"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          '@bob:phone.unauth@alice', ScanVerbBuilder());
      expect(authorized, false);
    });
  });

  group(
      'A group of tests related to enrollment authorization with read-write allowed',
      () {
    test(
        'test update on shared key with only read access to enrollment namespace',
        () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "r"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          '@bob:phone.fubar@alice', UpdateVerbBuilder());
      expect(authorized, false);
    });

    test(
        'test update on shared key with read-write access to enrollment namespace',
        () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "rw"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          '@bob:phone.fubar@alice', UpdateVerbBuilder());
      expect(authorized, true);
    });

    test(
        'test update on shared key with read-write access with unauthorized namespace',
        () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "rw"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          '@bob:phone.unauth@alice', UpdateVerbBuilder());
      expect(authorized, false);
    });

    test(
        'test update on public key with read-write access to enrollment namespace',
        () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "rw"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          'public:phone.fubar@alice', UpdateVerbBuilder());
      expect(authorized, true);
    });

    test(
        'test update on public key with read-write access with unauthorized namespace',
        () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "rw"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          'public:phone.unauth@alice', UpdateVerbBuilder());
      expect(authorized, false);
    });

    test(
        'test notify on shared key with read-write access with enrolled namespace',
        () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "rw"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          'public:phone.fubar@alice',
          NotifyVerbBuilder()..useAtKeyToString = true);
      expect(authorized, true);
    });

    test('test notify on shared key with read access with enrolled namespace',
        () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "r"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          'public:phone.fubar@alice',
          NotifyVerbBuilder()..useAtKeyToString = true);
      expect(authorized, false);
    });

    test(
        'test notify on shared key with read-write access with unauthorized namespace',
        () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "rw"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          'public:phone.unauth@alice',
          NotifyVerbBuilder()..useAtKeyToString = true);
      expect(authorized, false);
    });

    test(
        'test delete on shared key with read-write access with enrolled namespace',
        () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "rw"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          '@bob:phone.fubar@alice', DeleteVerbBuilder());
      expect(authorized, true);
    });

    test('test delete on shared key with read access with enrolled namespace',
        () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "r"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          '@bob:phone.fubar@alice', DeleteVerbBuilder());
      expect(authorized, false);
    });

    test(
        'test delete on shared key with read-write access with unauthorized namespace',
        () async {
      final testEnrollmentId = 'aaa111';
      LocalSecondary ls =
          localSecondaryOver(atClient, syncQueue: memorySyncQueue());

      ls.enrollment = Enrollment()
        ..enrollmentId = testEnrollmentId
        ..appName = 'testApkamAuthCachedLLookup'
        ..deviceName = 'testDevice'
        ..namespace = {"fubar": "r"};

      final bool authorized = await ls.isEnrollmentAuthorizedForOperation(
          '@bob:phone.unauth@alice', DeleteVerbBuilder());
      expect(authorized, false);
    });
  });
}

class LookupKeyMatcher extends Matcher {
  @override
  Description describe(Description description) => description.add(
      'A custom matcher to match the encrypted shared key for update verb builder');

  @override
  bool matches(item, Map matchState) {
    if (item is LookupVerbBuilder && item.atKey.key.contains('phone')) {
      return true;
    }
    return false;
  }
}
