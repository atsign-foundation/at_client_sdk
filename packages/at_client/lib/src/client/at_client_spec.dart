import 'dart:async';
import 'package:at_client/src/client/at_reachability.dart';

import 'package:at_auth/at_auth.dart' show AtKeysIo;
import 'package:at_client/src/client/data_event.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_client/src/client/request_options.dart';
import 'package:at_client/src/lifecycle/at_connection.dart';
import 'package:at_client/src/preference/at_client_preference.dart';
import 'package:at_client/src/service/enrollment_service.dart';
import 'package:at_client/src/service/notification_service.dart';
import 'package:at_client/src/service/sync_service.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_client/src/collections/collections.dart';
import 'package:at_client/src/response/response.dart';
import 'package:at_client/src/service/encryption_service.dart';

/// Interface for a client application that can communicate with a secondary server.
abstract class AtClient {
  /// The connection this client sends verbs to its atServer on.
  ///
  /// You should not use this. If you have to, because nothing else does what
  /// you need, please file a feature request at
  /// https://github.com/atsign-foundation/at_client_sdk/issues so that there
  /// is an alternative.
  RemoteSecondary? getRemoteSecondary();

  /// The local store this client reads and writes first.
  ///
  /// You should not use this. If you have to, because nothing else does what
  /// you need, please file a feature request at
  /// https://github.com/atsign-foundation/at_client_sdk/issues so that there
  /// is an alternative.
  LocalSecondary? getLocalSecondary();

  /// Stream of [DataEvent]s — `DataUpdated` for every successful local
  /// keystore mutation that passes through the update path,
  /// `DataDeleted` for every successful one that passes through the
  /// delete path. Subscribers see local app writes AND sync-applied
  /// remote changes via a single uniform stream. Internal-bookkeeping
  /// writes (e.g. `putValue`) intentionally do NOT emit — see the
  /// [DataEvent] dartdoc. A write to local storage that leaves a record not
  /// yet available emits no `DataUpdated` then. This client's own such write
  /// schedules one for the record's start; a sync pull of a record not already
  /// in view does not, so it is on time only if a data event, another such
  /// write, another record's start or a restart comes before its start. A start
  /// that passes before its timer is set, or during a check for newly available
  /// records, is announced when the timer next fires, or never if the client
  /// stops first. After a device sleep on a platform whose timers do not count
  /// time asleep, or a clock set forward, an announcement can be late by up to
  /// that time.
  ///
  /// Async (microtask-scheduled) by default; pair with
  /// [pendingEmissions] when caller-side semantics need "all events
  /// for my write have been delivered to listeners".
  Stream<DataEvent> get dataEvents;

  /// Resolves once every event currently in-flight on [dataEvents]
  /// has been delivered to all listeners. Useful for callers that
  /// just performed a write and want to observe the resulting event
  /// before continuing — `await atClient.pendingEmissions` gives
  /// "watch streams up-to-date" semantics without sync-emission's
  /// re-entrancy / listener-stalls-writer hazards.
  ///
  /// Returns `Future.value()` immediately when there are no in-flight
  /// emits.
  Future<void> get pendingEmissions;

  /// Waits until other atSigns can seal data to [namespace] for this atSign,
  /// doing whatever is missing, and reports what happened.
  ///
  /// Sending and receiving are not symmetric: sending needs the recipient's
  /// published key, while receiving needs this atSign's own key published by a
  /// startup step that is not awaited, so a process can finish its work and
  /// exit while peers still see no published key for it. This is for the
  /// caller that must not exit until it is reachable; nothing calls it for
  /// you, and it is idempotent and cheap when there is nothing to do.
  ///
  /// A concurrent call in this process, or this client's own PQ startup,
  /// waits for a mint already in flight and adopts what it published. Another
  /// process that is minting, of this enrollment or another, holds the mint
  /// lock: a call that meets it mints nothing and answers
  /// [AtReachability.failed] while nothing is published, and a process that
  /// stopped before publishing leaves the lock held until its ttl runs out.
  ///
  /// Answers rather than throws for the three cases that are configuration and
  /// not failure — a posture that does not seed, a namespace this enrollment
  /// cannot hold a key for, and an enrollment carrying no key package. Read
  /// [AtReachabilityResult.isReachable] rather than comparing the outcome, and
  /// [AtReachabilityResult.holdsPrivate] for whether this client can also open
  /// what peers seal there, and what it writes there to its own atSign.
  ///
  /// Nothing is left in flight when this returns [AtReachability.published]:
  /// the private half is conveyed to this atSign's other enrollments before the
  /// advertisement is written, and the advertisement is an awaited remote write
  /// rather than a local-first put, so a peer's `plookup` finds it on return.
  /// An enrollment the conveyance cannot reach is logged rather than fatal; it
  /// asks for the private at its next start, or at the first read that misses
  /// it.
  ///
  /// [timeout] bounds the whole operation, which may take several round
  /// trips. On [AtReachability.timedOut] nothing is known about whether the
  /// work eventually lands.
  Future<AtReachabilityResult> ensureReachable(String namespace,
      {Duration timeout = const Duration(seconds: 30)});

  /// The client's key source (`package:at_auth`), given at construction
  /// through `AtClientImpl.create(atKeysIo:)`, which requires one.
  /// Providers are handed it as `CryptoContext.atKeysIo`.
  AtKeysIo? get atKeysIo;

  /// Enrollment id for apkam enrolled clients
  set enrollmentId(String? enrollmentId);

  String? get enrollmentId;

  set syncService(SyncService syncService);

  SyncService get syncService;

  set notificationService(NotificationService notificationService);

  NotificationService get notificationService;

  set enrollmentService(EnrollmentService? enrollmentService);

  EnrollmentService? get enrollmentService;

  /// Sets the preferences this client reads, such as its namespace and its
  /// post-quantum posture. A client below its posture floor is raised to it
  /// again, on its own copy of [preference].
  void setPreferences(AtClientPreference preference);

  /// The preferences this client runs on. A client raised to its posture
  /// floor runs on its own copy of the preference it was given, so a setting
  /// changes through this or [setPreferences], not through that object.
  AtClientPreference? getPreferences();

  /// Whether [stop] has run.
  ///
  /// Once true, this instance's background services — the keystore-event
  /// timers, the data-event stream, the sync and notification services and
  /// the connection — are torn down, it holds no storage, and it cannot be
  /// restarted: the atSign is opened again with `Atsign.open`, which builds
  /// a new client.
  bool get isStopped;

  /// Whether this client has reached its atServer: online, offline or
  /// refused, as a current value and a stream of changes, with a way to try
  /// again now.
  AtConnection get connection;

  /// Stops everything this client runs: the keystore-event timers, the
  /// data-event stream, the sync and notification services and the
  /// connection, whose state ends as `offline(stopped)`. Every connection the
  /// client opened is closed by the time this returns, the monitor's and
  /// sync's included, and so is one it was handed. The client's claim on its
  /// storage is released; storage built with `closedByClient: true` is
  /// closed, while storage the caller supplied otherwise stays open for the
  /// caller to close.
  ///
  /// Does not drain: work in flight is not awaited, and fails with
  /// [StoppedException] where the stop cut it off. A sync round is abandoned
  /// at its next step, and what it had not pushed stays queued for the next
  /// client on this store. An app that wants its writes on the atServer first
  /// waits until `syncService.isInSync()` answers true.
  ///
  /// After this, a read or write of local storage throws [StoppedException],
  /// and the services are gone: reading one throws [StoppedException] too.
  ///
  /// A stopped client cannot be restarted, and the atSign can be opened
  /// again at once: the refusal of a second live client for the same
  /// principal or storage ends with this call.
  Future<void> stop();

  /// Updates value of [AtKey.key] is if it is already present. Otherwise creates a new key. Set [AtKey.sharedWith] if the key
  /// has to be shared with another atSign. Set [AtKey.metadata.isBinary] if you are updating binary value e.g image,file.
  /// By default namespace that is used to create the [AtClient] instance will be appended to the key. phone@alice will be saved as
  /// phone.persona@alice where 'persona' is the namespace. If you want to save by ignoring the namespace set [AtKey.metadata.namespaceAware]
  /// to false.
  /// Additional metadata can be set using [AtKey.metadata]
  ///
  /// A put states the times the metadata names, and leaves its `ttl`, `ttb`,
  /// `expiresAt` and `availableAt` as they were. An `expiresAt` or
  /// `availableAt` decides over the `ttl` or `ttb` beside it, which is worked
  /// out from it, so a key that was read keeps its start and its expiry: move
  /// the start with [Metadata.availableFrom], and change the expiry with
  /// [Metadata.expireAt] or remove it with [Metadata.neverExpire]. A `ttl` or
  /// `ttb` alone is counted from the call, a `ttl` from the start the put names
  /// when that is later. A `ttl` alone over a record still waiting to become
  /// available counts from the call too, so that record may never be readable.
  /// `updatedAt` is the time of the call, whatever the metadata holds. These
  /// times come from the device's clock, so a device with a wrong clock states
  /// wrong times, and a lifetime shorter than the clock's error can arrive
  /// expired. A put whose `expiresAt` has passed or is not after the start it
  /// names, or that states a time after the year 9999 or a `ttl` or `ttb`
  /// ending after it, is refused with an [AtKeyException] and nothing is
  /// written.
  ///
  /// [putRequestOptions] allows additional options to be provided. See [PutRequestOptions]
  ///
  /// From at_client v3.0.55 lowercase will be enforced on all AtKey types
  /// AtKeys will now be actively converted to lowercase in at_client
  /// The values(AtValue) will however continue to be case-sensitive
  /// ```
  /// update:phone@alice +1 999 9999
  ///   var key = AtKey()..key='phone'
  ///   put(key,'+1 999 9999');
  /// update:public:phone@alice +1 999 9999
  ///   var metaData = Metadata()..isPublic=true;
  ///   var key = AtKey()..key='phone'
  ///             ..metadata=metaData
  ///   put(key,'+1 999 9999');
  /// update:@bob:phone@alice +1 999 9999
  ///   var metaData = Metadata()..sharedWith='@bob';
  ///    var key = AtKey()..key='phone'
  ///                   ..metadata=metaData
  ///   put(key,'+1 999 9999');
  /// update:@alice:phone.persona@alice +1 999 9999
  ///   var key = AtKey()..key='phone'
  ///             ..sharedWith='@alice'
  ///   put(key, '+1 999 9999');
  /// update:@alice:phone@alice +1 999 9999
  ///   var metaData = Metadata()..namespaceAware=false
  ///   var key = AtKey()..key='phone'
  ///            sharedWith='@alice'
  ///   put(key, '+1 999 9999');
  /// update:@bob:phone.persona@alice +1 999 9999
  ///   var key = AtKey()..key='phone'
  ///             sharedWith='@bob'
  ///    put(key, '+1 999 9999');
  /// ```
  /// Throws [AtValueException] if invalid value type is found
  ///
  /// Throws [AtKeyException] if invalid key or metadata is found
  ///
  /// Throws [AtEncryptionException] if encryption process fails
  ///
  /// Throws [SelfKeyNotFoundException] if self encryption key is not found
  ///
  /// Throws [AtPrivateKeyNotFoundException] if encryption private key is not found
  ///
  /// Throws [AtPublicKeyNotFoundException] if encryption public key is not found
  ///
  /// At `PqPosture.pqActive`, a put made right after the client opens, before
  /// its start-up has published the namespace key the value is sealed to,
  /// waits for that key, at most 30 seconds, and then throws
  /// `NamespaceKeyUnavailableException` naming it if it is still not
  /// published. Start-up publishes that key only after its earlier steps
  /// finish, so the 30 seconds cover those too. Stopping the client ends the
  /// wait with [StoppedException].
  Future<bool> put(AtKey key, dynamic value,
      {PutRequestOptions? putRequestOptions});

  /// Used to store the textual data into the keystore.
  /// Updates value of [AtKey.key] is if it is already present. Otherwise creates a new key. Set [AtKey.sharedWith] if the key
  /// has to be shared with another atSign.
  /// By default namespace that is used to create the [AtClient] instance will be appended to the key. phone@alice will be saved as
  /// phone.persona@alice where 'persona' is the namespace.
  ///
  /// [putRequestOptions] allows additional options to be provided. See [PutRequestOptions]
  ///
  /// From at_client v3.0.55 lowercase will be enforced on all AtKey types
  /// The values(AtValue) will however continue to be case-sensitive
  /// ```
  /// update:phone@alice +1 999 9999
  ///   var key = AtKey.self('phone', namespace: 'wavi').build();
  ///   putText(key,'+1 999 9999');
  /// update:public:phone@alice +1 999 9999
  ///   var key = AtKey.public('location', namespace: 'wavi').build();
  ///   put(key,'+1 999 9999');
  /// update:@bob:phone@alice +1 999 9999
  ///    var key = (AtKey.shared('phone', namespace: 'wavi')
  ///             ..sharedWith('@bob'))
  ///           .build();
  ///   put(key,'+1 999 9999');
  /// update:@alice:phone.persona@alice +1 999 9999
  ///   var key = AtKey()..key='phone'
  ///             ..sharedWith='@alice'
  ///   put(key, '+1 999 9999');
  /// update:@alice:phone@alice +1 999 9999
  ///   var metaData = Metadata()..namespaceAware=false
  ///   var key = AtKey()..key='phone'
  ///            sharedWith='@alice'
  ///   put(key, '+1 999 9999');
  /// update:@bob:phone.persona@alice +1 999 9999
  ///   var key = AtKey()..key='phone'
  ///             sharedWith='@bob'
  ///    put(key, '+1 999 9999');
  /// ```
  Future<AtResponse> putText(AtKey atKey, String value,
      {PutRequestOptions? putRequestOptions});

  /// Used when storing binary data - e.g. images, files etc.
  /// See also [AtClient.put] and [AtClient.putText]
  Future<AtResponse> putBinary(AtKey atKey, List<int> value,
      {PutRequestOptions? putRequestOptions});

  /// Writes [key]'s metadata without its value, creating a key with no value
  /// when there is none. Unlike [put], it fills in neither [AtKey.sharedBy]
  /// nor the namespace.
  ///
  /// **[key] must be the one [get] or [put] filled in for this record.** Its
  /// metadata replaces the stored metadata, including the fields that say how
  /// the value is encrypted, so an [AtKey] built afresh and written over an
  /// encrypted record leaves its value unreadable. [get] fills nothing in for
  /// a record that is not yet available, or has expired.
  ///
  /// The times are stated as [put] states them: an `expiresAt` or
  /// `availableAt` decides over the `ttl` or `ttb` beside it, so a key that was
  /// read keeps its start and its expiry, and `updatedAt` is the time of the
  /// call. These times come from the device's clock, so a device with a wrong
  /// clock states wrong times. A key whose `expiresAt` has passed or is not
  /// after the start it names, or that states a time after the year 9999 or a
  /// `ttl` or `ttb` ending after it, is refused with an [AtKeyException] and
  /// nothing is written.
  ///
  /// ```dart
  /// final key = AtKey()
  ///   ..key = 'phone'
  ///   ..namespace = 'wavi'
  ///   ..sharedBy = '@alice';
  /// await atClient.get(key); // fills in key.metadata
  /// key.metadata.expireAt(DateTime.now().add(Duration(minutes: 1)));
  /// await atClient.putMeta(key);
  /// ```
  ///
  /// A need to update part of a record's metadata will get an API designed
  /// for that purpose.
  @Deprecated('Use put, which writes a value and its metadata together. '
      'Removed in at_client 5.0.0.')
  Future<bool> putMeta(AtKey key, {PutRequestOptions? putRequestOptions});

  /// Gets the value of [key]. An uncached key another Atsign owns is always
  /// looked up on the atServer; any other key is read where
  /// [getRequestOptions] and [AtClientPreference.remoteLocalPref] route it, as
  /// [getMeta] describes: local storage by default.
  /// If the key was stored with public access, set [AtKey.metadata.isPublic] to true. If the key was shared with another atSign set [AtKey.sharedWith]
  ///
  /// ```
  /// e.g alice is current atsign
  /// llookup:phone@alice
  ///   var atKey = AtKey()..key='phone'
  ///   get(atKey);
  /// llookup:public:phone@alice
  ///   var metaData = Metadata()..isPublic=true;
  ///   var atKey = AtKey()..key='phone'
  ///             ..metadata=metaData
  ///   get(atKey);
  /// lookup:phone@bob
  ///   var metaData = Metadata()..sharedWith='@bob';
  ///   var key = AtKey()..key='phone'
  ///                   ..metadata=metaData
  ///   get(key);
  /// llookup:@alice:phone.persona@alice
  ///   var key = AtKey()..key='phone'
  ///             ..sharedWith='@alice'
  ///   get(key);
  /// llookup:@alice:phone@alice
  ///   var metaData = Metadata()..namespaceAware=false
  ///   var key = AtKey()..key='phone'
  ///             ..sharedWith='@alice'
  ///   get(key);
  ///
  /// plookup public phone number of @bob
  /// plookup:phone@bob
  /// var metadata = Metadata()..isPublic=true;
  /// var publicPhoneKey = AtKey()..key = 'phone'
  ///                             ..sharedBy = '@bob'
  ///                             ..metadata = metadata;
  ///  get(publicPhoneKey);
  ///
  /// @alice : update:@bob:phone.personal@alice
  /// @bob   : lookup:phone.persona@alice
  ///   var key = AtKey()..key='phone'
  ///             ..sharedBy='@bob';
  ///   get(key);
  ///
  /// lookup:public:phone@alice
  ///   var metaData = Metadata()..isPublic=true
  ///                   ..namespaceAware='false'
  ///   var key = AtKey()..key='phone'
  ///             ..metadata=metaData
  ///   get(key);
  /// ```
  /// Throws [AtKeyException] for the invalid key formed
  ///
  /// Throws [AtDecryptionException] if fails to decrypt the value
  ///
  /// Throws [AtPrivateKeyNotFoundException] if the encryption private key is not found to decrypt the value
  ///
  /// Throws [AtPublicKeyChangeException] if the encryption public key used encrypt the value
  /// is different from the current encryption public key(at the time of decryption)
  ///
  /// Throws [SharedKeyNotFoundException] if the shared key to decrypt the value is not found
  ///
  /// Throws [SelfKeyNotFoundException] if the self encryption key is not found.
  ///
  /// Throws [AtClientException] if the cloud secondary is invalid or not reachable
  ///
  Future<AtValue> get(AtKey key, {GetRequestOptions? getRequestOptions});

  /// Gets the metadata of [key] without its value: nothing is decrypted, so a
  /// record this client cannot open still answers.
  ///
  /// [getRequestOptions] chooses where the lookup goes, as it does for [get]:
  /// [GetRequestOptions.useRemoteAtServer] set to true asks the atServer, set
  /// to false asks local storage, and left unset follows
  /// [AtClientPreference.remoteLocalPref]. An uncached key another Atsign owns
  /// is always looked up on the atServer, and [GetRequestOptions.bypassCache]
  /// skips the atServer's cached copy of it; a `local:` key is always read
  /// from local storage.
  ///
  /// Returns null when the record is held but not visible now: not yet
  /// available, or expired and not yet removed.
  ///
  /// Throws [AtKeyNotFoundException] when no record is held under [key],
  /// [AtKeyException] for an invalid [key], [AtClientException] when the lookup
  /// fails any other way, including an answer that is not metadata, and
  /// [StoppedException] after [stop].
  /// ```
  /// e.g alice is current atsign
  /// llookup:meta:phone@alice
  ///   var atKey = AtKey()..key='phone'
  ///   getMeta(atKey);
  /// llookup:meta:public:phone@alice
  ///   var metaData = Metadata()..isPublic=true;
  ///   var atKey = AtKey()..key='phone'
  ///             ..metadata=metaData
  ///   getMeta(atKey);
  /// lookup:meta:phone@bob
  ///   var atKey = AtKey()..key='phone'
  ///                   ..sharedBy='@bob'
  ///   getMeta(atKey);
  /// plookup:meta:phone@bob
  ///   var metaData = Metadata()..isPublic=true;
  ///   var atKey = AtKey()..key='phone'
  ///                   ..sharedBy='@bob'
  ///                   ..metadata=metaData
  ///   getMeta(atKey);
  ///
  /// ```
  Future<Metadata?> getMeta(AtKey key, {GetRequestOptions? getRequestOptions});

  /// Deletes [key] from local storage, and sync later pushes the removal to
  /// the atServer; [DeleteRequestOptions.useRemoteAtServer] sends it to the
  /// atServer directly, as a `remoteOnly` preference does when it is unset.
  /// A `local:` key is only ever deleted from local storage.
  /// By default namespace that is used to create the [AtClient] instance will be appended to the key. phone@alice translates to
  /// phone.persona@alice where 'persona' is the namespace. If you want to ignoring the namespace set [AtKey.metadata.namespaceAware]
  /// to false.
  ///
  /// [deleteRequestOptions] allows additional options to be provided. See [DeleteRequestOptions]
  /// ```
  /// e.g alice is current atsign
  /// delete:phone@alice
  ///   var metaData = Metadata()..namespaceAware=false
  ///   var key = AtKey()..key='phone'
  ///             ..metadata=metaData
  ///   delete(key);
  /// delete:@bob:phone@alice
  ///   var metaData = Metadata()..namespaceAware=false
  ///   var key = AtKey()..key='phone'
  ///             ..sharedWith='@bob'
  ///             ..metadata=metaData
  ///   delete(key);
  /// delete:public:phone.persona@alice
  ///   var metaData = Metadata()..isPublic=true
  ///                   ..namespaceAware=true
  ///   var key = AtKey()..key='phone'
  ///              ..metadata=metaData
  /// delete:@alice:phone.persona@alice
  ///   var key = AtKey()..key='phone'
  ///             ..sharedWith='@alice'
  ///   delete(key);
  /// delete:@alice:phone@alice
  ///   var metaData = Metadata()..namespaceAware=false
  ///   var key = AtKey()..key = 'phone'
  ///             ..sharedWith='@alice'
  ///             ..metadata=metaData
  ///   delete(key);
  /// delete:@bob:phone.persona@alice
  ///   var key = AtKey()..key = 'phone'
  ///             ..sharedWith='@bob'
  ///   delete(key);
  ///
  /// delete:public:phone@alice
  ///   var metaData = Metadata()..namespaceAware=false
  ///                  ..isPublic=true
  ///   var key = AtKey()..key = 'phone'
  ///             ..metadata = metaData
  ///   delete(key);
  ///```
  Future<bool> delete(AtKey key, {DeleteRequestOptions? deleteRequestOptions});

  /// Does a key exist
  Future<bool> keyExists(AtKey key, bool? useRemoteAtServer);

  /// Get all the keys stored in user's secondary in [AtKey] format. If [regex] is specified only matching keys are returned.
  /// If [sharedBy] is specified, then gets the keys from [sharedBy] user shared with current atClient user.
  /// If [sharedWith] is specified, then gets the keys shared to [sharedWith] user from the current atClient user.
  /// [sharedWith] is an exact match on the recipient, read as an Atsign (`bob`
  /// is `@bob`); non-empty text that is not one lists nothing. Keys other
  /// Atsigns shared with this client are listed with [sharedBy], not
  /// [sharedWith]. When both are given and [sharedBy] names
  /// another Atsign, every key is listed if [sharedWith] is this client's
  /// Atsign and none otherwise. A [sharedBy] that is empty or not an Atsign
  /// is sent to the atServer as given, and [sharedWith] is then not applied.
  /// The scan reads the atServer when [useRemoteAtServer] is true and local
  /// storage when it is false; `AtClientImpl` reads an omitted one as unset
  /// and follows [AtClientPreference.remoteLocalPref]. With [sharedBy],
  /// nothing is read from the device; a listing known to be empty makes no
  /// scan and does not check [regex].
  /// ```
  /// e.g alice is the current atsign
  ///  scan
  ///   getKeys();
  ///  scan .persona
  ///   getKeys(regex:'.persona');
  ///  scan:@bob
  ///   getKeys(sharedBy:'@bob');
  ///```
  Future<List<AtKey>> getAtKeys({
    String? regex,
    String? sharedBy,
    String? sharedWith,
    bool showHiddenKeys = false,
    bool useRemoteAtServer = false,
  });

  /// Get all the keys stored in user's secondary in string format. If [regex] is specified only matching keys are returned.
  /// If [sharedBy] is specified, then gets the keys from [sharedBy] user shared with current atClient user.
  /// If [sharedWith] is specified, then gets the keys shared to [sharedWith] user from the current atClient user.
  /// [sharedWith] is an exact match on the recipient, read as an Atsign (`bob`
  /// is `@bob`); non-empty text that is not one lists nothing. Keys other
  /// Atsigns shared with this client are listed with [sharedBy], not
  /// [sharedWith]. When both are given and [sharedBy] names
  /// another Atsign, every key is listed if [sharedWith] is this client's
  /// Atsign and none otherwise. A [sharedBy] that is empty or not an Atsign
  /// is sent to the atServer as given, and [sharedWith] is then not applied.
  /// The scan reads the atServer when [useRemoteAtServer] is true and local
  /// storage when it is false; `AtClientImpl` reads an omitted one as unset
  /// and follows [AtClientPreference.remoteLocalPref]. With [sharedBy],
  /// nothing is read from the device; a listing known to be empty makes no
  /// scan and does not check [regex].
  /// ```
  /// e.g alice is the current atsign
  ///  scan
  ///   getKeys();
  ///  scan .persona
  ///   getKeys(regex:'.persona');
  ///  scan:@bob
  ///   getKeys(sharedBy:'@bob');
  ///```
  Future<List<String>> getKeys({
    String? regex,
    String? sharedBy,
    String? sharedWith,
    bool showHiddenKeys = false,
    bool useRemoteAtServer = false,
  });

  ///Returns the status of the notification
  ///```
  ///notify:status:75037ac4-6a15-43cc-ba66-e621bb2a6366
  ///
  /// var atKey = AtKey()..key = 'phone'
  ///                    ..sharedWith = '@alice'
  ///                    ..sharedBy = '@bob';
  /// Send the notification
  /// var result = await atClient.notificationService.notify(
  ///     NotificationParams.forUpdate(atKey, value: '+1 987 986 2233'));
  ///  Get the status for its id
  ///   notifyStatus(result.notificationID);
  ///
  ///```
  Future<String> notifyStatus(String notificationId);

  ///Returns the list of received notifications of an atsign, Optionally, notifications can be filtered on from date, to date and regular expression
  ///```
  ///e.g alice is the current atsign
  ///  Get all the notifications
  ///  notify:list
  ///    notifyList();
  ///
  ///  Get notification starting from 2021-01-28 to 2021-01-29
  ///  notify:list:2021-01-28:2021-01-29
  ///     notifyList(fromDate: 2021-01-28, toDate: 2021-01-29);
  ///
  ///  Get notifications list which matches with the regex 'phone'
  ///  notify:list:phone
  ///     notifyList(regex: phone);
  ///
  ///  Get notification starting from 2021-01-28 to 2021-01-29 and
  ///         matches with the regex 'phone'
  ///  notify:list:2021-01-28:2021-01-29:phone
  ///     notifyList(fromDate: 2021-01-28, toDate: 2021-01-29, regex: phone);
  ///```
  Future<String> notifyList({String? fromDate, String? toDate, String? regex});

  static const defaultSppExpiry = Duration(minutes: 5);

  /// Sets a Semi Permanent Passcode (SPP) in the secondary server
  /// key-store. An SPP is a 6-character alphanumeric code used when
  /// submitting an enrollment request. Only connections with access
  /// to the "__manage" namespace are allowed to set an SPP.
  ///
  /// [expiry] caps how long the SPP is valid; defaults to
  /// [defaultSppExpiry] (5 minutes) when omitted, with a warning
  /// logged. Pass an explicit duration to opt into a different TTL.
  ///
  /// Returns an [AtResponse] whose `response` field is "ok" on
  /// success.
  ///
  /// Throws [InvalidPinException] when [otp] is not 6 alphanumeric
  /// characters.
  ///
  /// Throws [AtClientException] when the enrollmentId does not exist
  /// or does not have access to the "__manage" namespace.
  ///
  /// ```dart
  /// AtResponse sppResponse = await atClient.setSPP('ABC123');
  /// ```
  Future<AtResponse> setSPP(String otp, {Duration? expiry});

  /// Returns an OTP (One-Time Password) from the secondary server.
  ///
  ///
  /// Example usage:
  /// ```dart
  /// AtResponse otpResponse = await atClient.getOTP();
  /// ```
  ///
  Future<AtResponse> getOTP();

  /// Note - this method name is misleading as 'current' implies the atSign
  /// could change - but an AtClient should only ever have one atSign.
  String? getCurrentAtSign();

  Atsign get atSign;

  EncryptionService? get encryptionService;

  /// Returns an [AtCollection] of [CItem]s for the given [namespace].
  ///
  /// [namespace] **MUST be fully qualified**. For example:
  /// - if your application namespace is "app_1.my_apps"
  /// - and the collection name is "tasks"
  /// - then the fully qualified namespace is `"tasks.app_1.my_apps"`.
  ///
  /// The application namespace configured on [AtClientPreference] is
  /// **NOT** appended automatically — the caller must pass the complete
  /// namespace. Throws [ArgumentError] if [namespace] contains no dot.
  ///
  /// [defaultExpiration] is the ttl (time-to-live) for items in an
  /// AtCollection. In `draft()` and `create()`, if you do not set an
  /// `expiresAt`, the default ttl will be `now + defaultExpiration`.
  /// Once the time elapses and the item expires, the atServer hard
  /// deletes it, just like how AtKey ttls function.
  ///
  /// If [fromJson] is supplied it is registered as the factory for items
  /// of type [T] under [typeTag] (the wire-format identifier), via
  /// [AtCollection.registerFactory]. [fromJson] and [typeTag] travel
  /// together — supplying one without the other throws [ArgumentError].
  /// For polymorphic collections, omit both here and call
  /// `AtCollection.registerFactory<ConcreteType>(fromJson, typeTag: ...)`
  /// per concrete type.
  ///
  /// [typeTag] is required (whenever [fromJson] is supplied) because
  /// deriving the tag from `T.toString()` is unsafe under Dart's
  /// minifier / tree-shaker — see [AtCollection.registerFactory] for
  /// the full rationale.
  ///
  /// [writeTypeTag] stamps items this collection creates with that tag when
  /// no factory is registered for their type, without registering a
  /// [fromJson]. When [typeTag] is also set, the two must match.
  ///
  /// [namespace] is folded to lower case, as atProtocol keys are, and a
  /// client hands back the collection it already built for the same folded
  /// [namespace] and [eventSource]. While any collection of [namespace] is
  /// open, an open that would stamp a new [T] with another tag throws
  /// [ArgumentError] and caches nothing. An open stamps [typeTag], else the
  /// tag of the factory registered for [T], else [writeTypeTag], else `n/a`.
  /// The check holds on this client only: another client, session or device
  /// of the atSign does not see it. Implementers should refuse the same way.
  ///
  /// A collection's [defaultExpiration] is the lifetime every item written
  /// through it gets, and it is final once the collection is built. A reopen
  /// of the cached [namespace] and [eventSource] collection with another
  /// [defaultExpiration] throws [ArgumentError] naming `defaultExpiration` and
  /// caches nothing new, instead of handing out a collection whose items
  /// expire at a time the caller did not ask for. The same
  /// [defaultExpiration] returns the cached collection, and another
  /// [eventSource] is a separate collection with its own. Implementers should
  /// refuse the same way.
  ///
  /// [cleanupOrphansOnCreation] is ignored. Sub-items left after their parent is
  /// gone stay until they expire; [AtCollection.subCollection] says when an open
  /// sub-collection removes them.
  ///
  /// [eventSource] selects which underlying source(s) feed the
  /// collection's update / delete event streams. Defaults to
  /// [EventSource.both]. See the [EventSource] enum dartdoc for the
  /// per-value semantics.
  ///
  /// - [EventSource.data] subscribes to [AtClient.dataEvents] only.
  ///   Sees ALL local keystore mutations — including locally-driven
  ///   writes (which never generate notifications) and TTL expiry
  ///   deletions. Recommended when a real `SyncService` is running.
  /// - [EventSource.notifs] subscribes to `NotificationService` only.
  ///   Locally-driven writes that don't generate notifications are
  ///   NOT visible on the watch streams.
  /// - [EventSource.both] subscribes to both and emits events from
  ///   each as they arrive — no de-duplication.
  ///
  /// Throws [StoppedException] after [stop].
  Future<AtCollection<T>> collection<T>(
    String namespace,
    Duration defaultExpiration, {
    EventSource eventSource = EventSource.both,
    T Function(Map<String, dynamic>)? fromJson,
    String? typeTag,
    String? writeTypeTag,
    @Deprecated('Ignored: opening a collection removes nothing')
    bool cleanupOrphansOnCreation = false,
  });
}
