import 'package:at_client/at_client.dart';
import 'package:at_client/src/crypto/nskey/current_ck_pointer.dart';
import 'package:at_client/src/transformer/request_transformer/put_request_transformer.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';

void main() {
  const alice = '@alice';
  const enrollmentId = 'enr-1';
  const namespace = 'app_1.my_apps';

  setUpAll(() {
    registerFallbackValue(AtKey());
    registerFallbackValue(PutRequestOptions());
    registerFallbackValue(GetRequestOptions());
    registerFallbackValue(DeleteRequestOptions());
  });

  /// A client of [alice] authenticated as [enrollmentId], recording every put
  /// with the options it was sent under.
  ({MockAtClient client, List<(AtKey, String, PutRequestOptions?)> puts})
      client({String? enrolledAs = enrollmentId}) {
    final atClient = MockAtClient();
    when(() => atClient.getCurrentAtSign()).thenReturn(alice);
    when(() => atClient.enrollmentId).thenReturn(enrolledAs);
    final puts = <(AtKey, String, PutRequestOptions?)>[];
    when(() => atClient.put(any(), any(),
            putRequestOptions: any(named: 'putRequestOptions')))
        .thenAnswer((inv) async {
      puts.add((
        inv.positionalArguments[0] as AtKey,
        inv.positionalArguments[1] as String,
        inv.namedArguments[#putRequestOptions] as PutRequestOptions?,
      ));
      return true;
    });
    return (client: atClient, puts: puts);
  }

  group('the current-CK pointer', () {
    test('is written in the enrollment\'s own namespace — raw literal',
        () async {
      final c = client();

      await const CurrentCkPointer().write(
          c.client, '@bob', namespace, 'ck-1', 'nskey-1',
          sealNs: namespace, ownNskeyKid: 'own-1');

      final (key, value, options) = c.puts.single;
      final command = (await PutRequestTransformer().transform(
              Tuple<AtKey, dynamic>()
                ..one = key
                ..two = value,
              requestOptions: options))
          .buildCommand();
      // NOTE: frozen — the atServer grants each enrollment rw on
      // `<enrollmentId>.a.__e`, refuses it to every other enrollment, and moves
      // it aside on revocation; the record holds ids only, so it goes
      // unencrypted.
      expect(
          command,
          'update:isEncrypted:false:'
          '__ckcur.bob.app_1.my_apps.enr-1.a.__e@alice '
          '{"ckKid":"ck-1","nskeyKid":"nskey-1","ownNskeyKid":"own-1"}\n');
    });

    test(
        'a pointer for a key with no own generation is written as '
        '{"ckKid":"ck-1","nskeyKid":"nskey-1","ownNskeyKid":null}', () async {
      final c = client();

      await const CurrentCkPointer().write(
          c.client, '@bob', namespace, 'ck-1', 'nskey-1',
          sealNs: namespace);

      final (key, value, options) = c.puts.single;
      final command = (await PutRequestTransformer().transform(
              Tuple<AtKey, dynamic>()
                ..one = key
                ..two = value,
              requestOptions: options))
          .buildCommand();
      // NOTE: frozen — the null is written rather than left out, because a
      // reader takes a pointer with no `ownNskeyKid` field as one that never
      // recorded an own generation and refuses to resume it.
      expect(
          command,
          'update:isEncrypted:false:'
          '__ckcur.bob.app_1.my_apps.enr-1.a.__e@alice '
          '{"ckKid":"ck-1","nskeyKid":"nskey-1","ownNskeyKid":null}\n');
    });

    test('is written to the atServer first', () async {
      final c = client();

      await const CurrentCkPointer().write(
          c.client, '@bob', namespace, 'ck-1', 'nskey-1',
          sealNs: namespace);

      expect(c.puts.single.$3?.useRemoteAtServer, isTrue,
          reason: 'a client whose local storage does not survive a restart '
              'must still find the pointer, and sync reaches the atServer '
              'only when it gets round to it');
    });

    test(
        'is read from the atServer first, and from local storage when the '
        'atServer cannot answer', () async {
      final c = client();
      final routes = <bool?>[];
      when(() => c.client
              .get(any(), getRequestOptions: any(named: 'getRequestOptions')))
          .thenAnswer((inv) async {
        final remote =
            (inv.namedArguments[#getRequestOptions] as GetRequestOptions?)
                ?.useRemoteAtServer;
        routes.add(remote);
        if (remote == true) {
          throw AtClientException.message('the atServer is unreachable');
        }
        return AtValue()
          ..value = '{"ckKid":"ck-1","nskeyKid":"nskey-1","ownNskeyKid":null}';
      });

      final read = await const CurrentCkPointer()
          .read(c.client, '@bob', namespace, sealNs: namespace);

      expect(read, (
        ckKid: 'ck-1',
        nskeyKid: 'nskey-1',
        ownNskeyKid: null,
        ownRecorded: true,
      ));
      expect(routes, [true, false]);
    });

    test('is one read when the atServer answers', () async {
      final c = client();
      final routes = <bool?>[];
      when(() => c.client
              .get(any(), getRequestOptions: any(named: 'getRequestOptions')))
          .thenAnswer((inv) async {
        routes.add(
            (inv.namedArguments[#getRequestOptions] as GetRequestOptions?)
                ?.useRemoteAtServer);
        return AtValue()
          ..value =
              '{"ckKid":"ck-2","nskeyKid":"nskey-1","ownNskeyKid":"own-1"}';
      });

      final read = await const CurrentCkPointer()
          .read(c.client, '@bob', namespace, sealNs: namespace);

      expect(read, (
        ckKid: 'ck-2',
        nskeyKid: 'nskey-1',
        ownNskeyKid: 'own-1',
        ownRecorded: true,
      ));
      expect(routes, [true]);
    });

    test(
        'written before the own generation was recorded, reads as recording '
        'none', () async {
      final c = client();
      when(() => c.client
              .get(any(), getRequestOptions: any(named: 'getRequestOptions')))
          .thenAnswer((_) async =>
              AtValue()..value = '{"ckKid":"ck-1","nskeyKid":"nskey-1"}');

      final read = await const CurrentCkPointer()
          .read(c.client, '@bob', namespace, sealNs: namespace);

      expect(read, (
        ckKid: 'ck-1',
        nskeyKid: 'nskey-1',
        ownNskeyKid: null,
        ownRecorded: false,
      ));
    });

    test(
        'once retired, reads as none while local storage still holds the old '
        'pointer', () async {
      final c = client();
      const old = '{"ckKid":"ck-1","nskeyKid":"nskey-1","ownNskeyKid":null}';
      final record = const CurrentCkPointer()
          .keyFor(c.client, '@bob', namespace, sealNs: namespace)!;
      final onAtServer = {record.toString(): old};
      when(() => c.client.put(any(), any(),
              putRequestOptions: any(named: 'putRequestOptions')))
          .thenAnswer((inv) async {
        onAtServer[inv.positionalArguments[0].toString()] =
            inv.positionalArguments[1] as String;
        return true;
      });
      when(() => c.client.delete(any(),
              deleteRequestOptions: any(named: 'deleteRequestOptions')))
          .thenAnswer((inv) async {
        onAtServer.remove(inv.positionalArguments[0].toString());
        return true;
      });
      final routes = <bool?>[];
      when(() => c.client
              .get(any(), getRequestOptions: any(named: 'getRequestOptions')))
          .thenAnswer((inv) async {
        final remote =
            (inv.namedArguments[#getRequestOptions] as GetRequestOptions?)
                ?.useRemoteAtServer;
        routes.add(remote);
        if (remote != true) return AtValue()..value = old;
        final held = onAtServer[inv.positionalArguments[0].toString()];
        if (held == null) throw KeyNotFoundException('not on the atServer');
        return AtValue()..value = held;
      });

      await const CurrentCkPointer()
          .retire(c.client, '@bob', namespace, sealNs: namespace);

      expect(
          await const CurrentCkPointer()
              .read(c.client, '@bob', namespace, sealNs: namespace),
          isNull,
          reason: 'sync has not yet brought the retirement down, and the '
              'old pointer in local storage is not read');
      expect(routes, [true]);
    });

    test('is retired as a pointer naming no key — raw literal', () async {
      final c = client();

      await const CurrentCkPointer()
          .retire(c.client, '@bob', namespace, sealNs: namespace);

      final (key, value, options) = c.puts.single;
      final command = (await PutRequestTransformer().transform(
              Tuple<AtKey, dynamic>()
                ..one = key
                ..two = value,
              requestOptions: options))
          .buildCommand();
      expect(command,
          'update:isEncrypted:false:__ckcur.bob.app_1.my_apps.enr-1.a.__e@alice {}\n');
      expect(options?.useRemoteAtServer, isTrue,
          reason: 'is retired as a pointer naming no key: the retire goes to '
              'the atServer, where the next write reads the pointer');
    });

    test('a retire the atServer refuses throws', () async {
      final c = client();
      when(() => c.client.put(any(), any(),
              putRequestOptions: any(named: 'putRequestOptions')))
          .thenThrow(AtClientException.message('the atServer is unreachable'));

      await expectLater(
          const CurrentCkPointer()
              .retire(c.client, '@bob', namespace, sealNs: namespace),
          throwsA(isA<AtClientException>()),
          reason: 'a rotation must not delete records while the pointer still '
              'names their key');
    });

    test(
        'for a key sealed above its filing level is written under a name of '
        'its own — raw literal', () async {
      final c = client();

      await const CurrentCkPointer().write(
          c.client, '@alice', 'list.todos.app', 'ck-1', 'nskey-1',
          sealNs: 'todos.app');

      final (key, value, options) = c.puts.single;
      final command = (await PutRequestTransformer().transform(
              Tuple<AtKey, dynamic>()
                ..one = key
                ..two = value,
              requestOptions: options))
          .buildCommand();
      // NOTE: frozen — `seal-2` names the last two labels of the filing
      // level as the seal level; a namespace's last label holds no hyphen, so
      // no pointer for a key sealed at its filing level has this name.
      expect(
          command,
          'update:isEncrypted:false:'
          '__ckcur.alice.list.todos.app.seal-2.enr-1.a.__e@alice '
          '{"ckKid":"ck-1","nskeyKid":"nskey-1","ownNskeyKid":null}\n');
    });

    group('read as a record', () {
      /// [c] whose atServer answers each name in [remote], says it holds no
      /// other, or with [unreachable] cannot be reached, and whose local
      /// storage holds nothing.
      void serving(({MockAtClient client, List<dynamic> puts}) c,
          Map<String, String> remote,
          {bool unreachable = false}) {
        when(() => c.client
                .get(any(), getRequestOptions: any(named: 'getRequestOptions')))
            .thenAnswer((inv) async {
          final name = inv.positionalArguments[0].toString();
          final options =
              inv.namedArguments[#getRequestOptions] as GetRequestOptions?;
          if (options?.useRemoteAtServer != true) {
            throw KeyNotFoundException('$name is not in local storage');
          }
          if (unreachable) {
            throw AtClientException.message('the atServer is unreachable');
          }
          final held = remote[name];
          if (held == null) throw KeyNotFoundException('$name not held');
          return AtValue()..value = held;
        });
      }

      const sealLevels =
          '__ckcur.alice.list.todos.app.seal-2.enr-1.a.__e@alice';

      Future<({CurrentCk? ck, bool absent, Object? failure})> readSealLevels(
              ({MockAtClient client, List<dynamic> puts}) c) =>
          const CurrentCkPointer().readRecord(
              c.client, '@alice', 'list.todos.app',
              sealNs: 'todos.app');

      test('is absent when the atServer answers that it holds none', () async {
        final c = client();
        serving(c, {});

        final read = await readSealLevels(c);
        expect((read.ck, read.absent, read.failure), (null, true, null));
      });

      test(
          'is not known absent, and says why, when the atServer cannot be '
          'reached', () async {
        final c = client();
        serving(c, {}, unreachable: true);

        final read = await readSealLevels(c);
        expect((read.ck, read.absent), (null, false),
            reason: 'an offline read knows nothing, so nothing may stand in '
                'for the record, which a rotation may have retired');
        expect(read.failure, isA<AtClientException>(),
            reason: 'and a deleting rotation must not take it for a pointer '
                'naming none');
      });

      test('once retired, names no key and is not absent', () async {
        final c = client();
        serving(c, {sealLevels: '{}'});

        final read = await readSealLevels(c);
        expect((read.ck, read.absent, read.failure), (null, false, null));
      });
    });

    test('is not kept by a client with no enrollment id', () async {
      final c = client(enrolledAs: null);

      await const CurrentCkPointer().write(
          c.client, '@bob', namespace, 'ck-1', 'nskey-1',
          sealNs: namespace);
      final read = await const CurrentCkPointer()
          .read(c.client, '@bob', namespace, sealNs: namespace);

      expect(c.puts, isEmpty,
          reason: 'there is no namespace of its own to write it in');
      expect(read, isNull);
      verifyNever(() => c.client
          .get(any(), getRequestOptions: any(named: 'getRequestOptions')));
    });
  });
}
