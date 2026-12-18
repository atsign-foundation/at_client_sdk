/// Test support for command-line programs: [AtActivateConnections], which
/// points an `AtActivate.main` run at a test's atServer, and
/// [TestEnvelopeSigner], which signs offline and gives the `PublishedApsk`
/// that verifies what it signs.
///
/// Import it from tests only, beside `package:at_client_cli/at_client_cli.dart`,
/// or from a program's own wrapper of `AtActivate.main` that its tests run.
library;

export 'package:at_client/testing.dart';
export 'src/commands/at_activate_connections.dart';
