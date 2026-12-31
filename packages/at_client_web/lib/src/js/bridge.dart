import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:at_client/at_client.dart'
    show
        AtClient,
        AtSignLogger,
        Atsign,
        CAncestor,
        CEvent,
        CItem,
        CItemAvailable,
        CItemDeleted,
        CItemExpiringSoon,
        CItemUpdated,
        CReadReceipt,
        CSubItemDeleted,
        CSubItemUpdated,
        InvalidAtSignException,
        PredicateOp;
import 'package:at_client/passkey.dart' show PasskeySession;
import 'package:web/web.dart' as web;

import '../collections/js_collections_adapter.dart';
import '../exceptions.dart';
import '../session/portal_session.dart';
import '../session/session_options.dart';
import '../session/session_queue.dart';
import '../session/session_transport.dart';
import '../session/session_transport_options.dart';
import '../session/web_passkey_entry.dart';
import 'error_codes.dart';
import '../session/at_client_session.dart';

/// Opens the session of a caller's [SessionOptions].
typedef OpenJsSession = Future<Session> Function(SessionOptions options);

/// Opens the passkey session [options] describes over [transport], returning
/// the session and the open queue key its client was opened under.
typedef OpenPasskeySession = Future<(PasskeySession, String)> Function(
    PasskeySessionOptions options, SessionTransportOptions transport);

final _logger = AtSignLogger('BridgeEntry');

/// The browser's [OpenJsSession], and the only place a session is opened: a
/// keys session on [portalSession] over [sessionTransport], a passkey session
/// on [passkeyLogin]. The session's `close()` awaits the stop of what was
/// opened: the client's own for keys, the passkey session's, which also
/// closes its vault, for a passkey.
Future<Session> _openSession(SessionOptions options,
    {SessionTransport? keysTransport, OpenPasskeySession? passkeyOpen}) async {
  final (AtClient client, Future<void> Function() stop, String lock) =
      switch (options) {
    KeysSessionOptions() => await _openKeys(options, keysTransport),
    PasskeySessionOptions() => await _openPasskey(options, passkeyOpen),
  };
  return sessionOver(client, stop, options, lock: lock);
}

/// [_openSession] with the keys transport and the passkey login left to the
/// caller. No barrel exports it: it exists for tests, to drive the real
/// openers over fakes.
final Future<Session> Function(SessionOptions options,
    {SessionTransport? keysTransport,
    OpenPasskeySession? passkeyOpen}) openJsSession = _openSession;

/// The [Session] [options] describes over [client], whose [stop] ends what
/// opened it, queued on [lock] if given. A construction that throws awaits
/// [stop] before rethrowing, queued on [lock] like the session's own close, so
/// an opened client or passkey session is never left running.
Future<Session> sessionOver(
    AtClient client, Future<void> Function() stop, SessionOptions options,
    {String? lock}) async {
  try {
    return AtClientSession(client,
        namespace: options.namespace,
        isNavigatorOnline: () => web.window.navigator.onLine,
        networkChanges: networkChanges(),
        warn: _logger.warning,
        stop: stop,
        lock: lock);
  } on Object {
    await (lock == null ? stop() : queuedOpen(lock, stop));
    rethrow;
  }
}

/// The default transport for a keys session: [sessionTransport] over
/// [options]' root. [_openKeys] takes a caller's transport or this one.
SessionTransport keysTransport(KeysSessionOptions options) =>
    sessionTransport(SessionTransportOptions(root: options.rootDomain));

Future<(AtClient, Future<void> Function(), String)> _openKeys(
    KeysSessionOptions options,
    [SessionTransport? transport]) async {
  final lock = keysOpenLock(options.atSign, options.keys);
  final client = await portalSession(
      atSign: options.atSign,
      app: options.namespace,
      keys: options.keys,
      transport: transport ?? keysTransport(options));
  return (client, client.stop, lock);
}

Future<(AtClient, Future<void> Function(), String)> _openPasskey(
    PasskeySessionOptions options,
    [OpenPasskeySession? login]) async {
  final (session, lock) = await (login ?? browserPasskeyOpener)(
      options, SessionTransportOptions(root: options.rootDomain));
  return (session.client, session.stop, lock);
}

/// The shape of [passkeyLogin], which [browserPasskeyOpener] calls.
typedef PasskeyLogin = Future<PasskeySession> Function(
    {required String atSign,
    required String app,
    required String rpId,
    required String rpName,
    SessionTransportOptions? transport,
    void Function(String lock)? onOpenLock});

/// The browser's passkey login, and the default a passkey session opens with:
/// [passkeyLogin] over [transport] for [options], also returning the open
/// queue key the client it opened ran under. A login that returns without
/// reporting that key has its session stopped and is refused with a
/// [StateError]. [login] is for tests, to see what it is called with; no caller
/// outside them passes it.
Future<(PasskeySession, String)> browserPasskeyOpener(
    PasskeySessionOptions options, SessionTransportOptions transport,
    {PasskeyLogin login = passkeyLogin}) async {
  String? lock;
  final session = await login(
      atSign: options.atSign,
      app: options.namespace,
      rpId: options.rpId,
      rpName: options.rpName,
      transport: transport,
      onOpenLock: (opened) => lock = opened);
  if (lock case final opened?) return (session, opened);
  // The login reported no open lock, so there is nothing to queue the stop on.
  await session.stop();
  throw StateError('the passkey login did not report its open lock');
}

/// An event each time the browser goes online or offline, so a session's
/// `waiting:network` and `waiting:server` follow it. The session [sessionOver]
/// builds is given this stream; no barrel exports it.
Stream<void> networkChanges() {
  late StreamController<void> controller;
  late final JSFunction listener;
  controller = StreamController<void>(
    onListen: () {
      listener = ((web.Event _) => controller.add(null)).toJS;
      web.window.addEventListener('online', listener);
      web.window.addEventListener('offline', listener);
    },
    onCancel: () {
      web.window.removeEventListener('online', listener);
      web.window.removeEventListener('offline', listener);
    },
  );
  return controller.stream;
}

/// A rejection reason: a plain object with `code` and `message`, never an
/// `Error`; a collection failure adds `id`, `owner`, `kind` and `failures`
/// where it has them, and the rejection of a bad address owner adds `id`.
/// `id`, `owner` and each failure's `recipient` are peer-chosen and so take the
/// message's bound: one line, at most [maxErrorMessageLength] long.
JSObject _toRejection(Object error) {
  final code = errorCodeOf(error);
  final reason = JSObject()..['code'] = code.toJS;
  reason['message'] = atErrorMessage(error).toJS;
  switch (error) {
    case JsCollectionsError():
      if (error.id case final id?) {
        reason['id'] = boundedRejectionText(id).toJS;
      }
      if (error.owner case final owner?) {
        reason['owner'] = boundedRejectionText(owner).toJS;
      }
      if (error.causeType case final kind?) reason['kind'] = kind.toJS;
      if (error.failures.isNotEmpty) {
        reason['failures'] = _toJs(
            [for (final failure in error.failures) _boundedFailure(failure)]);
      }
    case InvalidArgumentException(:final id?):
      reason['id'] = boundedRejectionText(id).toJS;
    default:
  }
  return reason;
}

/// A collection [failure] with its peer-chosen `recipient` bounded like the
/// rejection's own `id` and `owner`; every other field passes through.
Map<String, String> _boundedFailure(Map<String, String> failure) => {
      for (final MapEntry(:key, :value) in failure.entries)
        key: key == 'recipient' ? boundedRejectionText(value) : value,
    };

/// A promise of [body]'s result that rejects with a [_toRejection] of whatever
/// [body] throws.
JSPromise<T> _promise<T extends JSAny?>(FutureOr<T> Function() body) =>
    JSPromise<T>((JSFunction resolve, JSFunction reject) {
      Future<T>.sync(body).then((value) => resolve.callAsFunction(null, value),
          onError: (Object error) =>
              reject.callAsFunction(null, _toRejection(error)));
    }.toJS);

/// An argument error that names the parameter and the type it expects, never
/// the value received.
InvalidArgumentException _invalidArgument(String name, String type) =>
    InvalidArgumentException(name, expected: type);

InvalidArgumentException _missingArgument(String name) =>
    InvalidArgumentException.missing(name);

/// The rejection for an [ArgumentError] a session options constructor throws,
/// named by [ArgumentError.name]: every option it validates has its own
/// rejection, a refused `.atKeys` document is a [InvalidKeyException], and
/// any other [ArgumentError] is rethrown as it is.
Never _rejectOption(ArgumentError e) => throw switch (e.name) {
      'atSign' => _invalidArgument('atSign', 'a valid atSign'),
      'namespace' =>
        _invalidArgument('namespace', 'a non-empty namespace segment'),
      'rootDomain' => _invalidArgument('rootDomain', 'host or host:port'),
      'keys' => InvalidKeyException(KeyRefusal.keysDocument),
      'rpId' => _invalidArgument('rpId', 'a non-empty string'),
      'rpName' => _invalidArgument('rpName', 'a non-empty string'),
      _ => e,
    };

final JSObject _objectClass = globalContext['Object']! as JSObject;
final JSAny _objectPrototype = _objectClass['prototype']!;
final JSObject _arrayClass = globalContext['Array']! as JSObject;
final JSObject _reflect = globalContext['Reflect']! as JSObject;

/// `Object.is`, called from JS so its second argument can stay `undefined`.
final JSFunction _objectIs = _objectClass['is']! as JSFunction;

/// Whether [entry], an `Object.entries` pair, holds JS `undefined`. Only a
/// pair whose value reached Dart as null is asked: dart2wasm cannot tell
/// `undefined` from `null` once a value crosses, so the pair is sliced to
/// `[value]` in JS and handed to `Object.is(value)`, whose second argument is
/// then `undefined`, and which is true only for an undefined value.
bool _isUndefinedMember(JSArray<JSAny?> entry, JSAny? value) =>
    value.isUndefinedOrNull &&
    (_reflect.callMethodVarArgs('apply'.toJS, [
      _objectIs,
      null,
      entry.callMethod('slice'.toJS, 1.toJS)
    ])! as JSBoolean)
        .toDart;

/// The JS `Object.prototype.hasOwnProperty`, called with the object it is
/// asked about as its `this`: `Object.hasOwn` is missing on engines older than
/// ES2022, and `callMethod` on the prototype would bind the prototype itself.
final JSFunction _hasOwnProperty =
    (_objectPrototype as JSObject)['hasOwnProperty']! as JSFunction;

bool _hasOwn(JSObject object, String name) =>
    (_hasOwnProperty.callAsFunction(object, name.toJS)! as JSBoolean).toDart;

JSAny? _own(JSObject object, String name) =>
    _hasOwn(object, name) ? object[name] : null;

/// The JS `Reflect.get`, for [_ownMember] to bind to one member.
final JSFunction _reflectGet = _reflect['get']! as JSFunction;

/// The own member [name] of [object] (enumerable or not), read once, and
/// whether it holds JS `undefined`; null when [object] has no such own member.
/// As in [_isUndefinedMember], a value that reached Dart as null cannot be told
/// from `undefined` there, so the member is read JS-side into a one-element
/// array, which `Object.is(value)` then asks.
({JSAny? value, bool isUndefined})? _ownMember(JSObject object, String name) {
  if (!_hasOwn(object, name)) return null;
  final read = _reflectGet
      .callMethodVarArgs('bind'.toJS, [null, object, name.toJS]) as JSFunction;
  final box =
      <JSAny?>[object].toJS.callMethod('map'.toJS, read)! as JSArray<JSAny?>;
  final value = box.toDart[0];
  return (
    value: value,
    isUndefined: value.isUndefinedOrNull &&
        (_reflect.callMethodVarArgs('apply'.toJS, [_objectIs, null, box])!
                as JSBoolean)
            .toDart,
  );
}

bool _isArray(JSAny value) =>
    (_arrayClass.callMethod('isArray'.toJS, value)! as JSBoolean).toDart;

bool _isPlainObject(JSObject object) {
  if (_isArray(object)) return false;
  final proto = _objectClass.callMethod('getPrototypeOf'.toJS, object);
  if (proto == null || proto.isUndefinedOrNull) return true;
  return (_objectClass.callMethod('is'.toJS, proto, _objectPrototype)!
          as JSBoolean)
      .toDart;
}

String? _optionalString(JSAny? value, String name) {
  if (value == null || value.isUndefinedOrNull) return null;
  if (!value.isA<JSString>()) throw _invalidArgument(name, 'a string');
  return (value as JSString).toDart;
}

String _string(JSAny? value, String name) =>
    _optionalString(value, name) ?? (throw _missingArgument(name));

/// The `type` option: a non-empty string. The bound at_client puts on a
/// written type tag is at_client's to enforce; a tag over it or holding a line
/// break is passed through and refused when the collection opens.
String _typeTag(JSAny? value) {
  final tag = _string(value, 'type');
  if (tag.trim().isEmpty) {
    throw _invalidArgument('type', 'a non-empty string');
  }
  return tag;
}

String? _field(JSObject object, String name) =>
    _optionalString(_own(object, name), name);

bool _flag(JSObject object, String name) {
  final value = _own(object, name);
  if (value == null || value.isUndefinedOrNull) return false;
  if (!value.isA<JSBoolean>()) throw _invalidArgument(name, 'a boolean');
  return (value as JSBoolean).toDart;
}

JSObject _object(JSAny? value, String name) {
  if (value == null ||
      value.isUndefinedOrNull ||
      !value.isA<JSObject>() ||
      value.isA<JSFunction>() ||
      !_isPlainObject(value as JSObject)) {
    throw _invalidArgument(name, 'an object');
  }
  return value;
}

/// [value] as a plain object, or null when it is absent.
JSObject? _optionalObject(JSAny? value, String name) =>
    value == null || value.isUndefinedOrNull ? null : _object(value, name);

JSFunction? _optionalFunction(JSAny? value, String name) {
  if (value == null || value.isUndefinedOrNull) return null;
  if (!value.isA<JSFunction>()) throw _invalidArgument(name, 'a function');
  return value as JSFunction;
}

JSFunction _function(JSAny? value, String name) =>
    _optionalFunction(value, name) ?? (throw _missingArgument(name));

List<String> _strings(JSAny? value, String name) {
  if (value == null || value.isUndefinedOrNull) return const [];
  if (!value.isA<JSArray>()) {
    throw _invalidArgument(name, 'an array of strings');
  }
  return [
    for (final item in (value as JSArray<JSAny?>).toDart) _string(item, name)
  ];
}

/// The atSigns [value] names. A string that is not an atSign is refused as
/// the collection refusal it was before the adapter took typed atSigns,
/// carrying [id] and [owner] when the caller knows the item.
List<Atsign> _recipients(JSAny? value, String name,
    {String? id, String? owner}) {
  final raw = _strings(value, name);
  try {
    return [for (final atSign in raw) Atsign(atSign)];
  } on InvalidAtSignException {
    throw JsCollectionsError(CollectionFailure.invalidArgument,
        refusal: CollectionRefusal.atSign, id: id, owner: owner);
  }
}

/// The deepest nesting [_toDart] accepts and [_toJs] returns. A cyclic
/// page object reaches it instead of recursing until the stack overflows.
const _maxJsDepth = maxItemDataDepth;

/// The JS value [value] as plain Dart values: strings, bools, numbers
/// (integral ones as `int`), lists and string-keyed maps. An object member
/// whose value is JS `undefined` is dropped, as `JSON.stringify` drops it,
/// while an `undefined` array element or top-level value is null. Anything
/// else — a function, bigint, Date, Map, Set, RegExp, or typed array — is
/// refused naming [name].
Object? _toDart(JSAny? value, String name, [int depth = 0]) {
  if (value == null || value.isUndefinedOrNull) return null;
  if (value.isA<JSString>()) return (value as JSString).toDart;
  if (value.isA<JSBoolean>()) return (value as JSBoolean).toDart;
  if (value.isA<JSNumber>()) {
    final number = (value as JSNumber).toDartDouble;
    if (number.isFinite &&
        number == number.truncateToDouble() &&
        number.abs() <= 9007199254740991) {
      return number.toInt();
    }
    if (!number.isFinite) throw _invalidArgument(name, 'finite numbers only');
    return number;
  }
  if (value.isA<JSArray>()) {
    if (depth >= _maxJsDepth) {
      throw _invalidArgument(name, 'at most $_maxJsDepth levels deep');
    }
    return [
      for (final item in (value as JSArray<JSAny?>).toDart)
        _toDart(item, name, depth + 1)
    ];
  }
  if (value.isA<JSObject>() && !value.isA<JSFunction>()) {
    final object = value as JSObject;
    if (!_isPlainObject(object)) {
      throw _invalidArgument(name, 'plain JSON values');
    }
    if (depth >= _maxJsDepth) {
      throw _invalidArgument(name, 'at most $_maxJsDepth levels deep');
    }
    // One pass: each own enumerable member is read once, by `Object.entries`,
    // and an undefined member is dropped.
    final entries = _objectClass.callMethod('entries'.toJS, object)!
        as JSArray<JSArray<JSAny?>>;
    return <String, dynamic>{
      for (final entry in entries.toDart)
        if (entry.toDart case [final key, final value]
            when !_isUndefinedMember(entry, value))
          (key! as JSString).toDart: _toDart(value, name, depth + 1)
    };
  }
  throw _invalidArgument(name, 'plain JSON values');
}

/// [value] (Dart values, as [_toDart] makes them) as JS values. A map
/// becomes an object with no prototype, so a key such as `__proto__` or
/// `toString` is data and never reaches `Object.prototype`. Nesting past
/// [_maxJsDepth] containers, counted as in [_toDart], throws
/// [itemTooDeep] before any recursion goes deeper.
JSAny? _toJs(Object? value, [int depth = 0]) {
  final isContainer = value is Map<Object?, Object?> || value is Iterable;
  if (isContainer && depth >= _maxJsDepth) throw itemTooDeep();
  return switch (value) {
    null => null,
    String s => s.toJS,
    bool b => b.toJS,
    num n => n.toDouble().toJS,
    Map<Object?, Object?> m => _bareObject(m, depth + 1),
    Iterable<Object?> l => [for (final item in l) _toJs(item, depth + 1)].toJS,
    _ => throw StateError('not a plain value: ${value.runtimeType}'),
  };
}

JSObject _bareObject(Map<Object?, Object?> map, int depth) {
  final object =
      _objectClass.callMethodVarArgs('create'.toJS, [null])! as JSObject;
  map.forEach((k, v) => object[k! as String] = _toJs(v, depth));
  return object;
}

/// [map] as a plain object whose values are [_toJs]s.
JSObject _envelope(Map<String, Object?> map) {
  final object = JSObject();
  map.forEach((k, v) => object[k] = _toJs(v));
  return object;
}

/// [event] as the JS object the caller sees. Its `id`, `owner` and `from`
/// are peer-chosen, and so are each ancestry entry's `id`, `subName` and
/// `owner` (see [_ancestry]), so all take the rejection bound: one line, at
/// most [maxErrorMessageLength] long. Every other field, the payload
/// included, is delivered as received. A [CEvent] subclass this bridge does
/// not know arrives as `unknown`.
JSObject _eventObject(CEvent event) {
  final id = boundedRejectionText(event.id);
  final owner = boundedRejectionText(event.owner.toString());
  return _envelope(switch (event) {
    CItemUpdated() => {
        'type': 'updated',
        'id': id,
        'owner': owner,
      },
    CItemDeleted(:final wasExpired) => {
        'type': 'deleted',
        'id': id,
        'owner': owner,
        'wasExpired': wasExpired,
      },
    CItemAvailable(:final availableAt) => {
        'type': 'available',
        'id': id,
        'owner': owner,
        'availableAt': availableAt.millisecondsSinceEpoch,
      },
    CItemExpiringSoon(:final expiresAt, :final leadTime) => {
        'type': 'expiringSoon',
        'id': id,
        'owner': owner,
        'expiresAt': expiresAt.millisecondsSinceEpoch,
        'leadTimeMs': leadTime.inMilliseconds,
      },
    CReadReceipt(:final from, :final readAt) => {
        'type': 'readReceipt',
        'id': id,
        'owner': owner,
        'from': boundedRejectionText(from.toString()),
        'readAt': readAt.millisecondsSinceEpoch,
      },
    CSubItemUpdated(:final ancestry) || CSubItemDeleted(:final ancestry) => {
        'type': event is CSubItemUpdated ? 'subItemUpdated' : 'subItemDeleted',
        'id': id,
        'owner': owner,
        'ancestry': _ancestry(ancestry),
      },
    _ => {
        'type': 'unknown',
        'id': id,
        'owner': owner,
      },
  });
}

/// [ancestry] as JS objects. Each entry's `id`, `subName` and `owner` are
/// peer-chosen and bounded like the event's own fields: one line, at most
/// [maxErrorMessageLength] long. An absent `owner` stays `null`.
List<Map<String, Object?>> _ancestry(List<CAncestor> ancestry) => [
      for (final ancestor in ancestry)
        {
          'id': boundedRejectionText(ancestor.id),
          'subName': boundedRejectionText(ancestor.subName),
          'owner': switch (ancestor.owner) {
            final owner? => boundedRejectionText(owner.toString()),
            null => null,
          },
        }
    ];

void _reportStreamError(JSFunction? report, Object error, String source) {
  if (report != null) {
    report.callAsFunction(null, _toRejection(error));
  } else {
    web.console.warn(
        'at_client_web: a $source error was dropped (${errorCodeOf(error)})'
            .toJS);
  }
}

/// The atKey text [value] names (for example `@bob:note.wavi@alice`). A
/// value that is not a string is an [InvalidKeyException] naming `key`; the
/// text itself is parsed once, in the session, never here.
String _jsKey(JSAny? value) {
  try {
    return _string(value, 'key');
  } on InvalidArgumentException catch (e) {
    throw InvalidKeyException.field(e);
  }
}

/// The JS surface of one open client, as `AtClient` in the TypeScript
/// package wraps it. Only the members carrying a member-level `@JSExport`
/// reach JS.
class BridgeSession {
  BridgeSession(this._session);

  final Session _session;

  /// Sends [value] on the atKey [key] gives as text; true only once the
  /// atServer reports it delivered. Bad key text rejects with `bad_key`, and
  /// a failed notify with `notify_failed`, `offline` or `timeout`.
  @JSExport()
  JSPromise<JSBoolean> notify(JSAny? key, JSAny? value) => _promise(() async =>
      (await _session.notify(_jsKey(key), _string(value, 'value'))).toJS);

  /// Calls [callback] with each notification matching [regex] as
  /// `{id, from, key, keyParts, value, epochMillis, operation}`, and
  /// [onError], when given, with the `{code, message}` of each error on the
  /// stream (without it the error is logged); returns the function that
  /// unsubscribes, or, when it cannot subscribe, the `{code, message}` object
  /// the promises reject with. It does not throw: a Dart `throw` reaches JS
  /// wrapped, with no `code` for the caller to read. `id` and `key` are
  /// peer-chosen, so both take the rejection bound: one line, at most
  /// [maxErrorMessageLength] long. `from` is the verified key owner,
  /// `keyParts` carries the key's parsed `name`, `namespace`, `sharedWith`
  /// and `sharedBy` (a null `namespace` or `sharedWith` stays null) and its
  /// `isPublic` and `isCached` flags, and `value` is the notification's
  /// payload, delivered as received.
  @JSExport()
  JSAny subscribe([JSAny? regex, JSAny? callback, JSAny? onError]) {
    try {
      final pattern = _string(regex, 'regex');
      final deliver = _function(callback, 'callback');
      final report = _optionalFunction(onError, 'onError');
      final unsubscribe = _session.subscribe(
        pattern,
        (n) {
          deliver.callAsFunction(
              null,
              _envelope({
                'id': boundedRejectionText(n.id),
                'from': n.from,
                'key': boundedRejectionText(n.key),
                'keyParts': {
                  'name': n.keyParts.name,
                  'namespace': n.keyParts.namespace,
                  'sharedWith': n.keyParts.sharedWith,
                  'sharedBy': n.keyParts.sharedBy,
                  'isPublic': n.keyParts.isPublic,
                  'isCached': n.keyParts.isCached,
                },
                'value': n.value,
                'epochMillis': n.epochMillis,
                'operation': n.operation,
              }));
        },
        onError: (error) {
          _reportStreamError(report, error, 'subscription');
        },
      );
      return unsubscribe.toJS;
    } on Object catch (error) {
      return _toRejection(error);
    }
  }

  /// The session's atSign, in `@name` form, lower case and without dots: the
  /// canonical form to compose keys with. It is a read of what the session
  /// already holds, so it still answers once the session is closed and never
  /// calls the atServer.
  @JSExport()
  JSString atSign() => _session.atSign.toJS;

  /// The connection status: `connecting`, `connected`, `waiting:network`,
  /// `waiting:server` or `waiting:auth`.
  @JSExport()
  JSString status() => _session.status.toJS;

  /// Calls [callback] with each later change of [status]; returns the
  /// function that stops it, or the `{code, message}` object when it cannot.
  @JSExport()
  JSAny onStatus([JSAny? callback]) {
    try {
      final deliver = _function(callback, 'callback');
      final stop =
          _session.onStatus((s) => deliver.callAsFunction(null, s.toJS));
      return stop.toJS;
    } on Object catch (error) {
      return _toRejection(error);
    }
  }

  /// The collection [name] holding items tagged `opts.type`; `opts` may add
  /// `eventSource` (`data`, `notifs` or `both`) and `expiration`, in
  /// milliseconds (seven days by default).
  @JSExport()
  JSPromise<JSObject> collection(JSAny? name, JSAny? opts) =>
      _promise(() async {
        final options = _object(opts, 'opts');
        final expiration = _own(options, 'expiration');
        final adapter = await _session.collection(_string(name, 'name'),
            type: _typeTag(_own(options, 'type')),
            eventSource: _field(options, 'eventSource'),
            expirationMs: expiration == null || expiration.isUndefinedOrNull
                ? null
                : _wholeNumber(expiration, 'expiration'));
        return createJSInteropWrapper(
            BridgeCollection(adapter, _session.atSign));
      });

  /// A one-time passcode for a new device to enroll with.
  @JSExport()
  JSPromise<JSString> otp() =>
      _promise(() async => (await _session.otp()).toJS);

  /// The requests awaiting a decision, each `{id, appName, deviceName,
  /// namespaces}` with `namespaces` mapping a namespace to its access.
  /// `appName`, `deviceName` and each namespace key are peer-chosen, so each
  /// takes the rejection bound: one line, at most [maxErrorMessageLength]
  /// long. `id` is the atServer's own enrollment id, returned as served.
  @JSExport()
  JSPromise<JSArray<JSObject>> pendingEnrollments() => _promise(() async => [
        for (final e in await _session.pendingEnrollments())
          _envelope({
            'id': e.id,
            'appName': boundedRejectionText(e.appName),
            'deviceName': boundedRejectionText(e.deviceName),
            'namespaces': {
              for (final MapEntry(:key, :value) in e.namespaces.entries)
                boundedRejectionText(key): value,
            },
          })
      ].toJS);

  /// Approves the request [id] for exactly what it asked for.
  @JSExport()
  JSPromise<JSAny?> approve(JSAny? id) => _promise(() async {
        await _session.approve(_string(id, 'id'));
        return null;
      });

  @JSExport()
  JSPromise<JSAny?> deny(JSAny? id) => _promise(() async {
        await _session.deny(_string(id, 'id'));
        return null;
      });

  @JSExport()
  JSPromise<JSAny?> close() => _promise(() async {
        await _session.close();
        return null;
      });
}

int _wholeNumber(JSAny? value, String name) {
  final n = _toDart(value, name);
  if (n is! int) throw _invalidArgument(name, 'a whole number');
  return n;
}

/// The where-clause ops that compare against their `value`; `isNull` and
/// `isNotNull` read none.
const _comparisonOps = {
  PredicateOp.eq,
  PredicateOp.neq,
  PredicateOp.lt,
  PredicateOp.lte,
  PredicateOp.gt,
  PredicateOp.gte,
};

/// The JS surface of one collection: the adapter's eight operations on JS
/// values. Items are addressed `{id, owner}`, `owner` being this session's
/// atSign when left out. Only the members carrying a member-level `@JSExport`
/// reach JS.
class BridgeCollection {
  BridgeCollection(this._adapter, this._self);

  final ItemCollection _adapter;
  final String _self;

  ItemAddress _address(JSAny? value) {
    final object = _object(value, 'address');
    final id = _string(_own(object, 'id'), 'id');
    final rawOwner = _field(object, 'owner');
    try {
      return (id: id, owner: Atsign(rawOwner ?? _self));
    } on InvalidAtSignException {
      throw InvalidArgumentException('owner',
          expected: 'a valid atSign', id: id);
    }
  }

  Map<String, dynamic> _data(JSAny? value) {
    _object(value, 'data');
    return _toDart(value, 'data')! as Map<String, dynamic>;
  }

  /// The item as an object whose `data` is converted from depth 0, so the
  /// cap counts the data's own levels and not the envelope around it. Every
  /// identifier field — `id`, `owner` and each `sharedWith` entry — passes as
  /// the adapter gives it, because a caller addresses the item by them. The
  /// `type` is a peer-chosen tag: it reaches JS as one line of at most 128
  /// characters, clipped with `...` when longer, as an event's or an unreadable
  /// entry's text does ([boundedRejectionText]).
  JSObject _item(CItem<Map<String, dynamic>> item) {
    try {
      return _envelope({
        'id': item.id,
        'owner': item.owner.toString(),
        'type': boundedRejectionText(item.type),
        'data': item.obj,
        'sharedWith': [for (final owner in item.sharedWith) owner.toString()],
        'createdAt': item.createdAt.millisecondsSinceEpoch,
        'expiresAt': item.expiresAt.millisecondsSinceEpoch,
        'availableAt': item.availableAt?.millisecondsSinceEpoch,
      });
    } on JsCollectionsError catch (e) {
      if (e.kind == CollectionFailure.tooDeep &&
          (e.id == null || e.owner == null)) {
        throw itemTooDeep(
          id: e.id ?? item.id,
          owner: e.owner ?? item.owner.toString(),
        );
      }
      rethrow;
    }
  }

  /// `{items, unreadable}`: the unreadable records carry a peer-chosen id and
  /// owner, so both take the rejection bound: one line, at most
  /// [maxErrorMessageLength] long.
  JSObject _listing(ItemListing listing) => JSObject()
    ..['items'] = [for (final item in listing.items) _item(item)].toJS
    ..['unreadable'] = _toJs([
      for (final u in listing.unreadable)
        {
          'id': boundedRejectionText(u.id),
          'owner': boundedRejectionText(u.owner.toString()),
          'code': collectionErrorCode(u.kind)
        }
    ]);

  /// Creates an item from `data`; `opts` may name its `id` and who it is
  /// `sharedWith`.
  @JSExport()
  JSPromise<JSObject> create(JSAny? data, [JSAny? opts]) => _promise(() async {
        final options = _optionalObject(opts, 'opts');
        final id = options == null ? null : _field(options, 'id');
        return _item(await _adapter.create(_data(data),
            id: id,
            sharedWith: options == null
                ? const []
                : _recipients(_own(options, 'sharedWith'), 'sharedWith',
                    id: id, owner: _self)));
      });

  /// The item at `address`, or null.
  @JSExport()
  JSPromise<JSAny?> get(JSAny? address) => _promise(() async {
        final item = await _adapter.get(_address(address));
        return item == null ? null : _item(item);
      });

  /// `{items, unreadable}`: every readable item.
  @JSExport()
  JSPromise<JSObject> list() => _promise(() async {
        return _listing(await _adapter.list());
      });

  /// `{items, unreadable}`: the items matching every `{path, op, value}` of
  /// `where`.
  @JSExport()
  JSPromise<JSObject> query(JSAny? where) => _promise(() async {
        if (where == null || !where.isA<JSArray>()) {
          throw _invalidArgument('where', 'an array');
        }
        final clauses = [
          for (final raw in (where as JSArray<JSAny?>).toDart)
            () {
              final clause = _object(raw, 'where');
              final rawOp = _own(clause, 'op');
              final rawPath = _own(clause, 'path');
              final member = _ownMember(clause, 'value');
              final hasValue = member != null && !member.isUndefined;
              final rawValue = hasValue ? member.value : null;
              final rawOpStr = _string(rawOp, 'op');
              final op = whereOps[rawOpStr];
              if (op == null) {
                throw JsCollectionsError(CollectionFailure.invalidArgument,
                    refusal: CollectionRefusal.whereOperator,
                    subject: rawOpStr);
              }
              if (_comparisonOps.contains(op) && !hasValue) {
                throw _invalidArgument(
                    'value', 'a value; use isNull to match a missing field');
              }
              return (
                path: _string(rawPath, 'path'),
                op: op,
                value: _toDart(rawValue, 'value'),
              );
            }()
        ];
        return _listing(await _adapter.query(clauses));
      });

  /// Replaces the data of the item at `address`.
  @JSExport()
  JSPromise<JSObject> update(JSAny? address, JSAny? data) => _promise(() async {
        return _item(await _adapter.update(_address(address), _data(data)));
      });

  /// Adds the atSigns of `atSigns` to the item's recipients.
  @JSExport()
  JSPromise<JSObject> share(JSAny? address, JSAny? atSigns) =>
      _promise(() async {
        final item = _address(address);
        return _item(await _adapter.share(
            item,
            _recipients(atSigns, 'atSigns',
                id: item.id, owner: item.owner.toString())));
      });

  /// Deletes the item at `address`; `opts.cascade` removes its sub-items too.
  @JSExport()
  JSPromise<JSAny?> remove(JSAny? address, [JSAny? opts]) => _promise(() async {
        final options = _optionalObject(opts, 'opts');
        await _adapter.remove(_address(address),
            cascade: options != null && _flag(options, 'cascade'));
        return null;
      });

  /// Calls `onEvent` with each event of the collection and `onError`, when
  /// given, with the `{code, message}` of each error on the stream; returns
  /// the function that stops watching, or the rejection object when it
  /// cannot start. `id`, `owner` and `from` are peer-chosen, and so are each
  /// ancestry entry's `id`, `subName` and `owner`, so all take the rejection
  /// bound: one line, at most [maxErrorMessageLength] long. Every other field,
  /// the payload included, is delivered as received.
  @JSExport()
  JSAny watch(JSAny? onEvent, [JSAny? onError]) {
    try {
      final deliver = _function(onEvent, 'onEvent');
      final report = _optionalFunction(onError, 'onError');
      final cancel = _adapter.watch(
        (event) {
          deliver.callAsFunction(null, _eventObject(event));
        },
        onError: (error) {
          _reportStreamError(report, error, 'watch');
        },
      );
      return (() {
        unawaited(cancel().catchError((Object _) {
          _logger.warning('Failed to cancel collection watch');
        }));
      }).toJS;
    } on Object catch (error) {
      return _toRejection(error);
    }
  }
}

/// The JS surface of the package: what `AtClient.create` calls.
///
/// The opener and the secure-context check are injectable; they default to
/// this browser's.
/// Only the members carrying a member-level `@JSExport` reach JS.
class BridgeEntry {
  BridgeEntry({OpenJsSession? open, bool Function()? isSecureContext})
      : _open = open ?? _openSession,
        _isSecureContext = isSecureContext ?? _pageIsSecure;

  final OpenJsSession _open;
  final bool Function() _isSecureContext;

  static bool _pageIsSecure() => web.window.isSecureContext;

  /// Opens a session for `{atSign, namespace, passkey?, rpId?, rpName?,
  /// keys?, rootDomain?}`: `passkey: true` asks for the passkey sign-in
  /// [rpId] and [rpName] name, and `keys` is then not read; otherwise `keys`
  /// is the `.atKeys` document, as its JSON text or as an object.
  /// `rootDomain` is `host` or `host:port`. The returned session is the
  /// caller's: `close()` is the caller's to call, and nothing closes it on
  /// its own.
  @JSExport()
  JSPromise<JSObject> create(JSAny? opts) => _promise(() async {
        if (!_isSecureContext()) {
          throw UnsupportedOperationException(
              UnsupportedOperation.secureContext);
        }
        final options = _options(opts);
        // A second open of an atSign as an enrollment that is already open
        // throws `AlreadyOpenSessionError`, and a store held open by another
        // process `AtStorageInUseException`; `error_codes.dart` maps both to
        // `already_open`. Every other StateError stays `internal`.
        final session = await _open(options);
        return createJSInteropWrapper(BridgeSession(session));
      });

  /// The [SessionOptions] [opts] names. The options validate their own
  /// fields; the bridge words what it says of each.
  SessionOptions _options(JSAny? opts) {
    final object = _object(opts, 'opts');
    final atSign = _string(_own(object, 'atSign'), 'atSign');
    final namespace = _string(_own(object, 'namespace'), 'namespace');
    final rootDomain = _field(object, 'rootDomain');
    if (_flag(object, 'passkey')) {
      final rpId = _string(_own(object, 'rpId'), 'rpId');
      final rpName = _string(_own(object, 'rpName'), 'rpName');
      try {
        return PasskeySessionOptions(
            atSign: atSign,
            namespace: namespace,
            rpId: rpId,
            rpName: rpName,
            rootDomain: rootDomain);
      } on ArgumentError catch (e) {
        _rejectOption(e);
      }
    }
    final keys = _keys(_own(object, 'keys'));
    try {
      return KeysSessionOptions(
          atSign: atSign,
          namespace: namespace,
          keys: keys,
          rootDomain: rootDomain);
    } on ArgumentError catch (e) {
      _rejectOption(e);
    }
  }

  Map<String, dynamic> _keys(JSAny? value) {
    final Object? document;
    if (value != null && value.isA<JSString>()) {
      try {
        document = jsonDecode((value as JSString).toDart);
      } on FormatException {
        throw InvalidKeyException(KeyRefusal.keysJson);
      }
      if (document is! Map<String, dynamic>) {
        throw InvalidKeyException(KeyRefusal.keysDocument);
      }
      return document;
    }
    document = _toDart(_object(value, 'keys'), 'keys');
    if (document is! Map<String, dynamic>) {
      throw _invalidArgument('keys', 'an .atKeys JSON object or its text');
    }
    return document;
  }
}
