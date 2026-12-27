// Copyright (c) 2023 Sendbird, Inc. All rights reserved.

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:http_parser/http_parser.dart' show MediaType;
import 'package:sendbird_chat_sdk/src/internal/main/chat_context/chat_context.dart';
import 'package:sendbird_chat_sdk/src/internal/main/chat_manager/session_manager.dart';
import 'package:sendbird_chat_sdk/src/internal/main/extensions/extensions.dart';
import 'package:sendbird_chat_sdk/src/internal/main/logger/sendbird_logger.dart';
import 'package:sendbird_chat_sdk/src/internal/main/stats/stat_manager.dart';
import 'package:sendbird_chat_sdk/src/internal/main/utils/json_converter.dart';
import 'package:sendbird_chat_sdk/src/internal/network/http/http_client/request/multipart_request.dart';
import 'package:sendbird_chat_sdk/src/public/core/channel/base_channel/base_channel.dart';
import 'package:sendbird_chat_sdk/src/public/main/define/exceptions.dart';
import 'package:sendbird_chat_sdk/src/public/main/define/sendbird_error.dart';
import 'package:sendbird_chat_sdk/src/public/main/model/info/file_info.dart';

enum HttpMethod {
  get,
  post,
  put,
  delete,
}

class HttpClient {
  final apiTimeoutSec = 10; // Check
  // Statistics uploads carry a large payload (up to 1000 stats) and are a
  // background, retryable call with no user waiting, so they get a longer
  // timeout than user-facing API calls (which stay at apiTimeoutSec). Android
  // uses 25s as its general API call timeout; we adopt that value for stat
  // uploads specifically. chat-js has no dedicated stat-upload timeout.
  // (CLNP-8835)
  final statUploadTimeoutSec = 25;
  static const minRequestDeadline = Duration(seconds: 45);
  static const _requestDeadlineMargin = Duration(seconds: 5);
  static const _requestAttemptsPerDeadline = 2;
  static final _deadlineScopeKey = Object();
  final Map<String, MultipartRequest> uploadingMultipartRequests = {};
  StreamController? errorStreamController =
      StreamController<SendbirdException>.broadcast(sync: true);

  final ChatContext _chatContext;
  final SessionManager _sessionManager;
  final StatManager? _statManager;

  late http.Client _client;

  HttpClient({
    required ChatContext chatContext,
    required SessionManager sessionManager,
    StatManager? statManager,
    http.Client? client,
  })  : _chatContext = chatContext,
        _sessionManager = sessionManager,
        _statManager = statManager {
    if (client != null) {
      _client = client;
    } else if (kIsWeb) {
      _client = http.Client();
    } else {
      _client = IOClient(io.HttpClient());
    }
  }

  ChatContext get chatContext => _chatContext;

  void cleanUp() {
    cancelAllUploadingMultipartRequest();
    errorStreamController?.close();
    errorStreamController = null;
  }

  Uri toUri(
    String url, {
    Map<String, dynamic>? queryParams,
  }) {
    return Uri(
      scheme: 'https',
      host: _chatContext.apiHost,
      path: url,
      queryParameters: _convertQueryParams(queryParams),
    );
  }

  // Statistics uploads get a longer timeout than user-facing API calls
  // (CLNP-8835). Exposed so the selection logic can be unit-tested.
  //
  // Match the two stat-upload endpoints by exact path suffix rather than a
  // `contains('statistics')` substring test — otherwise an unrelated request
  // whose path merely contains "statistics" (e.g. a user whose id is
  // "statistics" -> /v3/users/statistics) would wrongly get the 25s timeout.
  // Suffixes mirror UploadStatRequest.statUrl ('sdk/statistics') and
  // UploadNotificationStatRequest.statUrl ('sdk/notification_statistics').
  int timeoutSecForUri(Uri uri) {
    final path = uri.path;
    final isStatUpload = path.endsWith('sdk/statistics') ||
        path.endsWith('sdk/notification_statistics');
    return isStatUpload ? statUploadTimeoutSec : apiTimeoutSec;
  }

  Future<http.Response> _sendMultipartRequest(MultipartRequest request) async {
    return await http.Response.fromStream(await _client.send(request));
  }

  Future<http.Response> _send(
    HttpMethod method,
    Uri uri, {
    Map<String, String>? headers,
    Object? body,
    Encoding? encoding,
  }) async {
    late Future<http.Response> response;

    switch (method) {
      case HttpMethod.get:
        response = _client.get(uri, headers: headers);
        break;
      case HttpMethod.post:
        response = _client.post(
          uri,
          headers: headers,
          body:
              body == null ? null : (body is String ? body : jsonEncode(body)),
          encoding: encoding,
        );
        break;
      case HttpMethod.put:
        response = _client.put(
          uri,
          headers: headers,
          body:
              body == null ? null : (body is String ? body : jsonEncode(body)),
          encoding: encoding,
        );
        break;
      case HttpMethod.delete:
        response = _client.delete(
          uri,
          headers: headers,
          body:
              body == null ? null : (body is String ? body : jsonEncode(body)),
          encoding: encoding,
        );
        break;
    }

    final timeoutSec = timeoutSecForUri(uri);
    try {
      return await response.timeout(Duration(seconds: timeoutSec));
    } on TimeoutException {
      sbLog.e(StackTrace.current, '[TimeoutException] timeoutSec: $timeoutSec');
      rethrow;
    }
  }

  Future<dynamic> get({
    required Uri uri,
    Map<String, dynamic>? queryParams,
    Map<String, String>? headers,
    bool allowSessionKeyRefresh = true,
  }) {
    return _withDeadline(
        () => _get(uri, queryParams, headers, allowSessionKeyRefresh));
  }

  Future<dynamic> _get(
    Uri uri,
    Map<String, dynamic>? queryParams,
    Map<String, String>? headers,
    bool allowSessionKeyRefresh,
  ) async {
    final account = _chatContext.accountIdentity;
    final allHeaders = _commonHeaders();
    allHeaders.addAll(headers ?? {});

    _statManager?.startApiResultStat(
      endpoint: uri.toString(),
    );

    sbLog.d(StackTrace.current,
        () => '\n-[url] $uri\n-[headers] ${jsonEncoder.convert(allHeaders)}\n-[queryParams] ${jsonEncoder.convert(queryParams)}');

    http.Response res = await _send(HttpMethod.get, uri, headers: allHeaders);
    if (await _checkSessionKeyExpired(res, account, allowSessionKeyRefresh)) {
      _chatContext.checkAccount(account);
      allHeaders.addAll(_commonHeaders()); // Apply updated sessionKey
      res = await _send(HttpMethod.get, uri, headers: allHeaders);
    }
    return _response(res);
  }

  Future<dynamic> post({
    required Uri uri,
    Map<String, dynamic> queryParams = const {},
    Map<String, dynamic> body = const {},
    Map<String, String> headers = const {},
    bool? isAuthenticateFeed,
    bool allowSessionKeyRefresh = true,
  }) {
    return _withDeadline(() => _post(uri, queryParams, body, headers,
        isAuthenticateFeed, allowSessionKeyRefresh));
  }

  Future<dynamic> _post(
    Uri uri,
    Map<String, dynamic> queryParams,
    Map<String, dynamic> body,
    Map<String, String> headers,
    bool? isAuthenticateFeed,
    bool allowSessionKeyRefresh,
  ) async {
    final account = _chatContext.accountIdentity;
    final allHeaders = _commonHeaders(isAuthenticateFeed: isAuthenticateFeed);
    allHeaders.addAll(headers);

    _statManager?.startApiResultStat(
      endpoint: uri.toString(),
    );

    sbLog.d(StackTrace.current,
        () => '\n-[url] $uri\n-[headers] ${jsonEncoder.convert(allHeaders)}\n-[queryParams] ${jsonEncoder.convert(queryParams)}\n-[body] ${jsonEncoder.convert(body)}');

    http.Response res =
        await _send(HttpMethod.post, uri, headers: allHeaders, body: body);
    if (await _checkSessionKeyExpired(res, account, allowSessionKeyRefresh)) {
      _chatContext.checkAccount(account);
      allHeaders.addAll(_commonHeaders()); // Apply updated sessionKey
      res = await _send(HttpMethod.post, uri, headers: allHeaders, body: body);
    }
    return _response(res);
  }

  Future<dynamic> put({
    required Uri uri,
    Map<String, dynamic> queryParams = const {},
    Map<String, dynamic> body = const {},
    Map<String, String> headers = const {},
    bool allowSessionKeyRefresh = true,
  }) {
    return _withDeadline(
        () => _put(uri, queryParams, body, headers, allowSessionKeyRefresh));
  }

  Future<dynamic> _put(
    Uri uri,
    Map<String, dynamic> queryParams,
    Map<String, dynamic> body,
    Map<String, String> headers,
    bool allowSessionKeyRefresh,
  ) async {
    final account = _chatContext.accountIdentity;
    final allHeaders = _commonHeaders();
    allHeaders.addAll(headers);

    _statManager?.startApiResultStat(
      endpoint: uri.toString(),
    );

    sbLog.d(StackTrace.current,
        () => '\n-[url] $uri\n-[headers] ${jsonEncoder.convert(allHeaders)}\n-[queryParams] ${jsonEncoder.convert(queryParams)}\n-[body] ${jsonEncoder.convert(body)}');

    http.Response res =
        await _send(HttpMethod.put, uri, headers: allHeaders, body: body);
    if (await _checkSessionKeyExpired(res, account, allowSessionKeyRefresh)) {
      _chatContext.checkAccount(account);
      allHeaders.addAll(_commonHeaders()); // Apply updated sessionKey
      res = await _send(HttpMethod.put, uri, headers: allHeaders, body: body);
    }
    return _response(res);
  }

  Future<dynamic> delete({
    required Uri uri,
    Map<String, dynamic> queryParams = const {},
    Map<String, dynamic> body = const {},
    Map<String, String> headers = const {},
    bool allowSessionKeyRefresh = true,
  }) {
    return _withDeadline(
        () => _delete(uri, queryParams, body, headers, allowSessionKeyRefresh));
  }

  Future<dynamic> _delete(
    Uri uri,
    Map<String, dynamic> queryParams,
    Map<String, dynamic> body,
    Map<String, String> headers,
    bool allowSessionKeyRefresh,
  ) async {
    final account = _chatContext.accountIdentity;
    final allHeaders = _commonHeaders();
    allHeaders.addAll(headers);

    _statManager?.startApiResultStat(
      endpoint: uri.toString(),
    );

    sbLog.d(StackTrace.current,
        () => '\n-[url] $uri\n-[headers] ${jsonEncoder.convert(allHeaders)}\n-[queryParams] ${jsonEncoder.convert(queryParams)}\n-[body] ${jsonEncoder.convert(body)}');

    http.Response res =
        await _send(HttpMethod.delete, uri, headers: allHeaders, body: body);
    if (await _checkSessionKeyExpired(res, account, allowSessionKeyRefresh)) {
      _chatContext.checkAccount(account);
      allHeaders.addAll(_commonHeaders()); // Apply updated sessionKey
      res =
          await _send(HttpMethod.delete, uri, headers: allHeaders, body: body);
    }
    return _response(res);
  }

  MultipartRequest _createMultipartRequest({
    required HttpMethod method,
    required Uri uri,
    Map<String, dynamic>? body,
    Map<String, String>? headers,
    ProgressHandler? progressHandler,
  }) {
    final request = MultipartRequest(
      method.asString().toUpperCase(),
      uri,
      onProgress: progressHandler,
    );

    body?.forEach((key, value) {
      if (value is FileInfo) {
        final http.MultipartFile file;

        if (value.fileBytes != null) {
          file = http.MultipartFile.fromBytes(
            key,
            value.fileBytes!,
            filename: value.fileName,
            contentType: (value.mimeType == null || value.mimeType == "")
                ? null
                : MediaType.parse(value.mimeType!),
          );
        } else {
          file = http.MultipartFile(
            key,
            value.file!.openRead(),
            value.file!.lengthSync(),
            filename: value.fileName,
            contentType: (value.mimeType == null || value.mimeType == "")
                ? null
                : MediaType.parse(value.mimeType!),
          );
        }

        request.files.add(file);
      } else if (value is List<String>) {
        request.fields[key] = value.join(',');
      } else if (value is List) {
        final converted = value.map((e) => jsonEncode(e));
        request.fields[key] = converted.join(',');
      } else if (value is String) {
        request.fields[key] = value;
      } else if (value != null) {
        request.fields[key] = jsonEncode(value);
      }
    });

    request.headers.addAll(_commonHeaders());
    if (headers != null && headers.isNotEmpty) {
      request.headers.addAll(headers);
    }

    return request;
  }

  Future<dynamic> requestMultipart({
    required HttpMethod method,
    required Uri uri,
    Map<String, dynamic>? queryParams,
    Map<String, dynamic>? body,
    Map<String, String>? headers,
    ProgressHandler? progressHandler,
  }) async {
    final account = _chatContext.accountIdentity;
    final request = _createMultipartRequest(
      method: method,
      uri: uri,
      body: body,
      headers: headers,
      progressHandler: progressHandler,
    );

    sbLog.d(StackTrace.current,
        () => '\n-[url] $uri\n-[method] $method\n-[headers] ${jsonEncoder.convert(request.headers)}\n-[queryParams] ${jsonEncoder.convert(queryParams)}\n-[body] ${jsonEncoder.convert(body)}');

    String? reqId = body?['request_id'];
    http.Response res;
    try {
      if (reqId != null) {
        uploadingMultipartRequests[reqId] = request;
      }
      res = await _sendMultipartRequest(request);
    } catch (e) {
      if (e is http.ClientException) {
        await Future.delayed(const Duration(milliseconds: 1000)); // Check

        _chatContext.checkAccount(account);
        final retryRequest = _createMultipartRequest(
          method: method,
          uri: uri,
          body: body,
          headers: headers,
          progressHandler: progressHandler,
        );

        sbLog.d(StackTrace.current, () => 'Retry');
        if (reqId != null) {
          uploadingMultipartRequests[reqId] = retryRequest;
        }
        res = await _sendMultipartRequest(retryRequest);

        uploadingMultipartRequests.remove(reqId);
        return _response(res);
      }
      rethrow;
    }

    if (await _checkSessionKeyExpired(res, account)) {
      await Future.delayed(const Duration(milliseconds: 1000)); // Check

      _chatContext.checkAccount(account);
      final secondRequest = _createMultipartRequest(
        method: method,
        uri: uri,
        body: body,
        headers: headers,
        progressHandler: progressHandler,
      );

      if (reqId != null) {
        uploadingMultipartRequests[reqId] = secondRequest;
      }
      res = await _sendMultipartRequest(secondRequest);
    }

    uploadingMultipartRequests.remove(reqId);
    return _response(res);
  }

  bool cancelUploadingMultipartRequest(String requestId) {
    final req = uploadingMultipartRequests[requestId];
    if (req != null) {
      req.cancel();
      uploadingMultipartRequests.remove(requestId);
      return true;
    }
    return false;
  }

  void cancelAllUploadingMultipartRequest() {
    uploadingMultipartRequests.values.map((req) => req.cancel());
    uploadingMultipartRequests.clear();
  }

  Map<String, String> _commonHeaders({bool? isAuthenticateFeed}) {
    final sessionKey = _chatContext.sessionKey;
    final commonHeaders = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      if (sessionKey != null &&
          (isAuthenticateFeed == null || isAuthenticateFeed == false))
        'Session-Key': sessionKey
      else if (_chatContext.apiToken != null)
        'Api-Token': _chatContext.apiToken!
    };

    if (_chatContext.apiHeaders.isNotEmpty) {
      commonHeaders.addAll(_chatContext.apiHeaders);
    }
    return commonHeaders;
  }

  static const int _httpStatusTooManyRequests = 429;

  /// 429 응답의 대기 시간. Retry-After(초) 헤더가 우선, 없으면
  /// x-ratelimit-reset(초, 소수 가능)을 쓴다. 둘 다 없거나 파싱 불가면 null.
  static Duration? parseRateLimitRetryAfter(Map<String, String> headers) {
    for (final key in const ['retry-after', 'x-ratelimit-reset']) {
      final raw = headers[key];
      if (raw == null) continue;
      final seconds = double.tryParse(raw.trim());
      if (seconds == null || seconds < 0) continue;
      return Duration(milliseconds: (seconds * 1000).round());
    }
    return null;
  }

  RateLimitExceededException _rateLimitException(
    http.Response response,
    dynamic body,
  ) {
    final message =
        body is Map ? body['message'] as String? : response.body.toString();
    final code = body is Map ? body['code'] as int? : null;
    return RateLimitExceededException(
      message: message,
      code: code,
      httpStatusCode: response.statusCode,
      retryAfter: parseRateLimitRetryAfter(response.headers),
    );
  }

  Future<dynamic> _response(http.Response response) async {
    dynamic body;

    try {
      body = jsonDecode(response.body.toString());
    } catch (e) {
      sbLog.e(StackTrace.current, 'e: $e');
      if (response.statusCode == _httpStatusTooManyRequests) {
        // 본문이 JSON 이 아니어도 429 는 typed 예외로 전달한다.
        throw _rateLimitException(response, null);
      }
      throw MalformedDataException();
    }

    final hasErrorCode =
        response.statusCode >= 400 && response.statusCode < 500;
    final logFunc = hasErrorCode ? sbLog.e : sbLog.d;
    logFunc(StackTrace.current, () {
      final headersString = jsonEncoder.convert(response.headers);
      final bodyString = '${response.statusCode} ${jsonEncoder.convert(body)}';
      return '\n-[url] ${response.request!.url}\n-[response_headers] $headersString\n-[response] $bodyString';
    });

    if (response.statusCode >= 400 && response.statusCode < 500) {
      final err =
          SendbirdException(message: body['message'], code: body['code']);
      errorStreamController?.sink.add(err);
    }

    switch (response.statusCode) {
      case 200:
        return body;
      case 400:
        throw BadRequestException(message: body['message'], code: body['code']);
      case 401:
      case 403:
        throw UnauthorizedException(
            message: body['message'], code: body['code']);
      case _httpStatusTooManyRequests:
        throw _rateLimitException(response, body);
      case 500:
      default:
        throw InternalServerException(
            message: 'Internal server error: ${response.statusCode}');
    }
  }

  /// Covers two sends and one session refresh wait, never below [minRequestDeadline].
  Duration get requestDeadline {
    final derived = _chatContext.options.reconnectAttemptDeadline +
        Duration(seconds: apiTimeoutSec * _requestAttemptsPerDeadline) +
        _requestDeadlineMargin;
    return derived > minRequestDeadline ? derived : minRequestDeadline;
  }

  Future<T> _withDeadline<T>(Future<T> Function() request) {
    final deadline = requestDeadline;
    final scope = _DeadlineScope();
    return runZoned(
      () => request().timeout(deadline, onTimeout: () {
        scope.expired = true;
        sbLog.e(StackTrace.current,
            '[TimeoutException] requestDeadline: $deadline');
        throw TimeoutException('API request deadline exceeded', deadline);
      }),
      zoneValues: {_deadlineScopeKey: scope},
    );
  }

  Future<bool> _checkSessionKeyExpired(http.Response response, Object account,
      [bool allowSessionKeyRefresh = true]) async {
    _chatContext.checkAccount(account);
    dynamic body;

    try {
      body = jsonDecode(response.body.toString());
    } catch (e) {
      sbLog.e(StackTrace.current, 'e: $e');
      return false; // throw MalformedDataException();
    }

    if (response.statusCode >= 400 && response.statusCode < 500) {
      final err =
          SendbirdException(message: body['message'], code: body['code']);
      errorStreamController?.sink.add(err);

      if (allowSessionKeyRefresh &&
          err.code == SendbirdError.sessionKeyExpired) {
        try {
          await _sessionManager.updateSessionKey();
          // The caller already gave up; never resend its request afterwards.
          final scope = Zone.current[_deadlineScopeKey] as _DeadlineScope?;
          if (scope != null && scope.expired) {
            throw TimeoutException(
                'API request deadline exceeded', requestDeadline);
          }
          return true;
        } catch (e) {
          sbLog.e(StackTrace.current, 'e: $e');
          rethrow;
        }
      }
    }
    return false;
  }

  // http.BaseRequest? _copyRequest(http.BaseRequest request) {
  //   http.BaseRequest requestCopy;
  //
  //   if (request is http.Request) {
  //     requestCopy = http.Request(request.method, request.url)
  //       ..encoding = request.encoding
  //       ..bodyBytes = request.bodyBytes;
  //   } else {
  //     throw NotSupportedException();
  //   }
  //
  //   requestCopy
  //     ..persistentConnection = request.persistentConnection
  //     ..followRedirects = request.followRedirects
  //     ..maxRedirects = request.maxRedirects
  //     ..headers.addAll(request.headers)
  //     ..headers.addAll(_commonHeaders()); // Apply updated sessionKey
  //   return requestCopy;
  // }

  Map<String, dynamic> _convertQueryParams(Map<String, dynamic>? q) {
    if (q == null) return {};
    final result = <String, dynamic>{};
    q.forEach((key, value) {
      if (value is List) {
        if (value is List<String>) {
          result[key] = value;
        } else {
          result[key] = value.map((e) => e.toString()).toList();
        }
      } else if (value != null) {
        result[key] = value.toString();
      }
    });
    return result;
  }
}

class _DeadlineScope {
  bool expired = false;
}
