import 'package:at_client/at_client.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:mocktail/mocktail.dart';

import 'mocks.dart';
import 'transport.dart';

/// The message at_lookup gives a connection that goes away before the
/// response to a request arrives.
const String connectionWentAway =
    'The connection went away before a response arrived';

/// [failure] as at_lookup's `executeVerb` throws it: an [AtLookUpException]
/// carrying the code at_lookup gives its type, its text, and [failure] itself
/// as its cause.
AtLookUpException wrappedByAtLookUp(Exception failure) => AtLookUpException(
    AtLookUpExceptionUtil.getErrorCode(failure), failure.toString(),
    cause: failure);

/// What `AtClient.get` throws when at_lookup's `executeVerb` fails with
/// [failure]: a real [RemoteSecondary] rebuilds [wrappedByAtLookUp]'s
/// exception, and [AtExceptionManager.createException] rethrows it, as
/// `AtClient.get` does.
Future<AtClientException> thrownByGetFor(Exception failure) async {
  final builder = LLookupVerbBuilder()
    ..atKey = (AtKey()
      ..key = 'phone'
      ..sharedBy = '@alice');
  final lookUp = MockAtLookUp();
  when(() => lookUp.executeVerb(builder)).thenThrow(wrappedByAtLookUp(failure));
  final remote = RemoteSecondary('@alice', loopbackPreference(),
      atLookUp: lookUp, lookUps: loopbackLookUps());
  try {
    await remote.executeVerb(builder);
  } on AtException catch (e) {
    return AtExceptionManager.createException(e);
  }
  throw StateError('the lookup answered instead of failing with $failure');
}
