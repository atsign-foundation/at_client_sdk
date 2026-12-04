import 'dart:convert';

import 'package:at_auth/at_auth.dart' show EnrollmentRequestDecision;
import 'package:at_client/src/client/at_client_spec.dart';
import 'package:at_client/src/crypto/nskey/pq_signing_chain.dart'
    show ChainResult, ChainVerdict, PqSigningChain;
import 'package:at_client/src/enroll/at_sign_credential.dart';
import 'package:at_client/src/mixins/at_client_envelope_signer.dart'
    show AtClientEnvelopeSigner;
import 'package:at_client/src/response/at_notification.dart';
import 'package:at_client/src/response/enrollment.dart';
import 'package:at_client/src/service/enrollment_service.dart';
import 'package:at_client/src/util/enroll_list_request_param.dart';
import 'package:at_commons/at_builders.dart' show EnrollVerbBuilder;
import 'package:at_commons/at_commons.dart';
import 'package:at_utils/at_logger.dart';

final _logger = AtSignLogger('Enrollments');

/// A passcode the atServer issued or accepted, and when it stops working;
/// [expiry] is null when the atServer's own default decides that.
class Passcode {
  final String value;
  final DateTime? expiry;

  Passcode(this.value, this.expiry);

  bool get isExpired {
    final expiry = this.expiry;
    return expiry != null && DateTime.now().isAfter(expiry);
  }

  @override
  String toString() => value;
}

/// This atSign's enrollments, managed through a client that authenticates as
/// one holding `__manage`: the roster, the decisions on it, and the passcodes
/// a new request has to quote.
///
/// ```dart
/// for (final request in await client.enrollments.pending()) { ... }
/// client.enrollments.requests.listen((request) { ... });
/// await client.enrollments.approve(request.enrollmentId!);
/// final otp = await client.enrollments.otp();
/// ```
///
/// Reached as `client.enrollments`. Approving here is the approval that
/// conveys: this atSign's secrets are sealed to the enrollee's key package
/// as well as wrapped under the legacy symmetric key, which an approval
/// issued below the client cannot do.
class Enrollments {
  final AtClient _client;

  Enrollments(this._client);

  /// How long a passcode from [otp] or [spp] stays valid when the caller
  /// states no expiry.
  static const Duration defaultPasscodeExpiry = Duration(minutes: 5);

  /// The roster, narrowed to [statuses] when given, and to an [app] or a
  /// [device] name when given.
  Future<List<Enrollment>> list(
      {List<EnrollmentStatus>? statuses, String? app, String? device}) {
    final params = EnrollmentListRequestParam()
      ..appName = app
      ..deviceName = device;
    if (statuses != null) params.enrollmentListFilter = statuses;
    return _service.fetchEnrollmentRequests(enrollmentListParams: params);
  }

  /// The requests awaiting a decision.
  Future<List<Enrollment>> pending() =>
      list(statuses: const [EnrollmentStatus.pending]);

  /// Each new request as the atServer announces it, from the moment of
  /// listening; the ones already waiting are [pending]. Only a notification
  /// this client's own atSign sent is reported; any other is dropped with a
  /// warning.
  Stream<Enrollment> get requests => _client.notificationService
      .subscribe(regex: r'.*\.new\.enrollments\.__manage', shouldDecrypt: false)
      .where(_sentByOwnAtSign)
      .map(Enrollment.fromNotification);

  bool _sentByOwnAtSign(AtNotification notification) {
    if (_isSameAtSign(notification.from, _atSign)) return true;
    _logger.warning('Dropping notification ${notification.key} from '
        '"${notification.from}": only $_atSign announces its own enrollment '
        'requests');
    return false;
  }

  static bool _isSameAtSign(String a, String b) {
    try {
      return a.toAtsign() == b.toAtsign();
    } on InvalidAtSignException {
      return false;
    }
  }

  /// Approves [enrollmentId], conveying this atSign's secrets to the device
  /// it names, and returns its record as the atServer holds it afterwards,
  /// with the term the atServer recorded and when the enrollment expires.
  /// That record is revoked if another approver revoked it in the meantime.
  /// Throws [AtEnrollmentException] when no such request is awaiting
  /// approval, or when the atServer no longer holds it once approved.
  Future<Enrollment> approve(String enrollmentId) async {
    final request = await _byId(enrollmentId,
        const [EnrollmentStatus.pending, EnrollmentStatus.approved]);
    if (request == null) {
      throw AtEnrollmentException(
          '$_atSign has no enrollment $enrollmentId awaiting approval');
    }
    await _service.approve(EnrollmentRequestDecision.approved(
        enrollmentId: enrollmentId,
        // Empty when the request advertised a key package instead of wrapping
        // a key, which is what asks the approval to mint one.
        apkamSymmetricKey:
            AtBytes.fromString(request.encryptedAPKAMSymmetricKey ?? ''),
        atSign: _atSign));
    // NOTE: read after the approval, which sets the term and the expiry.
    final approved = await _byId(enrollmentId,
        const [EnrollmentStatus.approved, EnrollmentStatus.revoked]);
    if (approved == null) {
      throw AtEnrollmentException('$_atSign approved enrollment $enrollmentId, '
          'but its atServer no longer holds it');
    }
    return approved;
  }

  Future<Enrollment?> _byId(
          String enrollmentId, List<EnrollmentStatus> statuses) async =>
      (await list(statuses: statuses))
          .where((e) => e.enrollmentId == enrollmentId)
          .firstOrNull;

  /// Denies [enrollmentId]; the device it names never authenticates.
  Future<void> deny(String enrollmentId) =>
      _service.deny(EnrollmentRequestDecision.denied(enrollmentId, _atSign));

  /// Revokes [enrollmentId], closing its connections; [force] lets a client
  /// revoke the enrollment it is itself running as.
  Future<void> revoke(String enrollmentId, {bool force = false}) =>
      _service.revoke(EnrollmentRequestDecision.revoked(enrollmentId, _atSign,
          force: force));

  /// Restores a revoked [enrollmentId]; it authenticates again.
  Future<void> unrevoke(String enrollmentId) =>
      _decide(EnrollOperationEnum.unrevoke, enrollmentId);

  /// Deletes [enrollmentId]'s record from the atServer. Only a denied or
  /// revoked enrollment may be deleted; the atServer refuses the rest.
  Future<void> delete(String enrollmentId) =>
      _decide(EnrollOperationEnum.delete, enrollmentId);

  /// Whether [enrollmentId]'s keys are anchored to this atSign's signing
  /// root: [ChainVerdict.anchored] when every key it signs with walks to the
  /// root, [ChainVerdict.unsigned] when none of its active keys has a link,
  /// and otherwise the verdict for a key that fails, which
  /// [ChainResult.kid] names.
  Future<ChainResult> anchoring(String enrollmentId) => PqSigningChain(_client)
      .verifyChain(AtClientEnvelopeSigner(_client), enrollmentId);

  /// The atServer's record of [enrollmentId], or null when it holds none.
  Future<Enrollment?> fetch(String enrollmentId) async {
    final response = await _execute(EnrollVerbBuilder()
      ..operation = EnrollOperationEnum.fetch
      ..enrollmentId = enrollmentId);
    final decoded = jsonDecode(response);
    if (decoded == null) return null;
    return Enrollment.fromJSON(decoded as Map<String, dynamic>)
      ..enrollmentId = enrollmentId;
  }

  Future<void> _decide(EnrollOperationEnum operation, String enrollmentId) =>
      _execute(EnrollVerbBuilder()
        ..operation = operation
        ..enrollmentId = enrollmentId);

  /// Runs [builder] on the client's connection and hands back the payload
  /// after `data:`; anything else is the atServer's refusal, thrown.
  Future<String> _execute(EnrollVerbBuilder builder) async {
    final response = await _client.getRemoteSecondary()!.executeVerb(builder);
    if (!response.startsWith('data:')) {
      throw AtEnrollmentException(
          '${builder.buildCommand().trim()} for $_atSign was refused: '
          '$response');
    }
    return response.substring('data:'.length).trim();
  }

  /// A one-time passcode a new request may quote until [expiry] has passed;
  /// null leaves the atServer's own default in force.
  Future<Passcode> otp({Duration? expiry = defaultPasscodeExpiry}) async {
    final ttl = expiry == null ? '' : ':ttl:${expiry.inMilliseconds}';
    final response = await _client
        .getRemoteSecondary()!
        .executeCommand('otp:get$ttl\n', auth: true);
    if (response == null || !response.startsWith('data:')) {
      throw AtEnrollmentException(
          'the atServer issued no passcode for $_atSign: $response');
    }
    return Passcode(response.substring('data:'.length).trim(),
        expiry == null ? null : DateTime.now().add(expiry));
  }

  /// Sets [passcode], six to sixteen alphanumeric characters, as a passcode
  /// any number of requests may quote until [expiry] has passed; with none
  /// it stands until replaced.
  Future<Passcode> spp(String passcode, {Duration? expiry}) async {
    await _client.setSPP(passcode, expiry: expiry);
    return Passcode(
        passcode, expiry == null ? null : DateTime.now().add(expiry));
  }

  String get _atSign => _client.getCurrentAtSign()!;

  EnrollmentService get _service {
    final service = _client.enrollmentService;
    if (service == null) {
      throw StateError('this client has no enrollment service wired, so it '
          'cannot manage enrollments');
    }
    return service;
  }
}

/// `client.enrollments`: the approving side of enrollment, and
/// `client.ownGrants()`: what this client's own credential may do.
extension AtClientEnrollments on AtClient {
  Enrollments get enrollments => Enrollments(this);

  /// The grants of the credential this client authenticates with.
  ///
  /// `isPrimary` is true when the client authenticates with its Atsign's own
  /// keys, which no enrollment limits; `namespaces` is then `*: rw` and
  /// `__manage: rw`. A client that names no enrollment is answered as its
  /// Atsign's primary keys, as `AtClientImpl.create` takes a null enrollment
  /// id to mean the primary enrollment. Otherwise `namespaces` is its enrollment's grants, each
  /// `r` or `rw`, in the order they are recorded, and is empty when the
  /// enrollment holds none. Neither map can be changed.
  ///
  /// An approved enrollment's namespaces never change, so grants the keys
  /// store records for the enrollment are the atServer's: when it records
  /// them they answer, and the atServer is not asked. When it records none,
  /// the enrollment record is fetched once and kept for the life of the
  /// client; with no atServer in reach, a record an older at_onboarding_cli
  /// left in local storage answers until one is. A revoked or expired
  /// enrollment whose keys store records its grants still gets them here;
  /// the refusal comes from its first operation that reaches the atServer.
  ///
  /// Throws an [AtException] when it cannot tell, which is never to be read
  /// as "no limit": the record cannot be read, holds no namespaces, or holds
  /// an access that is not text. The one exception it throws that is not an
  /// [AtException] is [StoppedException], when a stopped client must ask its
  /// atServer; one whose keys store records its grants still answers them.
  /// With no grants recorded, an atServer that takes the connection and says
  /// nothing is waited for as `AtClientPreference.networkTimeout` allows, 30
  /// seconds by default for each network operation.
  Future<({bool isPrimary, Map<String, String> namespaces})> ownGrants() async {
    final enrollmentId = this.enrollmentId;
    if (isAtSignCredential(enrollmentId)) {
      return (
        isPrimary: true,
        namespaces: const {
          EnrollmentConstants.allNamespaces: 'rw',
          EnrollmentConstants.enrollManageNamespace: 'rw',
        }
      );
    }
    final local = getLocalSecondary();
    if (local == null) {
      throw AtEnrollmentException('Cannot read the grants of enrollment '
          '$enrollmentId: this client has no local secondary');
    }
    final Enrollment? record;
    try {
      record = await local.getEnrollmentDetails();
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
}
