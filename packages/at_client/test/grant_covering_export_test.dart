/// grantCovering as an app reaches it: this file imports
/// `package:at_client/at_client.dart` and nothing else from at_client, so it
/// stops compiling if the export goes.
///
/// Catalogue: features/at_client/grant_covering.feature
library;

import 'package:at_client/at_client.dart';
import 'package:test/test.dart';

void main() {
  ({String? grant, String? access, String? namespace}) ask(
      Map<String, dynamic> grants, String atKey) {
    final covering = grantCovering(grants, atKey);
    return (
      grant: covering?.grant,
      access: covering?.access,
      namespace: covering?.namespace
    );
  }

  const none = (grant: null, access: null, namespace: null);

  test('A grant on the key\'s namespace covers the key', () {
    expect(ask({'sshnp': 'rw'}, '@bob:a.b.sshnp@alice'),
        (grant: 'sshnp', access: 'rw', namespace: 'sshnp'));
  });

  test('A dotted grant covers a key whose name ends with it after a dot', () {
    expect(ask({'pump.sshnp': 'rw'}, 'a.pump.sshnp@alice'),
        (grant: 'pump.sshnp', access: 'rw', namespace: 'sshnp'));
  });

  test('A dotted grant does not cover a key beside it or above it', () {
    expect(ask({'pump.sshnp': 'rw'}, 'a.valve.sshnp@alice'), none);
    expect(ask({'pump.sshnp': 'rw'}, 'a.sshnp@alice'), none);
  });

  test('A grant equal to the key\'s whole name does not cover it', () {
    expect(ask({'pump.sshnp': 'rw'}, 'pump.sshnp@alice'), none);
  });

  test(
      'A grant on the key\'s namespace wins over a dotted grant and over *, '
      'even when it gives less', () {
    expect(
        ask({'*': 'rw', 'pump.sshnp': 'rw', 'sshnp': 'r'},
            'a.pump.sshnp@alice'),
        (grant: 'sshnp', access: 'r', namespace: 'sshnp'));
  });

  test('Of two dotted grants that both match, the first listed covers the key',
      () {
    expect(ask({'b.c': 'rw', 'a.b.c': 'r'}, 'x.a.b.c@alice'),
        (grant: 'b.c', access: 'rw', namespace: 'c'));
  });

  test('* covers a key no other grant covers', () {
    expect(ask({'buzz': 'r', '*': 'rw'}, 'a.sshnp@alice'),
        (grant: '*', access: 'rw', namespace: 'sshnp'));
  });

  test(
      'A key spelt in another case gets the answer its lower-case spelling '
      'gets', () {
    expect(ask({'cmp.rotation': 'r'}, 'X.CMP.Rotation@ALICE'),
        (grant: 'cmp.rotation', access: 'r', namespace: 'rotation'));
    expect(ask({'cmp.rotation': 'r'}, 'x.cmp.rotation@alice'),
        (grant: 'cmp.rotation', access: 'r', namespace: 'rotation'),
        reason: 'the control: the lower-case spelling');
  });

  test('A grant spelt in another case covers nothing', () {
    expect(ask({'Pump.SSHNP': 'rw'}, 'a.pump.sshnp@alice'), none);
  });

  test(
      'A key given without its atSign does not parse, and only * answers for '
      'it', () {
    expect(ask({'sshnp': 'rw'}, 'a.sshnp'), none);
    expect(ask({'sshnp': 'rw', '*': 'r'}, 'a.sshnp'),
        (grant: '*', access: 'r', namespace: null));
  });

  test('A key holding a space gets no answer', () {
    expect(ask({'sshnp': 'rw'}, ' a.sshnp@alice'), none);
    expect(ask({'sshnp': 'rw'}, 'a.sshnp @alice'), none);
  });

  test('No grants cover nothing', () {
    expect(ask({}, 'a.sshnp@alice'), none);
  });

  test(
      'An app that imports only package:at_client/at_client.dart can ask', () {
    final covering = grantCovering({'sshnp': 'rw'}, 'a.sshnp@alice');
    expect(covering?.grant, 'sshnp');
    expect(covering?.access, 'rw');
  });
}
