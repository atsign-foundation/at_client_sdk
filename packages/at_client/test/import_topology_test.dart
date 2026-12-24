import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _filesInCyclesCeiling = 65;

/// The public barrels are export surface only: no file under `lib/src` may
/// import them.
///
/// A src file importing a barrel creates an import cycle with everything the
/// barrel exports — the barrel exports the impl layer, the impl layer imports
/// the subsystems — so the fix for a violation is a concrete
/// `package:at_client/src/...` import of what the file actually uses.
void main() {
  late final graph = _libGraph();

  test('no file under lib/src imports a public barrel', () {
    final barrels = {
      p.canonicalize('lib/at_client.dart'),
      p.canonicalize('lib/at_client_mixins.dart'),
    };
    final violations = <String>[];

    final files = Directory('lib/src')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'));
    var checked = 0;
    for (final file in files) {
      checked++;
      for (final target in _targets(file.path).where(barrels.contains)) {
        violations.add('${file.path} -> ${p.relative(target)}');
      }
    }

    expect(checked, greaterThan(100),
        reason: 'the walk must actually reach lib/src');
    expect(violations, isEmpty,
        reason: 'lib/src files must import concrete src files, '
            'never a public barrel');
  });

  test('the enrollment service cannot reach the client impl', () {
    final service =
        p.canonicalize('lib/src/service/enrollment_service_impl.dart');
    final impl = p.canonicalize('lib/src/client/at_client_impl.dart');
    final manager = p.canonicalize('lib/src/manager/at_client_manager.dart');
    expect(graph.keys, containsAll([service, impl, manager]),
        reason: 'each path must name a file under lib; if one moved, name '
            'its new path here');
    final closure = _importClosure(graph, service);
    expect(closure.where(graph.containsKey).length, greaterThan(1),
        reason: 'the walk must leave its root');
    expect(closure, isNot(contains(impl)),
        reason: 'the impl may depend on the service, never the reverse');
    expect(closure, isNot(contains(manager)),
        reason: 'the manager constructs clients; nothing below it may '
            'import it back');
  });

  test('the secret-sharing substrate cannot reach the enrollment service', () {
    final substrate =
        p.canonicalize('lib/src/secret_sharing/at_client_secret_sharing.dart');
    final service =
        p.canonicalize('lib/src/service/enrollment_service_impl.dart');
    expect(graph.keys, containsAll([substrate, service]),
        reason: 'each path must name a file under lib; if one moved, name '
            'its new path here');
    final closure = _importClosure(graph, substrate);
    expect(closure.where(graph.containsKey).length, greaterThan(1),
        reason: 'the walk must leave its root');
    expect(closure, isNot(contains(service)),
        reason: 'privilege resolution reaches the substrate by injection, '
            'never by the substrate importing the service layer');
  });

  test(
      'Given a file that imports a second, which imports a third, and a '
      'fourth that imports the first, when the import closure of the first is '
      'collected, then it is the first three', () {
    final closure = _importClosure({
      'a': {'b'},
      'b': {'c'},
      'c': {},
      'd': {'a'},
    }, 'a');
    expect(closure, unorderedEquals({'a', 'b', 'c'}));
  });

  test(
      'Given a ring of three files, a separate pair that import each other, a '
      'file that only imports one of them and a file that only one of them '
      'imports, when the files in an import cycle are collected, then they '
      'are the ring and the pair', () {
    final cycles = _cycles({
      'a': {'b', 'g'},
      'b': {'c'},
      'c': {'a'},
      'd': {'e'},
      'e': {'d'},
      'f': {'a'},
      'g': {},
    });

    expect(
        cycles,
        unorderedEquals([
          {'a', 'b', 'c'},
          {'d', 'e'},
        ]));
  });

  test(
      'Given every Dart file under lib, when the files in an import cycle are '
      'counted, then there are no more than $_filesInCyclesCeiling', () {
    expect(graph.length, greaterThan(150),
        reason: 'the walk must actually reach lib');
    expect(graph[p.canonicalize('lib/src/client/at_client_impl.dart')],
        contains(p.canonicalize('lib/src/client/at_client_spec.dart')),
        reason: 'an import must be an edge');
    expect(graph[p.canonicalize('lib/at_client.dart')],
        contains(p.canonicalize('lib/src/client/at_client_spec.dart')),
        reason: 'a package: export must be an edge');
    expect(
        graph[p.canonicalize('lib/src/crypto/backends/crypto_backends.dart')],
        containsAll([
          p.canonicalize('lib/src/crypto/backends/crypto_backends_dart.dart'),
          p.canonicalize('lib/src/crypto/backends/crypto_backends_native.dart'),
        ]),
        reason: 'both sides of a conditional, relative export must be edges');

    final cycles = _cycles(graph);
    final count = cycles.fold(0, (sum, cycle) => sum + cycle.length);

    if (count < _filesInCyclesCeiling) {
      print('$count files under lib are in an import cycle, below the ceiling '
          'of $_filesInCyclesCeiling; lower the number in '
          'test/import_topology_test.dart.');
    }
    expect(count, lessThanOrEqualTo(_filesInCyclesCeiling),
        reason: 'an import put more files in a cycle. If new files import each '
            'other, move what they share into a file that imports neither; if '
            'a file joined an existing cycle, import the concrete file that '
            'is needed or have the value handed in. Raising the number needs '
            'a code owner. The cycles now:\n${_describe(cycles)}');
  });
}

String _describe(List<Set<String>> cycles) => [
      for (final cycle in cycles)
        '${cycle.length} files:\n'
            '${(cycle.map(p.relative).toList()..sort()).map((f) => '  $f').join('\n')}',
    ].join('\n');

/// [root] and every file it reaches in [graph] by imports and exports.
Set<String> _importClosure(Map<String, Set<String>> graph, String root) {
  final seen = <String>{};
  final stack = [root];
  while (stack.isNotEmpty) {
    final file = stack.removeLast();
    if (!seen.add(file)) continue;
    stack.addAll(graph[file] ?? const <String>{});
  }
  return seen;
}

/// The at_client files that [file] imports or exports, on either side of a
/// conditional directive.
Iterable<String> _targets(String file) {
  final unit = parseString(
          content: File(file).readAsStringSync(), throwIfDiagnostics: false)
      .unit;
  return [
    for (final directive in unit.directives.whereType<NamespaceDirective>())
      for (final uri in [
        directive.uri.stringValue,
        for (final c in directive.configurations) c.uri.stringValue,
      ])
        if (uri != null && uri.startsWith('package:at_client/'))
          p.canonicalize(
              p.join('lib', uri.substring('package:at_client/'.length)))
        else if (uri != null && !uri.contains(':'))
          p.canonicalize(p.join(p.dirname(file), uri)),
  ];
}

/// Every Dart file under `lib`, to the files it imports or exports.
Map<String, Set<String>> _libGraph() {
  final files = Directory('lib')
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.dart'))
      .map((f) => p.canonicalize(f.path));
  return {
    for (final file in files) file: _targets(file).toSet(),
  };
}

/// Each import cycle in [graph], as the files in it.
List<Set<String>> _cycles(Map<String, Set<String>> graph) {
  final reversed = <String, Set<String>>{};
  final visited = <String>{};
  final finished = <String>[];
  for (final root in graph.keys) {
    final stack = [(root, false)];
    while (stack.isNotEmpty) {
      final (file, expanded) = stack.removeLast();
      if (expanded) {
        finished.add(file);
      } else if (visited.add(file)) {
        stack.add((file, true));
        for (final target in graph[file] ?? const <String>{}) {
          reversed.putIfAbsent(target, () => {}).add(file);
          stack.add((target, false));
        }
      }
    }
  }
  final placed = <String>{};
  final cycles = <Set<String>>[];
  for (final root in finished.reversed) {
    final component = <String>{};
    final stack = [root];
    while (stack.isNotEmpty) {
      final file = stack.removeLast();
      if (!placed.add(file)) continue;
      component.add(file);
      stack.addAll(reversed[file] ?? const <String>{});
    }
    if (component.length > 1) cycles.add(component);
  }
  return cycles;
}
