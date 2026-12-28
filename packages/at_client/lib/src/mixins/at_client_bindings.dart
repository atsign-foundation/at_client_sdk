import 'package:at_client/src/client/at_client_spec.dart';
import 'package:at_client/src/response/at_notification.dart';
import 'package:at_client/src/service/notification_service.dart';
import 'package:at_client/src/service/notify_refusal.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_utils/at_logger.dart';

mixin AtClientBindings {
  AtClient get atClient;

  AtSignLogger get logger;

  Future<NotificationResult> notify(
    AtKey atKey,
    String value, {
    required bool checkForFinalDeliveryStatus,
    required bool waitForFinalDeliveryStatus,

    /// How long the notification lives, as
    /// `NotificationParams.notificationExpiry`.
    required Duration ttln,

    /// The most times the notification is sent while each try fails, a non-zero
    /// positive integer. A notify the atServer refuses for good, as
    /// [AtNotifyErrorReplyException.isRefusedForGood] says, is sent once, and
    /// one notify itself refuses is tried once: its validation refuses what its
    /// key names, such as a recipient that is not a well-formed Atsign, it
    /// fails with an [AtKeyException], the posture refuses the legacy send,
    /// the crypto provider is not registered, the crypto provider the caller
    /// named cannot handle the key, the recipient advertises, or the sender's
    /// own copy of the content key names, no key under an algorithm this
    /// client seals to, the namespace it seals to has no key, the enrollment
    /// may not file the
    /// content key, or the sealed value is longer than
    /// `AtClientPreference.maxDataSize`.
    /// A notification whose final status was not known when notify stopped
    /// asking for it is not sent again: its atServer took it and may still
    /// deliver it.
    int maxTries = 3,

    /// The provider to seal [value] under, as `NotificationParams.forUpdate`
    /// takes it; null for this client's default, or for the namespace-key
    /// provider when [sealToNamespace] is set.
    String? cryptoProviderId,

    /// The namespace of the recipient's namespace key [value] is sealed to,
    /// this client's own atSign included, as `NotificationParams.forUpdate`
    /// takes it; null for the most specific one the recipient advertises.
    String? sealToNamespace,
  }) async {
    var params = NotificationParams.forUpdate(
      atKey,
      value: value,
      notificationExpiry: ttln,
      cryptoProviderId: cryptoProviderId,
      sealToNamespace: sealToNamespace,
    );

    NotificationResult result;

    int attempts = 0;
    do {
      attempts++;
      result = await atClient.notificationService.notify(
        params,
        checkForFinalDeliveryStatus: checkForFinalDeliveryStatus,
        waitForFinalDeliveryStatus: waitForFinalDeliveryStatus,
        onSuccess: (NotificationResult notification) {
          logger.info('SUCCESS:$notification with key: ${atKey.toString()}');
        },
        onError: (notification) {
          logger.info('ERROR:$notification');
        },
      );
    } while (result.atClientException != null &&
        !isNotifyRefusal(result.atClientException) &&
        result.atClientException is! NotifyFinalStatusUnknownException &&
        attempts < maxTries &&
        !atClient.isStopped);
    final failure = result.atClientException;
    if (isNotifyRefusal(failure)) {
      final refuser =
          failure is AtNotifyErrorReplyException ? 'the atServer' : 'notify';
      logger.warning('Stopped sending ${atKey.toString()} notification: '
          '$refuser refused it, so it was not sent again');
    } else if (failure is NotifyFinalStatusUnknownException) {
      logger.warning('Stopped sending ${atKey.toString()} notification: its '
          'final status is not known and it may still be delivered, so it '
          'was not sent again');
    } else if (result.atClientException != null && atClient.isStopped) {
      logger.warning('Stopped sending ${atKey.toString()} notification: the '
          'client stopped');
    } else if (result.atClientException != null) {
      logger.warning(
          'Failed to send ${atKey.toString()} notification within $maxTries attempts.');
    }
    return result;
  }

  Stream<AtNotification> subscribe(
      {String? regex, bool shouldDecrypt = false}) {
    logger.info('Subscribing to notifications with regex: "$regex"');
    return atClient.notificationService.subscribe(
      regex: regex,
      shouldDecrypt: shouldDecrypt,
    );
  }
}
