import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    show AtData, AtKeyValueStore, AtMetaData;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';

class _MockKeyStore extends Mock
    implements AtKeyValueStore<String, AtData, AtMetaData?> {}

/// A client of [AtClientBindings], to drive its `notify`.
class _Bound with AtClientBindings {
  @override
  final AtClient atClient;
  @override
  final AtSignLogger logger = AtSignLogger('received_scheme_test');
  _Bound(this.atClient);
}

/// Telling how a shared value was protected, and answering in kind.
///
/// Catalogue: features/at_client/received_scheme.feature
void main() {
  const me = '@bob';
  const sender = '@alice';

  final logs = RecordedLogs();

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(AtKey());
    registerFallbackValue(NotificationParams.forUpdate(AtKey()));
    registerFallbackValue(LookupVerbBuilder());
  });

  AtKey sharedValue({AppMetadata? appMetadata}) => AtKey()
    ..key = 'order42'
    ..namespace = 'orders.my_app'
    ..sharedBy = sender
    ..sharedWith = me
    ..metadata = (Metadata()..appMetadata = appMetadata);

  /// A client of [atSign] whose local store holds [stored] and whose atServer
  /// serves [served], each by at-key string, and answers `data:null` for each
  /// name in [servedAsNull]. The atServer answers `lookup:meta` and
  /// `llookup:meta` and nothing else, or nothing at all when [unreachable],
  /// and the client reads no value. Each name asked of local storage is added
  /// to [askedLocally], and each command sent to the atServer to [sent].
  MockAtClient clientWith(Map<String, Metadata> stored,
      {Map<String, Metadata> served = const {},
      Set<String> servedAsNull = const {},
      List<String>? sent,
      List<String>? askedLocally,
      bool unreachable = false,
      String atSign = me}) {
    final client = MockAtClient();
    final local = MockLocalSecondary();
    final keyStore = _MockKeyStore();
    final remote = MockRemoteSecondary();
    when(() => client.getCurrentAtSign()).thenReturn(atSign);
    when(() => client.getLocalSecondary()).thenReturn(local);
    when(() => local.keyStore).thenReturn(keyStore);
    when(() => keyStore.getMeta(any())).thenAnswer((inv) async {
      final name = inv.positionalArguments[0] as String;
      askedLocally?.add(name);
      final metadata = stored[name];
      return metadata == null
          ? null
          : AtMetaData.fromCommonsMetadata(metadata, atSign);
    });
    when(() => client.getRemoteSecondary()).thenReturn(remote);
    when(() => remote.executeVerb(any())).thenAnswer((inv) async {
      final command =
          (inv.positionalArguments[0] as VerbBuilder).buildCommand();
      sent?.add(command.trim());
      if (unreachable) {
        throw SecondaryServerConnectivityException(
            'the atServer cannot be reached');
      }
      final meta = RegExp(r'^l?lookup:meta:(.+)\n$').firstMatch(command);
      if (meta == null) throw StateError('unexpected command: $command');
      if (servedAsNull.contains(meta.group(1))) return 'data:null';
      final metadata = served[meta.group(1)];
      if (metadata == null) throw KeyNotFoundException(meta.group(1)!);
      return 'data:${jsonEncode(metadata.toJson())}';
    });
    when(() => client.get(any())).thenAnswer((inv) async =>
        throw StateError('get reads the value: ${inv.positionalArguments[0]}'));
    when(() => client.get(any(),
        getRequestOptions:
            any(named: 'getRequestOptions'))).thenAnswer((inv) async =>
        throw StateError('get reads the value: ${inv.positionalArguments[0]}'));
    return client;
  }

  group('ReceivedScheme', () {
    test('a post-quantum provider is post-quantum and legacy is not', () {
      expect(
          const ReceivedScheme(providerId: symmetricAesGcmCryptoProviderId)
              .isPostQuantum,
          isTrue);
      expect(
          const ReceivedScheme(providerId: legacyCryptoProviderId)
              .isPostQuantum,
          isFalse);
    });

    test('two schemes with the same parts are equal, so they group', () {
      expect(
          const ReceivedScheme(
              providerId: symmetricAesGcmCryptoProviderId,
              keyAlgorithm: 'x-wing',
              suite: 'x-wing-rfc9180-v1'),
          const ReceivedScheme(
              providerId: symmetricAesGcmCryptoProviderId,
              keyAlgorithm: 'x-wing',
              suite: 'x-wing-rfc9180-v1'));
      expect(
          [legacyCryptoProviderId, legacyCryptoProviderId]
              .map((id) => ReceivedScheme(providerId: id))
              .toSet(),
          hasLength(1));
    });
  });

  group('AtNotification.receivedUnder', () {
    test('is the provider the sender stamped', () {
      final n = AtNotification.empty()
        ..metadata = (Metadata()
          ..appMetadata =
              AppMetadata(providerId: symmetricAesGcmCryptoProviderId));
      expect(n.receivedUnder, symmetricAesGcmCryptoProviderId);
    });

    test('is legacy when the sender stamped none', () {
      expect((AtNotification.empty()..metadata = Metadata()).receivedUnder,
          legacyCryptoProviderId,
          reason: 'an older client stamps nothing, and its value is read as '
              'legacy, so legacy is the scheme to answer it in');
      expect(AtNotification.empty().receivedUnder, legacyCryptoProviderId);
    });
  });

  group('AtClient.schemeOf', () {
    test('a value stamped legacy is legacy, with no algorithm or suite',
        () async {
      final scheme = await clientWith({}).schemeOf(sharedValue(
          appMetadata: AppMetadata(providerId: legacyCryptoProviderId)));
      expect(scheme, const ReceivedScheme(providerId: legacyCryptoProviderId));
    });

    test('a value sealed straight to an nskey names its KEM in its provider',
        () async {
      final scheme = await clientWith({}).schemeOf(sharedValue(
          appMetadata: AppMetadata(providerId: nskeyCryptoProviderId)));
      expect(scheme.keyAlgorithm, SecretSharingAlgos.xWing);
      expect(scheme.suite, SecretSharingAlgos.xWingRfc9180);
    });

    test('an AES-GCM value takes its KEM from the conveyance of its key',
        () async {
      final value = sharedValue(
          appMetadata: AppMetadata(
              providerId: symmetricAesGcmCryptoProviderId,
              additional: {'ckKid': 'ck1', 'ns': 'orders.my_app'}));
      final conveyance = SymmetricAesGcmProvider.openableConveyanceKeyFor(
          value, 'ck1', 'orders.my_app', me);
      final cached = AtKey()
        ..key = conveyance.key
        ..namespace = conveyance.namespace
        ..sharedBy = conveyance.sharedBy
        ..sharedWith = conveyance.sharedWith
        ..metadata = (Metadata()..isCached = true);

      final scheme = await clientWith({
        cached.toString(): Metadata()
          ..appMetadata = AppMetadata(providerId: mlKemNskeyCryptoProviderId),
      }).schemeOf(value);

      expect(scheme.providerId, symmetricAesGcmCryptoProviderId);
      expect(scheme.keyAlgorithm, SecretSharingAlgos.mlKem1024,
          reason: 'the value itself names only AES-GCM; which KEM sealed its '
              'content key is on the record that conveyed it');
      expect(scheme.suite, SecretSharingAlgos.mlKem1024Rfc9180);
    });

    test(
        'a value read without naming the reader takes its KEM from the '
        'conveyance to the reader', () async {
      final stamped = AppMetadata(
          providerId: symmetricAesGcmCryptoProviderId,
          additional: {'ckKid': 'ck1', 'ns': 'orders.my_app'});
      final toMe = SymmetricAesGcmProvider.openableConveyanceKeyFor(
          sharedValue(appMetadata: stamped), 'ck1', 'orders.my_app', me);
      final cached = AtKey()
        ..key = toMe.key
        ..namespace = toMe.namespace
        ..sharedBy = toMe.sharedBy
        ..sharedWith = toMe.sharedWith
        ..metadata = (Metadata()..isCached = true);
      final sharerOnly = AtKey()
        ..key = 'order42'
        ..namespace = 'orders.my_app'
        ..sharedBy = sender
        ..metadata = (Metadata()..appMetadata = stamped);

      final scheme = await clientWith({
        cached.toString(): Metadata()
          ..appMetadata = AppMetadata(providerId: mlKemNskeyCryptoProviderId),
      }).schemeOf(sharerOnly);

      expect(scheme.keyAlgorithm, SecretSharingAlgos.mlKem1024,
          reason:
              'the atServer serves order42.orders.my_app@alice to bob as the '
              'copy shared with bob, so its content key is the one conveyed '
              'to bob');
    });

    test('a conveyance that cannot be read leaves the KEM unknown', () async {
      final scheme = await clientWith({}).schemeOf(sharedValue(
          appMetadata: AppMetadata(
              providerId: symmetricAesGcmCryptoProviderId,
              additional: {'ckKid': 'ck1', 'ns': 'orders.my_app'})));
      expect(scheme.isPostQuantum, isTrue);
      expect(scheme.keyAlgorithm, isNull,
          reason: 'unknown, rather than a guess at the algorithm');
      expect(scheme.suite, isNull);
    });

    test('a key with no metadata of its own is read from local storage',
        () async {
      final bare = sharedValue()..metadata = Metadata();
      final scheme = await clientWith({
        bare.toString(): Metadata()
          ..appMetadata = AppMetadata(providerId: mlKemNskeyCryptoProviderId),
      }).schemeOf(bare);
      expect(scheme.providerId, mlKemNskeyCryptoProviderId,
          reason: 'getAtKeys returns bare keys, and a scan over them is what '
              'this is for');
    });

    test('a value only the atServer holds is told from its metadata alone',
        () async {
      final value = sharedValue()..metadata = Metadata();
      final conveyance = SymmetricAesGcmProvider.openableConveyanceKeyFor(
          value, 'ck1', 'orders.my_app', me);
      final sent = <String>[];

      final scheme = await clientWith({},
          sent: sent,
          served: {
            'order42.orders.my_app$sender': Metadata()
              ..appMetadata = AppMetadata(
                  providerId: symmetricAesGcmCryptoProviderId,
                  additional: {'ckKid': 'ck1', 'ns': 'orders.my_app'}),
            '${conveyance.key}.${conveyance.namespace}$sender': Metadata()
              ..appMetadata = AppMetadata(providerId: nskeyCryptoProviderId),
          }).schemeOf(value);

      expect(scheme.keyAlgorithm, SecretSharingAlgos.xWing);
      expect(sent, everyElement(startsWith('lookup:meta:')),
          reason: 'neither the value nor its content key is read, so a scan '
              'decrypts nothing and costs one lookup per record');
      expect(sent, hasLength(2));
    });

    test("another atSign's value its atServer serves no metadata for is legacy",
        () async {
      final value = sharedValue()..metadata = Metadata();
      final sent = <String>[];

      final scheme = await clientWith({},
          sent: sent,
          servedAsNull: {'order42.orders.my_app$sender'}).schemeOf(value);

      expect(sent, ['lookup:meta:order42.orders.my_app$sender'],
          reason: 'the value was asked for once, and answered data:null');
      expect(scheme, ReceivedScheme(providerId: legacyCryptoProviderId),
          reason: 'only a record of this atSign\'s own that the atServer '
              'serves no metadata for is refused; another atSign\'s reads as '
              'legacy');
    });

    test('a value naming no owner asks for its content key record once',
        () async {
      final value = AtKey()
        ..key = 'order42'
        ..namespace = 'orders.my_app'
        ..metadata = (Metadata()
          ..appMetadata = AppMetadata(
              providerId: symmetricAesGcmCryptoProviderId,
              additional: {'ckKid': 'ck1', 'ns': 'orders.my_app'}));
      final sent = <String>[];

      final scheme = await clientWith({}, sent: sent).schemeOf(value);

      expect(scheme.keyAlgorithm, isNull);
      expect(sent, hasLength(1),
          reason: 'a value with no owner has no owner-addressed name for its '
              'content key record, so the one name is asked for once');
    });

    group("on alice's client, for what bob shared", () {
      const alice = '@alice';
      const bob = '@bob';
      final contentKeySealed = AppMetadata(
          providerId: symmetricAesGcmCryptoProviderId,
          additional: {'ckKid': 'ck1', 'ns': 'todos'});
      AtKey report({String? sharedBy = bob, String? sharedWith}) => AtKey()
        ..key = 'report'
        ..namespace = 'todos'
        ..sharedBy = sharedBy
        ..sharedWith = sharedWith;

      test(
          'schemeOf answers for a received value from the cached copy, with '
          'the atServer out of reach', () async {
        for (final (shape, sharedWith) in [
          ('naming only bob', null),
          ('naming alice as recipient', alice),
        ]) {
          final sent = <String>[];
          final askedLocally = <String>[];

          final scheme = await clientWith({
            'cached:@alice:report.todos@bob': Metadata()
              ..appMetadata =
                  AppMetadata(providerId: mlKemNskeyCryptoProviderId),
          },
                  atSign: alice,
                  sent: sent,
                  askedLocally: askedLocally,
                  unreachable: true)
              .schemeOf(report(sharedWith: sharedWith));

          expect(
              scheme,
              const ReceivedScheme(
                  providerId: mlKemNskeyCryptoProviderId,
                  keyAlgorithm: SecretSharingAlgos.mlKem1024,
                  suite: SecretSharingAlgos.mlKem1024Rfc9180),
              reason: 'it answers with the scheme the cached copy records, '
                  'for a key $shape');
          expect(askedLocally, contains('cached:@alice:report.todos@bob'),
              reason: 'a value bob shared with alice is held locally under '
                  'its cached: name, for a key $shape');
          expect(sent, isEmpty,
              reason: 'it asks the atServer nothing, for a key $shape');
        }
      });

      test('schemeOf still asks the atServer when local storage holds no copy',
          () async {
        final sent = <String>[];

        final scheme = await clientWith({},
            atSign: alice,
            sent: sent,
            served: {
              'report.todos@bob': Metadata()
                ..appMetadata =
                    AppMetadata(providerId: mlKemNskeyCryptoProviderId),
            }).schemeOf(report());

        expect(sent, ['lookup:meta:report.todos@bob'],
            reason: "it asks bob's atServer for the record's metadata, as it "
                'does today');
        expect(scheme.providerId, mlKemNskeyCryptoProviderId);
      });

      test(
          'schemeOf on a post-quantum value whose key names a malformed '
          'sharer reports the algorithm as unknown', () async {
        final sent = <String>[];
        final askedLocally = <String>[];
        logs.records.clear();

        final scheme = await clientWith({},
                atSign: alice, sent: sent, askedLocally: askedLocally)
            .schemeOf(report(sharedBy: '@bo@b')
              ..metadata = (Metadata()..appMetadata = contentKeySealed));

        expect(scheme,
            const ReceivedScheme(providerId: symmetricAesGcmCryptoProviderId),
            reason: 'it answers with that provider and no key algorithm or '
                'suite, and throws nothing');
        expect(
            logs.at('INFO'),
            contains(allOf(
                startsWith('report.todos@bo@b names a content key record no '
                    'atKey can carry'),
                contains('invalid @sign'))),
            reason: "it logs that the content key's record cannot be named");
        expect([...askedLocally, ...sent], isEmpty,
            reason: 'a record that cannot be named is not looked for');
      });

      test(
          'a key with no metadata naming a malformed sharer fails as it did, '
          'not on the name of its sharer', () async {
        final sent = <String>[];
        final askedLocally = <String>[];

        await expectLater(
            clientWith({},
                    atSign: alice, sent: sent, askedLocally: askedLocally)
                .schemeOf(report(sharedBy: '@bo@b')),
            throwsA(isA<KeyNotFoundException>()),
            reason: 'a malformed sharer does not make schemeOf throw a new '
                'type');
        expect(askedLocally,
            ['report.todos@bo@b', 'cached:@alice:report.todos@bo@b'],
            reason: 'the cached copy is looked for without validating the '
                'sharer');
        expect(sent, ['lookup:meta:report.todos@bo@b'],
            reason: 'the atServer is asked as before');
      });

      for (final owner in [alice, '@al.ice']) {
        test(
            "a key of alice's own, spelt $owner, with no metadata, held "
            'nowhere, is looked for locally under its own name only', () async {
          final sent = <String>[];
          final askedLocally = <String>[];

          await expectLater(
              clientWith({},
                      atSign: alice, sent: sent, askedLocally: askedLocally)
                  .schemeOf(report(sharedBy: owner)),
              throwsA(isA<KeyNotFoundException>()),
              reason: 'an own record the atServer does not hold is not '
                  'available, as before');
          expect(askedLocally, ['report.todos$owner'],
              reason: 'only a record another Atsign shared has a cached copy, '
                  "so alice's own record is not looked for under a cached: "
                  'name');
          expect(sent, ['llookup:meta:report.todos$owner'],
              reason: 'an own record is asked of the atServer by its own '
                  'name');
        });
      }

      test(
          "an own value shared with bob, its key spelling alice's Atsign with "
          'a dot, names the content key record a plain spelling names', () {
        String recordFor(String owner) =>
            SymmetricAesGcmProvider.openableConveyanceKeyFor(
                    report(sharedBy: owner, sharedWith: bob),
                    'ck1',
                    'todos',
                    alice)
                .toString();

        expect(recordFor('@al.ice'), recordFor(alice),
            reason: '@al.ice and @alice are one Atsign, so alice opens the '
                'content key from her own copy either way');
      });

      test(
          'an own value addressed to alice, spelt with a dot, names the '
          'record its writer filed, not a copy for another recipient', () {
        final record = SymmetricAesGcmProvider.openableConveyanceKeyFor(
            report(sharedBy: alice, sharedWith: '@al.ice'),
            'ck1',
            'todos',
            alice);

        expect(record.sharedWith, '@al.ice',
            reason: '@al.ice is alice, so the value was not shared out and '
                'its content key record is the one addressed as the value is');
      });

      for (final (shape, key) in [
        ('that is public', report()..metadata = (Metadata()..isPublic = true)),
        ('that is local', report()..isLocal = true),
        ('naming carol', report(sharedWith: '@carol')),
        (
          'that is already the cached copy',
          report(sharedWith: alice)..metadata = (Metadata()..isCached = true)
        ),
      ]) {
        test('a key $shape is looked for locally under its own name only',
            () async {
          final askedLocally = <String>[];

          await clientWith({},
              atSign: alice,
              askedLocally: askedLocally,
              servedAsNull: {'report.todos@bob'}).schemeOf(key);

          expect(askedLocally, [key.toString()],
              reason: 'only a key naming no recipient or alice, neither '
                  'public nor local, has a cached copy addressed to alice '
                  'that its own name does not already ask for');
        });
      }

      test(
          'schemeOf for a value another Atsign shared looks only for the '
          'record addressed to this client', () async {
        final sent = <String>[];
        final askedLocally = <String>[];

        final scheme = await clientWith({},
                atSign: alice, sent: sent, askedLocally: askedLocally)
            .schemeOf(report()
              ..metadata = (Metadata()..appMetadata = contentKeySealed));

        expect(scheme.keyAlgorithm, isNull);
        expect(askedLocally,
            ['cached:@alice:ck1.__ck.todos@bob', '@alice:ck1.__ck.todos@bob'],
            reason: 'schemeOf for a value another Atsign shared looks for the '
                'content key record bob addressed to alice, and never for a '
                'record addressed from bob to bob');
        expect(sent, ['lookup:meta:ck1.__ck.todos@bob'],
            reason: 'bob\'s atServer serves alice the record bob addressed to '
                'her under that name, and is asked for it once');
      });
    });
  });

  group('AtClientBindings.notify', () {
    test('sends under the provider it is given, and the default otherwise',
        () async {
      final client = MockAtClient();
      final notifications = MockNotificationService();
      when(() => client.notificationService).thenReturn(notifications);
      when(() => client.isStopped).thenReturn(false);
      final sent = <NotificationParams>[];
      when(() => notifications.notify(any(),
          checkForFinalDeliveryStatus:
              any(named: 'checkForFinalDeliveryStatus'),
          waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
          onSuccess: any(named: 'onSuccess'),
          onError: any(named: 'onError'))).thenAnswer((inv) async {
        sent.add(inv.positionalArguments[0] as NotificationParams);
        return NotificationResult();
      });
      final bound = _Bound(client);

      await bound.notify(sharedValue(), 'answer',
          checkForFinalDeliveryStatus: false,
          waitForFinalDeliveryStatus: false,
          ttln: const Duration(minutes: 1),
          cryptoProviderId: legacyCryptoProviderId);
      await bound.notify(sharedValue(), 'answer',
          checkForFinalDeliveryStatus: false,
          waitForFinalDeliveryStatus: false,
          ttln: const Duration(minutes: 1));

      expect(
          sent.map((p) => p.cryptoProviderId), [legacyCryptoProviderId, null]);
    });

    test('sends the namespace key it is required to seal to', () async {
      final client = MockAtClient();
      final notifications = MockNotificationService();
      when(() => client.notificationService).thenReturn(notifications);
      when(() => client.isStopped).thenReturn(false);
      final sent = <NotificationParams>[];
      when(() => notifications.notify(any(),
          checkForFinalDeliveryStatus:
              any(named: 'checkForFinalDeliveryStatus'),
          waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
          onSuccess: any(named: 'onSuccess'),
          onError: any(named: 'onError'))).thenAnswer((inv) async {
        sent.add(inv.positionalArguments[0] as NotificationParams);
        return NotificationResult();
      });

      await _Bound(client).notify(sharedValue(), 'answer',
          checkForFinalDeliveryStatus: false,
          waitForFinalDeliveryStatus: false,
          ttln: const Duration(minutes: 1),
          sealToNamespace: 'device1.sshnp');

      expect(sent.single.sealToNamespace, 'device1.sshnp');
    });
  });
}
