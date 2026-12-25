// Isar 3.3.0으로 만든 SDK 로컬 DB 파일을 지금 버전으로 그대로 연다.
//
// 시험 파일은 Isar 3.3.0을 쓰는 커밋(2174b2f)에서 이 테스트를
// `flutter test --dart-define=WRITE_ISAR_330=true test/isar_330_file_test.dart`로 돌려 만들었다.
// 지금 버전으로 다시 만들면 안 된다. 모두 지어낸 값이다.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:sendbird_chat_sdk/sendbird_chat_sdk.dart';
import 'package:sendbird_chat_sdk/src/internal/main/chat/chat.dart';
import 'package:sendbird_chat_sdk/src/internal/main/chat_manager/db_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _write = bool.fromEnvironment('WRITE_ISAR_330');
const _pathChannel = MethodChannel('plugins.flutter.io/path_provider');
const _fixture = 'test/fixtures/isar_330_sendbird_chat.isar.gz';
const _tempPrefix = 'isar-330-sdk-';
const _appId = 'isar-330-app';
const _defaultAppId = 'isar-330-default';
const _dbName = 'sendbird_chat_$_appId';
const _versionKey = 'com.sendbird.chat.db_version_$_appId';
const _version = 2;
const _room = 'isar-330-room';
const _self = 'isar-330-self';
const _peer = 'isar-330-peer';
const _text = '가짜 본문 😀';
const _firstId = 7000000000;
const _createdAt = 1760000000000;
const _messages = 30;
const _uploadLimit = 25;
const _gzipLevel = 9;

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

Map<String, dynamic> _user(String id) => {'user_id': id, 'nickname': _text};

Map<String, dynamic> _message(int index) => {
      'channel_url': _room,
      'channel_type': 'group',
      'msg_id': _firstId + index,
      'message_id': _firstId + index,
      'message': '$_text $index',
      'created_at': _createdAt + index,
      'user': _user(index.isEven ? _self : _peer),
      'type': 'MESG',
    };

GroupChannel _channel(Chat chat) => GroupChannel.fromJsonWithChat(chat, {
      'channel_url': _room,
      'name': _text,
      'members': [_user(_self), _user(_peer)],
      'created_by': _user(_self),
      'last_message': _message(_messages - 1),
    });

Future<void> _fill(Chat chat) async {
  final db = chat.dbManager;
  chat.chatContext.uploadSizeLimit = _uploadLimit;
  await db.setLoginInfo(chat.chatContext, User(userId: _self, nickname: _text));
  await db.upsertGroupChannels([_channel(chat)]);
  await db.upsertMessages([
    for (var i = 0; i < _messages; i++)
      UserMessage.fromJsonWithChat(chat, _message(i)),
  ]);
}

Future<void> _close() async => Isar.getInstance(_dbName)?.close();

Future<Chat> _open() async {
  final chat = _Chat();
  expect(await chat.dbManager.init(), isTrue);
  return chat;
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
    SharedPreferences.setMockInitialValues({_versionKey: _version});
    // 보낸 사람을 읽는 코드가 기본 인스턴스를 거친다.
    await SendbirdChat().init(
        appId: _defaultAppId,
        options: SendbirdChatOptions(useCollectionCaching: false));
  });
  tearDown(() async {
    await _close();
    await _folder.delete(recursive: true);
  });

  if (_write) {
    test('시험 파일을 만든다', () async {
      final chat = await _open();
      await _fill(chat);
      await _expectRows(chat.dbManager);
      await _close();
      await File(_fixture).writeAsBytes(
          GZipCodec(level: _gzipLevel).encode(await _live.readAsBytes()));
    });
    return;
  }

  test('옛 파일의 로그인, 채널, 메시지를 그대로 읽는다', () async {
    await _live.writeAsBytes(
        gzip.decode(await File(_fixture).readAsBytes()), flush: true);
    await _expectRows((await _open()).dbManager);
  });

  test('옛 파일에 쓰고 다시 열어도 값이 남는다', () async {
    await _live.writeAsBytes(
        gzip.decode(await File(_fixture).readAsBytes()), flush: true);
    final chat = await _open();
    await chat.dbManager.getDB().deleteUserMessage('$_firstId');
    await _close();
    final reopened = (await _open()).dbManager;
    expect(await reopened.getDB().getUserMessageCount(), _messages - 1);
    expect((await reopened.getGroupChannel(_room))!.name, _text);
  });
}
