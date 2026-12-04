import 'package:at_client/src/crypto/crypto.dart'
    show
        ContentKeyFilingRefusedException,
        LegacyEncryptionRefusedException,
        NamespaceKeyUnavailableException;
import 'package:at_client/src/crypto/sealing_scheme_mismatch.dart';
import 'package:at_client/src/service/notification_service.dart';
import 'package:at_commons/at_commons.dart';

/// A notify value longer than `AtClientPreference.maxDataSize` once sealed;
/// notify returns it in the result, and no `notify:` is sent.
class NotifyValueTooLargeException extends AtClientException {
  NotifyValueTooLargeException(String super.message) : super.message();
}

/// A notify whose key names something its validation refuses: a name the
/// key validator does not take, a sharedBy that is not this client's Atsign,
/// or a recipient that is not a well-formed Atsign. Its message, intent and
/// scenario are the refusal's.
class NotifyRequestRefusedException extends AtClientException {
  NotifyRequestRefusedException(AtException refusal)
      : super.message(refusal.message,
            intent: refusal.intent,
            exceptionScenario: refusal.exceptionScenario) {
    fromException(refusal);
  }
}

/// Whether [failure] is the atServer's reply to a notify it refused before
/// storing anything: AT0009, AT0003 or AT0401.
bool isRefusedBeforeStoring(Object? failure) =>
    failure is AtNotifyErrorReplyException &&
    const {'AT0009', 'AT0003', 'AT0401'}.contains(failure.errorCode);

/// Whether [failure], met sending a notification, is one the same notification
/// sent again unchanged meets again, unless the client's configuration, its
/// keys or the enrollment's grants change: a key whose name or sharedBy its
/// validation refuses, any [AtKeyException], a legacy send the posture
/// refuses, a crypto provider the client does not register, a scheme the named
/// crypto provider or the destination's advertisement cannot seal under, no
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
