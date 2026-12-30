// Copyright (c) 2023 Sendbird, Inc. All rights reserved.

import 'dart:async';

import 'package:sendbird_chat_sdk/src/internal/main/chat/chat.dart';
import 'package:sendbird_chat_sdk/src/internal/main/model/reconnect_configuration.dart';
import 'package:sendbird_chat_sdk/src/internal/main/model/reconnect_task.dart';
import 'package:sendbird_chat_sdk/src/internal/main/model/unread_message_count_info.dart';
import 'package:sendbird_chat_sdk/src/public/core/user/user.dart';
import 'package:sendbird_chat_sdk/src/public/main/chat/sendbird_chat_options.dart';
import 'package:sendbird_chat_sdk/src/public/main/define/exceptions.dart';
import 'package:sendbird_chat_sdk/src/public/main/model/info/app_info.dart';

enum Service {
  chat,
  feed,
}

class ChatContext {
  String appId;
  SendbirdChatOptions options;
  String? appVersion;
  String? apiToken; // for test

  ChatContext({
    required this.appId,
    required this.options,
  }) {
    reconnectConfig = _getDefaultReconnectConfiguration(); // Check
    reconnectTask = ReconnectTask(_getDefaultReconnectConfiguration()); // Check
  }

  ReconnectConfiguration _getDefaultReconnectConfiguration() {
    return ReconnectConfiguration(
      interval: 2,
      maxInterval: 20,
      multiplier: 2,
      maximumRetryCount: -1,
    ); // Check
  }

  factory ChatContext.test() =>
      ChatContext(appId: '', options: SendbirdChatOptions());

  // From here for cleanUp()

  // connect()
  String? accessToken;
  String? pendingPushToken;

  // 'LOGI' event
  User? currentUser;
  String? currentUserId;
  String? nickname;
  List<Service> services = [];
  String? sessionKey;
  String? eKey;
  AppInfo? appInfo;
  int uploadSizeLimit = 0;
  int? maxUnreadCountOnSuperGroup;
  int? lastConnectedAt;
  // Server-driven request deduplication window (ms) from the 'LOGI' event.
  int requestDedupIntervalMs = 0;
  ReconnectConfiguration? reconnectConfig;

  // Connection
  ReconnectTask? reconnectTask;
  Completer<User>? loginCompleter;
  String? connectingUrl;

  // Entered OpenChannels
  Set<String> enteredOpenChannelUrls = {};

  // Network
  String? apiHost;
  String? wsHost;
  Map<String, String> apiHeaders = {};

  // WebSocketClient
  static const _defaultPing = 15;
  static const _defaultWatchdog = 5;
  int pingInterval = _defaultPing;
  int watchdogInterval = _defaultWatchdog;

  void init({
    required Chat chat,
    required String appId,
    required SendbirdChatOptions options,
  }) {
    this.appId = appId;
    this.options = options;
    apiHost = chat.connectionManager.getDefaultApiHost();
    apiHeaders = chat.connectionManager.getDefaultApiHeader();
  }

  void setPingInterval(int seconds) {
    if (seconds >= 0) {
      pingInterval = seconds;
    }
  }

  void setWatchdogInterval(int seconds) {
    if (seconds >= 0) {
      watchdogInterval = seconds;
    }
  }

  // UnreadCountInfo
  UnreadMessageCountInfo unreadMessageCountInfo =
      UnreadMessageCountInfo(all: 0, customTypes: {}, ts: 0);

  // void resetReconnectTask() {
  //   final config = reconnectConfig;
  //   if (config != null) {
  //     reconnectTask = ReconnectTask(config);
  //   }
  // }

  bool get isChatConnected {
    return (services.isEmpty || services.contains(Service.chat)); // Check
  }

  bool get isFeedAuthenticated {
    return (services.contains(Service.feed));
  }

  Object _accountIdentity = Object();
  Object get accountIdentity => _accountIdentity;

  bool _loggingOut = false;
  bool get isLoggingOut => _loggingOut;

  void beginLogout() {
    _loggingOut = true;
    cleanUp();
  }

  void finishLogout() {
    currentUserId = null;
    _loggingOut = false;
  }

  void checkAccount(Object identity) {
    if (_loggingOut || !identical(identity, _accountIdentity)) {
      throw ConnectionCanceledException();
    }
  }

  void selectUser(String userId) {
    if (!_loggingOut && currentUserId == userId) return;
    _loggingOut = false;
    if (currentUserId != null || currentUser != null || sessionKey != null) {
      _clearAccount();
    } else {
      _accountIdentity = Object();
    }
    currentUserId = userId;
  }

  void _clearAccount() {
    _accountIdentity = Object();
    currentUser = null;
    if (!_loggingOut) currentUserId = null;
    nickname = null;
    services.clear();
    sessionKey = null;
    eKey = null;
    appInfo = null;
    uploadSizeLimit = 0;
    maxUnreadCountOnSuperGroup = null;
    lastConnectedAt = null;
    requestDedupIntervalMs = 0;
    reconnectConfig = _getDefaultReconnectConfiguration(); // Check

    pingInterval = _defaultPing;
    watchdogInterval = _defaultWatchdog;
    reconnectTask = ReconnectTask(_getDefaultReconnectConfiguration()); // Check
    connectingUrl = null;

    enteredOpenChannelUrls.clear();

    unreadMessageCountInfo =
        UnreadMessageCountInfo(all: 0, customTypes: {}, ts: 0);
  }

  void cleanUp() {
    _clearAccount();
    accessToken = null;
    pendingPushToken = null;
    loginCompleter = null;
    apiHost = null;
    wsHost = null;
    apiHeaders.clear();
  }
}
