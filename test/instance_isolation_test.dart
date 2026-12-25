import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sendbird_chat_sdk/sendbird_chat_sdk.dart';
import 'package:sendbird_chat_sdk/src/internal/network/http/api_client.dart';
import 'package:sendbird_chat_sdk/src/internal/network/http/http_client/request/channel/group_channel/group_channel_mark_as_read_request.dart';
import 'package:sendbird_chat_sdk/src/internal/network/websocket/command/command.dart';
import 'package:sendbird_chat_sdk/src/internal/network/websocket/command/command_type.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _appIds = ['first-app', 'second-app'];
const _userId = 'isolation-user';
const _sessionKey = 'isolation-session';
const _hostSuffix = 'sendbird.invalid';
const _timezone = 'UTC';
const _channelUrl = 'isolation-channel';
const _fileUrl = 'https://files.invalid/photo.png';
const _httpOk = 200;
const _one = 1;
const _defaultAppId = 'default-app';
const _peerId = 'isolation-peer';
const _handlerId = 'isolation-handler';
const _openChannelPath = 'open_channels';
const _leaveCategory = 10001;
const _enterCategory = 10102;
const _typingStartCategory = 10900;
const _typingExpiry = Duration(seconds: 11);

class _Instance {
  _Instance(this.appId, {SendbirdChat? sdk}) : sdk = sdk ?? SendbirdChat.create();

  final String appId;
  final SendbirdChat sdk;
  final hosts = <String>[];

  Future<void> start() async {
    await sdk.init(
        appId: appId, options: SendbirdChatOptions(useCollectionCaching: false));
    final chat = sdk.chat;
    chat.chatContext
      ..currentUser = User(userId: _userId, nickname: _userId)
      ..currentUserId = _userId
      ..sessionKey = _sessionKey
      ..apiHost = '$appId.$_hostSuffix'
      ..eKey = appId;
    chat.apiClient = ApiClient(
      chatContext: chat.chatContext,
      sessionManager: chat.sessionManager,
      client: MockClient((request) async {
        hosts.add(request.url.host);
        return http.Response(jsonEncode(_channelJson(request.url)), _httpOk);
      }),
    );
  }
}

Map<String, dynamic> _channelJson(Uri url) => {
      'timezone': _timezone,
      'channel_url': _channelUrl,
      'channel_type':
          url.pathSegments.contains(_openChannelPath) ? 'open' : 'group',
      'ts': _one,
      'members': [
        for (final userId in [_userId, _peerId])
          {'user_id': userId, 'nickname': userId, 'state': 'joined'}
      ],
    };

Command _systemEvent(int category, {String channelType = 'group'}) =>
    Command(cmd: CommandString.systemEvent, payload: {
      'cat': category,
      'channel_type': channelType,
      'channel_url': _channelUrl,
      'data': <String, dynamic>{'user_id': _peerId, 'nickname': _peerId},
    });

class _Recorder extends GroupChannelHandler {
  var typingUpdates = 0;
  final leftUserIds = <String>[];

  @override
  void onMessageReceived(BaseChannel channel, BaseMessage message) {}

  @override
  void onTypingStatusUpdated(GroupChannel channel) => typingUpdates++;

  @override
  void onUserLeft(GroupChannel channel, User user) =>
      leftUserIds.add(user.userId);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<_Instance> instances;
  late _Instance defaultInstance;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    defaultInstance = _Instance(_defaultAppId, sdk: SendbirdChat());
    await defaultInstance.start();
    instances = [for (final appId in _appIds) _Instance(appId)];
    for (final instance in instances) {
      await instance.start();
    }
  });

  final calls = <String, Future<void> Function(SendbirdChat)>{
    'setWeeklyDoNotDisturb': (sdk) =>
        sdk.setWeeklyDoNotDisturb(
            dndSchedules: DndSchedule.fullday(dayOfWeeks: [DayOfWeek.monday]),
            timezone: _timezone),
    'getWeeklyDoNotDisturb': (sdk) => sdk.getWeeklyDoNotDisturb(),
    'clearWeeklyDoNotDisturb': (sdk) => sdk.clearWeeklyDoNotDisturb(),
  };
  for (final call in calls.entries) {
    test('${call.key} goes to the app of its own instance', () async {
      for (final instance in instances) {
        await call.value(instance.sdk);
      }
      for (final instance in instances) {
        expect(instance.hosts, ['${instance.appId}.$_hostSuffix']);
      }
    });
  }

  final events = <String, Command>{
    'delivery': Command(cmd: CommandString.delivery, payload: {
      'channel_url': _channelUrl,
      'updated': {_peerId: _one},
    }),
    'poll vote': Command(cmd: CommandString.pollVoted, payload: {
      'channel_type': 'group',
      'channel_url': _channelUrl,
      'poll_id': _one,
      'message_id': _one,
    }),
    'poll removal': Command(cmd: CommandString.pollUpdated, payload: {
      'channel_type': 'group',
      'channel_url': _channelUrl,
      'poll': {'id': _one, 'status': 'removed'},
    }),
    'open channel enter': _systemEvent(_enterCategory, channelType: 'open'),
  };
  for (final event in events.entries) {
    test('a ${event.key} event loads the channel from its own app', () async {
      for (final instance in instances) {
        await instance.sdk.chat.commandManager.processCommand(event.value);
        expect(instance.hosts, ['${instance.appId}.$_hostSuffix']);
      }
      expect(defaultInstance.hosts, isEmpty);
    });
  }

  test('a mark as read response loads the channel from its own app', () async {
    for (final instance in instances) {
      final chat = instance.sdk.chat;
      await chat.apiClient.send(GroupChannelMarkAsReadRequest(chat,
          channelUrl: _channelUrl, messageId: _one, isExcluded: false));
      expect(instance.hosts.toSet(), {'${instance.appId}.$_hostSuffix'});
    }
    expect(defaultInstance.hosts, isEmpty);
  });

  test('a member leaving is reported from the cache of its own app', () async {
    for (final instance in instances) {
      final recorder = _Recorder();
      await instance.sdk.addChannelHandler(_handlerId, recorder);
      await instance.sdk.chat.commandManager
          .processCommand(_systemEvent(_leaveCategory));
      expect(recorder.leftUserIds, [_peerId]);
    }
    expect(defaultInstance.hosts, isEmpty);
  });

  testWidgets('an expired typing status is reported by its own app',
      (tester) async {
    for (final instance in instances) {
      final recorder = _Recorder();
      await instance.sdk.addChannelHandler(_handlerId, recorder);
      await instance.sdk.chat.commandManager
          .processCommand(_systemEvent(_typingStartCategory));
      expect(recorder.typingUpdates, _one);

      await tester.pump(_typingExpiry);
      expect(recorder.typingUpdates, _one + _one);
    }
    expect(defaultInstance.hosts, isEmpty);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a multiple files message keeps the instance that parsed it', () {
    for (final instance in instances) {
      final message = MultipleFilesMessage.fromJsonWithChat(instance.sdk.chat, {
        'channel_url': _channelUrl,
        'channel_type': 'group',
        'message_id': _one,
        'require_auth': true,
        'files': [
          {
            'url': _fileUrl,
            'thumbnails': [
              {'url': _fileUrl, 'plain_url': _fileUrl, 'height': _one, 'width': _one}
            ],
          }
        ],
      });
      final file = message.files.single;
      expect(message.chat, same(instance.sdk.chat));
      expect(file.chat, same(instance.sdk.chat));
      expect(file.thumbnails!.single.secureUrl, '$_fileUrl?auth=${instance.appId}');
    }
  });
}
