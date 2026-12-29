import 'package:at_client/at_client.dart';
import 'package:at_client/src/client/at_server_features.dart';
import 'package:at_commons/at_commons.dart' show InfoFeature;
import 'package:at_lookup/at_lookup.dart' show OutboundConnection;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';

class _Connection extends Mock implements OutboundConnection {}

/// [AtServerFeatures]: when it asks the atServer for its `info` features, and
/// what it makes of the answer.
void main() {
  const sample = InfoFeature.batchAbortOnFailure;
  const other = 'test.other';
  const bothListed = 'data:{"version":"3.17.0","features":['
      '{"name":"$sample","status":"GA","description":"x"},'
      '{"name":"$other","status":"GA","description":"x"}]}';

  final logs = RecordedLogs();
  late MockAtClient client;
  late MockRemoteSecondary remote;
  late int infoAsked;
  late String infoReply;
  late OutboundConnection connection;

  setUpAll(() => logs.installOn(level: 'warning'));

  setUp(() {
    client = MockAtClient();
    remote = MockRemoteSecondary();
    infoAsked = 0;
    infoReply = bothListed;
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
    expect(await features.has(sample), isTrue);
    expect(await features.has(other), isTrue);
    expect(await features.has('test.unlisted'), isFalse);
    expect(infoAsked, 1);
  });

  test('asks again on a new connection, and only then', () async {
    final features = AtServerFeatures(client);
    await features.has(sample);
    infoReply = 'data:{"version":"3.16.5"}';
    expect(await features.has(sample), isTrue,
        reason: 'the same connection keeps its answer');
    connection = _Connection();
    expect(await features.has(sample), isFalse,
        reason: 'a new connection can reach an atServer that restarted');
    expect(infoAsked, 2);
  });

  test('a Retired feature is absent, and any other status is present',
      () async {
    infoReply = 'data:{"version":"3.17.0","features":['
        '{"name":"$sample","status":"Retired","description":"x"},'
        '{"name":"$other","status":"Deprecated","description":"x"}]}';
    final features = AtServerFeatures(client);
    expect(await features.has(sample), isFalse);
    expect(await features.has(other), isTrue,
        reason: 'a Deprecated feature still works');
  });

  test('a feature that is not GA warns once per connection', () async {
    infoReply = 'data:{"version":"3.17.0","features":['
        '{"name":"$sample","status":"Beta","description":"x"},'
        '{"name":"$other","status":"GA","description":"x"}]}';
    final features = AtServerFeatures(client);
    logs.records.clear();
    await features.has(sample);
    await features.has(sample);
    await features.has(other);
    expect(logs.at('WARNING').where((m) => m.contains(sample)), hasLength(1));
    expect(logs.at('WARNING').where((m) => m.contains(other)), isEmpty,
        reason: 'the control: a GA feature warns nothing');

    connection = _Connection();
    await features.has(sample);
    expect(logs.at('WARNING').where((m) => m.contains(sample)), hasLength(2),
        reason: 'a new connection is a new answer, and warns again');
  });

  test('an answer it cannot read is no features, and is asked again', () async {
    infoReply = 'data:not json';
    final features = AtServerFeatures(client);
    expect(await features.has(sample), isFalse);
    infoReply = bothListed;
    expect(await features.has(sample), isTrue,
        reason: 'nothing unreadable is kept');
    expect(infoAsked, 2);
    when(() => remote.executeCommand(any(), auth: any(named: 'auth')))
        .thenThrow(StateError('offline'));
    expect(await AtServerFeatures(client).has(sample), isFalse);
  });
}
