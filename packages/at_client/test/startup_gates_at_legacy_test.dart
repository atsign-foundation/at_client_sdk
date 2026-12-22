/// Catalogue: features/at_client/startup_gates_test_only.feature
library;

import 'package:at_client/at_client.dart';
import 'package:at_client/src/client/pq_client_bootstrap.dart'
    show PqStartupGates;
import 'package:test/test.dart';

void main() {
  const named = PqStartupGates(askOnReadMiss: false);

  test('Named start-up gates are ignored at a posture that runs no step', () {
    final legacy = AtClientPreference(pqStartupGates: named);

    expect(legacy.posture.configuresPqProviders, isFalse,
        reason: 'the default posture is the one under test');
    expect(
        '${legacy.resolvedPqStartupGates}', '${const PqStartupGates.inert()}');

    final raised = legacy.raisedTo(PqPosture.pqReady);
    expect(raised.posture.configuresPqProviders, isTrue);
    expect(raised.resolvedPqStartupGates, same(named));
  });

  test('a posture that runs the start-up runs the steps a named set leaves on',
      () {
    final preference =
        AtClientPreference(posture: PqPosture.pqActive, pqStartupGates: named);

    expect(preference.resolvedPqStartupGates, same(named));
  });
}
