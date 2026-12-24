import 'dart:convert';

import 'package:at_client/at_client_io.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:test/test.dart';
import 'package:mocktail/mocktail.dart';
import 'test_utils/fake_at_server.dart';
import 'test_utils/mocks.dart';
import 'test_utils/ml_dsa_keyfile.dart';
import 'test_utils/test_keypairs.dart';
import 'test_utils/transport.dart';

/// Records every command an authenticator sends, answering each with an empty
/// response so the authenticator stops after `from:`.
class _RecordingExecutor implements AtCommandExecutor {
  final List<String> sent = [];

  @override
  Future<String> sendSync(String command,
      {int? maxWaitMilliSeconds, int? transientWaitTimeMillis}) async {
    sent.add(command);
    return '';
  }
}

void main() {
  AtLookupImpl mockAtLookUp = MockAtLookupImpl();
  SecondaryAddressFinder mockSecondaryAddressFinder =
      MockSecondaryAddressFinder();
  SecondaryAddress fakeSecondaryAddress =
      SecondaryAddress('fake.secondary.address', 8010);
  String atsign = '@remoteSecondaryTest';
  AtClientPreference atClientPreference = loopbackPreference();

  group('tests to verify functionality of remote secondary', () {
    setUp(() {
      reset(mockSecondaryAddressFinder);
      reset(mockAtLookUp);
      when(() => mockSecondaryAddressFinder.findSecondary(atsign.toLowerCase()))
          .thenAnswer((_) async => fakeSecondaryAddress);
    });

    test(
        'the lookup it builds is a muxable carrying an authenticator, not a '
        'lookup with credentials parked on it', () async {
      final remoteSecondary = RemoteSecondary(atsign, loopbackPreference(),
          privateKey: 'dummy_private_key', lookUps: loopbackLookUps());

      expect(remoteSecondary.atLookUp, isA<AtLookupMuxable>(),
          reason: 'withSecureSocket returns the muxable, which is the only '
              'shape that carries an authenticator at all');
      expect((remoteSecondary.atLookUp as AtLookupMuxable).authenticator,
          isNotNull,
          reason: 'credentials travel as an authenticator now; leaving this '
              'null puts authentication back on the deprecated ladder, which '
              'still works and so hides the regression from every live pack');
    });

    test('an injected lookup is used as given', () async {
      final remoteSecondary = RemoteSecondary(atsign, atClientPreference,
          lookUps: loopbackLookUps(), atLookUp: mockAtLookUp);

      expect(remoteSecondary.atLookUp, same(mockAtLookUp),
          reason: 'the caller supplied it, so it is used as given');
    });

    test('findSecondaryUrl asks the finder it was given', () async {
      RemoteSecondary remoteSecondary = RemoteSecondary(
          atsign, atClientPreference,
          lookUps: loopbackLookUps(),
          secondaryAddressFinder: mockSecondaryAddressFinder);
      String? address = await remoteSecondary.findSecondaryUrl();
      expect(address, fakeSecondaryAddress.toString());
    });

    test(
        'findSecondaryUrl with no finder of its own asks the one its lookup '
        'connects through', () async {
      when(() => mockAtLookUp.secondaryAddressFinder)
          .thenReturn(mockSecondaryAddressFinder);
      final remoteSecondary = RemoteSecondary(atsign, atClientPreference,
          lookUps: loopbackLookUps(), atLookUp: mockAtLookUp);

      expect(await remoteSecondary.findSecondaryUrl(),
          fakeSecondaryAddress.toString());
    });

    test('executeVerb using scan', () async {
      String fakeScanData = 'data:["key1:value1","key2:value2"]';
      ScanVerbBuilder scanVerbBuilder = ScanVerbBuilder();
      when(() => mockAtLookUp.executeVerb(scanVerbBuilder))
          .thenAnswer((_) async => fakeScanData);
      RemoteSecondary remoteSecondary = RemoteSecondary(
          atsign, atClientPreference,
          lookUps: loopbackLookUps());
      remoteSecondary.atLookUp = mockAtLookUp;

      String result = await remoteSecondary.executeVerb(scanVerbBuilder);
      expect(result, fakeScanData);
    });

    test('executeVerb throws exception', () async {
      ScanVerbBuilder scanVerbBuilder = ScanVerbBuilder();
      when(() => mockAtLookUp.executeVerb(scanVerbBuilder))
          .thenThrow('exception123');
      RemoteSecondary remoteSecondary = RemoteSecondary(
          atsign, atClientPreference,
          lookUps: loopbackLookUps());
      remoteSecondary.atLookUp = mockAtLookUp;

      expect(() async => await remoteSecondary.executeVerb(scanVerbBuilder),
          throwsA('exception123'));
    });

    test('executeAndParse using llookup', () async {
      String fakeLookupData = 'data:lookup data stub';
      LookupVerbBuilder lookupVerbBuilder = LookupVerbBuilder()
        ..atKey = (AtKey()
          ..key = 'dummy_key'
          ..sharedBy = '@alice');
      when(() => mockAtLookUp.executeVerb(lookupVerbBuilder))
          .thenAnswer((_) async => fakeLookupData);
      RemoteSecondary remoteSecondary = RemoteSecondary(
          atsign, atClientPreference,
          lookUps: loopbackLookUps());
      remoteSecondary.atLookUp = mockAtLookUp;
      String result = await remoteSecondary.executeAndParse(lookupVerbBuilder);
      expect(result, 'lookup data stub');
    });
  });

  test(
      'Given a RemoteSecondary whose atServer refuses an update that expects, '
      'when the builder is executed, then the command sent is '
      'update:expect:3:... and the caller catches an '
      'UpdateExpectationNotMetException', () async {
    const atSign = '@alice';
    final server = FakeAtServer(atSign: atSign)
      ..answerVerb = (_) => 'error:AT0036-phone.wavi@alice is not at version 3';
    final remote = RemoteSecondary(atSign, loopbackPreference(),
        lookUps: server.lookUps, secondaryAddressFinder: server.addressFinder);
    addTearDown(remote.closeConnection);
    final update = UpdateVerbBuilder()
      ..atKey = AtKey.fromString('phone.wavi@alice')
      ..value = '123'
      ..expect = UpdateExpect.version(3);

    await expectLater(
        remote.executeVerb(update),
        throwsA(isA<UpdateExpectationNotMetException>().having((e) => e.message,
            'message', 'phone.wavi@alice is not at version 3')));
    expect(server.socket.written.single, startsWith('update:expect:3:'));
  });

  group('the installed authenticator announces this client', () {
    const atSign = '@clientconfigtest';
    AtClientPreference preference() => loopbackPreference()
      ..atClientParticulars.appName = 'rs_test_app'
      ..atClientParticulars.platform = 'rs_test_platform';

    final shapes = <String, RemoteSecondary Function()>{
      'atKeysIo': () => RemoteSecondary(atSign, preference(),
          lookUps: loopbackLookUps(),
          atKeysIo:
              keysHoldingApkam(atSign, null, pkamKeyPairFor(atSign, null))),
      'privateKey': () => RemoteSecondary(atSign, preference(),
          privateKey: 'unused', lookUps: loopbackLookUps()),
      'cramSecret': () => RemoteSecondary(
          atSign, preference()..cramSecret = 'unused',
          lookUps: loopbackLookUps()),
    };

    shapes.forEach((shape, build) {
      test('a $shape client sends clientConfig in from:', () async {
        final authenticator =
            (build().atLookUp as AtLookupMuxable).authenticator;
        expect(authenticator, isNotNull,
            reason: 'a $shape client must install an authenticator');

        final executor = _RecordingExecutor();
        await authenticator!(executor);

        // The atServer reads client version, id, appName and platform from
        // this segment of from:, so its wire shape is pinned as a literal.
        const prefix = 'from:$atSign:clientConfig:';
        expect(executor.sent.first, startsWith(prefix),
            reason: 'the $shape authenticator sent from: without the '
                'clientConfig segment');
        final config =
            jsonDecode(executor.sent.first.substring(prefix.length).trim())
                as Map<String, dynamic>;
        expect(config['appName'], 'rs_test_app');
        expect(config['platform'], 'rs_test_platform');
        expect(config['clientId'], isNotEmpty);
        expect(config['version'], isNotEmpty);
      });
    });
  });
}
