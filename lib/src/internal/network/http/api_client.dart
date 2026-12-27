// Copyright (c) 2023 Sendbird, Inc. All rights reserved.

import 'dart:async';
import 'dart:io' as io;
import 'package:http/http.dart' as http;

import 'package:sendbird_chat_sdk/src/internal/main/chat_context/chat_context.dart';
import 'package:sendbird_chat_sdk/src/internal/main/chat_manager/session_manager.dart';
import 'package:sendbird_chat_sdk/src/internal/main/logger/sendbird_logger.dart';
import 'package:sendbird_chat_sdk/src/internal/main/stats/stat_manager.dart';
import 'package:sendbird_chat_sdk/src/internal/main/utils/string_utils.dart';
import 'package:sendbird_chat_sdk/src/internal/network/http/http_client/http_client.dart';
import 'package:sendbird_chat_sdk/src/internal/network/http/http_client/request/api_request.dart';
import 'package:sendbird_chat_sdk/src/internal/network/http/request_deduplicator.dart';
import 'package:sendbird_chat_sdk/src/public/main/define/exceptions.dart';

class ApiClient {
  final StatManager? _statManager;
  final HttpClient _httpClient;
  final RequestDeduplicator _requestDeduplicator;
  final _pending = <Completer<dynamic>>{};

  bool throwExceptionForTest = false;
  int? uploadingIndexToThrowExceptionForTest;

  /// Test-only hook invoked for every request that actually reaches the
  /// network (i.e. after request deduplication). Used to assert how many
  /// GET requests are issued for a channel.
  void Function(ApiRequest request)? requestObserverForTest;

  ApiClient({
    required ChatContext chatContext,
    required SessionManager sessionManager,
    StatManager? statManager,
    http.Client? client,
  })  : _statManager = statManager,
        _requestDeduplicator = RequestDeduplicator(chatContext),
        _httpClient = HttpClient(
          chatContext: chatContext,
          sessionManager: sessionManager,
          statManager: statManager,
          client: client,
        );

  void cleanUp() {
    if (_httpClient.chatContext.isLoggingOut) {
      for (final pending in _pending) {
        pending.completeError(ConnectionCanceledException());
      }
      _pending.clear();
    }
    _httpClient.cleanUp();
  }

  /// Clears the request-dedup cache. Called on every WS teardown so dedup
  /// state does not survive across connection sessions.
  void clearRequestDedup() {
    _requestDeduplicator.clear();
  }

  HttpClient get httpClient => _httpClient;

  Stream? get errorStreamController =>
      _httpClient.errorStreamController?.stream;

  // possible other solution T is return type
  Future<T> send<T>(ApiRequest request) async {
    if (_httpClient.chatContext.isLoggingOut) throw ConnectionCanceledException();
    final dedupKey = request.apiDedupKey;
    final pending = Completer<T>();
    _pending.add(pending);
    final result = dedupKey == null
        ? _send<T>(request)
        : _requestDeduplicator.run<T>(dedupKey, () => _send<T>(request));
    result.then<void>((value) {
      if (_pending.remove(pending)) pending.complete(value);
    }, onError: (Object error, StackTrace stack) {
      if (_pending.remove(pending)) pending.completeError(error, stack);
    });
    return pending.future;
  }

  Future<T> _send<T>(ApiRequest request) async {
    final context = _httpClient.chatContext;
    final account = context.accountIdentity;
    requestObserverForTest?.call(request);

    if (throwExceptionForTest) {
      throw NetworkErrorException();
    }

    final url = '/${request.version}/${request.url}';
    final uri = _httpClient.toUri(
      url,
      queryParams: request.queryParams,
    );

    final allowRefresh = !request.refreshesSessionKey &&
        !request.headers.containsKey(ApiRequest.sessionKeyHeader);

    try {
      // inject current user id if field is empty when only needs
      // need to clarify the condition
      if (request.method != HttpMethod.get &&
          request.body['user_id'] == null &&
          request.userId != null) {
        request.body['user_id'] = request.userId; // ?? _chatContext.userId;
      }

      Map<String, dynamic> json;

      switch (request.method) {
        case HttpMethod.get:
          json = await _httpClient.get(
            uri: uri,
            queryParams: request.queryParams,
            headers: request.headers,
            allowSessionKeyRefresh: allowRefresh,
          );
          break;

        case HttpMethod.post:
          if (!request.isMultipart) {
            json = await _httpClient.post(
              uri: uri,
              queryParams: request.queryParams,
              body: request.body,
              headers: request.headers,
              isAuthenticateFeed: request.isAuthenticateFeed,
              allowSessionKeyRefresh: allowRefresh,
            );
          } else {
            json = await _httpClient.requestMultipart(
              method: request.method,
              uri: uri,
              queryParams: request.queryParams,
              body: request.body,
              headers: request.headers,
              progressHandler: request.progressHandler,
            );
          }
          break;

        case HttpMethod.put:
          if (!request.isMultipart) {
            json = await _httpClient.put(
              uri: uri,
              queryParams: request.queryParams,
              body: request.body,
              headers: request.headers,
              allowSessionKeyRefresh: allowRefresh,
            );
          } else {
            json = await _httpClient.requestMultipart(
              method: request.method,
              uri: uri,
              queryParams: request.queryParams,
              body: request.body,
              headers: request.headers,
              progressHandler: request.progressHandler,
            );
          }
          break;

        case HttpMethod.delete:
          json = await _httpClient.delete(
            uri: uri,
            queryParams: request.queryParams,
            body: request.body,
            headers: request.headers,
            allowSessionKeyRefresh: allowRefresh,
          );
          break;
      }

      context.checkAccount(account);
      final res = await request.response(json);
      context.checkAccount(account);

      _statManager?.endApiResultStat(
        endpoint: uri.toString(),
        operation: request.runtimeType.toString(),
        method: request.method.name.toUpperCase(),
        success: true,
      );

      return res as T;
    } catch (e) {
      sbLog.e(StackTrace.current);

      if (e is SendbirdException) {
        _statManager?.endApiResultStat(
          endpoint: uri.toString(),
          operation: request.runtimeType.toString(),
          method: request.method.name.toUpperCase(),
          success: false,
          errorCode: e.code,
        );

        rethrow;
      } else {
        final message = safeErrorMessage(e.toString());
        final exception = e is TimeoutException
            ? NetworkErrorException(message: message)
            : RequestFailedException(message: message,
                isTransientTransport: e is io.SocketException || e is io.HttpException ||
                    e is http.ClientException);

        _statManager?.endApiResultStat(
          endpoint: uri.toString(),
          operation: request.runtimeType.toString(),
          method: request.method.name.toUpperCase(),
          success: false,
          errorCode: exception.code,
        );

        throw exception;
      }
    }
  }

  // https://github.com/dart-lang/http/issues/424
  bool cancelUploadingFile(String requestId) {
    return _httpClient.cancelUploadingMultipartRequest(requestId);
  }
}
