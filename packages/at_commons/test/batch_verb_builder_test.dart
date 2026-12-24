import 'package:at_commons/at_builders.dart';
import 'package:at_commons/at_commons.dart';
import 'package:test/test.dart';

UpdateVerbBuilder _update(String value) => UpdateVerbBuilder()
  ..atKey = AtKey.fromString('@bob:phone.wavi@alice')
  ..value = value
  ..omitMetadata = true;

NotifyVerbBuilder _notify() => NotifyVerbBuilder()
  ..id = '123'
  ..value = 'abc'
  ..atKey.key = 'phone'
  ..atKey.sharedWith = '@bob'
  ..atKey.sharedBy = '@alice';

/// The list [_update] with `abc` and then [_notify] are written as.
const _list = r'[{"id":1,"command":"update:@bob:phone.wavi@alice abc"},'
    r'{"id":2,"command":"notify:id:123:notifier:SYSTEM:isEncrypted:false:@bob:phone@alice:abc"}]';

/// A builder whose command has no closing newline.
class _Unterminated implements VerbBuilder {
  @override
  String buildCommand() => 'scan';

  @override
  bool checkParams() => true;
}

String _withoutClosingNewline(String command) {
  expect(command, endsWith('\n'));
  return command.substring(0, command.length - 1);
}

void main() {
  group('Given a BatchVerbBuilder', () {
    test(
        'when it holds an update and a notify, then it builds one batch command with ids 1 and 2, each command without its closing newline',
        () {
      final command =
          BatchVerbBuilder([_update('abc'), _notify()]).buildCommand();

      expect(
          command,
          'batch:'
          r'[{"id":1,"command":"update:@bob:phone.wavi@alice abc"},'
          r'{"id":2,"command":"notify:id:123:notifier:SYSTEM:isEncrypted:false:@bob:phone@alice:abc"}]'
          '\n');
    });

    test(
        'when abortOnFailure is set, then the command starts with batch:abortOnFailure:[ and VerbUtil.parseBatch reads the flag and the same list',
        () {
      final command =
          BatchVerbBuilder([_update('abc'), _notify()], abortOnFailure: true)
              .buildCommand();

      expect(command, startsWith(r'batch:abortOnFailure:['));
      final parsed = VerbUtil.parseBatch(_withoutClosingNewline(command));
      expect(parsed.abortOnFailure, isTrue);
      expect(parsed.entriesJson, _list);
    });

    test(
        'when abortOnFailure is not set, then VerbUtil.parseBatch reads no flag',
        () {
      final command =
          BatchVerbBuilder([_update('abc'), _notify()]).buildCommand();

      final parsed = VerbUtil.parseBatch(_withoutClosingNewline(command));
      expect(parsed.abortOnFailure, isFalse);
      expect(parsed.entriesJson, _list);
    });

    test(
        'when it holds a metadata-only update, then its entry is the update:meta command',
        () {
      final update = UpdateVerbBuilder()
        ..operation = AtConstants.updateMeta
        ..atKey = AtKey.fromString('@bob:phone.wavi@alice');
      update.atKey.metadata.ttl = 60000;

      expect(
          BatchVerbBuilder([update]).buildCommand(),
          'batch:'
          r'[{"id":1,"command":"update:meta:@bob:phone.wavi@alice:ttl:60000:isEncrypted:false"}]'
          '\n');
    });

    test(
        'when a command has no closing newline, then the command is written whole',
        () {
      expect(BatchVerbBuilder([_Unterminated()]).buildCommand(),
          'batch:' r'[{"id":1,"command":"scan"}]' '\n');
    });

    test(
        'when a command\'s value ends in a space, then the command is written with that space kept',
        () {
      expect(
          BatchVerbBuilder([_update('abc ')]).buildCommand(),
          'batch:'
          r'[{"id":1,"command":"update:@bob:phone.wavi@alice abc "}]'
          '\n');
    });

    test('when it holds no commands, then it builds batch:[]', () {
      expect(BatchVerbBuilder([]).buildCommand(), 'batch:[]\n');
    });
  });

  group(
      'Given a batch of two commands whose second holds a line feed before its end',
      () {
    test(
        'when the batch command is built, then buildCommand throws IllegalArgumentException naming entry 2, the line feed\'s offset and the command\'s length, and none of the command\'s text',
        () {
      final batch = BatchVerbBuilder([_update('abc'), _update('mango\nkiwi')]);

      expect(
          batch.buildCommand,
          throwsA(isA<IllegalArgumentException>().having(
              (e) => e.message,
              'message',
              allOf(
                  contains('entry 2 holds a line feed at offset 34 of 39'),
                  isNot(contains('mango')),
                  isNot(contains('kiwi')),
                  isNot(contains('phone'))))));
    });
  });

  group('Given a batch whose command\'s value ends in a line feed', () {
    test(
        'when the batch command is built, then buildCommand throws IllegalArgumentException naming the line feed at the command\'s last character',
        () {
      final batch = BatchVerbBuilder([_update('mango\n')]);

      expect(
          batch.buildCommand,
          throwsA(isA<IllegalArgumentException>().having(
              (e) => e.message,
              'message',
              contains('entry 1 holds a line feed at offset 34 of 35'))));
    });
  });

  group(
      'Given a batch whose commands each end with one line feed and hold no other',
      () {
    test(
        'when the batch command is built, then it is built with no line feed before its last character',
        () {
      final commands = [_update('abc'), _notify()];
      for (final command in commands.map((c) => c.buildCommand())) {
        expect(command.indexOf('\n'), command.length - 1);
      }

      expect(
          BatchVerbBuilder(commands).buildCommand(),
          'batch:'
          r'[{"id":1,"command":"update:@bob:phone.wavi@alice abc"},'
          r'{"id":2,"command":"notify:id:123:notifier:SYSTEM:isEncrypted:false:@bob:phone@alice:abc"}]'
          '\n');
    });
  });

  group(
      'Given a batch whose command holds a carriage return and no line feed before its end',
      () {
    test(
        'when the batch command is built, then it is built with the carriage return as given',
        () {
      expect(
          BatchVerbBuilder([_update('one\rtwo')]).buildCommand(),
          'batch:'
          r'[{"id":1,"command":"update:@bob:phone.wavi@alice one\rtwo"}]'
          '\n');
    });
  });
}
