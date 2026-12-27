// Copyright (c) 2023 Sendbird, Inc. All rights reserved.

import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sendbird_chat_sdk/src/internal/main/chat/chat.dart';
import 'package:sendbird_chat_sdk/src/internal/main/logger/sendbird_logger.dart';
import 'package:sendbird_chat_sdk/src/internal/network/http/http_client/request/main/app_session_key_update_request.dart';
import 'package:sendbird_chat_sdk/src/public/main/chat/sendbird_chat_options.dart';
import 'package:sendbird_chat_sdk/src/public/main/define/exceptions.dart';
import 'package:sendbird_chat_sdk/src/public/main/define/sendbird_error.dart';
import 'package:sendbird_chat_sdk/src/public/main/handler/session_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

class _AccessTokenRequesterImpl extends AccessTokenRequester {
  final SessionManager _sessionManager;
  final _SessionRefresh? _refresh;
  bool _used = false;

  _AccessTokenRequesterImpl({required SessionManager sessionManager,
      _SessionRefresh? refresh})
      : _sessionManager = sessionManager, _refresh = refresh;

  @override
  Future<void> onSuccess(String? newAccessToken) async {
    if (_refresh != null && _used) return;
    _used = true;
    await _sessionManager._requestSessionKey(newAccessToken, refresh: _refresh);
  }

  @override
  Future<void> onFail() async {
    if (_refresh != null && _used) return;
    _used = true;
    await _sessionManager._failedToRetrieveNewAccessToken(refresh: _refresh);
  }
}

class _SessionRefresh {
  _SessionRefresh(this.ownsSession);
  final bool Function() ownsSession;
  bool updating = false;
  bool restartTransport = false;
  bool credentialsTimedOut = false;
  Timer? renotifyTimer;
  final completers = <Completer<void>>[];
}

class _SecureSessionKeyStore implements SessionKeyStore {
  const _SecureSessionKeyStore();

  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
  );

  @override
  Future<String?> read(String path) => _storage.read(key: path);

  @override
  Future<void> write(String path, String value) =>
      _storage.write(key: path, value: value);

  @override
  Future<void> delete(String path) => _storage.delete(key: path);
}

class _KeyOperations {
  Future<void> pending = Future.value();
  Object? write;
}

class SessionManager {
  late String _userIdKeyPath;
  late String _sessionKeyPath;

  static const _keyField = 'key';
  static const _newKeyField = 'new_key';
  // The transport attempt owns its own deadline; a waiter it started outlives
  // that deadline so the two never expire at the same instant.
  static const _transportAttemptOwnerMargin = Duration(seconds: 1);
  // After the credential wait expires, the requester is notified again once
  // this cooldown passes so an app that dropped the first one can answer.
  static const _credentialRenotifyCooldown = Duration(seconds: 30);
  _SessionRefresh? _refresh;
  Object _keyWriteIdentity = Object();
  static const _ownerField = 'owner';
  static const _versionField = 'version';
  static const _versionSuffix = '.version';
  static const _storageTimeout = Duration(seconds: 2);
  SessionKeyStore get _store =>
      _chat.chatContext.options.sessionKeyStore ?? const _SecureSessionKeyStore();
  SessionKeyStore? _savedStore;
  static final _operations = <String, _KeyOperations>{};
  String? _savedOwner;
  String? _savedKey;

  final Chat _chat;
  late AccessTokenRequester accessTokenRequester;

  SessionManager({required Chat chat})
      : _chat = chat {
    // Use appId to support multi-instance
    final appId = chat.chatContext.appId;
    _userIdKeyPath = 'com.sendbird.chat.user_id_$appId';
    _sessionKeyPath = 'com.sendbird.chat.session_key_$appId';
    accessTokenRequester = _AccessTokenRequesterImpl(sessionManager: this);
  }

  // Set a `sessionKey` that will be used for SDK globally
  Future<void> setSessionKey(String? sessionKey, {bool logout = false}) async {
    sbLog.d(StackTrace.current);

    _chat.chatContext.sessionKey = sessionKey;
    final userId = _chat.chatContext.currentUserId;
    final write = _keyWriteIdentity = Object();
    final store = _store;
    if (sessionKey != null && _savedKey == sessionKey &&
        _savedOwner == userId && identical(_savedStore, store)) return;
    _savedStore = null;
    _savedKey = null;
    _savedOwner = null;
    if (userId == null && !logout) return;
    final path = _sessionKeyPath;
    final queue = _operations[path] ??= _KeyOperations();
    queue.write = write;
    bool isCurrent() => identical(write, queue.write) &&
        identical(write, _keyWriteIdentity) && path == _sessionKeyPath;
    final revoking = sessionKey == null ? _revokeVersion() : null;
    await _enqueue(path, queue, () async {
      if (sessionKey == null) {
        await revoking;
        await store.delete(path);
      } else {
        if (userId == null || !isCurrent()) return null;
        final prefs = await SharedPreferences.getInstance();
        await _removeLegacy(prefs);
        if (!isCurrent()) return null;
        await _save(store, prefs, userId, sessionKey);
        if (isCurrent()) {
          _savedStore = store;
          _savedOwner = userId;
          _savedKey = sessionKey;
        }
      }
      return null;
    });
  }

  // [cache] false returns the (in-memory or decrypted) session key WITHOUT caching
  // it back into ChatContext. The DB login fallback passes false: getSessionKey()'s
  // `??=` cache-back happens the instant decryption finishes and can't be undone, so
  // a logout that clears the key mid-decryption would be resurrected by it — before
  // the caller's validity gate runs. With false the caller's gated write owns
  // ChatContext.sessionKey instead. (CLNP-8835)
  Future<String?> getSessionKey({bool cache = true}) async {
    sbLog.d(StackTrace.current);

    if (_chat.chatContext.isLoggingOut) return null;
    if (_chat.chatContext.sessionKey != null) {
      return _chat.chatContext.sessionKey;
    }

    final socket = _chat.connectionManager.socketIdentity;
    final login = _chat.chatContext.loginCompleter;
    final userId = _chat.chatContext.currentUserId;
    if (userId == null) return null;
    final path = _sessionKeyPath;
    final queue = _operations[path] ??= _KeyOperations();
    if (queue.write != null) return null;
    final write = _keyWriteIdentity;
    final decryptedSessionKey = await _enqueue(path, queue, () => _restore(userId));
    if (queue.write != null || path != _sessionKeyPath ||
        !identical(write, _keyWriteIdentity) ||
        !identical(socket, _chat.connectionManager.socketIdentity) ||
        !identical(login, _chat.chatContext.loginCompleter) ||
        userId != _chat.chatContext.currentUserId) return null;
    if (cache) {
      _chat.chatContext.sessionKey ??= decryptedSessionKey;
    }
    return decryptedSessionKey;
  }

  // Set a `path` to store session key.
  // Recommend to set your own path to store this path for security purpose
  void setSessionKeyPath(String path) {
    sbLog.d(StackTrace.current);
    _savedKey = null;
    _sessionKeyPath = path;
  }

  // Set a `path` to store user id key.
  // Recommend to set your own path to store this path for security purpose
  void setUserIdKeyPath(String path) {
    sbLog.d(StackTrace.current);
    _userIdKeyPath = path;
  }

  bool Function() _captureSession() {
    final connection = _chat.connectionManager;
    final context = _chat.chatContext;
    final session = connection.authenticatedSessionIdentity;
    final userId = context.currentUserId;
    final token = context.accessToken;
    final apiHost = context.apiHost;
    final wsHost = context.wsHost;
    return () => identical(session, connection.authenticatedSessionIdentity) &&
        userId == context.currentUserId && token == context.accessToken &&
        apiHost == context.apiHost && wsHost == context.wsHost;
  }

  bool _isCurrent(_SessionRefresh refresh) =>
      identical(refresh, _refresh) && refresh.ownsSession();

  _SessionRefresh _beginRefresh() {
    final previous = _refresh;
    if (previous != null && _isCurrent(previous)) return previous;
    if (previous != null) _discardRefresh(previous);
    return _refresh = _SessionRefresh(_captureSession());
  }

  AccessTokenRequester createAccessTokenRequester() =>
      _AccessTokenRequesterImpl(sessionManager: this, refresh: _beginRefresh());

  void _discardRefresh(_SessionRefresh refresh) {
    refresh.renotifyTimer?.cancel();
    _flushUpdateSessionCompleterList(refresh, e: ConnectionCanceledException());
    if (identical(refresh, _refresh)) _refresh = null;
  }

  Future<void> updateSessionKey({bool restartTransport = false}) {
    sbLog.d(StackTrace.current);
    final requiresCredentials =
        _chat.connectionManager.getConnectionAttempt().authRequired;
    final current = _refresh;
    if (requiresCredentials && (current == null || !_isCurrent(current))) {
      return Future.error(SessionKeyRefreshFailedException());
    }
    final refresh = _beginRefresh();
    if (requiresCredentials && refresh.credentialsTimedOut && !refresh.updating) {
      return Future.error(SessionRefreshTimeoutException());
    }
    refresh.restartTransport = refresh.restartTransport || restartTransport;
    final completer = Completer<void>();
    refresh.completers.add(completer);
    if (!refresh.updating && !requiresCredentials) {
      refresh.updating = true;
      setSessionKey(null);
      _updateSessionKey(refresh);
    }
    final deadline = _chat.chatContext.options.reconnectAttemptDeadline +
        (restartTransport ? _transportAttemptOwnerMargin : Duration.zero);
    return completer.future.timeout(
      deadline,
      onTimeout: () {
        refresh.completers.remove(completer);
        _refresh?.completers.remove(completer);
        if (requiresCredentials) _markCredentialsTimedOut(refresh);
        throw SessionRefreshTimeoutException();
      },
    );
  }

  void _markCredentialsTimedOut(_SessionRefresh refresh) {
    refresh.credentialsTimedOut = true;
    refresh.renotifyTimer?.cancel();
    refresh.renotifyTimer = Timer(_credentialRenotifyCooldown,
        () => _renotifyCredentials(refresh));
  }

  void _renotifyCredentials(_SessionRefresh refresh) {
    refresh.renotifyTimer?.cancel();
    refresh.renotifyTimer = null;
    if (!refresh.credentialsTimedOut || refresh.updating || !_isCurrent(refresh)) return;
    // Stay pending while in background; foreground re-notifies once.
    if (_chat.isBackground) return;
    refresh.credentialsTimedOut = false;
    _chat.eventManager.notifyAccessTokenRequired();
  }

  /// Asks the app for credentials again when a previous wait already expired.
  /// Called when the SDK is nudged to reconnect (foreground, network change).
  void renotifyExpiredCredentials() {
    final refresh = _refresh;
    if (refresh == null || !refresh.credentialsTimedOut) return;
    _renotifyCredentials(refresh);
  }

  Future<void> _updateSessionKey(_SessionRefresh refresh) async {
    try {
      final res = await _chat.apiClient.send(
        AppSessionKeyUpdateRequest(
          _chat,
          appId: _chat.chatContext.appId,
          accessToken: _chat.chatContext.accessToken,
        ),
      );
      if (!_isCurrent(refresh)) {
        _discardRefresh(refresh);
        return;
      }
      await _applyRefreshedSessionKey(res, refresh);
    } catch (error) {
      if (!_isCurrent(refresh)) {
        _discardRefresh(refresh);
        return;
      }
      sbLog.e(StackTrace.current);
      if (error is SendbirdException && error.code == SendbirdError.accessTokenNotValid) {
        _refresh = null;
        final ownsTransition = _chat.connectionManager.requireAuthentication();
        if (!ownsTransition()) {
          _discardRefresh(refresh);
          return;
        }
        final replacement = _SessionRefresh(_captureSession());
        replacement.completers.addAll(refresh.completers);
        refresh.completers.clear();
        _refresh = replacement;
        _chat.eventManager.notifyAccessTokenRequired();
      } else {
        _flushUpdateSessionCompleterList(refresh, e: SessionKeyRefreshFailedException());
        _refresh = null;
        _handleRefreshFailure(error);
      }
    }
  }

  void _handleRefreshFailure(Object error) {
    if (error is SendbirdException &&
        (error.code == SendbirdError.accessTokenNotValid ||
            error.code == SendbirdError.accessTokenRevoked ||
            error.code == SendbirdError.userDeactivated ||
            error.code == SendbirdError.userNotExist)) {
      final ownsTransition = _chat.connectionManager.requireAuthentication();
      if (!ownsTransition()) return;
      if (error.code == SendbirdError.accessTokenRevoked) {
        _chat.eventManager.notifySessionClosed();
      } else {
        _chat.eventManager.notifySessionError(
            error.code == SendbirdError.accessTokenNotValid
                ? InvalidAccessTokenException() : error);
      }
      return;
    }
    setSessionKey(null);
    _chat.connectionManager.retryAfterTransientError(error);
  }

  void cleanUp() {
    final refresh = _refresh;
    if (refresh != null) _discardRefresh(refresh);
  }

  String get _versionPath => '$_sessionKeyPath$_versionSuffix';

  Future<String?> _enqueue(String path, _KeyOperations queue,
      Future<String?> Function() operation) {
    final result = queue.pending.then((_) => operation()).onError<Object>((_, __) => null);
    final pending = result.then<void>((_) {});
    queue.pending = pending;
    pending.whenComplete(() {
      if (identical(queue.pending, pending)) _operations.remove(path);
    });
    return result.timeout(_storageTimeout, onTimeout: () => null);
  }

  Future<void> _revokeVersion() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_versionPath);
      await _removeLegacy(prefs);
    } catch (_) {
      sbLog.e(StackTrace.current);
    }
  }

  Future<void> _removeLegacy(SharedPreferences prefs) async {
    if (prefs.containsKey(_userIdKeyPath)) await prefs.remove(_userIdKeyPath);
    if (prefs.containsKey(_sessionKeyPath)) await prefs.remove(_sessionKeyPath);
  }

  Future<void> _save(SessionKeyStore store, SharedPreferences prefs, String userId, String value) async {
    final version = const Uuid().v4();
    await prefs.setString(_versionPath, version);
    await store.write(_sessionKeyPath, jsonEncode({
      _ownerField: userId, _versionField: version, _keyField: value,
    }));
  }

  Future<String?> _restore(String userId) async {
    final prefs = await SharedPreferences.getInstance();
    await _removeLegacy(prefs);
    final version = prefs.getString(_versionPath);
    if (version == null) return null;
    final stored = await _store.read(_sessionKeyPath).timeout(_storageTimeout);
    if (stored == null) return null;
    final record = jsonDecode(stored) as Map<String, dynamic>;
    if (record[_ownerField] != userId || record[_versionField] != version) {
      return null;
    }
    return record[_keyField] as String?;
  }

  Future<void> _applyRefreshedSessionKey(Map<String, dynamic> payload,
      _SessionRefresh refresh) async {
    if (!_isCurrent(refresh)) {
      _discardRefresh(refresh);
      return;
    }
    if (payload[_keyField] != null) {
      await setSessionKey(payload[_keyField]);
    } else if (payload[_newKeyField] != null) {
      await setSessionKey(payload[_newKeyField]);
    }
    if (!_isCurrent(refresh)) {
      _discardRefresh(refresh);
      return;
    }

    _flushUpdateSessionCompleterList(refresh);
    _chat.connectionManager.sessionRefreshed();
    _chat.eventManager.notifySessionRefreshed();
    if (!_isCurrent(refresh)) {
      _discardRefresh(refresh);
      return;
    }
    _refresh = null;
    if (_chat.chatContext.isChatConnected) {
      await _chat.connectionManager.reconnectAfterSessionRefresh(
          restartTransport: refresh.restartTransport);
    }
  }

  void _flushUpdateSessionCompleterList(_SessionRefresh refresh, {SendbirdException? e}) {
    for (final element in refresh.completers) {
      if (e != null) {
        element.completeError(e);
      } else {
        element.complete();
      }
    }
    refresh.completers.clear();
  }

  Future<void> _requestSessionKey(String? newAccessToken, {_SessionRefresh? refresh}) async {
    final previous = refresh ?? _beginRefresh();
    if (!_isCurrent(previous)) {
      _discardRefresh(previous);
      return;
    }
    _chat.chatContext.accessToken = newAccessToken;
    final operation = _SessionRefresh(_captureSession());
    operation.completers.addAll(previous.completers);
    previous.completers.clear();
    _refresh = operation;

    if (newAccessToken == null) {
      _flushUpdateSessionCompleterList(operation, e: SessionKeyRefreshFailedException());
      _refresh = null;
      final ownsTransition = _chat.connectionManager.requireAuthentication();
      if (!ownsTransition()) return;
      _chat.eventManager.notifySessionClosed();
      return;
    }

    operation.updating = true;
    try {
      final res = await _chat.apiClient.send(
        AppSessionKeyUpdateRequest(
          _chat,
          appId: _chat.chatContext.appId,
          accessToken: newAccessToken,
        ),
      );
      await _applyRefreshedSessionKey(res, operation);
    } catch (e) {
      if (!_isCurrent(operation)) {
        _discardRefresh(operation);
        return;
      }
      sbLog.e(StackTrace.current);
      _flushUpdateSessionCompleterList(operation, e: SessionKeyRefreshFailedException());
      _refresh = null;
      _handleRefreshFailure(e);
    }
  }

  Future<void> _failedToRetrieveNewAccessToken({_SessionRefresh? refresh}) async {
    final operation = refresh ?? _beginRefresh();
    if (!_isCurrent(operation)) {
      _discardRefresh(operation);
      return;
    }
    _flushUpdateSessionCompleterList(operation, e: SessionKeyRefreshFailedException());
    _refresh = null;
    final ownsTransition = _chat.connectionManager.requireAuthentication();
    if (!ownsTransition()) return;
    _chat.eventManager.notifySessionError(InvalidAccessTokenException());
  }
}
