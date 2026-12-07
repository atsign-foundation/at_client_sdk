import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/src/manager/monitor.dart';
import 'package:at_client/src/secret_sharing/envelope_addressing.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/transport.dart';

const _alice = '@alice';
const _bob = '@bob';
const _kpid = 'f6cbb76a6cf23ba7';
const _msgId = 'a1af37b1-235b-4555-aff3-4a0fd430fef0';
const _ciphertext = 'sealed';
const _textBody = 'write to ops.__ssenv.sshnp@example';

class _FakeMonitor extends Fake implements Monitor {
  @override
  NotificationListenerState currentState =
      NotificationListenerState.notConnected;
  @override
  NotificationListenerState targetState =
      NotificationListenerState.notConnected;
  @override
  Future<void> start({int? lastNotificationTime}) async {}
  @override
  void stop() {}
  @override
  Stream<NotificationListenerState> get currentStateStream =>
      const Stream.empty();
}

/// Opens [_ciphertext] to [_textBody] and refuses anything else.
class _TextProvider extends CryptoProvider {
  @override
  final String id = 'text-provider';

  @override
  Future<String> decrypt(
      CryptoContext context, AtKey atKey, String value) async {
    if (value != _ciphertext) {
      throw FormatException('not the test ciphertext', value);
    }
    return _textBody;
  }

  @override
  Future<String> encrypt(
          CryptoContext context, AtKey atKey, String value) async =>
      value;
}

/// A value-less key notification, in the shape a wake-up arrives in.
String _frame(String key, {String from = _alice}) =>
    'notification: ${jsonEncode({
          'id': 'n-${key.hashCode}',
          'key': key,
          'from': from,
          'to': _alice,
          'epochMillis': DateTime.now().millisecondsSinceEpoch,
          'value': null,
          'operation': 'update',
          'messageType': 'MessageType.key',
          AtConstants.isEncrypted: false,
          'metadata': {'ttl': 604800000}
        })}\n';

/// A text message whose key is [key], as the atServer's monitor sends one.
String _textFrame(String key, {required bool encrypted}) =>
    'notification: ${jsonEncode({
          'id': 'n-${key.hashCode}',
          'key': key,
          'from': _bob,
          'to': _alice,
          'epochMillis': DateTime.now().millisecondsSinceEpoch,
          'value': null,
          'operation': 'update',
          'messageType': 'MessageType.text',
          AtConstants.isEncrypted: encrypted,
          'metadata': {
            if (encrypted)
              AtConstants.appMetadata: Metadata.encodeAppMetadata(
                  AppMetadata(providerId: 'text-provider')),
          }
        })}\n';

String _wakeUp(String namespaces,
        {String owner = _alice, String kpid = _kpid}) =>
    '$_alice:$_msgId.${EnvelopeAddressing.unsolicited}.$kpid.'
    '${EnvelopeAddressing.marker}.$namespaces$owner';

/// A wake-up reaches only a subscription whose regex names the envelope
/// marker, as at_client's envelope listener's does.
///
/// Catalogue: features/at_client/envelope_wake_up_delivery.feature
void main() {
  late MockAtClientImpl atClient;
  late NotificationServiceImpl service;
  late List<({String? regex, bool remote})> scans;

  setUpAll(() => registerFallbackValue(FakeAtKey()));

  setUp(() async {
    scans = [];
    atClient = MockAtClientImpl();
    when(() => atClient.getCurrentAtSign()).thenReturn(_alice);
    when(() => atClient.atSign).thenReturn(_alice.toAtsign());
    when(() => atClient.enrollmentId).thenReturn(null);
    when(() => atClient.getPreferences()).thenReturn(AtClientPreference()
      ..namespace = 'sshnp'
      ..crypto = CryptoConfig(
          defaultProviderId: 'text-provider', providers: [_TextProvider()]));
    when(() => atClient.put(any(), any(),
            putRequestOptions: any(named: 'putRequestOptions')))
        .thenAnswer((_) async => true);
    when(() => atClient.notificationService).thenAnswer((_) => service);
    when(() => atClient.syncService)
        .thenThrow(StateError('this client runs no sync service'));
    when(() => atClient.getAtKeys(
        regex: any(named: 'regex'),
        useRemoteAtServer: any(named: 'useRemoteAtServer'))).thenAnswer((inv) {
      scans.add((
        regex: inv.namedArguments[#regex] as String?,
        remote: inv.namedArguments[#useRemoteAtServer] == true
      ));
      return Future.value(<AtKey>[]);
    });
    service = await NotificationServiceImpl.create(atClient,
        monitor: _FakeMonitor(),
        secondaryAddressFinder: defaultAtDirectory) as NotificationServiceImpl;
  });

  tearDown(() => service.stopAllSubscriptions());

  List<String> heardBy(Stream<AtNotification> subscription) {
    final keys = <String>[];
    subscription.listen((n) => keys.add(n.key));
    return keys;
  }

  Future<void> arrive(List<String> frames) async {
    for (final frame in frames) {
      await service.handleNotificationReceipt(frame);
    }
    await Future<void>.delayed(Duration.zero);
  }

  test('A subscription over a whole namespace receives no wake-up', () async {
    final app = heardBy(service.subscribe(regex: r'\.sshnp@'));
    final sharing = AtClientSecretSharing(atClient)
      ..loadApkamKeys = () async => PersistedApkamKeys.single(
          encSeed: base64Encode(List<int>.generate(32, (i) => i)));
    addTearDown(sharing.stop);
    await sharing.reloadApkamKeys();
    final kpid = sharing.heldKpids.single;
    final sweepRegex = EnvelopeAddressing.sweepRegexForAny([kpid]);
    await sharing.startListening();
    expect(scans, [(regex: sweepRegex, remote: false)],
        reason: 'the listener starts with one sweep of the local store');
    const control = '$_alice:session.sshnp$_alice';

    await arrive([_frame(_wakeUp('sshnp', kpid: kpid)), _frame(control)]);

    expect(app, [control],
        reason: 'the application subscription hears the ordinary key beside '
            'it, and not the wake-up');
    expect(scans.where((s) => s.remote), [(regex: sweepRegex, remote: true)],
        reason: "the envelope listener's own subscription receives the "
            'wake-up and starts a scan of the atServer');
  });

  test('A wake-up whose key carries a longer namespace is withheld too',
      () async {
    final app = heardBy(service.subscribe(regex: r'\.sshrvd@'));
    const control = '$_alice:session.sshrvd$_alice';

    await arrive([_frame(_wakeUp('sshnp.sshrvd')), _frame(control)]);

    expect(app, [control]);
  });

  test('A subscription with no regex receives no wake-up', () async {
    final app = heardBy(service.subscribe());
    const control = '$_alice:session.sshnp$_alice';

    await arrive([_frame(_wakeUp('sshnp')), _frame(control)]);

    expect(app, [control]);
  });

  test(
      'A notification with a key of that shape from another Atsign is '
      'withheld too', () async {
    final app = heardBy(service.subscribe(regex: r'\.sshnp@'));
    const control = '$_alice:session.sshnp$_bob';

    await arrive([
      _frame(_wakeUp('sshnp', owner: _bob), from: _bob),
      _frame(control, from: _bob)
    ]);

    expect(app, [control]);
  });

  test('Any other notification with no value still reaches the application',
      () async {
    final app = heardBy(service.subscribe(regex: r'\.sshnp@'));
    const ordinary = '$_alice:heartbeat.sshnp$_alice';
    const undottedBefore = '$_alice:my__ssenv.sshnp$_alice';
    const undottedAfter = '$_alice:x.__ssenvs.sshnp$_alice';

    await arrive(
        [_frame(ordinary), _frame(undottedBefore), _frame(undottedAfter)]);

    expect(app, [ordinary, undottedBefore, undottedAfter],
        reason: 'only the marker with a dot on each side withholds a key');
  });

  test('A subscription whose regex names the wake-up marker receives wake-ups',
      () async {
    final named = heardBy(service.subscribe(regex: r'\.__ssenv\.sshnp'));
    final namedElsewhere =
        heardBy(service.subscribe(regex: r'\.__ssenv\.other@'));

    await arrive([_frame(_wakeUp('sshnp')), _frame(_wakeUp('sshnp.sshrvd'))]);

    expect(named, [_wakeUp('sshnp'), _wakeUp('sshnp.sshrvd')]);
    expect(namedElsewhere, isEmpty,
        reason: 'naming the marker lets a subscription receive the wake-ups '
            'its regex matches, and no others');
  });

  test(
      'A text message whose body holds the marker still reaches the '
      'application', () async {
    final app = heardBy(service.subscribe());
    const plain = '$_alice:$_textBody';

    await arrive([
      _textFrame(plain, encrypted: false),
      _textFrame('$_alice:$_ciphertext', encrypted: true)
    ]);

    expect(app, [plain, plain],
        reason: 'a text message, plain or decrypted, is delivered by its '
            'regex alone');
  });

  test('The marker is recognised in any case, in the key and in the regex',
      () async {
    final app = heardBy(service.subscribe(regex: r'\.sshnp@'));
    final named = heardBy(service.subscribe(regex: r'\.__SSENV\.sshnp@'));
    const shouted = '$_alice:$_msgId.0.$_kpid.__SSENV.sshnp$_bob';
    const control = '$_alice:session.sshnp$_bob';

    await arrive([_frame(shouted, from: _bob), _frame(control, from: _bob)]);

    expect(app, [control],
        reason: 'a key is withheld whatever the case of its marker');
    expect(named, [shouted],
        reason: 'a regex names the marker whatever its case');
  });
}
