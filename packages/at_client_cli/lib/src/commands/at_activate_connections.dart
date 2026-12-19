import 'package:at_client/at_client.dart' show AtClientStorage;
import 'package:at_lookup/at_lookup.dart'
    show AtLookUpFactory, SecondaryAddressFinder;

/// Where an at_activate run connects and keeps its stores: every connection
/// to an atServer its commands open, `onboard`, `enroll`, `status` and a
/// program's own commands included, is built by [lookUps], and every atServer
/// address is asked of [atDirectory]. A test passes its own to run against
/// its atServer.
///
/// [atDirectory] answers in place of the atDirectory `-r` names.
///
/// `onboard` given no CRAM secret asks the registrar `--registrarUrl` names
/// for one over HTTPS, which these do not cover; a test gives `-c`.
///
/// With [storage] null, each client keeps the store at_activate gives it.
final class AtActivateConnections {
  /// Connections from [lookUps], addresses from [atDirectory], and each
  /// client's store from [storage] when it is given.
  const AtActivateConnections(
      {required this.lookUps, required this.atDirectory, this.storage});

  final AtLookUpFactory lookUps;
  final SecondaryAddressFinder atDirectory;

  /// The store a client for an Atsign opens, or null for at_activate's own.
  final AtClientStorage Function(String atSign)? storage;
}
