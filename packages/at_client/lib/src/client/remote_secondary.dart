import 'dart:async';
import 'dart:convert' show jsonDecode, jsonEncode;

import 'package:at_auth/at_auth.dart'
    show
        AtKeysIo,
        authenticatorFor,
        authenticatorForCramSecret,
        authenticatorForPrivateKey;

import 'package:at_client/src/client/secondary.dart';
import 'package:at_client/src/lifecycle/at_connection.dart';
import 'package:at_client/src/preference/at_client_preference.dart';
import 'package:at_client/src/preference/client_config.dart';
import 'package:at_client/src/service/notification_service.dart'
    show AtNotifyErrorReplyException;
import 'package:at_client/src/util/at_client_util.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:at_utils/at_utils.dart';
import 'package:meta/meta.dart';

/// The exception [e], which a command threw as an `AtLookUpException`, is
/// reported as: the one its code stands for, with [e] as its original error.
@internal
AtException atExceptionOf(AtLookUpException e) =>
    AtExceptionUtils.get(e.errorCode, e.errorMessage)..originalError = e;

/// Contains methods used to execute verbs on remote secondary server of the atSign.
class RemoteSecondary implements Secondary {
  late final AtSignLogger logger;

  late String _atSign;

  late AtClientPreference _preference;

  late AtLookUp atLookUp;

  /// The atDirectory lookup this connection resolves its atServer with, or
  /// null to read the process-wide one per lookup.
  SecondaryAddressFinder? _secondaryAddressFinder;

  /// The keystore an authenticator reads, when this client was given one.
  AtKeysIo? _atKeysIo;

  /// The legacy credential, for a client that was given no keystore.
  String? _privateKey;
  String? _cramSecret;

  /// The enrollment the next authenticator built by [_installAuthenticator]
  /// should declare.
  String? _enrollmentId;

  /// Where this connection's outcomes are reported, when the client gave it
  /// one: every verb that comes back says online, every one that cannot get
  /// out or is refused says which.
  AtConnection? _connection;

  void _reportSuccess() => _connection?.report(AtConnectionState.online());

  void _reportFailure(Object error) {
    final state = classifyConnectionFailure(error);
    if (state != null) _connection?.report(state);
  }

  /// Hands the lookup the authenticator [clientAuthenticator] builds from
  /// this client's credentials, leaving it as it was when they hold none.
  void _installAuthenticator() {
    final authenticator = clientAuthenticator(_atSign,
        atKeysIo: _atKeysIo,
        privateKey: _privateKey,
        cramSecret: _cramSecret,
        enrollmentId: _enrollmentId,
        clientConfig: _getClientConfig());
    if (authenticator != null) atLookUp.authenticator = authenticator;
  }

  /// [connection] is the client's connection state, which every verb here
  /// then reports into; a secondary built without one reports nowhere.
  ///
  /// [lookUps] builds the connection unless [atLookUp] is one to use instead.
  /// [secondaryAddressFinder] resolves the atServer address; with none,
  /// [lookUps] finds it its own way.
  RemoteSecondary(String atSign, AtClientPreference preference,
      {String? privateKey,
      AtLookUp? atLookUp,
      String? enrollmentId,
      AtKeysIo? atKeysIo,
      AtConnection? connection,
      SecondaryAddressFinder? secondaryAddressFinder,
      required AtLookUpFactory lookUps}) {
    _atSign = AtUtils.fixAtSign(atSign);
    _secondaryAddressFinder = secondaryAddressFinder;
    logger = AtSignLogger('RemoteSecondary ($_atSign)');
    _preference = preference;
    _connection = connection;
    _atKeysIo = atKeysIo;
    _privateKey = privateKey;
    _cramSecret = preference.cramSecret;
    _enrollmentId = enrollmentId;
    // Credentials travel as an authenticator, which _installAuthenticator
    // supplies below from whichever of the four shapes this client holds -
    // none of them are set on the lookup itself.
    this.atLookUp = atLookUp ??
        lookUps(
          atSign: atSign,
          rootDomain: AtRootDomain(preference.rootDomain, preference.rootPort),
          authenticator: null,
          secondaryAddressFinder: secondaryAddressFinder,
        );
    _installAuthenticator();
  }

  /// [clientConfigOf] this client's particulars, with the client's id and,
  /// when set, its platform.
  Map<String, String> _getClientConfig() {
    final particulars = _preference.atClientParticulars;
    return {
      ...clientConfigOf(particulars),
      AtConstants.clientId: particulars.clientId,
      if (particulars.platform.isNotNull)
        AtConstants.platform: particulars.platform!,
    };
  }

  /// Executes the command returned by [VerbBuilder] on a remote
  /// secondary server. Authentication is handled by the injected
  /// `AtLookUp`. [cameFromServer] is accepted for [Secondary] interface
  /// compatibility and ignored — remote secondaries don't have a
  /// client→server sync queue to skip enqueuing into.
  @override
  Future<String> executeVerb(VerbBuilder builder,
          {bool cameFromServer = false}) =>
      _execute(builder, typedReply: false);

  /// Sends [builder]'s `notify:` as [executeVerb] does, and throws the
  /// atServer's `error:` reply that names a code as an
  /// [AtNotifyErrorReplyException], which for AT0015 is also the
  /// [AtKeyNotFoundException] notify's result carries for that code.
  @internal
  Future<String> executeNotify(NotifyVerbBuilder builder) =>
      _execute(builder, typedReply: true);

  Future<String> _execute(VerbBuilder builder,
      {required bool typedReply}) async {
    _throwIfStopped();
    try {
      String verbResult;
      logger.finer('Command sent to server: ${builder.buildCommand()}');
      verbResult = (await atLookUp.executeVerb(builder))!;
      logger.finer('Response from server: $verbResult');
      _reportSuccess();
      return verbResult;
    } on AtException catch (e) {
      _reportFailure(e);
      throw e
        ..stack(AtChainedException(_getIntent(builder),
            ExceptionScenario.remoteVerbExecutionFailed, e.message));
    } on AtLookUpException catch (e) {
      _reportFailure(e);
      final exception = _thrownFor(e, typedReply: typedReply);
      throw exception
        ..stack(AtChainedException(_getIntent(builder),
            ExceptionScenario.remoteVerbExecutionFailed, exception.message));
    }
  }

  /// What [e] is thrown to this secondary's callers as: the
  /// [UnAuthenticatedException] it wraps, as the authenticator threw it; when
  /// [typedReply], the atServer's reply naming a code as an
  /// [AtNotifyErrorReplyException]; or the exception [e]'s code stands for,
  /// with [e] as its original error.
  AtException _thrownFor(AtLookUpException e, {required bool typedReply}) {
    final cause = e.cause;
    if (cause is UnAuthenticatedException) return cause;
    if (typedReply && e.isErrorReply) {
      return e.errorCode == 'AT0015'
          ? _KeyNotFoundReply(e.errorMessage)
          : AtNotifyErrorReplyException(e.errorMessage, errorCode: e.errorCode);
    }
    return atExceptionOf(e);
  }

  Future<String> executeAndParse(VerbBuilder builder) async {
    // ignore: prefer_typing_uninitialized_variables
    var verbResult;
    try {
      verbResult = await executeVerb(builder);
      verbResult = verbResult.replaceFirst(RegExp('^data:'), '');
    } on AtException catch (e) {
      throw e
        ..stack(AtChainedException(Intent.fetchData,
            ExceptionScenario.remoteVerbExecutionFailed, e.message));
    }
    return verbResult;
  }

  /// Sends the commands [builders] build to the atServer as one authenticated
  /// `batch:` request, in order, and returns what it answered each with, at
  /// the entry's own position.
  ///
  /// The atServer runs the entries one after another and answers each on its
  /// own, so one entry's refusal says nothing of another's: an answer with no
  /// `data` carries the entry's error code and message, and an entry the reply
  /// does not mention carries neither.
  ///
  /// Throws what [executeCommand] throws when the batch itself fails.
  @internal
  Future<List<Response>> executeBatch(List<VerbBuilder> builders) async {
    final requests = [
      for (var i = 0; i < builders.length; i++)
        BatchRequest(i + 1, VerbUtil.replaceNewline(_commandOf(builders[i])))
    ];
    final reply =
        await executeCommand('batch:${jsonEncode(requests)}\n', auth: true);
    final entries =
        jsonDecode((reply ?? '').replaceFirst(RegExp('^data:'), '')) as List;
    final answers = List.generate(
        builders.length,
        (_) => Response()
          ..isError = true
          ..errorMessage = 'the atServer gave no answer for this entry, so '
              'whether it ran is unknown');
    for (final entry in entries.cast<Map>()) {
      final response = entry['response'] as Map;
      answers[(entry['id'] as int) - 1] = Response.fromJson(response)
        ..isError = response['data'] == null;
    }
    return answers;
  }

  /// [builder]'s command without its closing newline, as a batch entry is
  /// written.
  String _commandOf(VerbBuilder builder) {
    final command = builder.buildCommand();
    return command.endsWith('\n')
        ? command.substring(0, command.length - 1)
        : command;
  }

  Future<String?> executeCommand(String atCommand, {bool auth = false}) async {
    _throwIfStopped();
    if (atCommand.length > _preference.maxDataSize) {
      throw BufferOverFlowException(
          'The length of value exceeds the maximum allowed length. Maximum buffer size is ${_preference.maxDataSize} bytes. Found ${atCommand.length} bytes');
    }
    try {
      String? verbResult;
      verbResult = await atLookUp.executeCommand(atCommand, auth: auth);
      // NOTE: only an authenticated command proves the credentials; an
      // unauthenticated one that comes back says the atServer is reachable,
      // which is not the same thing, and is reported by the next one.
      if (auth) _reportSuccess();
      return verbResult;
    } on AtException catch (e) {
      _reportFailure(e);
      e.stack(AtChainedException(Intent.fetchData,
          ExceptionScenario.remoteVerbExecutionFailed, e.message));
      rethrow;
    } on AtLookUpException catch (e) {
      _reportFailure(e);
      final exception = atExceptionOf(e);
      throw exception
        ..stack(AtChainedException(Intent.fetchData,
            ExceptionScenario.remoteVerbExecutionFailed, exception.message));
    }
  }

  /// Executes sync verb on the remote server. Return commit entries greater than [lastSyncedId].
  Future<String?> sync(int lastSyncedId, {String? regex}) async {
    _throwIfStopped();
    var syncVerbBuilder = SyncVerbBuilder()
      ..commitId = lastSyncedId
      ..regex = regex
      ..limit = _preference.syncPageLimit;

    var atCommand = syncVerbBuilder.buildCommand();
    try {
      final result = await atLookUp.executeCommand(atCommand, auth: true);
      _reportSuccess();
      return result;
    } catch (e) {
      _reportFailure(e);
      rethrow;
    }
  }

  /// The address of this atSign's atServer, from the finder this was given
  /// or else the one its lookup connects through.
  Future<String?> findSecondaryUrl() async {
    var secondaryAddress =
        await (_secondaryAddressFinder ?? atLookUp.secondaryAddressFinder)
            .findSecondary(_atSign);
    return secondaryAddress.toString();
  }

  Intent _getIntent(VerbBuilder builder) {
    if (builder is NotifyVerbBuilder) {
      return Intent.notifyData;
    }
    if (builder is UpdateVerbBuilder) {
      return Intent.shareData;
    }
    if (builder is SyncVerbBuilder) {
      return Intent.syncData;
    }
    return Intent.fetchData;
  }

  /// Closes the connection and ends this remote secondary for good: every
  /// later call through it fails with [StoppedException]. A connection meant
  /// to be re-established uses [AtLookupMuxable.dropConnection] instead.
  Future<void> closeConnection() async {
    _stopped = true;
    await atLookUp.stop();
  }

  bool _stopped = false;

  void _throwIfStopped() {
    if (_stopped) {
      throw StoppedException('the connection for $_atSign has been stopped');
    }
  }
}

/// The authenticator a client's connections share, built from the first of
/// the credentials the caller passes: a keystore [atKeysIo], a bare PKAM
/// [privateKey], a CRAM [cramSecret]. Null when none is passed, which is a
/// real mode: an OTP enrollment's submit runs unauthenticated.
///
/// Its `from:` carries [clientConfig], as at_auth completes it.
AtAuthenticator? clientAuthenticator(
  String atSign, {
  AtKeysIo? atKeysIo,
  String? privateKey,
  String? cramSecret,
  String? enrollmentId,
  required Map<String, dynamic> clientConfig,
}) {
  if (atKeysIo != null) {
    return authenticatorFor(atKeysIo, atSign,
        enrollmentId: enrollmentId, clientConfig: clientConfig);
  }
  if (privateKey != null) {
    return authenticatorForPrivateKey(atSign, privateKey,
        enrollmentId: enrollmentId, clientConfig: clientConfig);
  }
  if (cramSecret != null) {
    return authenticatorForCramSecret(atSign, cramSecret,
        clientConfig: clientConfig);
  }
  return null;
}

/// The atServer's AT0015 reply to a `notify:`: the typed reply, and also the
/// [AtKeyNotFoundException] notify's result carries for that code.
class _KeyNotFoundReply extends AtKeyNotFoundException
    implements AtNotifyErrorReplyException {
  _KeyNotFoundReply(super.message);

  @override
  String get errorCode => 'AT0015';

  @override
  bool get isRefusedForGood => false;
}
