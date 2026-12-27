// Copyright (c) 2023 Sendbird, Inc. All rights reserved.

import 'package:sendbird_chat_sdk/src/internal/main/utils/error_message.dart'
    show retryAfterMessagePrefix;
import 'package:sendbird_chat_sdk/src/public/main/define/sendbird_error.dart';

enum SendStage { beforeWrite, afterWrite, unknown }

typedef DispatchObserver = void Function(String requestId, SendStage stage);

/// SendbirdException
class SendbirdException implements Exception {
  String? name;
  int? code;
  String? message;
  Map<String, dynamic>? data;
  SendStage? sendStage;

  SendbirdException({
    this.name,
    this.code,
    this.message,
    this.data,
    this.sendStage,
  });

  @override
  String toString() {
    final nameString = name != null ? '$name' : (SendbirdException).toString();
    final codeString = code != null ? '($code)' : '';
    final text = message;
    final messageString = text == null || text.startsWith(retryAfterMessagePrefix)
        ? ''
        : ': $text';
    return '$nameString$codeString$messageString';
  }
}

/// LoginTimeoutException
class LoginTimeoutException extends SendbirdException {
  LoginTimeoutException()
      : super(
            name: (LoginTimeoutException).toString(),
            code: SendbirdError.loginTimeout);
}

/// AckTimeoutException
class AckTimeoutException extends SendbirdException {
  AckTimeoutException({SendStage? sendStage = SendStage.afterWrite})
      : super(
            sendStage: sendStage,
            name: (AckTimeoutException).toString(),
            code: SendbirdError.ackTimeout);
}

/// ConnectionRequiredException
class ConnectionRequiredException extends SendbirdException {
  ConnectionRequiredException({SendStage? sendStage = SendStage.beforeWrite})
      : super(
            sendStage: sendStage,
            name: (ConnectionRequiredException).toString(),
            code: SendbirdError.connectionRequired);
}

/// ConnectionCanceledException
class ConnectionCanceledException extends SendbirdException {
  ConnectionCanceledException()
      : super(
            name: (ConnectionCanceledException).toString(),
            code: SendbirdError.connectionCanceled);
}

/// WebSocketFailedException
class WebSocketFailedException extends SendbirdException {
  WebSocketFailedException({int? code, String? message, SendStage? sendStage})
      : super(
            sendStage: sendStage,
            name: (WebSocketFailedException).toString(),
            code: code ?? SendbirdError.webSocketConnectionFailed,
            message: message);
}

/// RequestFailedException
class RequestFailedException extends SendbirdException {
  final bool isTransientTransport;
  RequestFailedException({int? code, String? message, this.isTransientTransport = false})
      : super(
            name: (RequestFailedException).toString(),
            code: code ?? SendbirdError.requestFailed,
            message: message);
}

/// ServerOverloadedException
/// @since 4.7.0
class ServerOverloadedException extends SendbirdException {
  ServerOverloadedException(
      {int? code, String? message, Map<String, dynamic>? data})
      : super(
            name: (ServerOverloadedException).toString(),
            code: code ?? SendbirdError.serverOverloaded,
            message: message,
            data: data);
}

/// InvalidInitializationException
class InvalidInitializationException extends SendbirdException {
  InvalidInitializationException()
      : super(
            name: (InvalidInitializationException).toString(),
            code: SendbirdError.invalidInitialization);
}

/// InvalidCollectionDisposedException
class InvalidCollectionDisposedException extends SendbirdException {
  InvalidCollectionDisposedException()
      : super(
            name: (InvalidCollectionDisposedException).toString(),
            code: SendbirdError.invalidCollectionDisposed);
}

/// InvalidParameterException
class InvalidParameterException extends SendbirdException {
  InvalidParameterException()
      : super(
            name: (InvalidParameterException).toString(),
            code: SendbirdError.invalidParameter);
}

/// NotSupportedException
class NotSupportedException extends SendbirdException {
  NotSupportedException()
      : super(
            name: (NotSupportedException).toString(),
            code: SendbirdError.notSupported);
}

/// NetworkErrorException
class NetworkErrorException extends SendbirdException {
  NetworkErrorException({int? code, String? message})
      : super(
            name: (NetworkErrorException).toString(),
            code: code ?? SendbirdError.networkError,
            message: message);
}

/// QueryInProgressException
class QueryInProgressException extends SendbirdException {
  QueryInProgressException()
      : super(
            name: (QueryInProgressException).toString(),
            code: SendbirdError.queryInProgress);
}

/// MarkAsReadRateLimitExceededException
class MarkAsReadRateLimitExceededException extends SendbirdException {
  MarkAsReadRateLimitExceededException()
      : super(
            name: (MarkAsReadRateLimitExceededException).toString(),
            code: SendbirdError.markAsReadRateLimitExceeded);
}

/// MalformedException
class MalformedDataException extends SendbirdException {
  MalformedDataException()
      : super(
            name: (MalformedDataException).toString(),
            code: SendbirdError.malformedData);
}

/// BadRequestException
class BadRequestException extends SendbirdException {
  BadRequestException({String? message, int? code})
      : super(
            name: (BadRequestException).toString(),
            code: code,
            message: message);
}

/// UnauthorizedException
class UnauthorizedException extends SendbirdException {
  UnauthorizedException({String? message, int? code})
      : super(
            name: (UnauthorizedException).toString(),
            code: code,
            message: message);
}

/// RateLimitExceededException
///
/// HTTP 429 응답. `code` 는 서버 응답 본문의 code(있으면 500910),
/// `httpStatusCode` 는 HTTP 상태, `retryAfter` 는 Retry-After 헤더 또는
/// x-ratelimit-reset 값(초)에서 파싱한 대기 시간이다(없으면 null).
class RateLimitExceededException extends SendbirdException {
  final int httpStatusCode;
  final Duration? retryAfter;

  RateLimitExceededException({
    String? message,
    int? code,
    this.httpStatusCode = 429,
    this.retryAfter,
  }) : super(
            name: (RateLimitExceededException).toString(),
            code: code ?? SendbirdError.rateLimitExceeded,
            message: message);
}

/// InternalServerException
class InternalServerException extends SendbirdException {
  InternalServerException({String? message, int? code})
      : super(
            name: (InternalServerException).toString(),
            code: code,
            message: message);
}

/// FileSizeLimitExceededException
class FileSizeLimitExceededException extends SendbirdException {
  FileSizeLimitExceededException()
      : super(
            name: (FileSizeLimitExceededException).toString(),
            code: SendbirdError.fileSizeLimitExceeded);
}

/// SessionKeyRefreshFailedException
class SessionKeyRefreshFailedException extends SendbirdException {
  SessionKeyRefreshFailedException()
      : super(
            name: (SessionKeyRefreshFailedException).toString(),
            code: SendbirdError.sessionKeyRefreshFailed);
}

/// SessionRefreshTimeoutException
/// Thrown when a session refresh did not finish within the wait deadline.
/// The refresh may still complete later, so this is a transient error and
/// not a confirmed session failure (no session handler notification).
class SessionRefreshTimeoutException extends SendbirdException {
  final bool isTransientTransport = true;
  SessionRefreshTimeoutException()
      : super(
            name: (SessionRefreshTimeoutException).toString(),
            code: SendbirdError.sessionRefreshTimeout,
            message: 'Session refresh timed out');
}

/// AccessTokenRevokedException
class AccessTokenRevokedException extends SendbirdException {
  AccessTokenRevokedException()
      : super(
            name: (AccessTokenRevokedException).toString(),
            code: SendbirdError.accessTokenRevoked);
}

/// InvalidAccessTokenException
class InvalidAccessTokenException extends SendbirdException {
  InvalidAccessTokenException()
      : super(
            name: (InvalidAccessTokenException).toString(),
            code: SendbirdError.passedInvalidAccessToken);
}

/// OperationCanceledException
class OperationCanceledException extends SendbirdException {
  OperationCanceledException()
      : super(name: (OperationCanceledException).toString());
}

/// InvalidMessageTypeException
class InvalidMessageTypeException extends SendbirdException {
  InvalidMessageTypeException()
      : super(name: (InvalidMessageTypeException).toString());
}
