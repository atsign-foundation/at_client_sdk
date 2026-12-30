import 'package:at_commons/at_builders.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'at_lookup_test_utils.dart';
import 'fake_at_server_transport.dart';

/// Catalogue: features/at_lookup/execute_verb_unsent_builder.feature
void main() {
  test('A builder executeVerb has no way to send', () async {
    final transports = FakeAtServerTransportFactory();
    final addressFinder = MockSecondaryAddressFinder();
    when(() => addressFinder.findSecondary('@alice'))
        .thenAnswer((_) async => SecondaryAddress('127.0.0.1', 12345));
    final builders = <VerbBuilder>[
      FromVerbBuilder()..atSign = '@alice',
      KeysVerbBuilder('get'),
      MonitorVerbBuilder(),
      PkamVerbBuilder(),
    ];

    for (final builder in builders) {
      final lookUp = AtLookUp.withTransport(
        atSign: '@alice',
        rootDomain: const AtRootDomain('127.0.0.1', 64),
        authenticator: (_) async => true,
        secondaryAddressFinder: addressFinder,
        transport: AtLookupTransport(transportFactory: transports),
      );
      addTearDown(lookUp.close);

      final thrown = await lookUp
          .executeVerb(builder)
          .then<Object?>((_) => null, onError: (Object e) => e);

      expect(
          thrown,
          isA<AtLookUpException>()
              .having((e) => e.errorCode, 'errorCode', 'AT0022')
              .having((e) => e.errorMessage, 'errorMessage',
                  contains('${builder.runtimeType}'))
              .having((e) => e.isErrorReply, 'isErrorReply', isFalse),
          reason: 'a ${builder.runtimeType} is refused by its type, and the '
              'refusal is not marked as the reply to a command');
    }

    expect(transports.created.expand((t) => t.written), isEmpty,
        reason: 'nothing is sent to the atServer');
  });
}
