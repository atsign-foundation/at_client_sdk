/// Catalogue: features/at_client/write_carries_times.feature
library;

import 'dart:io';
import 'dart:isolate';

import 'package:at_client/at_client.dart';
import 'package:test/test.dart';

import 'write_times_rig.dart';

/// A key type of an app's own, which names its record its own way.
class _AppKey extends AtKey {
  @override
  String toString() => 'app_${key.toLowerCase()}.$namespace$sharedBy';
}

/// The key types `at_commons` declares, and an app's own.
final _types = <String, AtKey Function()>{
  'PublicKey': PublicKey.new,
  'SelfKey': SelfKey.new,
  'SharedKey': () => SharedKey()..sharedWith = '@bob',
  'LocalKey': LocalKey.new,
  // ignore: deprecated_member_use
  'PrivateKey': PrivateKey.new,
  // ignore: deprecated_member_use
  'PrivateKey marked public': () => PrivateKey()..metadata.isPublic = true,
  'an app\'s own type': _AppKey.new,
};

/// The record each type names, as at_client wrote it before a write was given
/// a copy of the key.
const _names = {
  'PublicKey': 'public:typed.wavi@alice',
  'SelfKey': 'typed.wavi@alice',
  'SharedKey': '@bob:typed.wavi@alice',
  'LocalKey': 'local:typed.wavi@alice',
  'PrivateKey': 'privatekey:typed.wavi',
  'PrivateKey marked public': 'privatekey:typed.wavi',
  'an app\'s own type': 'app_typed.wavi@alice',
};

/// The types `put` refuses as not naming a valid key, on either route.
const _putRefuses = {'PrivateKey', 'PrivateKey marked public'};

/// The types whose device `putMeta` some stores refuse, and others accept.
const _storeMayRefuse = {'PrivateKey', 'PrivateKey marked public'};

void main() {
  AtSignLogger.root_level = 'shout';

  test('every AtKey type at_commons declares is in the table', () async {
    final library = await Isolate.resolvePackageUri(
        Uri.parse('package:at_commons/at_commons.dart'));
    final source = File.fromUri(library!.resolve('src/keystore/at_key.dart'))
        .readAsStringSync();
    final declared = RegExp(r'^class (\w+) extends AtKey\b', multiLine: true)
        .allMatches(source)
        .map((match) => match.group(1)!)
        .toSet();

    expect(declared, contains('SelfKey'),
        reason: 'the control: the parse finds the subtypes');
    expect(_types.keys, containsAll(declared),
        reason: 'a key type at_commons adds needs a row here');
  });

  for (final MapEntry(key: type, value: make) in _types.entries) {
    for (final metadataOnly in [false, true]) {
      for (final remote in [true, false]) {
        final refused = !metadataOnly && _putRefuses.contains(type);
        final verb = metadataOnly ? 'putMeta' : 'put';
        group('$type, $verb, ${remote ? 'remote' : 'device write'}', () {
          test('A typed key is written under the name it gives itself',
              () async {
            final rig = await Rig.open();
            final sent = <String>[];
            rig.server.answerVerb = (command) {
              if (!command.startsWith('update:')) return null;
              sent.add(command);
              return 'data:1';
            };
            final store = rig.client.getLocalSecondary()!.keyStore!;
            Future<Set<String>> held() async =>
                (await (await store.getKeys()).toList()).toSet();
            final before = await held();
            final key = make()
              ..key = 'Typed'
              ..namespace = namespace
              ..sharedBy = atSign;
            final options = PutRequestOptions()
              ..shouldEncrypt = false
              ..useRemoteAtServer = remote;

            Future<Object?> write() => metadataOnly
                ? rig.client.putMeta(key, putRequestOptions: options)
                : rig.client.put(key, 'v', putRequestOptions: options);

            if (refused) {
              await expectLater(write(), throwsA(isA<Exception>()),
                  reason: 'the name the key gives itself is refused');
              expect(sent, isEmpty,
                  reason: 'a refused write sends the atServer nothing');
              expect((await held()).difference(before), isEmpty,
                  reason: 'a refused write stores nothing');
              return;
            }
            final name = _names[type]!;
            if (metadataOnly && !remote && _storeMayRefuse.contains(type)) {
              await write().then((_) {}, onError: (_) {});
              expect((await held()).difference(before), anyOf(isEmpty, {name}),
                  reason: 'whatever the store holds is under the name the key '
                      'gives itself');
              return;
            }
            await write();

            // NOTE: a local: key never leaves the device.
            if (remote && type != 'LocalKey') {
              expect(
                  sent.single,
                  metadataOnly
                      ? startsWith('update:meta:$name:')
                      : endsWith(':$name v\n'),
                  reason: 'the command names the record as the key does');
            } else {
              expect((await held()).difference(before), {name},
                  reason: 'the device holds the record the key names');
            }
          });
        });
      }
    }
  }
}
