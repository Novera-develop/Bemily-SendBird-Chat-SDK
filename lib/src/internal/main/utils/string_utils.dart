// Copyright (c) 2023 Sendbird, Inc. All rights reserved.

import 'dart:math';

import 'package:sendbird_chat_sdk/src/internal/main/chat/chat.dart';

const _chars = 'AaBbCcDdEeFfGgHhIiJjKkLlMmNnOoPpQqRrSsTtUuVvWwXxYyZz1234567890';
final _random = Random();

String getRandomString(int length) {
  return String.fromCharCodes(Iterable.generate(
      length, (_) => _chars.codeUnitAt(_random.nextInt(_chars.length))));
}

String getFileExtension(String fileName) {
  return ".${fileName.split('.').last}";
}

String getUrlEncodedUserId(Chat chat, String? userId) {
  return Uri.encodeComponent(userId ?? chat.chatContext.currentUserId ?? '');
}

List<String> getUrlEncodedUserIds(Chat chat, List<String> userIds) {
  return userIds.map((userId) => Uri.encodeComponent(userId)).toList();
}

const _webSocketRefusal = 'was not upgraded to websocket';
const _retryPrefix = 'retry_after≈';
const _secondsUnit = 's';
const _decimalPoint = '.';
const _zeroDigit = '0';
const _secondsGroup = 1;
const _fractionGroup = 2;
final _retrySeconds = RegExp(
    r'\bretry_after[ \t]{0,3}[:=≈]?[ \t]{0,3}([0-9]{1,6})(?:\.([0-9]{1,6}))?[ \t]{0,3}s\b');

String? safeErrorMessage(Object? source) {
  if (source is! String) return null;
  if (source.contains(_webSocketRefusal)) return _webSocketRefusal;
  final match = _retrySeconds.firstMatch(source);
  if (match == null) return null;
  final seconds = int.parse(match.group(_secondsGroup)!);
  final digits = match.group(_fractionGroup);
  if (digits == null) return '$_retryPrefix$seconds$_secondsUnit';
  final fraction = int.parse(digits).toString().padLeft(digits.length, _zeroDigit);
  return '$_retryPrefix$seconds$_decimalPoint$fraction$_secondsUnit';
}
