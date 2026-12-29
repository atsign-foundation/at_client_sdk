// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:mocktail/mocktail.dart' show Fake;
import 'package:test/test.dart';

import 'test_utils/get_failures.dart';
import 'test_utils/recorded_logs.dart';

const _ns = 'my_app';

/// The atServers of several atSigns, in memory. Each holds its own records,
/// and a cached copy of every record shared with it.
class _Servers {
  final _stores = <String, Map<String, _Record>>{};

  /// Key-name fragments whose next put fails, as on a dropped connection.
  final failOnce = <String>[];

  /// Key-name fragments whose puts always fail, as for a recipient that
  /// cannot be sent to.
  final failAlways = <String>[];

  /// Every key name put, in order.
  final puts = <String>[];

  /// Key-name fragments whose reads fail with [lostConnection], as on a
  /// connection that went away.
  final lostReads = <String>[];

  /// Regex fragments whose key scan fails with [lostConnection], as for a
  /// listing whose connection went away.
  final lostScans = <String>[];

  late Object lostConnection;

  Map<String, _Record> of(String atSign) =>
      _stores.putIfAbsent(atSign, () => {});

  _Record? find(String atSign, String name) {
    final record = of(atSign)[name];
    return record == null || record.expired ? null : record;
  }

  /// Puts a collection item straight into [atSign]'s store, as though it had
  /// arrived from elsewhere.
  void plant(String atSign, String name, String type, Object? obj) =>
      of(atSign)[name] = _Record(jsonEncode({'type': type, 'obj': obj}));

  /// Puts a lock record straight into [atSign]'s store.
  void plantLock(String atSign, String name, String value) =>
      of(atSign)['$name.locks.invitations.$_ns$atSign'] =
          _Record(value, immutable: true);

  Iterable<MapEntry<String, _Record>> locks(String atSign) =>
      of(atSign).entries.where((e) => e.key.contains('.locks.invitations.'));
}

class _Record {
  final String value;
  final int? ttl;
  final bool immutable;
  final DateTime createdAt = DateTime.now().toUtc();

  _Record(this.value, {this.ttl, this.immutable = false});

  DateTime? get expiresAt =>
      ttl == null ? null : createdAt.add(Duration(milliseconds: ttl!));

  bool get expired =>
      expiresAt != null && DateTime.now().toUtc().isAfter(expiresAt!);
}

/// A client of one atSign whose atServer is in [_Servers]. It validates keys
/// and refuses a second write to an immutable record, as an atServer does;
/// anything else it was not written for throws.
class _Client extends Fake implements AtClient {
  final _Servers servers;
  final String me;
  final _collections = <String, Object>{};

  _Client(this.servers, this.me);

  @override
  Atsign get atSign => me.toAtsign();

  @override
  String? getCurrentAtSign() => me;

  @override
  AtClientPreference? getPreferences() => null;

  @override
  LocalSecondary? getLocalSecondary() => null;

  @override
  Future<AtCollection<T>> collection<T>(
    String namespace,
    Duration defaultExpiration, {
    EventSource eventSource = EventSource.both,
    T Function(Map<String, dynamic>)? fromJson,
    String? typeTag,
    String? writeTypeTag,
    @Deprecated('Ignored: opening a collection removes nothing')
    bool cleanupOrphansOnCreation = false,
  }) async =>
      _collections.putIfAbsent(
        namespace,
        () => collectionWithInjectedNotifications<T>(
          this,
          namespace,
          defaultExpiration,
          notifications: const Stream.empty(),
          fromJson: fromJson,
          typeTag: typeTag,
          writeTypeTag: writeTypeTag,
        ),
      ) as AtCollection<T>;

  @override
  Future<bool> put(AtKey key, dynamic value,
      {PutRequestOptions? putRequestOptions}) async {
    final name = key.toString();
    servers.puts.add(name);
    final validation = AtKeyValidators.get().validate(
      name,
      ValidationContext()
        ..atSign = me
        ..validateOwnership = true
        ..enforceNamespace = true,
    );
    if (!validation.isValid) throw AtKeyException(validation.failureReason);
    if (servers.failAlways.any(name.contains)) {
      throw AtClientException.message('Could not reach the recipient');
    }
    final once = servers.failOnce.where(name.contains).firstOrNull;
    if (once != null) {
      servers.failOnce.remove(once);
      throw AtClientException.message('Connection lost');
    }
    if (servers.find(me, name)?.immutable == true) {
      throw AtClientException.message('Immutable records may not be updated');
    }
    final record = _Record(value as String,
        ttl: key.metadata.ttl, immutable: key.metadata.immutable);
    servers.of(me)[name] = record;
    final to = key.sharedWith;
    if (to != null && _at(to) != me) {
      servers.of(_at(to))['cached:$name'] = record;
    }
    return true;
  }

  @override
  Future<AtValue> get(AtKey key, {GetRequestOptions? getRequestOptions}) async {
    final name = key.toString();
    if (servers.lostReads.any(name.contains)) throw servers.lostConnection;
    var record = servers.find(me, name);
    if (record == null && name.startsWith('public:') && key.sharedBy != null) {
      record = servers.find(_at(key.sharedBy!), name);
    }
    if (record == null) throw AtKeyNotFoundException('$name does not exist');
    return AtValue()
      ..value = record.value
      ..metadata = (Metadata()
        ..createdAt = record.createdAt
        ..expiresAt = record.expiresAt
        ..ttl = record.ttl
        ..immutable = record.immutable);
  }

  @override
  Future<Metadata?> getMeta(AtKey key,
      {GetRequestOptions? getRequestOptions}) async {
    final value = await get(key, getRequestOptions: getRequestOptions);
    return value.metadata;
  }

  @override
  Future<bool> delete(AtKey key,
      {DeleteRequestOptions? deleteRequestOptions}) async {
    final name = key.toString();
    servers.of(me).remove(name);
    final to = key.sharedWith;
    if (to != null) servers.of(_at(to)).remove('cached:$name');
    return true;
  }

  @override
  Future<List<AtKey>> getAtKeys({
    String? regex,
    String? sharedBy,
    String? sharedWith,
    bool showHiddenKeys = false,
    bool useRemoteAtServer = false,
  }) async {
    if (servers.lostScans.any((f) => (regex ?? '').contains(f))) {
      throw servers.lostConnection;
    }
    final matches = RegExp(regex ?? '.*');
    return [
      for (final entry in servers.of(me).entries)
        if (!entry.value.expired &&
            (showHiddenKeys || !entry.key.startsWith('public:_')) &&
            matches.hasMatch(entry.key))
          AtKey.fromString(entry.key),
    ];
  }

  static String _at(String atSign) =>
      atSign.startsWith('@') ? atSign : '@$atSign';
}

/// Catalogue: features/at_client/invitations_lost_connection.feature
void main() {
  final logs = RecordedLogs();
  late _Servers servers;
  late AtClientInvitations alice;
  late AtClientInvitations bob;

  AtClientInvitations clientOf(String atSign) =>
      AtClientInvitations(_Client(servers, atSign), invitationsNamespace: _ns);

  String wrongCode(String code) => code == '111111' ? '222222' : '111111';

  Future<SentInvitation> sent(String id) async =>
      (await (await alice.sentInvitations).get(id, alice.me)).obj;

  Future<List<InvitationOutcome>> pass() async =>
      [for (final d in await alice.processAcceptances()) d.outcome];

  Map<String, Map<String, String>> stores() => {
        for (final atSign in ['@alice', '@bob'])
          atSign: {
            for (final e in servers.of(atSign).entries) e.key: e.value.value
          },
      };

  Future<void> loseConnection() async => servers.lostConnection =
      await thrownByGetFor(ConnectionInvalidException(connectionWentAway));

  Future<Object> thrownBy(Future<Object?> Function() call) async {
    try {
      await call();
    } catch (e) {
      return e;
    }
    fail('the call returned instead of throwing');
  }

  setUpAll(logs.installOn);

  setUp(() {
    servers = _Servers();
    alice = clientOf('@alice');
    bob = clientOf('@bob');
  });

  group('processAcceptances', () {
    test('accepts the right code, and the invitee opens the content', () async {
      final created = await alice.invite(
          publicDetails: {'from': 'Alice'}, content: {'text': 'secret'});
      await bob
          .accept(created.link, created.code, details: {'name': 'Bob Brown'});

      expect(await pass(), [InvitationOutcome.accepted]);
      final accepted = await sent(created.link.id);
      expect(accepted.status, SentInvitationStatus.accepted);
      expect(accepted.acceptedBy, bob.me);
      expect(accepted.acceptanceDetails, {'name': 'Bob Brown'});

      final connected = await bob.processConnections();
      expect(connected.single.obj.content, {'text': 'secret'});
      expect(await pass(), isEmpty,
          reason: 'an acceptance of a decided invitation is not reported '
              'again');
    });

    test(
        'shares the content key only with an atSign whose acceptance '
        'carries the code', () async {
      final created = await alice.invite(content: {'text': 'secret'});
      final id = created.link.id;
      servers.plantLock('@alice', 'outcome.$id', 'accepted:@mallory');

      await alice.processAcceptances();

      expect(
          servers.of('@mallory').keys.where((k) => k.contains('.connections.')),
          isEmpty,
          reason: 'an outcome record the atServer holds is not proof that '
              'the atSign it names sent the code');
      expect((await sent(id)).status, SentInvitationStatus.pending);
    });

    test('skips a record it cannot read, and handles the others', () async {
      final created = await alice.invite();
      await bob.accept(created.link, created.code);
      servers.plant(
          '@alice',
          'cached:@alice:bad.acceptances.invitations.$_ns@mallory',
          'at_client.InvitationAcceptance',
          {'invitationId': 1, 'code': 'x'});

      expect(await pass(), [InvitationOutcome.accepted],
          reason: 'any atSign can share an unreadable acceptance');
    });

    test('counts an acceptance with an overlong id as a wrong code', () async {
      final created = await alice.invite();
      servers.plant(
          '@alice',
          'cached:@alice:${'x' * 180}.acceptances.invitations.$_ns@mallory',
          'at_client.InvitationAcceptance', {
        'invitationId': created.link.id,
        'code': wrongCode(created.code),
      });

      expect(await pass(), [InvitationOutcome.wrongCode],
          reason: 'the invitee chooses the acceptance id, and the claim built '
              'from it must still be a valid key');
    });

    test('accepts on a later pass when recording the decision failed',
        () async {
      final created = await alice.invite();
      await bob.accept(created.link, created.code);
      servers.failOnce.add('outcome.');

      expect(await pass(), isEmpty);
      expect(await pass(), [InvitationOutcome.accepted],
          reason: 'a failure before the decision is recorded must not strand '
              'a correct acceptance');
    });

    test('the fifth wrong code burns the invitation', () async {
      final created = await alice.invite();
      for (var i = 1; i <= Invitations.attemptLimit; i++) {
        await clientOf('@m$i').accept(created.link, wrongCode(created.code));
      }

      expect(await pass(), [
        ...List.filled(
            Invitations.attemptLimit - 1, InvitationOutcome.wrongCode),
        InvitationOutcome.burned,
      ]);

      servers.plant(
          '@alice',
          'cached:@alice:late.acceptances.invitations.$_ns@bob',
          'at_client.InvitationAcceptance',
          {'invitationId': created.link.id, 'code': created.code});
      expect(await pass(), isEmpty);
      expect((await sent(created.link.id)).status, SentInvitationStatus.burned);
    });

    test(
        'burns on the next wrong code when every slot was taken without a '
        'burn', () async {
      final created = await alice.invite();
      final id = created.link.id;
      for (var slot = 1; slot <= Invitations.attemptLimit; slot++) {
        servers.plantLock('@alice', 'attempt$slot.$id', 'wrong');
      }
      await clientOf('@m1').accept(created.link, wrongCode(created.code));

      expect(await pass(), [InvitationOutcome.burned],
          reason: 'a client that stopped before recording the burn must not '
              'lift the attempt limit');

      servers.plant(
          '@alice',
          'cached:@alice:late.acceptances.invitations.$_ns@bob',
          'at_client.InvitationAcceptance',
          {'invitationId': id, 'code': created.code});
      expect(await pass(), isEmpty);
      expect((await sent(id)).status, SentInvitationStatus.burned);
    });

    test('does not count wrong codes once the invitation is decided', () async {
      final created = await alice.invite();
      await bob.accept(created.link, created.code);
      expect(await pass(), [InvitationOutcome.accepted]);

      for (var i = 1; i <= Invitations.attemptLimit; i++) {
        servers.plant(
            '@alice',
            'cached:@alice:late$i.acceptances.invitations.$_ns@m$i',
            'at_client.InvitationAcceptance',
            {'invitationId': created.link.id, 'code': wrongCode(created.code)});
      }

      expect(await pass(), isEmpty);
      expect(servers.locks('@alice').map((e) => e.key),
          everyElement(isNot(contains('attempt'))));
    });

    test('one invitee it cannot share with does not hold up the others',
        () async {
      final forDave = await alice.invite();
      final forBob = await alice.invite();
      await clientOf('@dave').accept(forDave.link, forDave.code);
      await bob.accept(forBob.link, forBob.code);
      servers.failAlways.add('@dave:');

      final decided = await alice.processAcceptances();
      expect([
        for (final d in decided)
          if (d.acceptance.owner == bob.me) d.outcome
      ], [
        InvitationOutcome.accepted
      ]);
      expect(
          (await sent(forDave.link.id)).status, SentInvitationStatus.pending);

      servers.failAlways.clear();
      await alice.processAcceptances();
      final finished = await sent(forDave.link.id);
      expect(finished.status, SentInvitationStatus.accepted,
          reason: 'a later pass finishes what the failed share left');
      expect(finished.acceptedBy, '@dave'.toAtsign());
    });

    test(
        'a lost connection while listing the acceptances throws before any is '
        'handled', () async {
      final created = await alice.invite();
      await bob.accept(created.link, created.code);
      final before = stores();
      await loseConnection();
      servers.lostReads.add('.acceptances.');

      final thrown = await thrownBy(alice.processAcceptances);

      expect(isTransportFailure(thrown), isTrue);
      expect(stores(), before);
      servers.lostReads.clear();
      expect(await pass(), [InvitationOutcome.accepted]);
    });

    test(
        'a lost connection while listing the sent invitations throws before '
        'any acceptance is handled', () async {
      final created = await alice.invite();
      await bob.accept(created.link, created.code);
      final before = stores();
      await loseConnection();
      servers.lostScans.add(r'[^.]+\.sent\.invitations');

      final thrown = await thrownBy(alice.processAcceptances);

      expect(isTransportFailure(thrown), isTrue);
      expect(stores(), before);
      servers.lostScans.clear();
      expect(await pass(), [InvitationOutcome.accepted]);
    });

    test('writes the records of an invitation it decided once', () async {
      final created = await alice.invite();
      await bob.accept(created.link, created.code);
      servers.puts.clear();

      expect(await pass(), [InvitationOutcome.accepted]);

      final written = servers.puts.where((k) => k.contains('.connections.'));
      expect(written, isNotEmpty);
      expect(written.toSet(), hasLength(written.length),
          reason: 'the clean-up must not finish it a second time');
    });

    test('decides an acceptance naming the invitation in upper case once',
        () async {
      final created = await alice.invite();
      final id = created.link.id;
      servers.plant(
          '@alice',
          'cached:@alice:upper1.acceptances.invitations.$_ns@bob',
          'at_client.InvitationAcceptance',
          {'invitationId': id.toUpperCase(), 'code': created.code});
      servers.puts.clear();
      final before = logs.records.length;

      expect(await pass(), [InvitationOutcome.accepted]);

      expect((await sent(id)).status, SentInvitationStatus.accepted);
      final written = servers.puts.where((k) => k.contains('.connections.'));
      expect(written.toSet(), hasLength(written.length),
          reason: 'the clean-up must not finish it a second time');
      expect(
          logs.records
              .skip(before)
              .where((r) => r.message.contains('no acceptance from')),
          isEmpty);
    });

    test(
        'finishes an invitation that was revoked but not finished, however '
        'its acceptance fares', () async {
      final created = await alice.invite();
      final id = created.link.id;
      await bob.accept(created.link, created.code);
      servers.plantLock('@alice', 'outcome.$id', 'revoked');

      expect(await pass(), [InvitationOutcome.alreadyDecided]);

      expect((await sent(id)).status, SentInvitationStatus.revoked);
    });

    test('writes the record of an invitation it burned once', () async {
      final created = await alice.invite();
      final id = created.link.id;
      for (var slot = 1; slot < Invitations.attemptLimit; slot++) {
        servers.plantLock('@alice', 'attempt$slot.$id', 'wrong');
      }
      await bob.accept(created.link, wrongCode(created.code));
      servers.puts.clear();

      expect(await pass(), [InvitationOutcome.burned]);

      expect((await sent(id)).status, SentInvitationStatus.burned);
      expect(servers.puts.where((k) => k.contains('.sent.invitations.')),
          hasLength(1));
    });

    test('finishes a revoke that stopped part way', () async {
      final created = await alice.invite();
      final id = created.link.id;
      servers.plantLock('@alice', 'outcome.$id', 'revoked');

      await alice.processAcceptances();

      expect((await sent(id)).status, SentInvitationStatus.revoked);
      expect(
          servers.find('@alice', 'public:_$id.invitations.$_ns@alice'), isNull);
    });

    test('its lock records expire with the invitation', () async {
      final created = await alice.invite();
      final id = created.link.id;
      await clientOf('@m1').accept(created.link, wrongCode(created.code));
      expect(await pass(), [InvitationOutcome.wrongCode]);
      await bob.accept(created.link, created.code);
      expect(await pass(), contains(InvitationOutcome.accepted));

      final item = await (await alice.sentInvitations).get(id, alice.me);
      final locks = servers.locks('@alice').toList();
      expect(locks.map((e) => e.key.split('.').first),
          unorderedMatches(['attempt1', 'outcome', 'claim']));
      for (final lock in locks) {
        final expiresAt = lock.value.expiresAt;
        expect(expiresAt, isNotNull, reason: '${lock.key} never expires');
        expect(
            expiresAt!.difference(item.expiresAt).inSeconds.abs(), lessThan(60),
            reason: lock.key);
      }
    });
  });

  group('the invitee', () {
    test('an invitation must last at least a millisecond', () async {
      for (final expiresIn in [
        Duration.zero,
        const Duration(microseconds: 500),
        const Duration(days: -1),
      ]) {
        await expectLater(
            alice.invite(expiresIn: expiresIn), throwsArgumentError,
            reason: 'a preview with a ttl of 0 would never expire');
      }
      expect(servers.puts, isEmpty);
    });

    test('a preview with a known id from another inviter is refused', () async {
      final created = await alice.invite();
      final id = created.link.id;
      await bob.preview(created.link);
      servers.of('@mallory')['public:_$id.invitations.$_ns@mallory'] = _Record(
          jsonEncode(InvitationPreview(publicDetails: const {
        'from': 'Mallory'
      }, expiresAt: DateTime.now().toUtc().add(const Duration(days: 1)))
              .toJson()));

      await expectLater(
          bob.preview(InvitationLink(inviter: '@mallory'.toAtsign(), id: id)),
          throwsStateError);
      expect(
          (await (await bob.receivedInvitations).get(id, bob.me)).obj.inviter,
          alice.me);
    });

    test('an expired or connected invitation cannot be accepted', () async {
      for (final (status, expiresAt) in [
        ('previewed', DateTime.now().toUtc().subtract(const Duration(days: 1))),
        ('connected', DateTime.now().toUtc().add(const Duration(days: 1))),
      ]) {
        final id = status == 'previewed' ? 'a' * 32 : 'b' * 32;
        servers.plant(
            '@bob',
            '$id.received.invitations.$_ns@bob',
            'at_client.ReceivedInvitation',
            ReceivedInvitation(
              inviter: alice.me,
              publicDetails: const {},
              expiresAt: expiresAt,
              status: ReceivedInvitationStatus.values.byName(status),
            ).toJson());

        await expectLater(
            bob.accept(InvitationLink(inviter: alice.me, id: id), '123456'),
            throwsStateError,
            reason: status);
      }
      expect(servers.puts.where((k) => k.contains('.acceptances.')), isEmpty);
    });

    test(
        'an invitations listing whose read loses its connection throws and '
        'changes nothing', () async {
      final created = await alice.invite();
      await bob.accept(created.link, created.code);
      final before = stores();
      await loseConnection();
      servers.lostReads.add('.acceptances.');

      final thrown = await thrownBy(() => bob.decline(created.link.id));

      expect(isTransportFailure(thrown), isTrue);
      expect(stores(), before);
      expect(before['@bob']!.keys.where((k) => k.contains('.acceptances.')),
          isNotEmpty,
          reason: 'the control: there was an acceptance to withdraw');
    });

    test('declining after accepting withdraws the acceptance', () async {
      final created = await alice.invite();
      await bob.accept(created.link, created.code);

      await bob.decline(created.link.id);

      expect(
          servers.of('@alice').keys.where((k) => k.contains('.acceptances.')),
          isEmpty);
      expect(await pass(), isEmpty);
    });

    test('content sent separately opens even after the inviter confirmed',
        () async {
      final created = await alice
          .invite(content: {'text': 'secret'}, contentOutOfBand: true);
      await bob.accept(created.link, created.code);
      await alice.processAcceptances();
      expect((await bob.processConnections()).single.obj.content, isNull);

      await bob.preview(created.link,
          outOfBandContent: created.outOfBandContent);

      expect((await bob.processConnections()).single.obj.content,
          {'text': 'secret'});
    });

    test('a wrong code already counted costs no write on later passes',
        () async {
      final created = await alice.invite();
      await clientOf('@m1').accept(created.link, wrongCode(created.code));
      expect(await pass(), [InvitationOutcome.wrongCode]);
      servers.puts.clear();

      expect(await pass(), [InvitationOutcome.handledElsewhere]);
      expect(servers.puts, isEmpty);
    });
  });

  group('the wire format is frozen', () {
    // NOTE: the other party's app, and this atSign's other clients, read
    // these records by name and shape, whichever build wrote them.
    test('invite and accept write these records', () async {
      final created = await alice.invite(publicDetails: {'from': 'Alice'});
      final id = created.link.id;
      await bob
          .accept(created.link, created.code, details: {'name': 'Bob Brown'});

      expect(
          servers.find('@alice', '$id.sent.invitations.my_app@alice')?.value,
          matches(RegExp(r'^\{"type":"at_client\.SentInvitation","obj":\{'
              r'"code":"\d{6}","expiresAt":"[0-9T:.\-]+Z",'
              r'"publicDetails":\{"from":"Alice"\},"status":"pending"\}\}$')));
      final acceptance = servers
          .of('@bob')
          .entries
          .where((e) => e.key.startsWith('@alice:'))
          .single;
      expect(
          acceptance.key,
          matches(RegExp(r'^@alice:[a-z0-9]{8}\.acceptances\.invitations\.'
              r'my_app@bob$')));
      expect(
          acceptance.value.value,
          '{"type":"at_client.InvitationAcceptance","obj":{"invitationId":'
          '"$id","code":"${created.code}","details":{"name":"Bob Brown"}}}');
      expect(servers.find('@bob', '$id.received.invitations.my_app@bob'),
          isNotNull);
    });

    test('deciding writes these records', () async {
      const id = '0123456789abcdef0123456789abcdef';
      const key = 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=';
      servers.plant('@alice', '$id.sent.invitations.my_app@alice',
          'at_client.SentInvitation', {
        'code': '123456',
        'expiresAt': '2099-01-01T00:00:00.000Z',
        'publicDetails': <String, dynamic>{},
        'contentKey': key,
        'status': 'pending',
      });
      servers.plant(
          '@alice',
          'cached:@alice:accm1001.acceptances.invitations.my_app@m1',
          'at_client.InvitationAcceptance',
          {'invitationId': id, 'code': '000000', 'details': {}});
      expect(await pass(), [InvitationOutcome.wrongCode]);
      servers.plant(
          '@alice',
          'cached:@alice:accbob01.acceptances.invitations.my_app@bob',
          'at_client.InvitationAcceptance', {
        'invitationId': id,
        'code': '123456',
        'details': {'name': 'Bob'}
      });
      expect(await pass(), contains(InvitationOutcome.accepted));

      expect({
        for (final lock in servers.locks('@alice')) lock.key: lock.value.value
      }, {
        'claim.7eedb0bdf62f572d0d3a053ba9a7a42dc31a667cdbdad7f89df021bf85e20581'
            '.locks.invitations.my_app@alice': 'claimed',
        'attempt1.$id.locks.invitations.my_app@alice': 'wrong',
        'outcome.$id.locks.invitations.my_app@alice': 'accepted:@bob',
      });
      expect(
          servers
              .find(
                  '@bob',
                  'cached:@bob:$id.connections.invitations.'
                      'my_app@alice')
              ?.value,
          '{"type":"at_client.InvitationConnection","obj":{"invitationId":'
          '"$id","contentKey":"$key"}}');
      expect(
          servers.find('@alice', '$id.sent.invitations.my_app@alice')?.value,
          '{"type":"at_client.SentInvitation","obj":{"code":"123456",'
          '"expiresAt":"2099-01-01T00:00:00.000Z","publicDetails":{},'
          '"contentKey":"$key","status":"accepted","acceptedBy":"@bob",'
          '"acceptanceDetails":{"name":"Bob"}}}');
    });
  });

  group('processConnections', () {
    test('completes only an invitation this atSign accepted', () async {
      final mallory = clientOf('@mallory');
      final created = await mallory.invite();
      await bob.preview(created.link);
      servers.plant(
          '@bob',
          'cached:@bob:${created.link.id}.connections.invitations.$_ns@mallory',
          'at_client.InvitationConnection',
          {'invitationId': created.link.id});

      expect(await bob.processConnections(), isEmpty,
          reason: 'an inviter who knows the invitee must not make them a '
              'contact without their acceptance');
    });

    test(
        'a lost connection while listing the confirmations throws and '
        'completes nothing', () async {
      final created = await alice.invite();
      await bob.accept(created.link, created.code);
      await alice.processAcceptances();
      final before = stores();
      await loseConnection();
      servers.lostReads.add('.connections.');

      final thrown = await thrownBy(bob.processConnections);

      expect(isTransportFailure(thrown), isTrue);
      expect(stores(), before);
      servers.lostReads.clear();
      expect(await bob.processConnections(), hasLength(1));
    });

    test('skips a confirmation it cannot complete, and completes the others',
        () async {
      final carol = clientOf('@carol');
      final fromAlice = await alice.invite(content: {'text': 'from Alice'});
      final fromCarol = await carol.invite(content: {'text': 'from Carol'});
      await bob.accept(fromAlice.link, fromAlice.code);
      await bob.accept(fromCarol.link, fromCarol.code);
      await alice.processAcceptances();
      servers.plant(
          '@bob',
          'cached:@bob:${fromCarol.link.id}.connections.invitations.$_ns@carol',
          'at_client.InvitationConnection', {
        'invitationId': fromCarol.link.id,
        'contentKey': InvitationKey.mint().base64,
      });
      servers.plant(
          '@bob',
          'cached:@bob:bad.connections.invitations.$_ns@mallory',
          'at_client.InvitationConnection',
          {'invitationId': 7});

      final connected = await bob.processConnections();

      expect([
        for (final c in connected) c.obj.content
      ], [
        {'text': 'from Alice'}
      ]);
    });
  });
}
