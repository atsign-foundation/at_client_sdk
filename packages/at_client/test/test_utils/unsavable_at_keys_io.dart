import 'dart:async';

import 'package:at_auth/at_auth.dart' show AtKeys, InMemoryAtKeysIo;
import 'package:at_commons/at_commons.dart' show AtClientException, Atsign;

/// A key store whose every save fails, as one kept on an unreachable atServer
/// does; counts the saves it was asked for.
class UnsavableAtKeysIo extends InMemoryAtKeysIo {
  int updates = 0;

  @override
  Future<void> update(
      Atsign atsign, FutureOr<bool> Function(AtKeys keys) mutate) async {
    updates++;
    throw AtClientException.message('the key store cannot be reached');
  }
}
