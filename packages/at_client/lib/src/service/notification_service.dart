import 'dart:async';

import 'package:at_client/src/response/at_notification.dart';
import 'package:at_commons/at_commons.dart';
import 'package:uuid/uuid.dart';

/// A notification [NotificationService.droppedEvents] reports as given up on:
/// its key, empty when the frame could not be parsed into one, and the reason
/// logged for it.
typedef DroppedNotification = ({String key, String reason});

abstract class NotificationService {
  /// Our atSign
  Atsign get atSign;

  /// Gives back stream of notifications from the server to the subscribing client.
  ///
  /// - Supply [regex] to stream only notifications whose keys match the regex.
  /// - When [shouldDecrypt] is true, then [AtNotification.value] is decrypted
  /// (if it was encrypted). [shouldDecrypt] defaults to false in order to
  /// preserve backwards compatibility.
  /// - Calls with the same [regex] and [shouldDecrypt] return streams that
  /// compare equal.
  /// - Each listener is a subscription of its own, with its own copy of each
  /// notification; subscriptions asking for the same decryption share one
  /// decryption of it.
  /// - A listener's subscription is held until it cancels. Any notification it
  /// was still waiting to decrypt is then reported on [droppedEvents].
  /// - A notification about a key whose name holds the key-sharing envelope
  /// marker (`.__ssenv.`, in any case) reaches only a subscription whose
  /// [regex] contains `__ssenv`, in any case; any other, one with no [regex]
  /// included, never receives it. This rule does not apply to a text message,
  /// whatever its body holds.
  /// - when [AtClientPreference.monitorAutoStart] is true, the notifications listener
  /// will be started either the first time that [subscribe] is called by the
  /// application code, or 30 seconds after creation if there have been no
  /// subscriptions.
  /// - when [AtClientPreference.monitorAutoStart] is false, the notifications listener
  /// will not be started until explicitly requested to do so by the
  /// application, via [startListening]
  Stream<AtNotification> subscribe({String? regex, bool shouldDecrypt});

  /// Every notification this service gives up on without delivering it, such
  /// as one this client cannot decrypt, with the reason it logs at `warning`.
  ///
  /// A dropped notification is otherwise indistinguishable to a subscriber
  /// from one that was never sent. Broadcast, and it does not replay.
  Stream<DroppedNotification> get droppedEvents;

  /// Stops all subscriptions on the current instance. By default
  /// will also stop listening for notifications from the atServer. If you
  /// wish to stop listening for notifications for some reason, but keep the
  /// subscriptions, then you should call [startListening].
  void stopAllSubscriptions({bool stopNotificationsListener = true});

  /// Explicitly start the notification listener. If the notification listener
  /// is already started, this should do nothing. Sets [targetListenerState] to
  /// [NotificationListenerState.listening]
  void startListening();

  /// Stop the notification listener. If the notification listener is already
  /// stopped, this should do nothing. Sets [targetListenerState] to
  /// [NotificationListenerState.notConnected]
  void stopListening();

  /// Whether the service **should be** currently listening for notifications.
  /// - [startListening] sets this to [NotificationListenerState.listening]
  /// - [stopListening] sets this to [NotificationListenerState.notConnected]
  NotificationListenerState get targetListenerState;

  /// Whether the service **is** currently listening for notifications.
  /// If network connectivity is lost or weird, the listener will detect that,
  /// and will disconnect and periodically try to reconnect until successful,
  /// or until [stopListening] has been called.
  NotificationListenerState get currentListenerState;

  /// Get an event every time the currentListenerState is set. **NB** The
  /// listener state can be set to the same value it was previously. This
  /// happens for example for every time the listener attempts to reconnect
  /// to the atServer while the network is unavailable.
  Stream<NotificationListenerState> get currentListenerStateStream;

  /// Same as `currentListenerState == NotificationListenerState.listening`
  /// as a convenience for application code
  bool get listening =>
      currentListenerState == NotificationListenerState.listening;

  /// The time at which a notification was last received. [null] if nothing
  /// has yet been received.
  DateTime? get lastReceipt;

  static const Duration defaultExpiration = Duration(minutes: 15);

  /// Send a notification to [to] named [idAndNamespace], with body (payload)
  /// [body]. Will encrypt [body] before sending if [shouldEncrypt] is true
  /// (default).
  ///
  /// [idAndNamespace] is the record's whole name below the owner: an id and
  /// the namespace it belongs to, joined by a dot. `'order42.orders.my_app'`
  /// is the id `order42` in the namespace `orders.my_app`, and lands on the
  /// wire as `@recipient:order42.orders.my_app@sender`. The split is at the
  /// **first** dot, and the namespace is what scopes the encryption key, so at
  /// least one dot is required — a value with none throws [ArgumentError].
  ///
  /// Returns the id of the notification, which can then be used when calling
  /// the [getStatus] and [fetch] functions.
  ///
  /// Notifications will disappear after [expiration] has passed; notifications
  /// are intended for inter-process communication and generally have a useful
  /// lifetime of seconds or minutes.
  ///
  /// Needs an atServer from p3.17.0; an older one refuses every notification.
  ///
  /// [body] is most usually some json encoded as a String.
  ///
  /// An [ephemeral] notification is persisted by no atServer and lives at most
  /// two minutes whatever [expiration] says, sent as a relative `ttln` which
  /// the atServer times; it cannot be combined with [cacheAtRecipient], which
  /// persists a copy at the recipient.
  ///
  /// Any other notification's expiry is sent as an absolute `eAtn`, this
  /// device's clock plus [expiration], so the atServer drops it if that clock
  /// is slow by more than [expiration]. The send still reports success: the
  /// atServer accepts it, returns an id and discards it.
  ///
  /// [sealToNamespace] is the namespace of [to]'s namespace key the body is
  /// sealed to, as `PutRequestOptions.sealToNamespace` has it, [to] being
  /// this client's own atSign included; it needs a body to encrypt.
  ///
  /// Throws as [notify] reports in its result, including an
  /// [AtClientException] when the record of the content key the body is
  /// sealed under cannot be written to the atServer first, and an
  /// [AtEncryptionException] when a rotation retired that key or this client
  /// no longer holds it; the notification is not sent.
  Future<String> send({
    required Atsign to,
    required String idAndNamespace,
    String body = '',
    bool shouldEncrypt = true,
    String? cryptoProviderId,
    String? sealToNamespace,
    Duration expiration = NotificationService.defaultExpiration,
    bool cacheAtRecipient = false,
    DateTime? recipientCacheExpiration,
    bool ephemeral = false,
  });

  /// Notifications for a key named exactly [namespace], or with one segment,
  /// such as an id, before it: for `foo.my_app`, both `@alice:foo.my_app@bob`
  /// and `@alice:12345.foo.my_app@bob`, but not a key with two or more segments
  /// before it. [namespace] is matched literally.
  ///
  /// The stream ends when the client stops, or when [stopAllSubscriptions] is
  /// called. After either, a stream first listened to gives a
  /// [StoppedException] and then ends, and calling this method throws one.
  ///
  /// [namespace] could be, for example 'foo.bar.my_application'
  /// We are setting shouldDecrypt to [true] when subscribing, so that the
  /// value in each notification is decrypted.
  ///
  /// If [acceptedSenders] is supplied, we filter out any notifications except
  /// those which were sent by one of the atSigns in [acceptedSenders]. If
  /// [acceptedSenders] is not supplied, we do not filter.
  Stream<AtNotification> subscribeFiltered({
    Set<Atsign>? acceptedSenders,
    required String namespace,
  });

  /// Sends notification to [notificationParams.atKey.sharedWith] atSign.
  ///
  /// Needs an atServer from p3.17.0; an older one refuses every notification.
  ///
  /// See [send] for the more recent, simpler way to do this.
  ///
  /// Returns [NotificationResult] when calling the method synchronously using `await`. While
  /// [waitForFinalDeliveryStatus] is true it waits for the final delivery status. It asks the atServer half a
  /// second after the send, then after pauses of 2, 3, 5, 8, 13, 20 and 30 seconds, then every 30 seconds, and
  /// for the last time 5 minutes after the send. If the notification is still queued then, the result is
  /// undelivered and its [NotificationResult.atClientException] says the final status was not known, onError is
  /// called, and nothing is thrown. The notification is not withdrawn and may still be delivered, so sending it
  /// again can deliver it twice.
  /// However there is something in between 'fire and forget' and 'wait a long time' available - if you call the
  /// method synchronously using `await` but you also set [waitForFinalDeliveryStatus] to false, then the future
  /// will complete once the notification has been successfully sent to our cloud secondary, which is thereafter
  /// responsible for forwarding to the recipient; the polling for delivery status will continue asynchronously,
  /// on the same schedule and with the same stop, and then your provided [onSuccess] or [onError] function will
  /// be called.
  ///
  /// If you set the optional [checkForFinalDeliveryStatus] parameter to false, then you can prevent the polling for
  /// final delivery status to be done at all by this method, and instead if you need to, you can do the periodic
  /// checking for final delivery status elsewhere in your code. A notify this
  /// client refuses, whether its validation refuses what its key names, it
  /// fails with an [AtKeyException], its posture refuses the legacy send, its
  /// crypto provider is not registered, the crypto provider it names cannot
  /// handle the key, the recipient advertises, or the sender's own copy of the
  /// content key names, no key under an algorithm this client seals to, the
  /// namespace it seals to has no key, its enrollment may not file the content
  /// key, or its sealed value is longer than [AtClientPreference.maxDataSize],
  /// or one the atServer answers with AT0009, AT0003, AT0401 or AT0033, is not polled
  /// for, whatever these two flags say: it was never sent, or the atServer
  /// refused it before storing it, so there is no status to ask for. A notify
  /// whose recipient the atDirectory does not know, or could not be asked
  /// about, one the atServer answers with any other code, and one that fails
  /// while sealing for any other reason, is polled for. That includes one
  /// that was never sent because its content key's record could not be
  /// written to the atServer first. While notify waits for the final status,
  /// it throws when it cannot ask the atServer for it.
  ///
  /// When run asynchronously, register to onSentToSecondary, onSuccess and onError callbacks to get [NotificationResult].
  ///
  /// onSentToSecondary is called when the notification has been sent from our client to our cloud secondary
  ///
  /// onSuccess is called when the notification has been delivered to the recipient's secondary successfully.
  ///
  /// onError is called when the notification could not be delivered: sending it failed; its final status is
  /// `undelivered`, `expired`, `errored` or `refused`, or the atServer no longer holds it; or notify stopped asking for its final
  /// status, because the status was not known when the poll stopped, the service was stopped, or the ask failed while
  /// nobody awaited the poll. A failed send already reported to onError is not reported again for any of those. For
  /// `expired`, `errored` or a notification the atServer no longer holds, the result onError is given carries no
  /// exception; for `refused`, by which the atServer says a gate refused it at delivery, the exception says so.
  /// A status the atServer answers that notify does not know ends the poll with a warning, and neither
  /// is called. onSuccess and onError are each called once at most. What either throws synchronously reaches the
  /// caller when it waits for the final status ([waitForFinalDeliveryStatus] true), and is otherwise logged; an
  /// onError that throws for a failed send reaches the caller either way.
  ///
  /// Following exceptions are encapsulated in [NotificationResult.atClientException]
  ///* [AtKeyException] when invalid [NotificationParams.atKey.key] is formed or when
  ///invalid metadata is provided.
  ///* [AtClientException] on invalid [NotificationParams.atKey.sharedWith] or [NotificationParams.atKey.sharedBy]
  ///* [AtClientException] when keys to encrypt the data are not found.
  ///* [AtClientException] when [notificationParams.notifier] is null when [notificationParams.strategy] is set to latest.
  ///* [AtClientException] when fails to connect to cloud secondary server.
  ///* [AtClientException] when the record of the content key the notification
  ///is sealed under, which a local-first put left for sync, cannot be written
  ///to the atServer first; the notification is not sent.
  ///* [AtEncryptionException] when a rotation deleting that content key retired
  ///it, or this client no longer holds it; the notification is not sent.
  ///* [AtNotifyErrorReplyException] when the atServer answers the notify with
  ///an `error:` reply that names a code; for AT0015 it is also an
  ///[AtKeyNotFoundException].
  ///
  /// An exception that is not an [AtClientException] is reported as a plain [AtClientException] with its message,
  /// except that a [KeyNotFoundException] is an [AtKeyNotFoundException], and a refusal met before the notification
  /// is validated is an unexported [AtClientException] subtype with the refusal's message.
  /// [NotificationResult.thrown] holds the exception as it was thrown, or null when notify made the failure itself,
  /// such as when the service stopped. When the poll stops asking while the notification is still queued, both hold
  /// one exception, an [AtTimeoutException]. Nothing else leaves an [AtTimeoutException] in
  /// [NotificationResult.atClientException], so `result.atClientException is AtTimeoutException` tells that notify
  /// stopped asking and the notification may still be delivered; a send that timed out leaves one in
  /// [NotificationResult.thrown] only.
  ///
  /// Usage
  ///
  /// ```dart
  /// var currentAtSign = '@alice'
  /// ```
  ///
  /// 1. To notify update of a key to @bob.
  ///```dart
  ///  var key = AtKey()
  ///    ..key = 'phone'
  ///    ..sharedWith = '@bob';
  ///
  ///  var notificationService = client.notificationService;
  ///  await notificationService.notify(NotificationParams.forUpdate(key));
  ///```
  ///2. To notify and cache a key to @bob
  ///```dart
  ///  var metaData = Metadata()..ttr = '600000';
  ///  var key = AtKey()
  ///    ..key = 'phone'
  ///    ..sharedWith = '@bob'
  ///    ..metadata = metaData;
  ///
  ///  var value = '+1 998 999 4940'
  ///
  ///  var notificationService = client.notificationService;
  ///  await notificationService.notify(NotificationParams.forUpdate(key, value: value));
  ///```
  ///3. To notify deletion of a key to @bob.
  ///```dart
  ///  var key = AtKey()
  ///     ..key = 'phone'
  ///     ..sharedWith = '@bob';
  ///
  ///   var notificationService = client.notificationService;
  ///   await notificationService.notify(NotificationParams.forDelete(key));
  ///```
  Future<NotificationResult> notify(NotificationParams notificationParams,
      {bool waitForFinalDeliveryStatus = true,
      bool checkForFinalDeliveryStatus = true,
      bool encryptValue = true,
      Function(NotificationResult)? onSuccess,
      Function(NotificationResult)? onError,
      Function(NotificationResult)? onSentToSecondary});

  /// Returns the status of the given notificationId
  ///
  /// Usage:
  ///
  /// To get the status of a notification
  ///```dart
  /// var notificationService = client.notificationService;
  /// var notificationResult = await notificationService.getStatus('abc-123');
  ///```
  ///
  /// * Returns [NotificationResult] for the given notification-id.
  ///
  /// * When notification is delivered successfully, [NotificationResult.notificationStatusEnum] is set to delivered
  ///
  /// * Otherwise [NotificationResult.notificationStatusEnum] is set to undelivered, which means only that the
  /// atServer has not reported the notification delivered: it may have failed, expired or be unknown to the
  /// atServer, or still be queued.
  ///
  /// * The exception are captured in [NotificationResult.atClientException]
  Future<NotificationResult> getStatus(String notificationId);

  /// Returns the [AtNotification] of the given notificationId
  ///
  /// Usage:
  ///
  ///  To fetch a notification with id: abc-123
  /// ```dart
  /// var notificationService = client.notificationService;
  /// var atNotification = await notificationService.fetch('abc-123');
  /// ```
  /// Returns [NotificationStatus.delivered] when notification exist in the key-store
  /// ```
  ///  AtNotification{id: abc-123, key: @bob:phone.wavi@alice,
  ///  from: @alice, to: @bob, epochMillis: 1666268427030, value: "+1 887 887 7876",
  ///  operation: OperationType.update, status: NotificationStatus.delivered}
  /// ```
  ///
  /// Returns [NotificationStatus.expired] when
  /// * Notification id does not exist
  /// * Notification is expired / delete
  /// ```
  ///  AtNotification{id: abc-123, status: NotificationStatus.expired}
  /// ```
  /// Throws [AtClientException] when server is not reachable or server timeout's to respond
  Future<AtNotification> fetch(String notificationId);
}

/// [NotificationParams] represents a notification input params.
class NotificationParams {
  late String _id;
  late AtKey _atKey;
  String? _value;
  late OperationEnum _operation;
  PriorityEnum _priority = PriorityEnum.low;
  StrategyEnum _strategy = StrategyEnum.all;
  int _latestN = 1;
  String _notifier = AtConstants.system;
  Duration _notificationExpiry = Duration(hours: 24);
  String? _cryptoProviderId;
  String? _sealToNamespace;
  bool _ephemeral = false;

  String get id => _id;

  AtKey get atKey => _atKey;

  String? get value => _value;

  OperationEnum get operation => _operation;

  PriorityEnum get priority => _priority;

  StrategyEnum get strategy => _strategy;

  String get notifier => _notifier;

  int get latestN => _latestN;

  Duration get notificationExpiry => _notificationExpiry;

  String? get cryptoProviderId => _cryptoProviderId;

  /// The namespace of the namespace key its value is sealed to, the
  /// recipient's or, for a notification to this client's own atSign, its own,
  /// as `PutRequestOptions` has it.
  String? get sealToNamespace => _sealToNamespace;

  /// Whether no atServer persists the notification.
  bool get ephemeral => _ephemeral;

  /// Returns [NotificationParams] to send an update notification.
  ///
  /// Optionally accepts the following
  ///
  /// * priority: Represents the priority of the notification. The notification marked [PriorityEnum.high] takes precedence over other notifications.
  ///
  /// * strategy: When notifications marked with [StrategyEnum.all], all the notifications are sent. For [StrategyEnum.latest], only the [latestN] of a notifier are sent
  ///
  /// * latestN: Represents the count of notifications to store that belong to a particular [notifier].
  ///
  /// * notifier: Groups the notifications that has the same notifier.
  ///
  /// * notificationExpiry: Refers to the amount of time the notification is
  /// available in the KeyStore. Beyond which the notification is removed from the KeyStore.
  /// It is sent as an absolute `eAtn`, this device's clock plus this duration,
  /// so the atServer drops the notification if that clock is slow by more than
  /// this duration. The send itself still succeeds: the atServer accepts it,
  /// returns an id and discards it, so no
  /// [NotificationResult.atClientException] says it was dropped.
  ///
  /// * ephemeral: no atServer persists the notification, and it lives at most
  /// two minutes whatever [notificationExpiry] says, sent as a relative `ttln`
  /// which the atServer times instead of an `eAtn`. It cannot be combined with
  /// a ttr or ccd on [atKey].
  static NotificationParams forUpdate(AtKey atKey,
      {String? value,
      PriorityEnum priority = PriorityEnum.low,
      StrategyEnum strategy = StrategyEnum.all,
      int latestN = 1,
      String notifier = AtConstants.system,
      Duration? notificationExpiry,
      String? cryptoProviderId,
      String? sealToNamespace,
      bool ephemeral = false}) {
    return NotificationParams()
      .._id = Uuid().v4()
      .._atKey = atKey
      .._value = value
      .._operation = OperationEnum.update
      .._sealToNamespace = sealToNamespace
      .._ephemeral = ephemeral
      .._priority = priority
      .._strategy = strategy
      .._latestN = latestN
      .._notifier = notifier
      .._notificationExpiry = notificationExpiry ?? Duration(hours: 24)
      .._cryptoProviderId = cryptoProviderId;
  }

  /// Returns [NotificationParams] to send a delete notification.
  static NotificationParams forDelete(AtKey atKey, {String? cryptoProviderId}) {
    return NotificationParams()
      .._id = Uuid().v4()
      .._atKey = atKey
      .._operation = OperationEnum.delete
      .._cryptoProviderId = cryptoProviderId;
  }
}

/// [NotificationResult] encapsulates the notification response
class NotificationResult {
  late String notificationID;
  AtKey? atKey;
  NotificationStatusEnum notificationStatusEnum =
      NotificationStatusEnum.undelivered;

  /// Why the notification failed, or that its final status is not known, or
  /// null when it did not fail; null too when the atServer reports it expired
  /// or errored, or no longer holds it, and once a final-status poll finds it
  /// delivered, even after a send whose reply was lost.
  AtClientException? atClientException;

  /// The [AtException] [atClientException] was made from, as it was thrown;
  /// null when there is no failure, when notify made the failure itself, such
  /// as when the service stopped, or when what was thrown is not an
  /// [AtException]. When the poll stops asking while the notification is
  /// still queued, it is [atClientException], an [AtTimeoutException]. A send
  /// that timed out leaves an [AtTimeoutException] here too, so the stop is
  /// told by `atClientException is AtTimeoutException`, which at_client sets
  /// in no other case.
  AtException? thrown;

  @override
  String toString() {
    return 'id: $notificationID status: $notificationStatusEnum';
  }
}

/// The atServer's `error:` reply to this client's `notify:`, as
/// [NotificationResult.atClientException] reports it. Its message is the
/// reply's text.
class AtNotifyErrorReplyException extends AtClientException {
  /// The codes [isRefusedForGood] is true for.
  static const Set<String> _refusedForGoodCodes = {'AT0009', 'AT0033'};

  /// The code the reply names, or null for one built without a code.
  final String? errorCode;

  /// A reply whose text is [message] and whose code is [errorCode].
  AtNotifyErrorReplyException(String super.message, {required this.errorCode})
      : super.message();

  /// Whether the same notify, sent again unchanged, is refused again unless
  /// the enrollment's grants or the gate's rules change: true for AT0009, a
  /// notify the atServer does not authorise, and AT0033, one its gate does not
  /// let through to that recipient.
  bool get isRefusedForGood => _refusedForGoodCodes.contains(errorCode);
}

/// The configurations for the Notification listeners
class NotificationConfig {
  /// To filter notification keys matching the regex
  String regex = '';

  /// To enable/disable decrypting of the value in the [AtNotification]
  /// Defaulted to false to preserve backward compatibility.
  bool shouldDecrypt = false;
}

enum NotificationListenerState { listening, notConnected }

enum NotificationStatusEnum { delivered, undelivered }
