import 'package:at_client/src/crypto/crypto.dart'
    show
        ContentKeyFilingRefusedException,
        LegacyEncryptionRefusedException,
        NamespaceKeyUnavailableException;
import 'package:at_client/src/service/notification_service.dart';
import 'package:at_commons/at_commons.dart';

/// Whether [failure], met sending a notification, is one the same
/// notification sent again unchanged meets again: a legacy send the posture
/// refuses, a crypto provider the client does not register, no key at the
/// namespace it seals to, a content key it may not file, or an error reply
/// the atServer refuses for good.
bool isNotifyRefusal(Object? failure) =>
    failure is LegacyEncryptionRefusedException ||
    failure is CryptoProviderNotRegistered ||
    failure is NamespaceKeyUnavailableException ||
    failure is ContentKeyFilingRefusedException ||
    (failure is AtNotifyErrorReplyException && failure.isRefusedForGood);
