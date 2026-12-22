/// A program's own code that passes start-up gates draws an analyzer warning.
///
/// Catalogue: features/at_client/startup_gates_test_only.feature
@TestOn('vm')
library;

import 'package:test/test.dart';

import 'analyze_samples.dart';

/// A library outside any test directory that builds an AtClientPreference
/// from [arguments].
String programPassing(String arguments) => '''
import 'package:at_client_cli/at_client_cli.dart';

AtClientPreference preference() => AtClientPreference($arguments);
''';

void main() {
  test('Code outside tests that passes start-up gates is warned', () {
    final control = analyze([programPassing('')], 'startup_gates_control');
    expect(control.exitCode, 0,
        reason: 'the same library without the argument must be clean, and '
            'dart analyze said:\n${control.stdout}${control.stderr}');

    final result = analyze(
        [programPassing('pqStartupGates: null')], 'startup_gates_warning');
    final output = '${result.stdout}${result.stderr}';
    expect(
        output.split('\n'),
        contains(allOf(contains('invalid_use_of_visible_for_testing_member'),
            contains("'pqStartupGates'"), contains('sample_0.dart:3:'))),
        reason: 'dart analyze said:\n$output');
  });
}
