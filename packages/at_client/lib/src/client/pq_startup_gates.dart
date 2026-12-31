/// Gates for the PQ startup's steps — **every** step, not only the ones that
/// write to the atServer.
///
/// Every default is on; [PqStartupGates.inert] turns the whole startup off, so
/// the client makes no wire write, takes no subscription and changes no
/// keyfile.
class PqStartupGates {
  /// Every gate is on unless this call names it false.
  const PqStartupGates({
    this.hydrateHeldSecrets = true,
    this.collectConveyedKeys = true,
    this.startEnvelopeListener = true,
    this.mintInUseSigningKeys = true,
    this.refreshOwnLinks = true,
    this.reconcileKeyPackage = true,
    this.seedNamespaceKeys = true,
    this.requestRootPrivate = true,
    this.requestMissingPrivates = true,
    this.anchorOwnKeys = true,
    this.sweepUnanchoredEnrollments = true,
    this.reconcileEnrollmentSnapshot = true,
    this.askOnReadMiss = true,
  });

  /// Every gate off: the startup runs, every step returns at once, and
  /// `startupComplete` completes having done nothing.
  const PqStartupGates.inert()
      : hydrateHeldSecrets = false,
        collectConveyedKeys = false,
        startEnvelopeListener = false,
        mintInUseSigningKeys = false,
        refreshOwnLinks = false,
        reconcileKeyPackage = false,
        seedNamespaceKeys = false,
        requestRootPrivate = false,
        requestMissingPrivates = false,
        anchorOwnKeys = false,
        sweepUnanchoredEnrollments = false,
        reconcileEnrollmentSnapshot = false,
        askOnReadMiss = false;

  /// Read-precondition: primes the in-memory store this client answers other
  /// enrollments' pulls from, and may write a reconciled signing-root private.
  final bool hydrateHeldSecrets;

  /// Read-precondition: files the key material conveyed to this enrollment
  /// into the keyfile. Also the route by which `_apsk` gets published, via
  /// `KeyPackageRegistration.register()`.
  final bool collectConveyedKeys;

  /// Active: the periodic sweep timer, the sync progress listener and the
  /// notification subscription that let envelopes arrive after start.
  final bool startEnvelopeListener;

  /// Active: brings this enrollment's signing keys into line with
  /// `AtClientPreference.dataSigningKeyAlgorithms` — minting, advertising and
  /// filing one for every algorithm the set names and the enrollment does not
  /// hold, and retiring every one it holds that the set no longer names.
  /// Inert while that set is empty.
  final bool mintInUseSigningKeys;

  /// Read-precondition: reads which of this enrollment's keys have a link,
  /// so content is signed with those. Off, it signs with every key it
  /// holds.
  final bool refreshOwnLinks;

  /// Active: adds to this enrollment's advertised key package what
  /// `AtClientPreference.keyEstablishmentAlgorithms` names — filing and
  /// advertising an encapsulation keypair for every algorithm the list names
  /// and the keyfile holds no active key for, the client's own where it holds
  /// one. It retires nothing, so a key whose algorithm the list omits stays
  /// active and advertised. Inert once the keyfile holds what the list names
  /// and the published package matches it.
  final bool reconcileKeyPackage;

  /// Active: mints and publishes this atSign's namespace keys. ANDed with
  /// `AtClientPreference.seedNamespaceKeys`, which is the knob an app sets.
  final bool seedNamespaceKeys;

  /// Active: broadcasts an ask for the signing-root private.
  final bool requestRootPrivate;

  /// Active: broadcasts asks for nskey privates this enrollment lacks.
  final bool requestMissingPrivates;

  /// Active: links this enrollment's keys through `enroll:link`, minting the
  /// signing root first when this enrollment is fully privileged and the
  /// atSign publishes none.
  final bool anchorOwnKeys;

  /// Active: a holder of the signing root's private key root-links every key
  /// on the atSign's other approved enrollments that lacks a sound root link.
  final bool sweepUnanchoredEnrollments;

  /// Records the atServer's record of this enrollment's grants on the
  /// keyfile, when it records none.
  final bool reconcileEnrollmentSnapshot;

  /// Active: the read path's self-heal — a miss on an own generation reads
  /// the own advertisement, fetches this enrollment's conveyance records and
  /// broadcasts a pull. Off, a miss makes no call to the atServer.
  final bool askOnReadMiss;

  /// The gates that are off, in declaration order, or `every step` when none
  /// are — so a difference between two sets reads as the steps it changes.
  @override
  String toString() {
    final off = [
      for (final gate in _named.entries)
        if (!gate.value) gate.key
    ];
    return off.isEmpty ? 'every step' : 'every step but ${off.join(', ')}';
  }

  /// NOTE: by value, because only `const` instances are canonicalized — a
  /// caller writing `PqStartupGates()` without `const` would otherwise differ
  /// from the default over a difference that does not exist.
  @override
  bool operator ==(Object other) {
    if (other is! PqStartupGates) return false;
    final mine = _named.values.toList();
    final theirs = other._named.values.toList();
    for (var i = 0; i < mine.length; i++) {
      if (mine[i] != theirs[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(_named.values);

  Map<String, bool> get _named => {
        'hydrateHeldSecrets': hydrateHeldSecrets,
        'collectConveyedKeys': collectConveyedKeys,
        'startEnvelopeListener': startEnvelopeListener,
        'mintInUseSigningKeys': mintInUseSigningKeys,
        'refreshOwnLinks': refreshOwnLinks,
        'reconcileKeyPackage': reconcileKeyPackage,
        'seedNamespaceKeys': seedNamespaceKeys,
        'requestRootPrivate': requestRootPrivate,
        'requestMissingPrivates': requestMissingPrivates,
        'anchorOwnKeys': anchorOwnKeys,
        'sweepUnanchoredEnrollments': sweepUnanchoredEnrollments,
        'reconcileEnrollmentSnapshot': reconcileEnrollmentSnapshot,
        'askOnReadMiss': askOnReadMiss,
      };
}
