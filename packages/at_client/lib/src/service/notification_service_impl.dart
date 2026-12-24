import 'dart:async';
import 'dart:convert';
import 'dart:math' show max, min;

import 'package:at_client/src/client/at_client_spec.dart';
import 'package:at_client/src/client/at_server_features.dart'
    show notificationLifetimeFor;
import 'package:at_client/src/client/request_options.dart';
import 'package:at_client/src/crypto/crypto_seam.dart'
    show
        CryptoConfig,
        FiledNskeyPrivate,
        NskeyPrivateUnavailableException,
        SignalsPrivateFiling;
import 'package:at_client/src/crypto/crypto_runtime.dart';
import 'package:at_client/src/crypto/nskey/nskey_provider.dart'
    show NamespaceKeyUnavailableException;
import 'package:at_client/src/crypto/nskey/nskey_private_filing.dart'
    show NskeyPrivateFiling;
import 'package:at_client/src/lifecycle/at_connection.dart';
import 'package:at_client/src/preference/at_client_preference.dart';
import 'package:at_client/src/preference/client_config.dart';
import 'package:at_client/src/preference/notification_replay.dart';
import 'package:at_client/src/response/at_notification.dart';
import 'package:at_client/src/secret_sharing/envelope_addressing.dart';
import 'package:at_client/src/service/last_received_notification_key_name.dart';
import 'package:at_client/src/service/notification_service.dart';
import 'package:at_client/src/service/notify_refusal.dart';
import 'package:at_client/src/util/at_client_util.dart';
import 'package:at_commons/at_commons.dart' hide StringBuffer;
import 'package:at_client/src/manager/monitor.dart';
import 'package:at_client/src/response/default_response_parser.dart';
import 'package:at_client/src/response/notification_response_parser.dart';
import 'package:at_client/src/response/response.dart';
import 'package:at_client/src/transformer/request_transformer/notify_request_transformer.dart';
import 'package:at_client/src/transformer/response_transformer/notification_response_transformer.dart';
import 'package:at_client/src/util/at_client_validation.dart';
import 'package:at_client/src/crypto/nskey/nskey_records.dart'
    show parseCkConveyanceKey;
import 'package:at_client/src/util/regex_match_util.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_client/src/client/remote_secondary.dart'
    show clientAuthenticator;
import 'package:at_lookup/at_lookup.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart'
    as at_persistence_secondary_server;
import 'package:at_utils/at_utils.dart';
import 'package:meta/meta.dart';
import 'package:at_client/src/util/swallowed_error.dart';

class NotificationServiceImpl extends NotificationService {
  /// Every listener on a [subscribe] stream, in the order each began
  /// listening: each a subscription of its own, with the regex and decryption
  /// it asked for.
  final Map<StreamController<AtNotification>, NotificationConfig>
      _subscriptions = {};
  final emptyRegex = '';

  /// The original name of the last-received-notification record, which a
  /// monitor resumes from. Read only to migrate it.
  static const notificationIdKey = AtConstants.statsNotificationId;

  /// The name of the last-received-notification record, which a monitor
  /// resumes from.
  static const lastReceivedNotificationKey = lastReceivedNotificationKeyName;

  final AtClient atClient;
  late final Monitor monitor;
  late final AtSignLogger logger;
  DateTime? _lastReceipt;

  /// When this service was created: the watermark a first monitor connect
  /// resumes from when the store holds none.
  final DateTime _createdAt = DateTime.now();

  /// The clock a window replay measures back from.
  @visibleForTesting
  DateTime Function() now = DateTime.now;

  /// The replay start, resolved from the policy on the first connect and then
  /// kept for the life of this service. Cleared when a resolution fails, so a
  /// store that was not ready yet is read again on the next connect.
  Future<int>? _replayFrom;

  /// The epoch millis of the latest notification this service received.
  int? _lastReceivedMillis;

  /// How many notifications [_isDuplicate] remembers.
  @visibleForTesting
  static const seenIdCapacity = 1024;

  /// Notifications already delivered, oldest first (a `LinkedHashMap` keeps insertion
  /// order, so `_seenNotifications.keys.first` is the oldest). Keyed by compound
  /// record `(from.toAtsign(), id)`.
  final _seenNotifications =
      <(Atsign, String), ({int? epochMillis, String? key})>{};

  /// The epoch millis of the stored watermark.
  int? _watermarkMillis;

  /// Notification pairs `(from.toAtsign(), id)` delivered at [_watermarkMillis],
  /// oldest first.
  List<(Atsign, String)> _watermarkIds = [];

  static List<String> _watermarkPair(AtNotification n) =>
      [n.from.toAtsign().toString(), n.id];

  void _recordSeen((Atsign, String) entry, {int? epochMillis, String? key}) {
    _seenNotifications[entry] = (epochMillis: epochMillis, key: key);
    // FIFO: replays arrive close behind the original, so recency of use adds
    // nothing over recency of first sight.
    if (_seenNotifications.length > seenIdCapacity) {
      _seenNotifications.remove(_seenNotifications.keys.first);
    }
  }

  /// Whether [n] was already delivered, recording it when it was not. An
  /// inclusive since filter, a reconnect and a tab handoff all replay the
  /// notification a service already delivered, and subscribers must see it once.
  ///
  /// Replays with matching key and timestamp log quietly at `finer`. A same-id
  /// notification with a conflicting key or timestamp is logged at `warning`
  /// and reported on [droppedEvents].
  bool _isDuplicate(AtNotification n) {
    // Every stats notification carries this id; none is a replay of another.
    if (n.id == '-1') return false;

    final key = (n.from.toAtsign(), n.id);
    final seen = _seenNotifications[key];
    if (seen != null) {
      final isMatch = (seen.key == null || seen.key == n.key) &&
          (seen.epochMillis == null || seen.epochMillis == n.epochMillis);
      if (isMatch) {
        if (seen.key == null) {
          _seenNotifications[key] =
              (epochMillis: seen.epochMillis ?? n.epochMillis, key: n.key);
        }
        logger.finer(
            'Ignoring ${n.key}: notification (${key.$1}, ${key.$2}) was already delivered');
      } else {
        _drop(
            n.key,
            'Dropping duplicate notification with conflicting key or timestamp: '
            'from=${key.$1} id=${key.$2} (seen key=${seen.key} epoch=${seen.epochMillis}, '
            'received key=${n.key} epoch=${n.epochMillis})');
      }
      return true;
    }

    _recordSeen(key, epochMillis: n.epochMillis, key: n.key);
    return false;
  }

  @visibleForTesting
  AtClientValidation atClientValidation = AtClientValidation();

  /// The last-received-notification watermark's key, built afresh for every
  /// read and write: a read copies the stored metadata onto the key it is
  /// given, and a write must not store it back.
  @visibleForTesting
  AtKey get lastReceivedNotificationAtKey =>
      AtKey.local(lastReceivedNotificationKey, _watermarkOwner,
              namespace: _watermarkNamespace)
          .build();

  final String _watermarkOwner;
  final String? _watermarkNamespace;

  @override
  Atsign get atSign => atClient.atSign;

  final SecondaryAddressFinder secondaryAddressFinder;

  /// Notifications held back because the nskey private that opens them has not
  /// been filed yet, keyed by the generation they are waiting for.
  ///
  /// A conveyed private is filed asynchronously, so a value sealed to it can
  /// arrive first, and dropping it would be data loss: nothing re-delivers a
  /// notification once discarded. In memory, and the watermark has already
  /// moved past a parked notification, so a stop or restart loses what is
  /// parked; the stop says how many at `warning`.
  final Map<FiledNskeyPrivate, List<_ParkedNotification>> _parked = {};

  /// The most notifications the park may hold; the oldest is dropped, at
  /// `warning`, once it is full.
  @visibleForTesting
  static int maxParked = 64;

  /// How long a notification may sit parked waiting for the key that opens
  /// it.
  ///
  /// Must exceed [NskeyPrivateFiling.conveyanceWait]: below that, a
  /// notification is dropped while the key it waits for is still legitimately
  /// in flight, and the drop is attributed to the sender rather than to this
  /// timer.
  @visibleForTesting
  static Duration parkTtl =
      NskeyPrivateFiling.conveyanceWait + const Duration(minutes: 1);

  StreamSubscription<FiledNskeyPrivate>? _filingSubscription;

  /// Subscribes to the filing signal, if this client's key ring emits one.
  ///
  /// Idempotent, and re-attempted at park time because the bootstrap wires the
  /// ring asynchronously. The ring comes from [CryptoConfig.forClient], not
  /// from `getPreferences().crypto`, which carries none when the app names no
  /// config and would leave this silently subscribed to nothing.
  void _listenForFilings() {
    if (_filingSubscription != null) return;
    final ring = CryptoConfig.forClient(atClient).keyRing;
    if (ring is! SignalsPrivateFiling) return;
    _filingSubscription =
        (ring as SignalsPrivateFiling).privatesFiled.listen(_reDriveParked);
  }

  /// How many entries are held waiting for a key, right now: one for each
  /// subscription a parked notification waits to reach.
  @visibleForTesting
  int get parkedCount =>
      _parked.values.fold<int>(0, (sum, entries) => sum + entries.length);

  /// How many notifications have been parked over this service's life.
  ///
  /// Cumulative, because [parkedCount] drops back to zero as soon as the
  /// re-drive runs.
  @visibleForTesting
  int parkedTotal = 0;

  final StreamController<int> _parkedController =
      StreamController<int>.broadcast();

  /// Emits the running [parkedTotal] each time a notification is parked.
  ///
  /// Broadcast, and it does not replay: a listener attached after a park sees
  /// only later ones, so a caller waiting for a specific park subscribes
  /// before whatever causes it.
  @visibleForTesting
  Stream<int> get parkedEvents => _parkedController.stream;

  final StreamController<DroppedNotification> _droppedController =
      StreamController<DroppedNotification>.broadcast();

  @override
  Stream<DroppedNotification> get droppedEvents => _droppedController.stream;

  /// Logs [reason] at `warning` and emits it on [droppedEvents] for [key].
  void _drop(String key, String reason) {
    logger.warning(reason);
    if (!_droppedController.isClosed) {
      _droppedController.add((key: key, reason: reason));
    }
  }

  /// Delivers [n] to one subscription if its regex matches, as that
  /// subscription asked for it. A content key's conveyance is for no
  /// subscription, and a key holding the envelope marker only for one whose
  /// regex names the marker.
  ///
  /// [transforms] holds this notification's transforms, keyed by whether they
  /// decrypt, so subscriptions share one decryption, and each gets its own
  /// copy of the result: what one listener does to its notification, no other
  /// sees. The regex is matched first wherever the key
  /// is not itself ciphertext, so a subscription that does not receive the
  /// notification decrypts nothing.
  ///
  /// Returns whether [n] was for this subscription, which is true even when
  /// its listener cancelled before it could be given the notification.
  Future<bool> _deliver(
      AtNotification n,
      NotificationConfig config,
      StreamController controller,
      Map<bool, Future<AtNotification>> transforms) async {
    final isTextMessage = NotificationResponseTransformer.isText(n);
    // NOTE: a content key's conveyance is the SDK's own, and one delivered to
    // a subscriber asking to decrypt would hand it the key in plain text.
    bool matches(String key) =>
        parseCkConveyanceKey(key) == null &&
        (isTextMessage ||
            EnvelopeAddressing.appNamespaceOfName(key.toLowerCase()) == null ||
            config.regex.toLowerCase().contains(EnvelopeAddressing.marker)) &&
        (config.regex == emptyRegex || hasRegexMatch(key, config.regex));

    final keyIsCiphertext = NotificationResponseTransformer.decryptsKey(n);
    if (!keyIsCiphertext && !matches(n.key)) return false;
    final transformed = await transforms.putIfAbsent(
        keyIsCiphertext || config.shouldDecrypt,
        () => NotificationResponseTransformer(atClient).transform(Tuple()
          ..one = n
          ..two = config));
    if (keyIsCiphertext && !matches(transformed.key)) return false;
    if (!controller.isClosed) {
      controller.add(NotificationResponseTransformer.copyOf(transformed));
    }
    return true;
  }

  /// Holds [n] until the generation it needs is filed.
  void _park(NskeyPrivateUnavailableException e, AtNotification n,
      NotificationConfig config, StreamController controller) {
    // NOTE: nothing is parked for a subscription released while this
    // notification was being decrypted; nothing would release the entry.
    if (!_subscriptions.containsKey(controller)) {
      _drop(
          n.key,
          'Not parking notification ${n.key}: the subscription to '
          '"${config.regex}" was released while it was being decrypted');
      return;
    }
    final key = (
      owner: e.owner.toAtsign().toString(),
      namespace: e.namespace,
      nskeyKid: e.nskeyKid
    );
    // NOTE: the ring may only have been wired after this service was built,
    // and a park with nothing listening for the filing is a notification held
    // until its ttl and then dropped.
    _listenForFilings();
    final entries = _parked.putIfAbsent(key, () => []);
    entries.add(_ParkedNotification(n, config, controller, DateTime.now()));
    parkedTotal++;
    logger.info('Parked notification ${n.key}: waiting for the nskey private '
        'for ${key.owner}:${key.namespace} generation ${key.nskeyKid}');
    _evictParkedOverBounds();
    if (!_parkedController.isClosed) _parkedController.add(parkedTotal);
  }

  /// Enforces both park bounds, naming at `warning` whatever it drops — a
  /// silently discarded notification is indistinguishable from one that was
  /// never sent.
  void _evictParkedOverBounds() {
    final now = DateTime.now();
    for (final entry in _parked.entries.toList()) {
      entry.value.removeWhere((parked) {
        if (now.difference(parked.parkedAt) < parkTtl) return false;
        _drop(
            parked.notification.key,
            'Dropping parked notification ${parked.notification.key}'
            ': the nskey private for ${entry.key.namespace} generation '
            '${entry.key.nskeyKid} did not arrive within $parkTtl');
        return true;
      });
      if (entry.value.isEmpty) _parked.remove(entry.key);
    }

    // NOTE: the bound counts notifications, not entries, so the number of
    // subscriptions a notification waits for does not shrink the park.
    final held = Set<AtNotification>.identity()
      ..addAll(_parked.values.expand((l) => l).map((p) => p.notification));
    while (held.length > maxParked) {
      final oldest = _parked.values
          .expand((l) => l)
          .reduce((a, b) => b.parkedAt.isBefore(a.parkedAt) ? b : a)
          .notification;
      for (final entry in _parked.entries.toList()) {
        entry.value
            .removeWhere((parked) => identical(parked.notification, oldest));
        if (entry.value.isEmpty) _parked.remove(entry.key);
      }
      held.remove(oldest);
      _drop(
          oldest.key,
          'Dropping parked notification ${oldest.key}'
          ': the park is full at $maxParked notifications');
    }
  }

  /// Re-drives everything waiting on the generation just filed.
  Future<void> _reDriveParked(FiledNskeyPrivate filed) async {
    final key = (
      owner: filed.owner.toAtsign().toString(),
      namespace: filed.namespace,
      nskeyKid: filed.nskeyKid
    );
    final waiting = _parked.remove(key);
    if (waiting == null || waiting.isEmpty) return;

    logger.info('The nskey private for ${key.namespace} generation '
        '${key.nskeyKid} was filed; re-driving ${waiting.length} parked '
        'notification(s)');
    // Every subscriber parked on one notification holds the same instance, so
    // re-driving them shares one decryption too.
    final transformsByNotification =
        Map<AtNotification, Map<bool, Future<AtNotification>>>.identity();
    for (final parked in waiting) {
      // NOTE: [waiting] is out of the park, so a listener that cancels during
      // this loop is not released from it.
      if (!_subscriptions.containsKey(parked.controller)) {
        _dropReleased(parked);
        continue;
      }
      try {
        final forThisListener = await _deliver(
            parked.notification,
            parked.config,
            parked.controller,
            transformsByNotification.putIfAbsent(
                parked.notification, () => {}));
        // NOTE: a listener that cancelled while its own entry was being
        // decrypted was not given the notification; adding to its cancelled
        // controller is a silent no-op.
        if (forThisListener && !_subscriptions.containsKey(parked.controller)) {
          _dropReleased(parked);
        }
      } catch (e) {
        if (isStopped) return;
        _drop(
            parked.notification.key,
            'Re-driving parked notification ${parked.notification.key} '
            'failed, and nothing retries it again: $e');
      }
    }
  }

  /// - [monitor] is providable for unit test purposes
  /// - [connection] is the client's connection state, which the monitor this
  ///   builds reports `online` into each time it reaches `listening`; the
  ///   caller that built the client passes it, since this service holds the
  ///   client as its interface and the interface's double has none.
  /// - [secondaryAddressFinder] finds the atServer of each atSign a
  ///   notification goes to, and the monitor's own.
  /// - [lookUps] builds the monitor's connection; the caller passes the
  ///   client's own factory for the same reason. Required unless [monitor]
  ///   is given; an [ArgumentError] otherwise.
  static Future<NotificationService> create(AtClient atClient,
      {Monitor? monitor,
      required SecondaryAddressFinder secondaryAddressFinder,
      AtConnection? connection,
      AtLookUpFactory? lookUps}) async {
    if (monitor == null && lookUps == null) {
      throw ArgumentError.notNull('lookUps');
    }
    return NotificationServiceImpl._(
        atClient: atClient,
        monitor: monitor,
        secondaryAddressFinder: secondaryAddressFinder,
        connection: connection,
        lookUps: lookUps);
  }

  final String myStatsNotifKey;

  NotificationServiceImpl._(
      {required this.atClient,
      Monitor? monitor,
      required this.secondaryAddressFinder,
      AtConnection? connection,
      AtLookUpFactory? lookUps})
      : myStatsNotifKey = 'statsNotification.${atClient.atSign}',
        _watermarkOwner = atClient.getCurrentAtSign()!,
        _watermarkNamespace = atClient.getPreferences()!.namespace {
    logger = AtSignLogger(
        'NotificationServiceImpl (${atClient.getCurrentAtSign()})');

    final preference = atClient.getPreferences()!;
    this.monitor = monitor ??
        Monitor(
          atSign: atSign,
          atClientPreference: preference,
          // A FRESH lookup, so the connection count is unchanged. Passing
          // `atClient.getRemoteSecondary()!.atLookUp` here instead would
          // collapse the two sockets into one - a one-line change, and NOT
          // safe yet, for the reason Monitor's `lookUp` gives.
          lookUp: lookUps!(
            atSign: atSign,
            rootDomain:
                AtRootDomain(preference.rootDomain, preference.rootPort),
            authenticator: clientAuthenticator(atSign,
                atKeysIo: atClient.atKeysIo,
                cramSecret: preference.cramSecret,
                enrollmentId: atClient.enrollmentId,
                clientConfig: clientConfigOf(preference.atClientParticulars)),
            secondaryAddressFinder: secondaryAddressFinder,
          )
            // The muxable heartbeats now, so the preference has to reach it or
            // it is silently ignored - and at_lookup's own default is 30s
            // against this preference's documented 59s, so leaving it unset
            // would halve the interval for every caller that never touched it.
            ..heartbeatInterval = preference.monitorHeartbeatInterval
            ..heartbeatResponseTimeout =
                preference.monitorHeartbeatResponseTimeout,
          handleNotification: handleNotificationReceipt,
          getLastNotificationTime: getLastNotificationTime,
          connection: connection,
        );

    // NOTE: here, not at the first park — the filing stream is broadcast and
    // not replayed, so subscribing only once a notification has already failed
    // to decrypt could miss the very filing that would release it.
    _listenForFilings();
  }

  /// How every write of the last-received-notification watermark is routed.
  ///
  /// The watermark is a `local:` record, never synced and holding nothing
  /// sensitive, so there is nothing for value-level encryption to protect.
  /// Saying so explicitly keeps these writes off the shared-data crypto path,
  /// where every post-quantum provider declines a local key and the fallback
  /// from that decline is the legacy provider, which a client that refuses it
  /// then refuses outright.
  ///
  /// A fresh instance per call: [PutRequestOptions] is mutable and the put
  /// pipeline may rewrite the options it is handed.
  static PutRequestOptions get _watermarkPutOptions =>
      PutRequestOptions()..shouldEncrypt = false;

  /// What gets persisted as the watermark: the notification minus its payload
  /// and its metadata blob.
  ///
  /// [pairs] are the notification `[from, id]` pairs delivered at `n.epochMillis`,
  /// stored as `idsAtEpochMillis`. Only `epochMillis`, `idsAtEpochMillis` and `id` are
  /// ever read back — see [getLastNotificationTime]. The payload is dropped
  /// because it is bounded only by [AtClientPreference.maxDataSize], rewritten
  /// on every notification, and held here without value-level encryption.
  static String _watermarkValue(AtNotification n, List<List<String>> pairs) =>
      jsonEncode(n.toJson()
        ..remove('value')
        ..remove('metadata')
        ..['idsAtEpochMillis'] = pairs);

  /// Records [n] as the newest watermark entry and returns the notification
  /// pairs `(from.toAtsign(), id)` stored with it: the pairs already at its
  /// millisecond plus its own, capped at [seenIdCapacity].
  List<(Atsign, String)> _recordWatermark(AtNotification n) {
    final entry = (n.from.toAtsign(), n.id);
    _watermarkIds =
        n.epochMillis == _watermarkMillis ? [..._watermarkIds, entry] : [entry];
    _watermarkMillis = n.epochMillis;
    if (_watermarkIds.length > seenIdCapacity) _watermarkIds.removeAt(0);
    return _watermarkIds;
  }

  /// Migrate any legacy (non-`local:`) forms of the
  /// last-received-notification key to the canonical
  /// `local:lastreceivednotification.<ns>@<atSign>` form, and delete
  /// every legacy form found so they no longer pollute the local
  /// keystore.
  ///
  /// Fixes the underlying defect behind #1942 — `AtCollection`
  /// regex scans over the local keystore were matching the bare
  /// (non-`local:`) `lastreceivednotification.<ns>@<atSign>` key
  /// because it has the same structural shape as a self-owned
  /// collection item. The canonical key has been `local:`-prefixed
  /// since the move to `AtKey.local`, but clients upgraded from
  /// older builds still carry the bare form on disk.
  ///
  /// Three forms have existed:
  ///   1. `local:lastreceivednotification.<ns>@<atSign>` — canonical
  ///   2. `      lastreceivednotification.<ns>@<atSign>` — intermediate
  ///   3. `      _latestNotificationIdv2.<ns>@<atSign>`  — original
  ///
  /// If the canonical key is missing its value is seeded from the
  /// newest legacy form that has one (preferring the intermediate
  /// over the original — its value is fresher). Every legacy entry
  /// is then deleted. The migration is idempotent: re-running it
  /// after a clean DB is a no-op.
  ///
  /// Deletes are local-only — both legacy name prefixes are
  /// excluded by `SyncUtil.shouldSync`, so the removals do not
  /// propagate to the atServer.
  /// Returns the canonical value after migration. The seeded value
  /// is returned directly (rather than re-read by the caller) so the
  /// `put` we just did doesn't have to round-trip back through a
  /// `get` — useful both for performance and because some mocks /
  /// fakes aren't stateful across the put-then-get.
  @visibleForTesting
  Future<AtValue?> migrateLegacyLastReceivedNotificationKeysForTest() =>
      _migrateLegacyLastReceivedNotificationKeys();

  Future<AtValue?> _migrateLegacyLastReceivedNotificationKeys() async {
    final keyStore = atClient.getLocalSecondary()!.keyStore!;
    final ns = atClient.getPreferences()!.namespace;
    final currentAtSign = atClient.getCurrentAtSign()!;
    final canonicalStr = lastReceivedNotificationAtKey.toString();

    // The canonical key can exist with a null value (e.g. when an
    // earlier `put` seeded a placeholder). Check the actual value,
    // not just existence — otherwise we'd never seed from a legacy
    // form when the canonical row is present-but-empty.
    AtValue? canonicalValue;
    if (await keyStore.exists(canonicalStr)) {
      try {
        canonicalValue = await atClient.get(lastReceivedNotificationAtKey);
        if (canonicalValue.value == null) canonicalValue = null;
      } on StoppedException {
        rethrow;
      } on Exception catch (e) {
        // Treat read failures as "needs seeding" — the legacy
        // forms become the source of truth.
        logger.warning('Could not read $canonicalStr; the monitor resumes '
            'from a legacy watermark if one exists, else from when this '
            'service was created, so nothing sent before then is fetched: $e');
      }
    }

    // Newest legacy form first so we prefer fresher values when
    // seeding the canonical key.
    final legacyForms = <String>[
      'lastreceivednotification.$ns$currentAtSign',
      '$notificationIdKey.$ns$currentAtSign',
    ];
    for (final legacyStr in legacyForms) {
      if (!await keyStore.exists(legacyStr)) continue;

      // Seed the canonical key from the first legacy form that has a
      // value — only when the canonical doesn't already carry one.
      if (canonicalValue == null) {
        try {
          final v = await atClient.get(AtKey.fromString(legacyStr));
          if (v.value != null) {
            await atClient.put(lastReceivedNotificationAtKey, v.value,
                putRequestOptions: _watermarkPutOptions);
            canonicalValue = v;
          }
        } on StoppedException {
          rethrow;
        } on Exception catch (e) {
          logger.warning(
              'Migration: failed to seed canonical key from $legacyStr: $e');
        }
      }

      // Drop the legacy key regardless of whether we seeded from it
      // — older forms are no longer load-bearing once the canonical
      // exists, and pollute the local keystore (#1942).
      try {
        await atClient.delete(AtKey.fromString(legacyStr));
      } on StoppedException {
        rethrow;
      } on Exception catch (e) {
        logger.warning('Migration: failed to delete legacy key $legacyStr: $e');
      }
    }
    return canonicalValue;
  }

  /// The epochMillis a monitor connect asks the atServer to deliver
  /// notifications from: the later of the replay start that
  /// [AtClientPreference.notificationReplay] resolves to, and the latest
  /// notification this service received.
  ///
  /// The replay start is resolved once per service, so a reconnect does not
  /// move it forward. Never null: a monitor started with no time is delivered
  /// nothing sent before `monitor:` went out, and by then the app may already
  /// have sent notifications whose replies have arrived.
  @visibleForTesting
  Future<int?> getLastNotificationTime() async {
    final pending = _replayFrom ??=
        _resolveReplayFrom(atClient.getPreferences()!.notificationReplay);
    try {
      final replayFrom = await pending;
      return max(replayFrom, _lastReceivedMillis ?? 0);
    } catch (_) {
      // A failed resolution is not a start: keep it for nobody, so the next
      // connect reads the store again rather than rethrow this error forever.
      // A concurrent caller may already have replaced it, so only clear the
      // one that failed.
      if (identical(_replayFrom, pending)) _replayFrom = null;
      rethrow;
    }
  }

  /// The replay start [policy] resolves to. Reads and seeds the store only
  /// under the policies that use it.
  Future<int> _resolveReplayFrom(NotificationReplay policy) => policy.when(
        connect: () async => _createdAt.millisecondsSinceEpoch,
        resume: () async =>
            (await _storedOrSeededWatermark()) ??
            _createdAt.millisecondsSinceEpoch,
        window: (within) async {
          final createdAtMillis = _createdAt.millisecondsSinceEpoch;
          // A negative duration would put the start after now, so it is
          // treated as zero: the window starts when it is resolved. Computed
          // in millis so even a duration as long as a `Duration` can hold
          // cannot overflow a `DateTime`.
          final withinMillis = within.inMilliseconds;
          final requestedMillis = max(
              0,
              now().millisecondsSinceEpoch -
                  (withinMillis < 0 ? 0 : withinMillis));
          // The later of the checkpoint and the window's reach, but never
          // later than creation: what arrived between creation and this
          // connect is delivered once under every policy.
          final checkpoint = await _storedOrSeededWatermark();
          return min(createdAtMillis,
              max(checkpoint ?? requestedMillis, requestedMillis));
        },
        full: () async => 0,
      );

  /// The stored watermark's epochMillis, or null when the store held none. In
  /// that case the store is seeded with the creation time.
  Future<int?> _storedOrSeededWatermark() async {
    // Migration runs first and returns the canonical key's value
    // (either the pre-existing value or one freshly seeded from a
    // legacy form). Use that directly instead of re-reading the
    // canonical key — the migration has already done that work.
    AtValue? atValue = await _migrateLegacyLastReceivedNotificationKeys();
    if (atValue?.value != null) {
      logger.finer('json from hive: ${atValue?.value}');
      final watermark = jsonDecode(atValue?.value);
      // On the first read only, records every id delivered at the
      // watermark's millisecond as delivered, so their replay is dropped.
      // Later reads keep the in-memory ids, which include any write still
      // in flight.
      if (_watermarkMillis == null) {
        final rawPairs = watermark['idsAtEpochMillis'];
        final from = watermark['from'];
        final id = watermark['id'];
        _watermarkIds = [];

        Atsign? parseAtsign(dynamic s) {
          if (s is! String || s.isEmpty) return null;
          try {
            return s.toAtsign();
          } on InvalidAtSignException {
            return null;
          }
        }

        if (rawPairs is List) {
          for (final item in rawPairs) {
            if (item is List &&
                item.length >= 2 &&
                item[0] is String &&
                item[1] is String) {
              final sender = parseAtsign(item[0]);
              if (sender != null) {
                _watermarkIds.add((sender, item[1] as String));
              }
            } else if (item is String && from is String) {
              // Legacy list of bare ids from an earlier build: associate with watermark's from
              final sender = parseAtsign(from);
              if (sender != null) {
                _watermarkIds.add((sender, item));
              }
            }
          }
        } else if (id is String && from is String) {
          // 4.0.0 watermark: stores 'from' and 'id' as top-level strings, without idsAtEpochMillis
          final sender = parseAtsign(from);
          if (sender != null) {
            _watermarkIds.add((sender, id));
          }
        }
        _watermarkMillis = watermark['epochMillis'];
        final watermarkKey = watermark['key'] as String?;
        for (final entry in _watermarkIds) {
          final isWatermarkSelf = id is String && entry.$2 == id;
          _recordSeen(entry,
              epochMillis: _watermarkMillis,
              key: isWatermarkSelf ? watermarkKey : null);
        }
      }
      return watermark['epochMillis'];
    }

    // First-call branch: no last-received-notification record exists.
    // Seeded with the creation time, so a restart or a reconnect before any
    // notification arrives resumes from the same point.
    final createdAtMillis = _createdAt.millisecondsSinceEpoch;
    AtNotification n = AtNotification(
      'abcd-123456-wxyz',
      '@bob:notification.foo.bar.baz@alice',
      '@alice',
      '@bob',
      createdAtMillis,
      MessageTypeEnum.key.toString(),
      false,
      value: 'placeholder',
      metadata: Metadata(),
    );
    // NOTE: best-effort. A failure escaping here reaches
    // `Monitor.stayConnected`, which treats anything thrown during its connect
    // sequence as a failed connection and retries forever; not seeding the
    // watermark costs one replayed window.
    try {
      await atClient.put(lastReceivedNotificationAtKey,
          _watermarkValue(n, [_watermarkPair(n)]),
          putRequestOptions: _watermarkPutOptions);
    } on StoppedException {
      rethrow;
    } catch (e) {
      logger.warning('Failed to seed the last-received-notification '
          'watermark; the next monitor connect will seed it again: $e');
    }

    return null;
  }

  @visibleForTesting
  bool isStopped = false;

  /// Stops this service for good: every subscription ends, and the monitor's
  /// connection is closed before this returns.
  Future<void> stop() async {
    stopAllSubscriptions();
    await monitor.close();
  }

  final Completer<void> _stopping = Completer<void>();

  void _throwIfStopped() {
    if (isStopped) {
      throw StoppedException('the notification service for '
          '${atClient.getCurrentAtSign()} has stopped');
    }
  }

  /// Waits [duration], or until this service stops, whichever is sooner.
  Future<void> _pause(Duration duration) async {
    final elapsed = Completer<void>();
    final timer = Timer(duration, elapsed.complete);
    await Future.any([elapsed.future, _stopping.future]);
    timer.cancel();
  }

  @override
  void stopAllSubscriptions({bool stopNotificationsListener = true}) {
    if (isStopped) {
      logger.info(
          'stopAllSubscriptions() called, but service is already stopped. Ignoring.');
      return;
    }
    isStopped = true;
    _stopping.complete();

    if (stopNotificationsListener) {
      stopListening();
    }

    unawaited(_filingSubscription?.cancel());
    _filingSubscription = null;
    final stranded = _parked.values.fold<int>(0, (sum, l) => sum + l.length);
    if (stranded > 0) {
      logger.warning('Discarding $stranded parked notification(s) on shutdown: '
          'the nskey privates they were waiting for never arrived');
      for (final parked in _parked.values.expand((l) => l)) {
        if (!_droppedController.isClosed) {
          _droppedController.add((
            key: parked.notification.key,
            reason: 'Discarded on shutdown: the nskey private it was waiting '
                'for never arrived'
          ));
        }
      }
    }
    _parked.clear();

    for (final controller in _subscriptions.keys) {
      if (!controller.isClosed) controller.close();
    }
    _subscriptions.clear();
    if (!_parkedController.isClosed) _parkedController.close();
    if (!_droppedController.isClosed) _droppedController.close();
  }

  final notificationParser = NotificationResponseParser();

  @visibleForTesting
  Future<void> handleNotificationReceipt(String notificationJSON) async {
    try {
      logger.finest('DEBUG: $notificationJSON');
      if (isStopped) return;

      final notifs = notificationParser
          .getAtNotifications(notificationParser.parse(notificationJSON));
      _lastReceipt = DateTime.now().toUtc();
      for (var n in notifs) {
        if (_isDuplicate(n)) {
          continue;
        }
        if (n.key == myStatsNotifKey) {
          logger.finer('Received ${n.key} (serverCommitId) ${n.value}');
        } else {
          logger.finer('Received ${n.key}');
        }
        // NOTE: a `for` loop, not `_subscriptions.forEach` — `Map.forEach`
        // takes a void callback and discards the Future an `async` one
        // returns, so every await below would run detached and delivery would
        // not stay ordered. Order is what the values depend on: a content
        // key is conveyed before the value citing it, and a subscriber that
        // processes them out of order sees a value it cannot open. `.toList()`
        // because a subscriber registering or cancelling mid-notification
        // would otherwise throw ConcurrentModificationError.
        final transforms = <bool, Future<AtNotification>>{};
        for (final entry in _subscriptions.entries.toList()) {
          final streamController = entry.key;
          final notificationConfig = entry.value;
          try {
            await _deliver(n, notificationConfig, streamController, transforms);
          } on NskeyPrivateUnavailableException catch (e) {
            _park(e, n, notificationConfig, streamController);
          } catch (e) {
            if (isStopped) return;
            // NOTE: `warning`, not `finer` — this notification is dropped here
            // and never retried, and a silent drop is indistinguishable to the
            // subscriber from one that was never sent.
            _drop(
                n.key,
                'Dropping notification ${n.key} for subscriber '
                '(regex "${notificationConfig.regex}"): $e');
          }
        }
        // NOTE: after delivery, never before. A stop between the two then
        // leaves the watermark behind a notification no subscriber saw, and
        // the next connection replays it: at least once rather than lost.
        if (n.id != '-1') {
          if (n.epochMillis > (_lastReceivedMillis ?? 0)) {
            _lastReceivedMillis = n.epochMillis;
          }
          if (isStopped) return;
          try {
            await atClient.put(
                lastReceivedNotificationAtKey,
                _watermarkValue(
                    n,
                    _recordWatermark(n)
                        .map((p) => [p.$1.toString(), p.$2])
                        .toList()),
                putRequestOptions: _watermarkPutOptions);
          } catch (e) {
            if (isStopped) {
              logger.finer('Not saving the last received notification ID: '
                  'the service was stopped during the write ($e)');
            } else {
              logSwallowed(logger, e,
                  'Failed to save last received notification ID: $e');
            }
          }
        }
      }
    } catch (e) {
      final reason = 'unexpected error:${e.toString()}'
          ' while processing notificationJson: $notificationJSON';
      logger.severe(reason);
      if (!_droppedController.isClosed) {
        _droppedController.add((key: '', reason: reason));
      }
    }
  }

  /// [name], the record's name below the owner.
  ///
  /// Throws [ArgumentError] unless it has an interior dot: a name with no
  /// namespace has nothing for the notification to be encrypted under.
  static String _requireDottedName(String name) {
    final dot = name.indexOf('.');
    if (dot <= 0 || dot == name.length - 1) {
      throw ArgumentError(
          'idAndNamespace must be an id and a namespace joined by a dot, with '
          'both non-empty — for example "order42.orders.my_app". Got "$name". '
          'The part after the first dot is the namespace, and it is what the '
          'notification is encrypted under.');
    }
    return name;
  }

  @override
  Future<String> send({
    required Atsign to,
    required String idAndNamespace,
    String body = '',
    bool shouldEncrypt = true,
    Duration expiration = NotificationService.defaultExpiration,
    bool cacheAtRecipient = false,
    String? cryptoProviderId,
    String? sealToNamespace,
    DateTime? recipientCacheExpiration,
    bool ephemeral = false,
  }) async {
    if (cacheAtRecipient && recipientCacheExpiration == null) {
      throw ArgumentError(
          'You must supply recipientCacheExpiration when cacheAtRecipient is true');
    }
    if (ephemeral && cacheAtRecipient) {
      throw ArgumentError('An ephemeral notification cannot be cached at the '
          'recipient: caching persists a copy there');
    }
    final String name = _requireDottedName(idAndNamespace);
    final String key = '$to:$name$atSign';
    final AtKey atKey = AtKey.fromString(key);
    atKey.metadata.namespaceAware = false;
    // NOTE: the split has to be at the FIRST dot, because everything after it
    // is the namespace and the namespace is what scopes the encryption key.
    // `AtKey.fromString` cuts at the LAST dot instead, handing back `a.b` +
    // `c` where the caller said `a` + `b.c`, and leaving a two-segment name
    // with no namespace at all. Rewriting the two fields does not disturb the
    // ciphertext binding, which is computed over them rejoined.
    final int dot = name.indexOf('.');
    atKey
      ..key = name.substring(0, dot)
      ..namespace = name.substring(dot + 1);
    final String notifPayload;
    body = body.trim();
    if (sealToNamespace != null && (body.isEmpty || !shouldEncrypt)) {
      throw ArgumentError.value(sealToNamespace, 'sealToNamespace',
          'applies only to a body that is encrypted');
    }
    if (body.isNotEmpty && shouldEncrypt) {
      String providerId;
      try {
        providerId = await CryptoRuntime(atClient).prepareWrite(atKey,
            requestedProviderId: cryptoProviderId,
            sealToNamespace: sealToNamespace,
            useRemoteAtServer: true,
            stampProviderId: false);
      } on NamespaceKeyUnavailableException catch (e) {
        if (!CryptoRuntime.mayFallBackToLegacy(atClient.getPreferences())) {
          rethrow;
        }
        logger.warning('falling back to legacy encryption for the '
            'notification of $name: ${e.message}');
        providerId = await CryptoRuntime(atClient).prepareWrite(atKey,
            requestedProviderId: CryptoRuntime.legacyProviderId,
            useRemoteAtServer: true,
            stampProviderId: false);
      }
      atKey.metadata.appMetadata ??= AppMetadata(providerId: providerId);
      notifPayload =
          await CryptoRuntime(atClient).encryptForNotification(atKey, body);
      atKey.metadata.isEncrypted = true;
    } else {
      notifPayload = body;
      atKey.metadata.isEncrypted = false;
    }

    if (cacheAtRecipient) {
      atKey.metadata.ttr = -1;
      int ttl = recipientCacheExpiration!.millisecondsSinceEpoch -
          DateTime.now().millisecondsSinceEpoch;
      if (ttl < 0) {
        ttl = 1;
      }
      atKey.metadata.ttl = ttl;
    }

    // NOTE: [NotifyVerbBuilder.useAtKeyToString] is required, not incidental.
    // The field-by-field form writes only the key, and the name here is split
    // across `key` and `namespace`, so the namespace would never reach the
    // wire.
    final lifetime = await notificationLifetimeFor(atClient,
        expiration: expiration, ephemeral: ephemeral);
    final builder = NotifyVerbBuilder()
      ..atKey = atKey
      ..ttln = lifetime.ttln
      ..notificationExpiresAt = lifetime.expiresAt
      ..ephemeral = lifetime.ephemeral
      ..value = notifPayload.isEmpty ? null : notifPayload
      ..useAtKeyToString = true;

    logger.info('SENDING: $key');

    await atClient
        .getRemoteSecondary()
        ?.executeCommand(builder.buildCommand(), auth: true);

    return builder.id;
  }

  @override
  Stream<AtNotification> subscribeFiltered({
    Set<Atsign>? acceptedSenders,
    required String namespace,
  }) {
    _throwIfStopped();
    String r = '^$atSign:([^.]+\\.)?$namespace@';
    // NOTE: a downstream pause buffers in this single-subscription
    // controller while the upstream subscription keeps delivering.
    StreamController<AtNotification> sc = StreamController<AtNotification>();
    StreamSubscription<AtNotification>? notifStreamSubscription;
    sc.onListen = () {
      if (isStopped) {
        sc.addError(StoppedException('the notification service for $atSign '
            'stopped before this subscription was listened to'));
        unawaited(sc.close());
        return;
      }
      Stream<AtNotification> notifStream = subscribe(
        regex: r,
        shouldDecrypt: true,
      );
      notifStreamSubscription = notifStream.listen((AtNotification n) async {
        if (acceptedSenders == null || acceptedSenders.contains(n.from)) {
          sc.add(n);
        } else {
          logger.warning('Ignored notification ${n.key}');
        }
      });
    };
    sc.onCancel = () {
      notifStreamSubscription?.cancel();
    };
    return sc.stream;
  }

  @override
  Future<NotificationResult> notify(NotificationParams notificationParams,
      {bool waitForFinalDeliveryStatus = true,
      bool checkForFinalDeliveryStatus = true,
      bool encryptValue = true,
      Function(NotificationResult)? onSuccess,
      Function(NotificationResult)? onError,
      Function(NotificationResult)? onSentToSecondary}) async {
    var notificationResult = NotificationResult()
      ..notificationID = notificationParams.id
      ..atKey = notificationParams.atKey;
    var validated = false;

    try {
      await _validateNotify(notificationParams, encryptValue);
      validated = true;
      final builder = await _buildNotify(notificationParams);
      // Run the notify verb on the remote secondary instance.
      await atClient.getRemoteSecondary()?.executeNotify(builder);
      if (onSentToSecondary != null) {
        onSentToSecondary(notificationResult);
      }
    } on AtException catch (e) {
      // Setting notificationStatusEnum to errored
      notificationResult.notificationStatusEnum =
          NotificationStatusEnum.undelivered;
      notificationResult.atClientException = !validated &&
              (e is InvalidAtKeyException ||
                  e is UnAuthorizedException ||
                  e is InvalidAtSignException)
          ? NotifyRequestRefusedException(e)
          : AtExceptionManager.createException(e);
      notificationResult.thrown = e;
      // Invoke onErrorCallback
      if (onError != null) {
        onError(notificationResult);
      }
    }
    final failure = notificationResult.atClientException;
    if (!checkForFinalDeliveryStatus ||
        isRefusedBeforeStoring(failure) ||
        isNotifyRefusal(failure)) {
      return notificationResult;
    } else {
      if (waitForFinalDeliveryStatus) {
        await _pollFinalStatus(
            notificationParams, notificationResult, onSuccess, onError,
            awaited: true);
        return notificationResult;
      } else {
        unawaited(_pollFinalStatus(
            notificationParams, notificationResult, onSuccess, onError,
            awaited: false));
        return notificationResult;
      }
    }
  }

  /// The `notify:` that sending [notificationParams] sends, built and checked
  /// exactly as [notify] does, with nothing sent.
  ///
  /// Throws what [notify] reports in [NotificationResult.thrown] for a
  /// notification it does not send.
  @internal
  Future<NotifyVerbBuilder> prepareNotify(NotificationParams notificationParams,
      {bool encryptValue = true}) async {
    await _validateNotify(notificationParams, encryptValue);
    return _buildNotify(notificationParams);
  }

  Future<void> _validateNotify(
      NotificationParams notificationParams, bool encryptValue) async {
    notificationParams.atKey.metadata.isEncrypted = encryptValue;
    // If sharedBy atSign is null, default to current atSign.
    if (notificationParams.atKey.sharedBy.isNull) {
      notificationParams.atKey.sharedBy = atClient.getCurrentAtSign();
    }
    // Prepend '@' if not already set.
    notificationParams.atKey.sharedBy =
        AtUtils.fixAtSign(notificationParams.atKey.sharedBy!);
    await atClientValidation.validateNotificationRequest(
        secondaryAddressFinder,
        notificationParams,
        atClient.getPreferences()!,
        atClient.getCurrentAtSign()!);
  }

  Future<NotifyVerbBuilder> _buildNotify(
      NotificationParams notificationParams) async {
    final builder = await NotificationRequestTransformer(atClient)
        .transform(notificationParams);
    notificationValueValidation(notificationParams, builder);
    return builder;
  }

  /// Checks the size the notification value. If the size exceeds the [AtClientPreference.maxDataSize]
  /// [NotifyValueTooLargeException] is thrown.
  ///
  @visibleForTesting
  void notificationValueValidation(
      NotificationParams notificationParams, NotifyVerbBuilder builder) {
    if (builder.value != null &&
        builder.value.length > atClient.getPreferences()!.maxDataSize) {
      throw NotifyValueTooLargeException(
          'The length of value exceeds the maximum allowed length. Maximum buffer size is ${atClient.getPreferences()!.maxDataSize} bytes. Found ${builder.value.toString().length} bytes');
    }
  }

  /// The poll for a notification's final status, in the two ways [notify]
  /// runs it.
  ///
  /// A stop ending the poll is reported in the result either way: the
  /// notification was sent, its final status is what the caller will not
  /// learn, and a caller that stopped its own client is not owed an exception
  /// for it. So is a poll that stops asking while the notification is still
  /// queued. Any other failure is the caller's when [awaited], and otherwise
  /// is reported in the result and logged, rather than left to surface as an
  /// unhandled error in whatever zone sent the notification. Each of these
  /// reaches [onError] only when the send's own failure was not already
  /// reported to it. [onSuccess] and [onError] are called once at most; what
  /// either throws synchronously is the caller's when [awaited], and is
  /// otherwise logged.
  Future<void> _pollFinalStatus(
      NotificationParams notificationParams,
      NotificationResult notificationResult,
      Function? onSuccess,
      Function? onError,
      {required bool awaited}) async {
    final onFailure =
        notificationResult.atClientException == null ? onError : null;
    final String status;
    try {
      status = NotificationResponseParser()
          .parse(await _getFinalNotificationStatus(notificationParams.id))
          .response;
    } on NotifyFinalStatusUnknownException catch (e) {
      notificationResult.atClientException = e;
      notificationResult.thrown = e;
      _callBack(onFailure, notificationResult, awaited);
      return;
    } catch (e) {
      if (isStopped) {
        logger.finer('Not learning the final status of notification '
            '${notificationParams.id}: the service was stopped');
        notificationResult.atClientException = AtClientException(
            error_codes['AtClientException'],
            'Stopped before notification ${notificationParams.id} reached '
            'a final status');
        notificationResult.thrown = null;
      } else if (awaited) {
        rethrow;
      } else {
        logger.warning('Could not learn the final status of notification '
            '${notificationParams.id}: $e');
        notificationResult.atClientException = e is AtClientException
            ? e
            : AtClientException(error_codes['AtClientException'],
                'Could not learn the final status of the notification: $e');
        notificationResult.thrown = e is AtException ? e : null;
      }
      _callBack(onFailure, notificationResult, awaited);
      return;
    }
    switch (status) {
      case 'delivered':
        notificationResult.notificationStatusEnum =
            NotificationStatusEnum.delivered;
        notificationResult.atClientException = null;
        notificationResult.thrown = null;
        _callBack(onSuccess, notificationResult, awaited);
        break;
      case 'undelivered':
        notificationResult.notificationStatusEnum =
            NotificationStatusEnum.undelivered;
        notificationResult.atClientException = AtClientException(
            error_codes['AtClientException'],
            'Unable to connect to secondary server');
        notificationResult.thrown = null;
        _callBack(onFailure, notificationResult, awaited);
        break;
      case 'expired':
      case 'errored':
      case 'null':
        _callBack(onFailure, notificationResult, awaited);
        break;
      default:
        logger.warning('Stopped asking for the final status of notification '
            '${notificationParams.id}: its atServer answered "$status", which '
            'is not a status notify knows');
    }
  }

  /// Calls [callback] with [result], if there is one; what it throws
  /// synchronously is the caller's when [awaited], and is otherwise logged.
  void _callBack(Function? callback, NotificationResult result, bool awaited) {
    if (callback == null) return;
    if (awaited) {
      callback(result);
      return;
    }
    try {
      callback(result);
    } catch (e) {
      logger.warning('A callback for notification '
          '${result.notificationID} threw: $e');
    }
  }

  /// How long a poll for a final status goes on before it stops asking.
  @visibleForTesting
  Duration finalStatusWaitLimit = const Duration(minutes: 5);

  /// Starts the clock a poll measures [finalStatusWaitLimit] on, and returns
  /// what reads the time since.
  @visibleForTesting
  Duration Function() Function() startClock = _stopwatchClock;

  static Duration Function() _stopwatchClock() {
    final stopwatch = Stopwatch()..start();
    return () => stopwatch.elapsed;
  }

  /// The pauses between asks after the first, in seconds; the last repeats.
  static const List<int> _statusPauses = [2, 3, 5, 8, 13, 20, 30];

  /// The pause before the ask that follows [asks] asks for a final status:
  /// half a second before the first, then 2, 3, 5, 8, 13, 20 and 30 seconds,
  /// and 30 seconds from then on.
  @visibleForTesting
  static Duration statusPause(int asks) => asks == 0
      ? const Duration(milliseconds: 500)
      : Duration(seconds: _statusPauses[min(asks, _statusPauses.length) - 1]);

  /// Asks the atServer for the status of the notification [notificationId]
  /// until it is no longer queued, and returns it: after each [statusPause],
  /// with a last ask once [finalStatusWaitLimit] has passed.
  ///
  /// Throws once the service is stopped: the answer would never reach anyone.
  /// Throws [NotifyFinalStatusUnknownException] when the notification is
  /// still queued at the last ask.
  Future<String> _getFinalNotificationStatus(String notificationId) async {
    String status = '';
    var asks = 0;
    var last = false;
    final waited = startClock();
    while (status.isEmpty || status == 'data:queued') {
      if (isStopped) {
        throw AtClientException(
            error_codes['AtClientException'],
            'Stopped before notification $notificationId reached a final '
            'status');
      }
      final left = finalStatusWaitLimit - waited();
      // NOTE: the stop is tested before the pause is worked out, so a pause
      // shortened to the time left is never followed by another ask.
      if (last || left <= Duration.zero) {
        throw NotifyFinalStatusUnknownException(
            'The final status of notification $notificationId was not known '
            'within 5 minutes; it may still be delivered');
      }
      final pause = statusPause(asks);
      last = pause >= left;
      await _pause(last ? left : pause);
      if (isStopped) continue;
      status = await atClient.notifyStatus(notificationId);
      asks++;
    }
    return status;
  }

  @visibleForTesting
  Timer? delayedStartListeningTimer;

  @visibleForTesting
  Duration? delayedStartListeningTimerDuration;

  /// Throws [StoppedException] once this service has stopped.
  @override
  Stream<AtNotification> subscribe(
      {String? regex, bool shouldDecrypt = false}) {
    _throwIfStopped();
    logger.finer('subscribe(regex: $regex, shouldDecrypt: $shouldDecrypt');
    regex ??= emptyRegex;
    final notificationConfig = NotificationConfig()
      ..regex = regex
      ..shouldDecrypt = shouldDecrypt;

    // Temporary fix for https://github.com/atsign-foundation/at_client_sdk/issues/770
    //     (Temporary because it's a bit of a kludge, but the proper fix requires the implementation
    //      of enhancements to the monitor verb which allow for multiple subscriptions, and changes
    //      to this service and to the Monitor to make use of that enhancement.)
    // Previously we were initializing the notification service
    // before there were any 'real' subscriptions
    // and because the notification service currently starts the monitor
    // without any regex, the monitor immediately starts to stream all notifications
    //
    // As a result, if there is even a very short delay between when the notification service
    // is created and when the app calls 'subscribe', then the app will 'miss'
    // those notifications.
    //
    // So - for now, if the subscription is 'statsNotification', then we will delay
    // initialization of the service until when the app does a real 'subscribe' call.
    //
    // Normally, the app code will call subscribe which will
    // start the monitor, and SyncService will start receiving statsNotifications.
    // However, if the app isn't explicitly calling 'sync', and hasn't called subscribe(),
    // then there will be a delay of 30 seconds before the monitor is started, the first
    // statsNotification message is received, and a sync request is queued.
    // In order to compensate for that, the SyncServiceImpl itself now queues a sync request
    // when it is initialized.
    //
    // Additionally, in order to give application code full control over the
    // lifecycle of the notifications listener, we will only start the monitor
    // for subscriptions when AtClientPreference.monitorAutoStart is true,
    // which it is by default (legacy behaviour). This gives application code
    // much better clear control over the notification listening lifecycle.
    if (atClient.getPreferences()?.monitorAutoStart == true) {
      if (regex == 'statsNotification') {
        delayedStartListeningTimerDuration ??= Duration(seconds: 30);
        delayedStartListeningTimer?.cancel();
        delayedStartListeningTimer =
            Timer(delayedStartListeningTimerDuration!, () {
          if (!isStopped) startListening();
        });
      } else {
        startListening();
      }
    }
    return _SubscriptionStream(this, notificationConfig);
  }

  /// Starts one listener on a [subscribe] stream, with a controller of its own
  /// that is held until the listener cancels.
  StreamSubscription<AtNotification> _listen(
      NotificationConfig config, void Function(AtNotification)? onData,
      {Function? onError, void Function()? onDone, bool? cancelOnError}) {
    final controller = StreamController<AtNotification>();
    if (isStopped) {
      controller.close();
    } else {
      _subscriptions[controller] = config;
      controller.onCancel = () => _release(controller);
    }
    return controller.stream.listen(onData,
        onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  }

  /// Releases [controller]'s subscription, with every notification parked
  /// for it, once its listener has cancelled.
  void _release(StreamController<AtNotification> controller) {
    if (_subscriptions.remove(controller) == null) return;
    final released = <_ParkedNotification>[];
    _parked.removeWhere((_, entries) {
      entries.removeWhere((parked) {
        if (!identical(parked.controller, controller)) return false;
        released.add(parked);
        return true;
      });
      return entries.isEmpty;
    });
    released.forEach(_dropReleased);
  }

  /// Reports [parked] as dropped because the listener it waits to reach has
  /// cancelled.
  void _dropReleased(_ParkedNotification parked) => _drop(
      parked.notification.key,
      'Dropping parked notification ${parked.notification.key} for a '
      'subscription to "${parked.config.regex}": its listener cancelled '
      'before it could be delivered');

  @override
  Future<NotificationResult> getStatus(String notificationId) async {
    var status = await atClient.notifyStatus(notificationId);
    var atResponse = DefaultResponseParser().parse(status);
    NotificationResult notificationResult;
    // If the Notification Response is error, set the notification status to undelivered
    if (atResponse.isError) {
      return NotificationResult()
        ..notificationID = notificationId
        ..notificationStatusEnum = NotificationStatusEnum.undelivered
        ..atClientException = AtClientException(
            atResponse.errorCode, atResponse.errorDescription);
    }

    notificationResult = NotificationResult()
      ..notificationID = notificationId
      ..notificationStatusEnum =
          _getNotificationStatusEnum(atResponse.response);
    return notificationResult;
  }

  /// Returns the NotificationStatusEnum for the given string of notificationStatus
  NotificationStatusEnum _getNotificationStatusEnum(String notificationStatus) {
    switch (notificationStatus.toLowerCase()) {
      case 'delivered':
        return NotificationStatusEnum.delivered;
      case 'undelivered':
        return NotificationStatusEnum.undelivered;
      default:
        return NotificationStatusEnum.undelivered;
    }
  }

  ///Not a part of API. Exposed for unit test
  @visibleForTesting
  int getStreamListenersCount() {
    return _subscriptions.length;
  }

  @override
  Future<AtNotification> fetch(String notificationId) async {
    var notifyFetchVerbBuilder = NotifyFetchVerbBuilder()
      ..notificationId = notificationId;
    String? atNotificationStr;
    try {
      atNotificationStr = await atClient
          .getRemoteSecondary()
          ?.executeVerb(notifyFetchVerbBuilder);
    } on AtException catch (e) {
      throw AtExceptionManager.createException(e);
    }
    if (atNotificationStr == null) {
      throw AtClientException.message('Failed to fetch the notification id',
          intent: Intent.remoteVerbExecution,
          exceptionScenario: ExceptionScenario.remoteVerbExecutionFailed);
    }
    AtResponse atResponse = DefaultResponseParser().parse(atNotificationStr);
    var atNotificationMap = jsonDecode(atResponse.response);
    if (atNotificationMap['notificationStatus'] ==
        at_persistence_secondary_server.NotificationStatus.expired.toString()) {
      return AtNotification.empty()
        ..id = atNotificationMap['id']
        ..status = atNotificationMap['notificationStatus'];
    }
    return AtNotification.empty()
      ..id = atNotificationMap['id']
      ..key = atNotificationMap['notification']
      ..from = atNotificationMap['fromAtSign']
      ..to = atNotificationMap['toAtSign']
      ..epochMillis = DateTime.parse(atNotificationMap['notificationDateTime'])
          .millisecondsSinceEpoch
      ..status = atNotificationMap['notificationStatus']
      ..value = atNotificationMap['atValue']
      ..operation = atNotificationMap['opType']
      ..messageType = atNotificationMap['messageType']
      ..expiresAtInEpochMillis =
          DateTime.parse(atNotificationMap['expiresAt']).millisecondsSinceEpoch;
  }

  /// Throws [StoppedException] once this service has stopped.
  @override
  void startListening() {
    _throwIfStopped();
    if (monitor.targetState == NotificationListenerState.listening) {
      logger.info('startListening() called, but already targeting listening');
      return;
    }
    logger.finer('startListening(): starting notification listener');
    monitor.start();
  }

  @override
  void stopListening() {
    if (delayedStartListeningTimer != null) {
      delayedStartListeningTimer!.cancel();
      delayedStartListeningTimer = null;
    }
    if (monitor.targetState == NotificationListenerState.notConnected) {
      logger.info('stopListening() called, but'
          ' target state is already ${monitor.targetState}');
      return;
    }

    logger.info('stopListening() called: stopping notification listener');
    monitor.stop();
  }

  @override
  NotificationListenerState get currentListenerState => monitor.currentState;

  @override
  NotificationListenerState get targetListenerState => monitor.targetState;

  @override
  DateTime? get lastReceipt => _lastReceipt;

  @override
  Stream<NotificationListenerState> get currentListenerStateStream =>
      monitor.currentStateStream;
}

/// A [NotificationServiceImpl.subscribe] stream: each listener is a
/// subscription of its own, and two streams asking one service for the same
/// regex and decryption compare equal, so a caller that subscribes again on
/// every rebuild keeps the subscription it has.
class _SubscriptionStream extends Stream<AtNotification> {
  _SubscriptionStream(this._service, this._config);

  final NotificationServiceImpl _service;
  final NotificationConfig _config;

  @override
  bool get isBroadcast => true;

  @override
  StreamSubscription<AtNotification> listen(
          void Function(AtNotification event)? onData,
          {Function? onError,
          void Function()? onDone,
          bool? cancelOnError}) =>
      _service._listen(_config, onData,
          onError: onError, onDone: onDone, cancelOnError: cancelOnError);

  @override
  bool operator ==(Object other) =>
      other is _SubscriptionStream &&
      identical(other._service, _service) &&
      other._config.regex == _config.regex &&
      other._config.shouldDecrypt == _config.shouldDecrypt;

  @override
  int get hashCode => Object.hash(
      identityHashCode(_service), _config.regex, _config.shouldDecrypt);
}

/// One notification held back, with everything needed to deliver it later.
///
/// Holds the subscriber's [StreamController] rather than looking one up at
/// re-drive time, so a value cannot be handed to a controller other than the
/// one its subscriber registered.
class _ParkedNotification {
  final AtNotification notification;
  final NotificationConfig config;
  final StreamController controller;
  final DateTime parkedAt;

  _ParkedNotification(
      this.notification, this.config, this.controller, this.parkedAt);
}
