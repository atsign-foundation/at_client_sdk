import 'dart:convert';

import 'package:at_auth/at_auth.dart' show AtKeys;
import 'package:at_client/src/response/enrollment.dart';
import 'package:at_commons/at_commons.dart';

/// The grants of one credential: whether it is its Atsign's primary keys,
/// and the namespaces and access it holds.
typedef Grants = ({bool isPrimary, Map<String, String> namespaces});

/// The grants of the primary enrollment, which no enrollment limits.
Grants primaryGrants() => (
      isPrimary: true,
      namespaces: const {
        EnrollmentConstants.allNamespaces: 'rw',
        EnrollmentConstants.enrollManageNamespace: 'rw',
      }
    );

/// The command that fetches [enrollmentId]'s own record.
String enrollFetchCommand(String enrollmentId) =>
    'enroll:fetch:{"enrollmentId":"$enrollmentId"}\n';

/// The record an `enroll:fetch` [answer] holds.
Enrollment enrollmentFromFetchAnswer(String answer) {
  final Map details = jsonDecode(answer.replaceFirst(RegExp('^data:'), ''));
  return Enrollment()
    ..appName = details['appName']
    ..deviceName = details['deviceName']
    ..namespace = details['namespace']
    ..encryptedAPKAMSymmetricKey = details['encryptedAPKAMSymmetricKey']
    ..status = details['status'];
}

/// The grants [keys] record for [enrollmentId], as an approved [Enrollment],
/// or null when they record none: keys written by an activation or a
/// retrofit, or before grants were recorded at all.
Enrollment? enrollmentRecordedIn(AtKeys keys, String enrollmentId) {
  final snapshot = keys.enrollmentInfo(enrollmentId);
  final grants = snapshot?.namespaces;
  if (grants == null) return null;
  return Enrollment()
    ..enrollmentId = enrollmentId
    ..appName = snapshot!.appName
    ..deviceName = snapshot.deviceName
    ..namespace = Map<String, dynamic>.from(grants)
    ..status = EnrollmentStatus.approved.name;
}

/// The grants of [enrollmentId] as [read] gives its record. Throws an
/// [AtException] when it cannot tell: the record cannot be read, holds no
/// namespaces, or holds an access that is not text. [StoppedException]
/// passes through.
Future<Grants> grantsOfRecord(
    String? enrollmentId, Future<Enrollment?> Function() read) async {
  final Enrollment? record;
  try {
    record = await read();
  } on AtException {
    rethrow;
  } on StoppedException {
    rethrow;
  } catch (e) {
    throw AtEnrollmentException('Cannot read the grants of enrollment '
        '$enrollmentId: its record could not be read (${e.runtimeType})');
  }
  final namespaces = record?.namespace;
  if (namespaces == null) {
    throw AtEnrollmentException('Cannot read the grants of enrollment '
        '$enrollmentId: its record holds no namespaces');
  }
  final grants = <String, String>{};
  for (final MapEntry(key: namespace, value: access) in namespaces.entries) {
    if (access is! String) {
      throw AtEnrollmentException('Cannot read the grants of enrollment '
          '$enrollmentId: its record holds an access that is not text');
    }
    grants[namespace] = access;
  }
  return (
    isPrimary: false,
    namespaces: Map<String, String>.unmodifiable(grants)
  );
}
