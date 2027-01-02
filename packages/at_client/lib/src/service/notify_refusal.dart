import 'package:at_client/src/crypto/crypto_seam.dart'
    show LegacyEncryptionRefusedException, SealingSchemeMismatchException;
import 'package:at_client/src/crypto/nskey/nskey_provider.dart'
    show ContentKeyFilingRefusedException, NamespaceKeyUnavailableException;
import 'package:at_client/src/service/notification_service.dart';
import 'package:at_commons/at_commons.dart';

/// A notify value longer than `AtClientPreference.maxDataSize` once sealed;
/// notify returns it in the result, and no `notify:` is sent.
class NotifyValueTooLargeException extends AtClientException {
  NotifyValueTooLargeException(String super.message) : super.message();
}

/// The poll for a notification's final status stopped while the atServer
/// still reported it queued: its final status is not known, and it may still
/// be delivered.
class NotifyFinalStatusUnknownException extends AtClientException
    implements AtTimeoutException {
  NotifyFinalStatusUnknownException(String super.message) : super.message();
}

/// A notify whose key names something its validation refuses: a name the
/// key validator does not take, a sharedBy that is not a well-formed Atsign
/// or not this client's, or a recipient that is not a well-formed Atsign or
/// is too long. Its message, intent and scenario are the refusal's.
class NotifyRequestRefusedException extends AtClientException {
  NotifyRequestRefusedException(AtException refusal)
      : super.message(refusal.message,
            intent: refusal.intent,
            exceptionScenario: refusal.exceptionScenario) {
    fromException(refusal);
  }
}

/// Whether [failure] is the atServer's reply to a notify it refused before
/// storing anything: AT0009, AT0003, AT0401 or AT0033.
bool isRefusedBeforeStoring(Object? failure) =>
    failure is AtNotifyErrorReplyException &&
    const {'AT0009', 'AT0003', 'AT0401', 'AT0033'}.contains(failure.errorCode);

/// Whether [failure], met sending a notification, is one the same notification
/// sent again unchanged meets again, unless the client's configuration, its
/// keys or the enrollment's grants change: a key whose name, sharedBy or
/// recipient its validation refuses, any [AtKeyException], a legacy send the
/// posture refuses, a crypto provider the client does not register, a scheme
/// the named crypto provider, the destination's advertisement or the
/// generation the sender's own copy names cannot seal under, no
/// key at the namespace it seals to, a content key it may not file, a sealed
/// value longer than `AtClientPreference.maxDataSize`, or an error reply the
/// atServer refuses for good.
bool isNotifyRefusal(Object? failure) =>
    failure is LegacyEncryptionRefusedException ||
    failure is CryptoProviderNotRegistered ||
    failure is NamespaceKeyUnavailableException ||
    failure is ContentKeyFilingRefusedException ||
    failure is NotifyValueTooLargeException ||
    failure is SealingSchemeMismatchException ||
    failure is AtKeyException ||
    failure is NotifyRequestRefusedException ||
    (failure is AtNotifyErrorReplyException && failure.isRefusedForGood);
