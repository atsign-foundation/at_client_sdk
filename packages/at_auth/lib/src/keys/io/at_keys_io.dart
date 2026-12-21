import 'package:at_auth/src/auth/apkam_signer.dart';
import 'dart:async';

import 'package:at_auth/src/keys/serialization/assurance.dart';
import 'package:at_auth/src/keys/serialization/passphrase_envelope.dart';

import '../at_keys.dart' show AtKeys;
import 'package:at_commons/at_commons.dart';

/// Base type for reading [AtKeys]. Implemented by classes that read AtKeys
/// from different sources.
sealed class AtKeysIo {
  final passphraseCodec = const AtKeysPassphraseEnvelopeCodec();
  final assurance = const AtKeysAssurance();
  FutureOr<AtKeys> read(String atsign);

  /// Where [atsign]'s keys are kept, in words a message shows in brackets
  /// after "the AtKeys store", such as a keyfile's path or "this device's
  /// keychain", or empty when the store has nothing more specific to say.
  ///
  /// It never throws, since a caller names the source while reporting another
  /// failure, and names no key material.
  String describeSource(String atsign) => '';

  /// SPIKE. The key store that holds the private half of APKAM keys this
  /// source files as held in hardware, or null when it has none: such a key
  /// then cannot be signed with.
  ///
  /// Here rather than a parameter of its own so that every place that
  /// already receives the keys source can sign, which is a shortcut for the
  /// spike and one of the things a decision has to settle.
  ApkamHardware? get apkamHardware => null;
}

/// An interface that defines methods for AtKeys that can be written.
/// It can be implemented by classes that write AtKeys to different sources,
/// such as file system or keychain.
///
/// ⚠️ **The store a client runs on MUST be durable**: what is written to it
/// survives the process. A client files key material there that exists nowhere
/// else, the atSign's signing root among it, so a store that forgets strands
/// it. [InMemoryAtKeysIo] is the exception, for tests.
abstract class WrittenAtKeysIo extends AtKeysIo {
  /// Create-only initial persist (fresh onboard); implementations throw if
  /// the target already exists. Use [update] to change keys already stored.
  //todo: futureOr & Atsign types
  Future write(String atsign, AtKeys atKeys);

  /// Throws unless [write] could create [atsign]'s keys in this store now;
  /// the default checks nothing.
  ///
  /// It may create what the write would need first, such as the keyfile's
  /// directory, and leaves no keys or other file behind.
  Future<void> checkWritable(String atsign) async {}

  /// Persists [atKeys] as the complete new state for [atsign].
  ///
  /// Use it only for a keyset that was not read from this store, such as a
  /// pending enrollment's keys once its approval completes them. Key material
  /// is added to keys already stored through [update], never by [read],
  /// mutate and [flush].
  /// Implementations backed by durable storage must not lose data: when a
  /// target already exists, validate that everything in it is preserved in
  /// [atKeys] (see [AtKeysAssurance.validateMapUpdate]), then rewrite. When
  /// no target exists, flush creates it — there is nothing to lose.
  ///
  /// The never-lose contract applies to stores of bootstrap key material
  /// (the `.atKeys` file, keychain). A store holding rotating or evictable
  /// material defines its own retention policy — deletion there is a
  /// feature (forward secrecy), not data loss.
  ///
  /// The default implementation throws: pre-existing [WrittenAtKeysIo]
  /// implementations compile unchanged but must override [flush] to
  /// support runtime persistence.
  FutureOr<void> flush(Atsign atsign, AtKeys atKeys) {
    throw UnimplementedError(
        '$runtimeType does not implement flush(); override it to support '
        'runtime persistence');
  }

  /// Reads [atsign]'s keys, applies [mutate] to them, and persists the result
  /// — as **one** operation.
  ///
  /// This is what a caller adding key material should use, not a hand-rolled
  /// `read` → mutate → [flush]. Those three steps interleave: two of them
  /// running concurrently both read the same state, and the second [flush]
  /// presents a candidate missing the first's addition. [flush] is right to
  /// refuse it — nothing may be lost — so the outcome is a thrown assurance
  /// exception and one addition silently gone.
  ///
  /// Implementations backed by a lockable store take the lock across all three
  /// steps. The default here does not — it is read/mutate/flush — which is no
  /// worse than the hand-rolled form it replaces, and gives every store one
  /// call to serialise later. A store that holds a pending enrollment must
  /// override it to run as one operation: an approval and a cancel each
  /// decide inside [mutate], and with the default a cancel can write back a
  /// copy read before the approval was, removing the approved keys.
  ///
  /// [mutate] receives the freshly-read [AtKeys] and mutates it in place. It
  /// returns whether anything changed: **false** abandons the write, which is
  /// how a caller that finds the material already there — re-delivery is the
  /// substrate's normal mode — avoids rewriting the store to say nothing.
  /// Throwing from it abandons the write too.
  ///
  /// An implementation may run [mutate] more than once, each time on a fresh
  /// read, and writes only what the last run left. So [mutate] decides from
  /// the [AtKeys] it is given, and resets anything it records outside them.
  ///
  /// **This never creates.** It is a read-modify-write of material that must
  /// already be there, and [read] throws when it is not — so an implementation
  /// that can observe its backing going away between the read and the write
  /// must refuse rather than write it back. For a keyfile that matters beyond
  /// tidiness: the file is the credential, deleting it is how a device is
  /// decommissioned, and putting it back defeats the delete.
  ///
  /// It throws when the store cannot read or write, as a store kept on a
  /// network can while it cannot be reached. The change may or may not have
  /// been made, so a caller treats it as not made and makes it again later;
  /// if the first attempt did land, [mutate] then finds it there and returns
  /// false.
  Future<void> update(
      Atsign atsign, FutureOr<bool> Function(AtKeys keys) mutate) async {
    final keys = await read(atsign.toString());
    if (await mutate(keys) == false) return;
    await flush(atsign, keys);
  }
}

/// An interface that defines methods for AtKeys that can be generated.
/// It can be implemented by classes that generate AtKeys using different methods,
/// such as secure element.
abstract class GeneratedAtKeysIo extends AtKeysIo {
  AtKeys generateKeys(String publicKeyId);
}
