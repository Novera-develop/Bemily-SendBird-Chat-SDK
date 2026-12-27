import 'package:sendbird_chat_sdk/src/public/main/define/exceptions.dart';

const _webSocketRefusal = 'was not upgraded to websocket';
const retryAfterMessagePrefix = 'retry_after≈';
const _secondsUnit = 's';
const _decimalPoint = '.';
const _zeroDigit = '0';
const _secondsGroup = 1;
const _fractionGroup = 2;
final _retrySeconds = RegExp(
    r'\bretry_after[ \t]{0,3}[:=≈]?[ \t]{0,3}([0-9]{1,6})(?:\.([0-9]{1,6}))?[ \t]{0,3}s\b');

String? safeErrorMessage(Object? source) {
  if (source is SendbirdException) {
    source = source.message;
  } else if (source is Exception || source is Error) {
    source = source.toString();
  }
  if (source is! String) return null;
  if (source.contains(_webSocketRefusal)) return _webSocketRefusal;
  final match = _retrySeconds.firstMatch(source);
  if (match == null) return null;
  final seconds = int.parse(match.group(_secondsGroup)!);
  final digits = match.group(_fractionGroup);
  if (digits == null) return '$retryAfterMessagePrefix$seconds$_secondsUnit';
  final fraction = int.parse(digits).toString().padLeft(digits.length, _zeroDigit);
  return '$retryAfterMessagePrefix$seconds$_decimalPoint$fraction$_secondsUnit';
}
