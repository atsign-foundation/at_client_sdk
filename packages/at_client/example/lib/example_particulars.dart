import 'package:at_client/at_client.dart';

/// What every example names itself to its atServer, on each connection that
/// authenticates.
AtClientParticulars exampleParticulars() =>
    AtClientParticulars()
      ..appName = 'at_client_examples'
      ..appVersion = '1.0.0';
