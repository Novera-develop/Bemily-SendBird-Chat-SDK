// 포크 4.8.0(Isar 3.3.0)이 만든 SDK 로컬 DB 파일을 지금 버전으로 연다.
//
// 시험 파일은 브랜치 chore/isar-3.4.1의 같은 이름 테스트를 Isar 3.3.0으로 돌려 만들었다.
// 지금 버전으로 다시 만들면 안 된다. 모두 지어낸 값이다.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:sendbird_chat_sdk/sendbird_chat_sdk.dart';
import 'package:sendbird_chat_sdk/src/internal/main/chat/chat.dart';
import 'package:sendbird_chat_sdk/src/internal/main/chat_manager/db_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _pathChannel = MethodChannel('plugins.flutter.io/path_provider');
const _fixture = 'test/fixtures/isar_330_sendbird_chat.isar.gz';
const _tempPrefix = 'isar-330-sdk-';
const _appId = 'isar-330-app';
const _defaultAppId = 'isar-330-default';
const _dbName = 'sendbird_chat_$_appId';
const _versionKey = 'com.sendbird.chat.db_version_$_appId';
const _oldVersion = 2;
const _version = 3;
const _room = 'isar-330-room';
const _self = 'isar-330-self';
const _peer = 'isar-330-peer';
const _text = '가짜 본문 😀';
const _firstId = 7000000000;
const _messages = 30;
const _uploadLimit = 25;
const _newLimit = 30;

late Directory _folder;

File get _live => File('${_folder.path}/$_dbName.isar');

/// 앱에서와 같은 경로로 연다. 테스트용 갈래는 늘 새 폴더를 써서 옛 파일을 열지 않는다.
class _Chat extends Chat {
  _Chat()
      : super(
            appId: _appId,
            options: SendbirdChatOptions(useCollectionCaching: true));
  @override
  bool get isTest => false;
}

Future<void> _close() async => Isar.getInstance(_dbName)?.close();

Future<Chat> _openOldFile({required int savedVersion}) async {
  await _live.writeAsBytes(gzip.decode(await File(_fixture).readAsBytes()),
      flush: true);
  SharedPreferences.setMockInitialValues({_versionKey: savedVersion});
  return _open();
}

Future<Chat> _open() async {
  final chat = _Chat();
  expect(await chat.dbManager.init(), isTrue);
  return chat;
}

Future<Chat> _reopen() async {
  await _close();
  return _open();
}

Future<void> _expectRows(DBManager manager) async {
  final db = manager.getDB();
  expect((await db.getLogin(_self))!.uploadSizeLimit, _uploadLimit);
  expect((await db.getUser(_self))!.nickname, _text);
  final channel = await manager.getGroupChannel(_room);
  expect(channel!.name, _text);
  expect(channel.members.map((member) => member.userId), [_self, _peer]);
  expect(channel.lastMessage!.messageId, _firstId + _messages - 1);
  expect(await db.getUserMessageCount(), _messages);
  final message = await db.getUserMessage('${_firstId + 1}');
  expect(message!.message, '$_text 1');
  expect(message.sender!.userId, _peer);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    await Isar.initializeIsarCore(download: true);
    _folder = await Directory.systemTemp.createTemp(_tempPrefix);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathChannel, (_) async => _folder.path);
    SharedPreferences.setMockInitialValues({});
    // 보낸 사람을 읽는 코드가 기본 인스턴스를 거친다.
    await SendbirdChat().init(
        appId: _defaultAppId,
        options: SendbirdChatOptions(useCollectionCaching: false));
  });
  tearDown(() async {
    await _close();
    await _folder.delete(recursive: true);
  });

  test('버전이 올라 처음 열 때 한 번 비우고, 새로 쓴 값은 남는다', () async {
    final manager = (await _openOldFile(savedVersion: _oldVersion)).dbManager;
    expect(await manager.getDB().getLogin(_self), isNull);
    expect(await manager.getGroupChannel(_room), isNull);
    expect(await manager.getDB().getUserMessageCount(), 0);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt(_versionKey), _version);

    final chat = await _reopen();
    chat.chatContext.uploadSizeLimit = _newLimit;
    await chat.dbManager.setLoginInfo(
        chat.chatContext, User(userId: _self, nickname: _text));
    final db = (await _reopen()).dbManager.getDB();
    expect((await db.getLogin(_self))!.uploadSizeLimit, _newLimit);
    expect((await db.getUser(_self))!.nickname, _text);
  });

  test('P3 오프라인 복귀에서 옛 키를 버리고 저장한 목록을 유지한다', () async {
    const oldKey = 'com.sendbird.chat.session_key_$_appId';
    const oldUser = 'com.sendbird.chat.user_id_$_appId';
    final chat = await _openOldFile(savedVersion: _version);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(oldKey, _room);
    await prefs.setString(oldUser, _self);
    chat.chatContext.currentUserId = _self;
    final user = await chat.dbManager.getLoginInfoByException(
        _self, WebSocketFailedException());
    expect(user?.userId, _self);
    expect(chat.chatContext.sessionKey, isNull);
    expect(prefs.containsKey(oldKey), isFalse);
    expect(prefs.containsKey(oldUser), isFalse);
    await _expectRows(chat.dbManager);
  });

  test('비우지 않아도 옛 파일의 구조는 그대로 읽힌다', () async {
    await _expectRows((await _openOldFile(savedVersion: _version)).dbManager);
  });
}
