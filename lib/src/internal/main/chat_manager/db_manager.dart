// Copyright (c) 2023 Sendbird, Inc. All rights reserved.

import 'package:flutter/foundation.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sendbird_chat_sdk/sendbird_chat_sdk.dart';
import 'package:sendbird_chat_sdk/src/internal/db/db.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/channel/c_feed_channel.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/channel/c_group_channel.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/channel/meta/c_channel_info.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/channel/meta/channel_info.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/chunk/c_channel_chunk.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/chunk/c_message_chunk.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/chunk/chunk.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/chunk/message_chunk.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/login/c_login.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/login/login.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/message/c_admin_message.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/message/c_file_message.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/message/c_multiple_files_message.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/message/c_notification_message.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/message/c_user_message.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/message/meta/c_channel_access.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/message/meta/c_channel_message.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/message/meta/c_message_changelog_info.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/message/meta/message_changelog_info.dart';
import 'package:sendbird_chat_sdk/src/internal/db/schema/user/c_user.dart';
import 'package:sendbird_chat_sdk/src/internal/main/chat/chat.dart';
import 'package:sendbird_chat_sdk/src/internal/main/chat_context/chat_context.dart';
import 'package:sendbird_chat_sdk/src/internal/main/chat_manager/collection_manager/collection_manager.dart';
import 'package:sendbird_chat_sdk/src/internal/main/extensions/extensions.dart';
import 'package:sendbird_chat_sdk/src/internal/main/logger/sendbird_logger.dart';
import 'package:sendbird_chat_sdk/src/internal/main/model/reconnect_task.dart';
import 'package:sendbird_chat_sdk/src/internal/main/stats/model/default/local_cache_event_stat.dart';
import 'package:sendbird_chat_sdk/src/internal/main/stats/sendbird_statistics.dart';
import 'package:sendbird_chat_sdk/src/internal/main/stats/stat_utils.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:universal_io/io.dart';

class DBManager {
  final int _dbVersion = 3;
  late final String _dbName;
  final int _maxDBFileSize = 256; // MB
  late final String _dbVersionKey;

  late final Isar _isar;
  bool _isInitialized = false;

  // Number of Isar write transactions issued via [write]. Exposed so tests can
  // guard the CLNP-8914 batching: a channel (with its members/messages) and a
  // whole upserted page must each persist in exactly ONE transaction, and a
  // cache read must issue none.
  int writeTxnCount = 0;

  final Chat _chat;
  late final DB _db;
  late final Directory _dbDir;

  DBManager({required Chat chat}) : _chat = chat {
    // Use appId to support multi-instance
    final appId = chat.chatContext.appId;
    _dbName = 'sendbird_chat_$appId';
    _dbVersionKey = 'com.sendbird.chat.db_version_$appId';
  }

  bool isInitialized() {
    return _isInitialized;
  }

  DB getDB() {
    return _db;
  }

  Future<bool> init() async {
    sbLog.i(StackTrace.current);

    if (kIsWeb) {
      return false;
    }

    if (_isInitialized) {
      return true;
    }

    try {
      if (_chat.isTest) {
        // https://github.com/isar/isar#unit-tests
        await Isar.initializeIsarCore(download: true);
        _dbDir = Directory.systemTemp.createTempSync();
      } else {
        _dbDir = await getApplicationDocumentsDirectory();
      }

      _isar = await Isar.open(
        [
          // Login
          CLoginSchema,
          // Chunk
          CChannelChunkSchema,
          CMessageChunkSchema,
          // Channel
          CChannelInfoSchema,
          CFeedChannelSchema,
          CGroupChannelSchema,
          // Message
          CAdminMessageSchema,
          CMessageChangeLogInfoSchema,
          CChannelAccessSchema,
          CChannelMessageSchema,
          CFileMessageSchema,
          CMultipleFilesMessageSchema,
          CNotificationMessageSchema,
          CUserMessageSchema,
          // User
          CUserSchema,
        ],
        directory: _dbDir.path,
        name: _dbName,
        maxSizeMiB: Isar.defaultMaxSizeMiB, // 1024 MB
      );
    } catch (e) {
      sbLog.e(StackTrace.current, 'e: $e');
      return false;
    }

    _db = DB(chat: _chat, isar: _isar);
    _isInitialized = true;

    await _checkVersion();
    return true;
  }

  Future<void> _checkVersion() async {
    final prefs = await SharedPreferences.getInstance();
    final preDbVersion = prefs.getInt(_dbVersionKey);
    if (preDbVersion == null || _dbVersion > preDbVersion) {
      await clear();
      await prefs.setInt(_dbVersionKey, _dbVersion);
    } else {
      _chat.fileCacheManager.removeOldCachedFilesForIOS(); // Async
    }
  }

  bool isEnabled() {
    return _chat.chatContext.options.useCollectionCaching && _isInitialized;
  }

  Future<int?> getDBFileSize() async {
    int? dbFileSize;
    try {
      final path = p.join(_dbDir.path, '$_dbName.isar');
      final file = File(path);
      if (await file.exists()) {
        dbFileSize = await file.length();
        sbLog.i(StackTrace.current, () => '$dbFileSize');
      }
    } catch (e) {
      sbLog.e(StackTrace.current, 'e: $e');
    }
    return dbFileSize;
  }

  Future<void> write(Function writeFunc, {bool force = false}) async {
    if (isEnabled() || (_isInitialized && force)) {
      writeTxnCount++;
      try {
        await _db.write(writeFunc);
      } catch (e) {
        sbLog.e(StackTrace.current, e.toString());
        if (_chat.isTest) {
          rethrow;
        }

        _chat.chatContext.options.useCollectionCaching = false;
        await clear();
      }
    }
  }

  Future<void> clear() async {
    if (isEnabled()) {
      try {
        sbLog.d(StackTrace.current);
        await _db.clear();
        await _chat.fileCacheManager.clearCacheForIOS();
      } catch (e) {
        sbLog.e(StackTrace.current, e.toString());
      }
    }
  }

  Future<void> checkDBFileSize() async {
    if (isEnabled()) {
      final dbFileSize = await getDBFileSize();
      if (dbFileSize != null && dbFileSize > _maxDBFileSize * 1024 * 1024) {
        List<String> channelUrls = await _db.getOrderedChannelUrlsToDelete();

        int? size;
        for (final channelUrl in channelUrls) {
          size = await getDBFileSize();
          // Delete until the half of it. (Initial DB file size is 1MB.)
          if (size != null &&
              size > (_maxDBFileSize / 2) * 1024 * 1024 &&
              size > 1024 * 1024) {
            await deleteMessagesInChannel(channelUrl);
          } else {
            break;
          }
        }
      }
    }
  }

  // Login
  Future<void> setLoginInfo(ChatContext context, User user,
      {bool Function()? shouldPersist}) async {
    if (!isEnabled() || shouldPersist?.call() == false) return;
    final appInfo = context.appInfo == null ? null : CAppInfo.fromAppInfo(context.appInfo!);
    if (appInfo != null) {
      appInfo.premiumFeatureList = List.unmodifiable(appInfo.premiumFeatureList);
      appInfo.attributesInUse = List.unmodifiable(appInfo.attributesInUse);
    }
    final snapshot = Login(
      userId: user.userId,
      services: List.unmodifiable(context.services),
      appInfo: appInfo?.toAppInfo(),
      uploadSizeLimit: context.uploadSizeLimit,
      maxUnreadCountOnSuperGroup: context.maxUnreadCountOnSuperGroup,
      lastConnectedAt: context.lastConnectedAt,
      reconnectConfig: context.reconnectConfig == null ? null :
          CReconnectConfiguration.fromReconnectConfiguration(context.reconnectConfig!)
              .toReconnectConfiguration(),
      chat: _chat,
    );
    final userSnapshot = CUser.fromUser(user);
    final db = getDB();
    final login = await db.getLogin(snapshot.userId);
    if (shouldPersist?.call() == false) return;
    if (login == null) {
      await db.clear(shouldPersist: shouldPersist);
      if (shouldPersist?.call() == false) return;
    }
    final savedUser = CUser.setCUser(
        User(userId: userSnapshot.userId, nickname: userSnapshot.nickname)..set(_chat),
        userSnapshot);
    if (shouldPersist?.call() == false) return;
    await db.upsertUser(savedUser, shouldPersist: shouldPersist);
    if (shouldPersist?.call() == false) return;
    await db.upsertLogin(snapshot, shouldPersist: shouldPersist);
  }

  Future<int?> getLastConnectedAt(String userId) async {
    if (isEnabled()) {
      final login = await _db.getLogin(userId);
      if (login != null) {
        return login.lastConnectedAt;
      }
    }
    return null;
  }

  // [isValid] gates EVERY effect of this method — the destructive _db.clear() in
  // the token-error branch and the ChatContext writes in the cached-login branch.
  // When supplied (the connect error path passes a generation check), a concurrent
  // teardown/newer attempt during the DB reads makes it return false, so a stale
  // attempt neither erases the replacement session's local cache nor resurrects the
  // torn-down user's state (currentUser/services/session) after a logout or user
  // switch. In the cached-login branch it also returns null so the caller skips
  // completion. Each check sits immediately before its effect (no await between).
  // (CLNP-8835)
  Future<User?> getLoginInfoByException(
    String userId,
    SendbirdException e, {
    bool Function()? isValid,
  }) async {
    final connection = _chat.connectionManager;
    final socket = connection.socketIdentity;
    final loginRequest = _chat.chatContext.loginCompleter;
    bool isCurrent() => identical(socket, connection.socketIdentity) &&
        identical(loginRequest, _chat.chatContext.loginCompleter) &&
        isValid?.call() != false;
    User? user;
    if (isEnabled() && isCurrent()) {
      if (e.code == SendbirdError.userNotExist ||
          e.code == SendbirdError.accessTokenNotValid ||
          e.code == SendbirdError.accessTokenRevoked) {
        // clear() wipes the ENTIRE local cache. If a logout or newer-user connect
        // superseded this attempt, its token error is stale and must NOT erase the
        // replacement session's cached login/offline data, so the check is repeated
        // INSIDE the txn. (CLNP-8835)
        await getDB().clear(shouldPersist: isCurrent);
      } else {
        final login = await getDB().getLogin(userId);
        if (!isCurrent()) return null;
        if (login != null) {
          user = await getDB().getUser(userId);
          if (!isCurrent()) return null;
          if (user != null) {
            // Fetch every awaited value FIRST (incl. the session key), so the
            // ChatContext writes below form a single synchronous block — then gate
            // them right before applying. cache:false keeps getSessionKey from
            // writing ChatContext.sessionKey itself. (CLNP-8835)
            final sessionKey =
                await _chat.sessionManager.getSessionKey(cache: false);
            if (!isCurrent()) return null;
            _chat.chatContext.currentUser = user;
            _chat.chatContext.currentUserId = user.userId;
            _chat.chatContext.services = login.services;
            _chat.chatContext.appInfo = login.appInfo;
            _chat.chatContext.uploadSizeLimit = login.uploadSizeLimit;
            _chat.chatContext.maxUnreadCountOnSuperGroup =
                login.maxUnreadCountOnSuperGroup;
            _chat.chatContext.lastConnectedAt = login.lastConnectedAt;
            _chat.chatContext.reconnectConfig = login.reconnectConfig;
            _chat.chatContext.sessionKey = sessionKey;

            // reconnectTask
            if (_chat.chatContext.reconnectConfig != null) {
              _chat.chatContext.reconnectTask =
                  ReconnectTask(_chat.chatContext.reconnectConfig!);
            }
          }
        }
      }
    }
    return user;
  }

  // Channel
  Future<void> deleteMessagesInChannel(String channelUrl) async {
    if (isEnabled()) {
      // Messages
      await deleteMessagesInDeletedChannel(channelUrl);

      // MessageChangeLogInfo
      await _db.deleteMessageChangeLogInfo(channelUrl);
    }
  }

  // GroupChannel
  Future<bool> hasGroupChannels() async {
    return (await _db.getGroupChannelCount() > 0);
  }

  Future<void> upsertGroupChannels(List<GroupChannel> channels) async {
    if (isEnabled()) {
      // Persist the whole batch in a single write transaction. (CLNP-8914)
      await _db.upsertGroupChannels(channels);
    }
  }

  Future<void> updateGroupChannelReadStatus(GroupChannel channel,
      {required bool Function() shouldPersist}) async {
    if (isEnabled()) {
      await getDB().updateGroupChannelReadStatus(channel,
          shouldPersist: shouldPersist);
    }
  }

  Future<List<GroupChannel>> getGroupChannels({
    required GroupChannelListQuery query,
    int? offset,
  }) async {
    if (isEnabled()) {
      return await _db.getGroupChannels(query, offset);
    }
    return [];
  }

  // Existence-only look-ahead for hasMore — avoids deserializing a full page.
  // (CLNP-8914)
  Future<bool> hasMoreGroupChannels({
    required GroupChannelListQuery query,
    int? offset,
  }) async {
    if (isEnabled()) {
      return await _db.hasMoreGroupChannels(query, offset);
    }
    return false;
  }

  @Deprecated(
      'Internal API that is no longer used by the SDK; the collection now '
      'filters in memory.')
  Future<bool> canAddChannel({
    required GroupChannelListQuery query,
    required String channelUrl,
  }) async {
    if (isEnabled()) {
      // ignore: deprecated_member_use_from_same_package
      return await _db.canAddChannel(query, channelUrl);
    }
    return true;
  }

  Future<GroupChannel?> getGroupChannel(String channelUrl) async {
    if (isEnabled()) {
      return await _db.getGroupChannel(channelUrl);
    }
    return null;
  }

  Future<void> deleteGroupChannels(List<String> channelUrls) async {
    if (isEnabled()) {
      for (final channelUrl in channelUrls) {
        await _db.deleteGroupChannel(channelUrl);

        // ChannelAccess
        await _db.deleteChannelAccess(channelUrl);

        // Messages
        await deleteMessagesInDeletedChannel(channelUrl);

        // MessageChangeLogInfo
        await _db.deleteMessageChangeLogInfo(channelUrl);
      }
    }
  }

  Future<void> clearMessagesInChannel(String channelUrl) async {
    // Messages
    await deleteMessagesInDeletedChannel(channelUrl);

    // MessageChangeLogInfo
    await _db.deleteMessageChangeLogInfo(channelUrl);
  }

  // FeedChannel
  Future<void> upsertFeedChannels(List<FeedChannel> channels) async {
    if (isEnabled()) {
      for (final channel in channels) {
        await _db.upsertFeedChannel(channel);
      }
    }
  }

  Future<List<FeedChannel>> getFeedChannels({
    required FeedChannelListQuery query,
    int? offset,
  }) async {
    if (isEnabled()) {
      return await _db.getFeedChannels(query, offset);
    }
    return [];
  }

  Future<FeedChannel?> getFeedChannel(String channelUrl) async {
    if (isEnabled()) {
      return await _db.getFeedChannel(channelUrl);
    }
    return null;
  }

  Future<void> deleteFeedChannels(List<String> channelUrls) async {
    if (isEnabled()) {
      for (final channelUrl in channelUrls) {
        await _db.deleteFeedChannel(channelUrl);

        // ChannelAccess
        await _db.deleteChannelAccess(channelUrl);

        // Messages
        await deleteMessagesInDeletedChannel(channelUrl);

        // MessageChangeLogInfo
        await _db.deleteMessageChangeLogInfo(channelUrl);
      }
    }
  }

  // Message
  Future<bool> hasMessages(String channelUrl) async {
    return await _db.hasMessages(channelUrl);
  }

  Future<void> upsertMessages(List<RootMessage> messages) async {
    if (isEnabled()) {
      for (final message in messages) {
        switch (message.messageType) {
          case MessageType.user:
            await _db.upsertUserMessage(message as UserMessage);
            break;
          case MessageType.file:
            if (message is FileMessage) {
              final params = message.messageCreateParams;
              // fileBytes is not supported on db.
              if (params == null || params.fileInfo.fileBytes == null) {
                await _db.upsertFileMessage(message);
              }
            } else if (message is MultipleFilesMessage) {
              bool hasFileBytes = false;

              final params = message.messageCreateParams;
              if (params != null) {
                for (final uploadableFileInfo
                    in params.uploadableFileInfoList) {
                  if (uploadableFileInfo?.fileInfo.fileBytes != null) {
                    hasFileBytes = true;
                    break;
                  }
                }
              }

              // fileBytes is not supported on db.
              if (!hasFileBytes) {
                await _db.upsertMultipleFilesMessage(message);
              }
            }
            break;
          case MessageType.admin:
            await _db.upsertAdminMessage(message as AdminMessage);
            break;
          case MessageType.notification:
            await _db.upsertNotificationMessage(message as NotificationMessage);
            break;
        }
      }
    }
  }

  Future<List<RootMessage>> getMessages({
    required ChannelType channelType,
    required String channelUrl,
    required SendingStatus sendingStatus,
    required int timestamp,
    required MessageListParams params,
    required bool isPrevious,
    int? messageOffset,
  }) async {
    if (isEnabled()) {
      List<RootMessage> messages = await _db.getMessages(
        channelType,
        channelUrl,
        sendingStatus,
        timestamp,
        params,
        isPrevious,
      );

      if (channelType == ChannelType.group && messageOffset != null) {
        return _applyMessageOffset(
          channelType: channelType,
          channelUrl: channelUrl,
          messages: messages,
          messageOffset: messageOffset,
        );
      } else {
        return messages;
      }
    }
    return [];
  }

  Future<BaseMessage?> getBaseMessageById({
    required ChannelType channelType,
    required String channelUrl,
    required int messageId,
  }) async {
    if (isEnabled()) {
      BaseMessage? message = await _db.getBaseMessageById(
        channelType,
        channelUrl,
        messageId,
      );
      return message;
    }
    return null;
  }

  Future<List<RootMessage>> _applyMessageOffset({
    required ChannelType channelType,
    required String channelUrl,
    required List<RootMessage> messages,
    required int messageOffset,
  }) async {
    List<RootMessage> resultMessages = [];
    List<String> deletedMessageIds = [];

    for (final message in messages) {
      if (message.createdAt <= messageOffset) {
        deletedMessageIds.add(message.rootId);
      } else {
        resultMessages.add(message);
      }
    }

    if (deletedMessageIds.isNotEmpty) {
      await _db.deleteMessagesInChunk(
        channelUrl: channelUrl,
        rootIds: deletedMessageIds,
      );

      for (final messageId in deletedMessageIds) {
        await _db.deleteUserMessage(messageId);
        await _db.deleteFileMessage(messageId);
        await _db.deleteAdminMessage(messageId);
      }
    }

    return resultMessages;
  }

  Future<List<BaseMessage>> getPendingMessages({
    required ChannelType channelType,
    required String channelUrl,
  }) async {
    if (isEnabled()) {
      return await _db.getPendingMessages(
        channelType: channelType,
        channelUrl: channelUrl,
      );
    }
    return [];
  }

  Future<List<BaseMessage>> getFailedMessages({
    required ChannelType channelType,
    required String channelUrl,
    bool reverse = false,
  }) async {
    if (isEnabled()) {
      return await _db.getFailedMessages(
        channelType: channelType,
        channelUrl: channelUrl,
        reverse: reverse,
      );
    }
    return [];
  }

  Future<FileMessage?> getFailedFileMessage({
    required ChannelType channelType,
    required String channelUrl,
    required String requestId,
  }) async {
    if (isEnabled()) {
      return await _db.getFailedFileMessage(
        channelType: channelType,
        channelUrl: channelUrl,
        requestId: requestId,
      );
    }
    return null;
  }

  Future<void> removeOldFailedMessages(
    List<String> filePathList,
  ) async {
    if (isEnabled()) {
      final channels = await getGroupChannels(
          query: GroupChannelListQuery(chat: _chat));
      for (final channel in channels) {
        final failedMessages = await getFailedMessages(
          channelType: ChannelType.group,
          channelUrl: channel.channelUrl,
        );

        List<BaseMessage> messagesToRemove = [];

        for (final message in failedMessages) {
          if (message is FileMessage) {
            for (final filePath in filePathList) {
              if (message.messageCreateParams?.fileInfo.file?.path ==
                  filePath) {
                messagesToRemove.add(message);
                break;
              }
            }
          }
        }

        if (messagesToRemove.isNotEmpty) {
          await removeFailedMessages(
            channelType: ChannelType.group,
            channelUrl: channel.channelUrl,
            messages: messagesToRemove,
          );
        }
      }
    }
  }

  Future<void> removeFailedMessages({
    required ChannelType channelType,
    required String channelUrl,
    required List<BaseMessage> messages,
  }) async {
    final failedMessages = messages
        .where((message) => message.sendingStatus == SendingStatus.failed)
        .toList();

    if (isEnabled()) {
      await _db.removeFailedMessages(
        channelType: channelType,
        channelUrl: channelUrl,
        messages: failedMessages,
      );

      for (final message in failedMessages) {
        if (message is FileMessage) {
          await _chat.fileCacheManager.removeCachedFileForIOS(
            requestId: message.requestId,
            file: message.messageCreateParams?.fileInfo.file,
          );
        }
      }
    }

    // Event
    for (final messageCollection
        in _chat.collectionManager.baseMessageCollections) {
      if (messageCollection.baseChannel.channelUrl == channelUrl) {
        _chat.collectionManager.sendEventsToMessageCollection(
          messageCollection: messageCollection,
          baseChannel: messageCollection.baseChannel,
          eventSource: CollectionEventSource.eventMessageDeleted,
          sendingStatus: SendingStatus.failed,
          deletedMessageIds:
              failedMessages.map((message) => message.rootId).toList(),
        );
        break;
      }
    }
  }

  Future<void> removeAllFailedMessages({
    required ChannelType channelType,
    required String channelUrl,
  }) async {
    if (isEnabled()) {
      await _db.removeAllFailedMessages(
        channelType: channelType,
        channelUrl: channelUrl,
      );
      await _chat.fileCacheManager.clearCacheForIOS();
    }

    // Event
    for (final messageCollection
        in _chat.collectionManager.baseMessageCollections) {
      if (messageCollection.baseChannel.channelUrl == channelUrl) {
        final failedMessages = messageCollection.messageList
            .where((message) =>
                message is! BaseMessage ||
                message.sendingStatus == SendingStatus.failed)
            .toList();

        _chat.collectionManager.sendEventsToMessageCollection(
          messageCollection: messageCollection,
          baseChannel: messageCollection.baseChannel,
          eventSource: CollectionEventSource.eventMessageDeleted,
          sendingStatus: SendingStatus.failed,
          deletedMessageIds:
              failedMessages.map((message) => message.rootId).toList(),
        );
        break;
      }
    }
  }

  Future<void> removeAllPendingMessages({
    required ChannelType channelType,
    required String channelUrl,
  }) async {
    if (isEnabled()) {
      await _db.removeAllPendingMessages(
        channelType: channelType,
        channelUrl: channelUrl,
      );
    }
  }

  Future<List<RootMessage>> getStartingPointMessages({
    required ChannelType channelType,
    required String channelUrl,
    required int timestamp,
    int? messageOffset,
  }) async {
    if (isEnabled()) {
      List<RootMessage> messages = await _db.getStartingPointMessages(
        channelType,
        channelUrl,
        timestamp,
      );

      if (channelType == ChannelType.group && messageOffset != null) {
        return _applyMessageOffset(
          channelType: channelType,
          channelUrl: channelUrl,
          messages: messages,
          messageOffset: messageOffset,
        );
      } else {
        return messages;
      }
    }
    return [];
  }

  Future<void> deleteMessagesInDeletedChannel(String channelUrl) async {
    if (isEnabled()) {
      // MessageChunk
      await _db.deleteMessageChunk(channelUrl);

      // Message
      await _db.deleteMessages(channelUrl);
    }
  }

  Future<void> deleteMessages(BaseChannel channel, List<String> rootIds) async {
    if (isEnabled()) {
      // Message
      if (channel is GroupChannel) {
        for (final rootId in rootIds) {
          await _db.deleteUserMessage(rootId);
          await _db.deleteFileMessage(rootId);
          await _db.deleteAdminMessage(rootId);
        }
      } else if (channel is FeedChannel) {
        for (final rootId in rootIds) {
          await _db.deleteNotificationMessage(rootId);
        }
      }
    }
  }

  Future<void> deleteUserMessage(UserMessage message) async {
    if (isEnabled()) {
      await _db.deleteUserMessage(message.rootId);
    }
  }

  Future<void> deleteFileMessage(FileMessage message) async {
    if (isEnabled()) {
      await _db.deleteFileMessage(message.rootId);
    }
  }

  // MessageChunk
  Future<void> upsertMessagesInChunk({
    required String channelUrl,
    required List<RootMessage> messages,
  }) async {
    if (messages.isEmpty) {
      return;
    }

    if (isEnabled()) {
      int oldestTs = messages.first.createdAt;
      int latestTs = messages.first.createdAt;
      for (final message in messages) {
        if (message.createdAt < oldestTs) {
          oldestTs = message.createdAt;
        }
        if (message.createdAt > latestTs) {
          latestTs = message.createdAt;
        }
      }
      final Chunk newChunk = Chunk(oldestTs: oldestTs, latestTs: latestTs);

      final messageChunk = await _db.getMessageChunk(channelUrl);
      if (messageChunk != null) {
        messageChunk.addNewChunk(newChunk);
        await _db.upsertMessageChunk(messageChunk);
      } else {
        await _db.upsertMessageChunk(
          MessageChunk(channelUrl: channelUrl, chunks: [newChunk]),
        );
      }
    }
  }

  Future<MessageChunk?> getMessageChunk(String channelUrl) async {
    if (isEnabled()) {
      return await _db.getMessageChunk(channelUrl);
    }
    return null;
  }

  Future<void> deleteMessagesInChunk({
    required String channelUrl,
    required List<String> rootIds,
  }) async {
    if (isEnabled()) {
      await _db.deleteMessagesInChunk(channelUrl: channelUrl, rootIds: rootIds);
    }
  }

  // ChannelInfo
  Future<void> upsertChannelInfo(ChannelInfo info) async {
    await _db.upsertChannelInfo(info);
  }

  Future<ChannelInfo?> getChannelInfo() async {
    return await _db.getChannelInfo();
  }

  // MessageChangeLogInfo
  Future<void> upsertMessageChangeLogInfo(MessageChangeLogInfo info) async {
    await _db.upsertMessageChangeLogInfo(info);
  }

  Future<MessageChangeLogInfo?> getMessageChangeLogInfo(
      String channelUrl) async {
    return await _db.getMessageChangeLogInfo(channelUrl);
  }

  // Cache Hit or Miss
  Future<bool> isCacheHit({
    required BaseMessageCollection collection,
    required MessageListParams params,
    required List<RootMessage> localMessages,
    required int? lastSyncedTimeStamp,
    required MessageCollectionLoadType loadType,
  }) async {
    bool isCacheHit = true;
    String cause = '';

    try {
      // Check local message count
      switch (loadType) {
        case MessageCollectionLoadType.initialize:
          // Can not be CacheHit from initialize.
          return false;
        // int startingPointMessageCount = 0;
        // if (params.inclusive) {
        //   for (final message in localMessages) {
        //     if (message.createdAt == collection.startingPoint) {
        //       startingPointMessageCount++;
        //     }
        //   }
        // }
        //
        // // We may get the correct hasNext from server.
        // if (params.previousResultSize + params.nextResultSize !=
        //     localMessages.length - startingPointMessageCount) {
        //   isCacheHit = false; // ResultSize is not same queried cache count.
        //   cause = 'Insufficient local message count';
        // }
        // break;
        case MessageCollectionLoadType.loadPrevious:
          // Server does not support hasPrevious.
          if (params.previousResultSize != localMessages.length) {
            isCacheHit = false; // ResultSize is not same queried cache count.
            cause = 'Insufficient local message count';
          }
          break;
        case MessageCollectionLoadType.loadNext:
          // We may get the correct hasNext from server.
          if (params.nextResultSize != localMessages.length) {
            isCacheHit = false; // ResultSize is not same queried cache count.
            cause = 'Insufficient local message count';
          }
          break;
      }

      // Check params
      if (isCacheHit) {
        if (params.replyType != null) {
          isCacheHit = false; // This can not be queried in local.
          cause = 'params.replyType is not null';
        } else if (params.showSubChannelMessagesOnly) {
          isCacheHit = false; // This can not be queried in local.
          cause = 'params.showSubChannelMessagesOnly is true';
        }
      }

      if (isCacheHit) {
        // Check if the localMessages in chunk.
        final messageChunk =
            await _db.getMessageChunk(collection.baseChannel.channelUrl);
        if (messageChunk != null) {
          int oldestTs = localMessages.first.createdAt;
          int latestTs = localMessages.first.createdAt;
          for (final message in localMessages) {
            if (message.createdAt < oldestTs) {
              oldestTs = message.createdAt;
            }
            if (message.createdAt > latestTs) {
              latestTs = message.createdAt;
            }
          }

          final isInCurrentChunk = messageChunk.isInCurrentChunk(
            oldestTs: oldestTs,
            latestTs: latestTs,
            lastSyncedTimeStamp: lastSyncedTimeStamp,
          );

          if (isInCurrentChunk) {
            isCacheHit = true;
          } else {
            isCacheHit = false;
            cause = 'Not contained in current chunk';
          }
        } else {
          isCacheHit = false;
          cause = 'Not contained in current chunk';
        }
      }
    } catch (e) {
      sbLog.e(StackTrace.current, e.toString());
      isCacheHit = false;
      cause = e.toString();
    }

    // LocalCacheEvent Stat
    _appendLocalCacheEventStat(
      channelUrl: collection.baseChannel.channelUrl,
      startingPoint: collection.startingPoint,
      measuredOn: _getMeasuredOn(loadType),
      event: isCacheHit ? LocalCacheEvent.cacheHit : LocalCacheEvent.cacheMiss,
      maxDbSize: _maxDBFileSize,
      messageInitPolicy: 'cache_and_replace_by_api',
      useLocalCache: _chat.getOptions().useCollectionCaching,
      collectionId: collection.collectionId,
    );

    sbLog.d(StackTrace.current,
        () => '[${loadType.asString()}] ${isCacheHit ? '[HIT]' : '[MISS]($cause)'}');
    return isCacheHit;
  }

  LocalCacheEventMeasuredOn _getMeasuredOn(MessageCollectionLoadType loadType) {
    switch (loadType) {
      case MessageCollectionLoadType.initialize:
        return LocalCacheEventMeasuredOn.initialLoad;
      case MessageCollectionLoadType.loadPrevious:
        return LocalCacheEventMeasuredOn.loadPrev;
      case MessageCollectionLoadType.loadNext:
        return LocalCacheEventMeasuredOn.loadNext;
    }
  }

  void _appendLocalCacheEventStat({
    required String channelUrl,
    required int startingPoint,
    required LocalCacheEventMeasuredOn measuredOn,
    required LocalCacheEvent event,
    required int maxDbSize,
    required String messageInitPolicy,
    required bool useLocalCache,
    required String collectionId,
  }) {
    final Map<String, dynamic> data = {
      'channel_url': channelUrl,
      'starting_point': startingPoint,
      'measured_on': StatUtils.getLocalCacheEventMeasuredOnString(measuredOn),
      'event': StatUtils.getLocalCacheEventString(event),
      'max_db_size': maxDbSize,
      'message_init_policy': messageInitPolicy,
      'use_local_cache': useLocalCache,
      'collection_id': collectionId,
    };
    SendbirdStatistics.appendStat(
      type: SendbirdStatistics.featureLocalCacheEventType,
      data: data,
      chat: _chat,
    );
  }

  void appendLocalCacheStat({
    required bool useLocalCache,
    bool? useGroupChannelCollection,
    bool? useMessageCollection,
  }) {
    final Map<String, dynamic> data = {
      'use_local_cache': useLocalCache,
    };

    if (useGroupChannelCollection != null || useMessageCollection != null) {
      data['collection_interface'] = {};

      if (useGroupChannelCollection != null) {
        data['collection_interface']['group_channel'] =
            useGroupChannelCollection;
      }

      if (useMessageCollection != null) {
        data['collection_interface']['message'] = useMessageCollection;
      }
    }

    SendbirdStatistics.appendStat(
      type: SendbirdStatistics.featureLocalCacheType,
      data: data,
      chat: _chat,
    );
  }
}

enum MessageCollectionLoadType {
  initialize,
  loadPrevious,
  loadNext,
}
