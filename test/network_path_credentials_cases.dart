part of 'network_path_reconnect_test.dart';

const _thirdAccessToken = 'test-access-token-third';
const _connectedPhase = 'connected';
const _connectingPhase = 'connecting';
const _reconnectingPhase = 'reconnecting';
const _connectionPhases = [
  _connectedPhase, _connectingPhase, _reconnectingPhase,
];
const _three = 3;
const _transportCredentialFields = ['accessToken', 'apiHost', 'wsHost'];
const _accessTokenField = 'accessToken';
const _apiHostField = 'apiHost';
const _wsHostField = 'wsHost';
const _cacheModes = [false, true];
const _sessionKeyField = 'key';
const _beforeSessionWrite = 'device';
const _beforeLoginCompletion = 'dispatcher';
const _loginBarriers = [_beforeSessionWrite, _beforeLoginCompletion];
const _loginTimeout = Duration(seconds: SendbirdChatOptions.defaultConnectionTimeout);

void registerNetworkCredentialsTests() {
  const deliveryPage = '{"channels":[],"next":"","ts":1}';
  const deliveryMethod = 'PUT';
  const deliveryField = 'sendbird';
  const deliveryPayload = {
    'app_id': _appId, 'created_at': _one,
    'recipient': {'id': _cachedUserId},
    'channel': {'channel_url': _retainedChannel},
    'session_key': {_sessionKeyField: _ackRequestId},
  };
  const denial = '{"error":true,"code":400302,"message":"Access token is not valid."}';
  const markers = [_firstAccessToken, _nextAccessToken, _nextSessionKey,
    _nextNickname, _ackRequestId];
  const refused = 'was not upgraded to websocket';
  const retry = 'retry_after≈0.27s';
  const failure = '$_socketUrl?user=$_userId ($retry) $_ackRequestId';
  const messageField = 'message';
  const codeField = 'code';
  const requestField = 'req_id';
  const utf8Json = {'content-type': 'application/json; charset=utf-8'};
  const waitHeader = 'retry-after';
  const waitSeconds = '2';
  const cases = <String, String?>{
    failure: retry,
    'retry_after: 2s': 'retry_after≈2s',
    'retry_after=0.000001 s': 'retry_after≈0.000001s',
    'retry_after≈0.00s': 'retry_after≈0.00s',
    'retry_after≈-1s': null,
    'retry_after≈99999999999999999999999s': null,
    'retry_after≈0.1234567890123456789s': null,
    'retry_after≈1ms': null,
    'retry_after≈2sensitive': null,
    'retry_after≈1e2s': null,
    'retry_after≈NaNs': null,
    'retry_after≈1.2.3s': null,
    'retry_after≈$_ackRequestId': null,
    _socketUrl: null,
  };
  testWidgets('P3 error contract socket rejection', (tester) async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    fixture.connection.changeState(DisconnectedState(chat: fixture.chat));
    final rejected = expectLater(fixture.chat.connect(_userId),
        throwsA(isA<WebSocketFailedException>().having(
            (e) => e.message == refused, messageField, isTrue)));
    await _flush(tester);
    await fixture.sockets.last.error(WebSocketException(
        '$_socketUrl?user=$_userId $refused $_ackRequestId'));
    await _flush(tester);
    await rejected;
  });

  testWidgets('P3 error contract server command', (tester) async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    final chat = fixture.chat;
    fixture.sockets.last.connected = true;
    final result = expectLater(chat.commandManager.sendCommand(
        Command(cmd: CommandString.read, requestId: _ackRequestId)),
        throwsA(isA<SendbirdException>().having(
            (e) => e.message == retry && e.sendStage == SendStage.afterWrite,
            messageField, isTrue)));
    await fixture.sockets.last.data('${CommandString.error}${jsonEncode({
      requestField: _ackRequestId,
      codeField: SendbirdError.socketTooManyMessages,
      messageField: failure,
    })}');
    await _flush(tester);
    await result;
  });

  test('P3 error contract HTTP body and error stream', () async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    final chat = fixture.chat;
    chat.chatContext.apiHost = _nextApiHost;
    for (final entry in cases.entries) {
      final body = jsonEncode({codeField: SendbirdError.socketTooManyMessages,
          messageField: entry.key});
      final client = chat.apiClient = ApiClient(chatContext: chat.chatContext,
          sessionManager: chat.sessionManager, client: MockClient((_) async =>
              http.Response(body, HttpStatus.badRequest, headers: utf8Json)));
      final observed = <bool>[];
      final subscription = client.errorStreamController!.listen((e) => observed.add(e.message == entry.value));
      await expectLater(GroupChannelListQuery(chat: chat).next(),
          throwsA(isA<BadRequestException>().having(
              (e) => e.message == entry.value, messageField, isTrue)));
      expect(observed, isNotEmpty);
      expect(observed, everyElement(isTrue));
      await subscription.cancel();
      client.cleanUp();
    }
  });

  const invalidUtf8 = [0xff];
  const overlap = 'retry_after≈0.900300s';
  const longWait = 'retry_after≈400111s';
  void checkRateLimit(String label, List<int> bytes, String? expected) {
    test('P3 error contract HTTP 429 $label', () async {
      final fixture = _Fixture();
      addTearDown(fixture.dispose);
      final chat = fixture.chat;
      chat.chatContext.apiHost = _nextApiHost;
      chat.apiClient = ApiClient(chatContext: chat.chatContext,
          sessionManager: chat.sessionManager, client: MockClient((_) async =>
              http.Response.bytes(bytes, HttpStatus.tooManyRequests,
                  headers: {...utf8Json, waitHeader: waitSeconds})));
      await expectLater(GroupChannelListQuery(chat: chat).next(),
          throwsA(isA<RateLimitExceededException>().having(
              (e) => e.message == expected &&
                  e.retryAfter == const Duration(seconds: _two) &&
                  (expected == null || !e.toString().contains(expected)),
              messageField, isTrue)));
    });
  }

  checkRateLimit('invalid UTF-8', invalidUtf8, null);
  checkRateLimit('plain text', utf8.encode(failure), retry);
  checkRateLimit('fractional seconds', utf8.encode(overlap), overlap);
  checkRateLimit('whole seconds', utf8.encode(longWait), longWait);

  test('P3 error contract HTTP 429 keeps typed delay', () async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    final chat = fixture.chat;
    chat.chatContext.apiHost = _nextApiHost;
    final body = jsonEncode({codeField: SendbirdError.rateLimitExceeded,
        messageField: failure});
    chat.apiClient = ApiClient(chatContext: chat.chatContext,
        sessionManager: chat.sessionManager, client: MockClient((_) async =>
            http.Response(body, HttpStatus.tooManyRequests,
                headers: {...utf8Json, waitHeader: waitSeconds})));
    await expectLater(GroupChannelListQuery(chat: chat).next(),
        throwsA(isA<RateLimitExceededException>().having(
            (e) => e.message == retry && e.retryAfter == const Duration(seconds: _two),
            messageField, isTrue)));
  });

  testWidgets('P3 delivery isolates the temporary header from concurrent lists', (tester) async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    final chat = fixture.chat;
    final context = chat.chatContext;
    final manager = chat.sessionManager = SessionManager(chat: chat);
    context.accessToken = _firstAccessToken;
    await manager.setSessionKey(_userId);
    final started = Completer<void>();
    final release = Completer<void>();
    var correctDelivery = false;
    final cleanHeaders = <bool>[];
    chat.apiClient = ApiClient(chatContext: context, sessionManager: manager,
        client: MockClient((request) async {
      if (request.method == deliveryMethod) {
        correctDelivery = request.headers[_u5gSessionKeyHeader] == _ackRequestId;
        started.complete();
        await release.future;
      } else {
        cleanHeaders.add(!request.headers.containsKey(_u5gSessionKeyHeader));
      }
      return http.Response(deliveryPage, _u5gHttpOk, request: request);
    }));
    final login = chat.connect(_cachedUserId, accessToken: _nextAccessToken);
    await _flush(tester);
    expect(context.sessionKey == null, isTrue);
    final delivery = chat.markAsDelivered(data: {deliveryField: jsonEncode(deliveryPayload)});
    await started.future;
    await GroupChannelListQuery(chat: chat).next();
    release.complete();
    await delivery;
    await GroupChannelListQuery(chat: chat).next();
    await fixture.sockets.last.data('$_loginCommand${jsonEncode({
      ..._loginPayload, _userIdField: _cachedUserId, _sessionKeyField: _nextSessionKey,
    })}');
    await _flush(tester);
    expect((await login).userId, _cachedUserId);
    expect(correctDelivery, isTrue);
    expect(cleanHeaders, [true, true]);
  });

  testWidgets('P3 unregister statistics omit device credentials', (tester) async {
    final sdk = SendbirdChat.create();
    await sdk.init(appId: _appId, options: SendbirdChatOptions(useCollectionCaching: false));
    final chat = sdk.chat;
    chat.connectionManager.setLoginInfo(fromWebSocket: false, userId: _userId);
    const empty = '{}';
    chat.apiClient = ApiClient(chatContext: chat.chatContext, sessionManager: chat.sessionManager,
        statManager: chat.statManager, client: MockClient((_) async => http.Response(empty, _u5gHttpOk)));
    await sdk.unregisterPushToken(type: PushTokenType.fcm, token: _ackRequestId);
    await _flush(tester);
    final prefs = await SharedPreferences.getInstance();
    final rows = prefs.getStringList(chat.statManager.defaultStatPrefs.prefDefaultStats);
    expect(rows?.isNotEmpty, isTrue);
    expect(rows?.any((s) => s.contains(_ackRequestId)), isFalse);
  });

  for (final level in [LogLevel.error, LogLevel.info]) {
    testWidgets('P3 log safety $level', (tester) async {
      final fixture = _Fixture();
      addTearDown(fixture.dispose);
      final chat = fixture.chat;
      final failed = level == LogLevel.error;
      chat.setLogLevel(level);
      addTearDown(() => chat.setLogLevel(LogLevel.none));
      var logged = false;
      var exposed = false;
      var requests = _none;
      chat.apiClient = ApiClient(chatContext: chat.chatContext,
          sessionManager: chat.sessionManager, client: MockClient((request) async {
        if (!failed && requests == _none) expect(request.method, deliveryMethod);
        requests++;
        return failed ? http.Response(denial, _u5gHttpBadRequest, request: request)
            : http.Response(deliveryPage, _u5gHttpOk);
      }));
      await runZoned(() async {
        chat.chatContext.accessToken = _firstAccessToken;
        if (failed) {
          final offline = _Fixture();
          addTearDown(offline.dispose);
          offline.connection.changeState(DisconnectedState(chat: offline.chat));
          final rejected = expectLater(offline.chat.connect(_userId,
              accessToken: _firstAccessToken), throwsA(isA<WebSocketFailedException>()));
          await _flush(tester);
          offline.sockets.last.failConnect(WebSocketFailedException());
          await _flush(tester);
          expect(offline.connection.isDisconnected(), isTrue);
          await rejected;
        }
        final connected = chat.connect(_cachedUserId, accessToken: _nextAccessToken);
        await _flush(tester);
        await fixture.sockets.last.data('$_loginCommand${jsonEncode({
          ..._loginPayload, _userIdField: _cachedUserId, _nicknameField: _nextNickname,
          _sessionKeyField: _nextSessionKey,
        })}');
        await _flush(tester);
        expect(fixture.connection.isConnected(), isTrue);
        await connected;
        if (failed) {
          await expectLater(GroupChannelListQuery(chat: chat).next(),
              throwsA(isA<BadRequestException>()));
          fixture.sockets.last.closed();
          await _flush(tester);
        } else {
          await chat.markAsDelivered(data: {deliveryField: jsonEncode(deliveryPayload)});
          await GroupChannelListQuery(chat: chat).next();
        }
        await chat.disconnect();
        await _flush(tester);
      }, zoneSpecification: ZoneSpecification(print: (_, __, ___, line) {
        logged = true;
        exposed |= markers.any(line.contains);
      }));
      expect(requests, failed ? _one : _two);
      expect(logged, isTrue);
      expect(exposed, isFalse);
    });
  }

  const emptyPage = '{"channels":[],"next":"","ts":1}';
  for (final sameAccount in _cacheModes) {
    testWidgets('P3 owner during login sameAccount=$sameAccount', (tester) async {
      final fixture = _Fixture();
      final chat = fixture.chat;
      final context = chat.chatContext;
      final target = sameAccount ? _userId : _cachedUserId;
      final user = context.currentUser;
      context
        ..accessToken = _firstAccessToken
        ..eKey = _userId
        ..lastConnectedAt = _one
        ..requestDedupIntervalMs = _one
        ..unreadMessageCountInfo.all = _one;
      String? sent;
      chat.apiClient = ApiClient(chatContext: context,
          sessionManager: chat.sessionManager, client: MockClient((request) async {
        sent = request.headers[_u5gSessionKeyHeader];
        return http.Response(emptyPage, _u5gHttpOk);
      }));
      final login = chat.connect(target, accessToken: _nextAccessToken);
      await _flush(tester);
      expect(context.currentUserId == target, isTrue);
      expect(fixture.sockets.last.loginAccessToken == _nextAccessToken, isTrue);
      expect(fixture.sockets.last.loginSessionKey, isNull);
      await GroupChannelListQuery(chat: chat).next();
      expect(sent == (sameAccount ? _userId : null), isTrue);
      expect(context.sessionKey == (sameAccount ? _userId : null), isTrue);
      expect(context.currentUser, sameAccount ? same(user) : isNull);
      expect(context.eKey == (sameAccount ? _userId : null), isTrue);
      expect(context.lastConnectedAt, sameAccount ? _one : isNull);
      expect(context.requestDedupIntervalMs, sameAccount ? _one : _none);
      expect(context.unreadMessageCountInfo.all, sameAccount ? _one : _none);
      await fixture.sockets.last.data('$_loginCommand${jsonEncode({
        ..._loginPayload, _userIdField: target, _sessionKeyField: _nextSessionKey,
      })}');
      await _flush(tester);
      expect((await login).userId == target, isTrue);
      await GroupChannelListQuery(chat: chat).next();
      expect(sent == _nextSessionKey, isTrue);
      fixture.dispose();
    });
  }

  testWidgets('P3 owner drops old pending list and unread data', (tester) async {
    const channels = 'channels';
    const unread = 'unread_message_count';
    const next = 'next';
    const timestamp = 'ts';
    const end = '';
    final fixture = _Fixture();
    final chat = fixture.chat;
    final requestStarted = Completer<void>();
    final response = Completer<http.Response>();
    chat.apiClient = ApiClient(chatContext: chat.chatContext,
        sessionManager: chat.sessionManager, client: MockClient((request) async {
      requestStarted.complete();
      return response.future;
    }));
    final pending = GroupChannelListQuery(chat: chat).next();
    await requestStarted.future;
    final login = chat.connect(_cachedUserId, accessToken: _nextAccessToken);
    await _flush(tester);
    await fixture.sockets.last.data('$_loginCommand${jsonEncode({
      ..._loginPayload, _userIdField: _cachedUserId, _sessionKeyField: _nextSessionKey,
    })}');
    await _flush(tester);
    expect((await login).userId == _cachedUserId, isTrue);
    final trace = audit.Trace(_appId, _cachedUserId, FakeAsync());
    final isar = audit.CounterIsar(trace);
    chat.dbManager = audit.DbPort(chat: chat, trace: trace, isar: isar);
    chat.chatContext.unreadMessageCountInfo.all = _two;
    final cancelled = expectLater(pending, throwsA(isA<ConnectionCanceledException>()));
    response.complete(http.Response(jsonEncode({
      channels: [{...audit.channelJson(audit.A.room), unread: _one}],
      next: end, timestamp: _one,
    }), _u5gHttpOk));
    await _flush(tester);
    await cancelled;
    expect(chat.channelCache.find<GroupChannel>(channelKey: audit.A.room), isNull);
    expect(isar.channels, isEmpty);
    expect(chat.chatContext.unreadMessageCountInfo.all, _two);
    fixture.dispose();
  });

  testWidgets('P3 owner drops a previous total unread count after switching back', (tester) async {
    const reply = '{"unread_count":1}';
    final fixture = _Fixture();
    final chat = fixture.chat;
    final started = Completer<void>();
    final gate = Completer<void>();
    chat.apiClient = ApiClient(chatContext: chat.chatContext,
        sessionManager: chat.sessionManager, client: MockClient((request) async {
      started.complete();
      await gate.future;
      return http.Response(reply, _u5gHttpOk);
    }));
    final pending = chat.getTotalUnreadMessageCount();
    await started.future;
    for (final target in [_cachedUserId, _userId]) {
      fixture.connection.setLoginInfo(fromWebSocket: false, userId: target);
    }
    gate.complete();
    await expectLater(pending, throwsA(isA<ConnectionCanceledException>()));
    fixture.dispose();
  });

  _registerCredentialRaceTests();
  for (final phase in _connectionPhases) {
    for (final nickname in <String?>[null, _nextNickname]) {
      testWidgets('same credentials preserve $phase nickname=$nickname',
          (tester) async {
        final fixture = _Fixture();
        fixture.chat.chatContext.accessToken = _firstAccessToken;
        final pending = _setCredentialPhase(fixture, phase);
        if (phase == _connectedPhase) {
          await fixture.connection.doReconnect(reset: true);
          await _flush(tester);
          await fixture.sockets.last.login();
          await _flush(tester);
          expect(fixture.connection.webSocketClient.isConnected(), isTrue);
          expect(fixture.connection.connectionSnapshot.authenticated, isTrue);
        }
        final starts = fixture.starts;
        final closes = fixture.sockets.last.closes;
        final current = fixture.chat.chatContext.currentUser!;
        var completed = false;
        final joined = fixture.chat.connect(_userId,
            accessToken: _firstAccessToken, nickname: nickname).then((user) {
          completed = true;
          return user;
        });
        await _flush(tester);
        expect(completed, phase == _connectedPhase);
        expect(fixture.starts, starts);
        expect(fixture.sockets.last.closes, closes);
        expect(fixture.chat.chatContext.accessToken, _firstAccessToken);
        pending?.complete(current);
        await _flush(tester);
        expect(await joined, same(current));
        fixture.dispose();
        await _flush(tester);
      });
    }

    for (final field in _transportCredentialFields) {
      testWidgets('changed $field replaces $phase credentials',
          (tester) async {
        final fixture = _Fixture();
        fixture.chat.chatContext.accessToken = _firstAccessToken;
        final pending = _setCredentialPhase(fixture, phase);
        final cancelled = pending == null ? null : expectLater(pending.future,
            throwsA(isA<ConnectionCanceledException>()));
        final previous = fixture.sockets.single;
        final closeBarrier = Completer<bool>();
        previous.closeBarrier = closeBarrier;
        final replacement = fixture.chat.connect(_userId,
            accessToken: field == _accessTokenField
                ? _thirdAccessToken : _firstAccessToken,
            apiHost: field == _apiHostField ? _nextApiHost : null,
            wsHost: field == _wsHostField ? _nextWsHost : null);
        await _flush(tester);
        expect(previous.closes, _one);
        expect(fixture.starts, _none);
        closeBarrier.complete(true);
        await _flush(tester);
        if (cancelled != null) await cancelled;
        expect(fixture.starts, _one);
        expect(fixture.sockets.last.loginAccessToken,
            field == _accessTokenField ? _thirdAccessToken : _firstAccessToken);
        expect(fixture.sockets.last.loginSessionKey, isNull);
        if (field == _apiHostField) {
          expect(fixture.chat.chatContext.apiHost, _nextApiHost);
        }
        if (field == _wsHostField) {
          expect(Uri.parse(fixture.sockets.last._url!).host,
              Uri.parse(_nextWsHost).host);
        }
        await fixture.sockets.last.login();
        await _flush(tester);
        expect((await replacement).userId, _userId);
        expect(fixture.connection.isConnected(), isTrue);
        fixture.dispose();
        await _flush(tester);
      });
    }
  }

  test('successive token changes reach loopback',
      () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(
          InternetAddress.loopbackIPv4, _ephemeralPort);
      final tokens = <String?>[];
      final sessionKeys = <String?>[];
      final peers = <WebSocket>[];
      final peerClosures = <Future<void>>[];
      final subscription = server.listen((request) async {
        tokens.add(request.headers.value(_tokenHeader));
        sessionKeys.add(request.headers.value(_authHeader));
        final peer = await WebSocketTransformer.upgrade(request);
        peers.add(peer);
        final closed = Completer<void>();
        peerClosures.add(closed.future);
        peer.listen((_) {}, onDone: closed.complete);
        peer.add('$_loginCommand${jsonEncode(_loginPayload)}');
      });
      final sdk = SendbirdChat.create();
      await sdk.init(appId: _appId,
          options: SendbirdChatOptions(useCollectionCaching: false));
      final fixture = _Fixture(chat: sdk.chat, useLocalServer: true);
      final wsHost = Uri(scheme: _localSocketScheme,
          host: server.address.address, port: server.port).toString();
      try {
        await sdk.connect(_userId, accessToken: _firstAccessToken, wsHost: wsHost);
        final first = fixture.chat.chatContext.currentUser;
        expect(await sdk.connect(_userId,
            accessToken: _firstAccessToken, wsHost: wsHost), same(first));
        expect(tokens.length, _one);
        expect(tokens.single, _firstAccessToken);
        expect(sessionKeys.single, null);

        await sdk.connect(_userId,
            accessToken: _nextAccessToken, wsHost: wsHost);
        await peerClosures.first.timeout(_budget);
        expect(tokens.length, _two);
        expect(tokens.last, _nextAccessToken);
        expect(sessionKeys.last, isNull);
        final second = fixture.chat.chatContext.currentUser;
        expect(await sdk.connect(_userId,
            accessToken: _nextAccessToken, wsHost: wsHost), same(second));
        expect(tokens.length, _two);

        await sdk.connect(_userId,
            accessToken: _thirdAccessToken, wsHost: wsHost);
        await peerClosures[_one].timeout(_budget);
        expect(tokens.length, _three);
        expect(tokens.last, _thirdAccessToken);
        expect(sessionKeys.last, isNull);
        expect(fixture.chat.chatContext.accessToken, _thirdAccessToken);
        final third = fixture.chat.chatContext.currentUser;
        expect(await sdk.connect(_userId,
            accessToken: _thirdAccessToken, wsHost: wsHost), same(third));
        expect(tokens.length, _three);
      } finally {
        await fixture.connection.disconnect(logout: false);
        fixture.dispose();
        for (final peer in peers) {
          await peer.close();
        }
        await subscription.cancel();
        await server.close(force: true);
      }
    }, _LocalHttpOverrides());
  });
}

Completer<User>? _setCredentialPhase(_Fixture fixture, String phase) {
  if (phase == _connectedPhase) return null;
  final pending = Completer<User>();
  fixture.chat.chatContext.loginCompleter = pending;
  fixture.connection.changeState(phase == _connectingPhase
      ? ConnectingState(chat: fixture.chat)
      : ReconnectingState(chat: fixture.chat));
  return pending;
}

void _registerCredentialRaceTests() {
  for (final cache in _cacheModes) {
    testWidgets('replacement cancels old login timeout cache=$cache',
        (tester) async {
      final fixture = _Fixture(useCache: cache);
      fixture.connection.changeState(DisconnectedState(chat: fixture.chat));
      final timers = <Timer>[];
      Object? firstError;
      final first = runZoned(() => fixture.chat.connect(_userId,
          accessToken: _firstAccessToken), zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createTimer(zone, duration, callback);
          if (duration == _loginTimeout) timers.add(timer);
          return timer;
        },
      )).then<void>((_) {}, onError: (Object error) { firstError = error; });
      await _flush(tester);
      expect(fixture.chat.dbManager.isEnabled(), cache);
      expect(timers, hasLength(_one));
      expect(timers.single.isActive, isTrue);
      final previous = fixture.sockets.last;
      final replacement = fixture.chat.connect(_userId,
          accessToken: _nextAccessToken);
      await _flush(tester);
      expect(firstError, isA<ConnectionCanceledException>());
      expect(timers.single.isActive, isFalse);
      expect(previous.closes, _one);
      final closes = previous.closes;
      await fixture.sockets.last.login();
      await _flush(tester);
      expect((await replacement).userId, _userId);
      await tester.pump(_loginTimeout);
      await first;
      expect(fixture.connection.isConnected(), isTrue);
      expect(fixture.sockets.last.connected, isTrue);
      expect(fixture.sockets.last.closes, closes);
      fixture.dispose();
      await _flush(tester);
    });

    for (final barrierStage in _loginBarriers) {
      testWidgets('replacement rejects paused LOGI $barrierStage cache=$cache',
          (tester) async {
        final barrier = Completer<void>();
        var loginInfos = _none;
        Completer<User>? newLogin;
        late _Fixture fixture;
        fixture = _Fixture(useCache: cache, onLoginInfo: () {
          loginInfos++;
          if (loginInfos == _two) {
            newLogin = fixture.chat.chatContext.loginCompleter;
            barrier.complete();
          }
        });
        final first = expectLater(fixture.chat.connect(_userId,
            accessToken: _firstAccessToken),
            throwsA(isA<ConnectionCanceledException>()));
        await _flush(tester);
        if (barrierStage == _beforeSessionWrite) {
          fixture.deviceTokens.barrier = barrier;
        } else {
          fixture.dispatcher.barrier = barrier;
        }
        var resumed = false;
        final previous = fixture.sockets.last;
        void onResumed() {
          resumed = true;
          expectSync(newLogin, isNotNull);
          expectSync(newLogin!.isCompleted, isFalse);
          expectSync(fixture.starts, _one);
        }
        if (barrierStage == _beforeSessionWrite) {
          fixture.deviceTokens.onResumed = onResumed;
        } else {
          fixture.dispatcher.onResumed = onResumed;
        }
        final oldLogin = previous.data('$_loginCommand${jsonEncode({
          ..._loginPayload, _sessionKeyField: _nextSessionKey,
        })}');
        await _flush(tester);
        expect(resumed, isFalse);
        final writesBefore = fixture.sessions.writtenKeys.length;
        final sessionBefore = fixture.chat.chatContext.sessionKey;
        final replacement = fixture.chat.connect(_userId,
            accessToken: _nextAccessToken);
        await _flush(tester);
        await first;
        await oldLogin;
        expect(resumed, isTrue);
        expect(fixture.sessions.writtenKeys.length, writesBefore);
        expect(fixture.chat.chatContext.sessionKey, sessionBefore);
        expect(newLogin!.isCompleted, isFalse);
        expect(fixture.handler.connectedUsers, isEmpty);
        if (barrierStage == _beforeSessionWrite) {
          expect(fixture.sessions.writtenKeys, isEmpty);
          if (cache) expect((fixture.chat.dbManager as _CachedDB).users, isEmpty);
        }
        fixture.deviceTokens.onResumed = null;
        fixture.dispatcher.onResumed = null;
        await fixture.sockets.last.login();
        await _flush(tester);
        expect((await replacement).userId, _userId);
        expect(fixture.handler.connectedUsers, [_userId]);
        fixture.dispose();
        await _flush(tester);
      });
    }
  }

  for (final phase in _connectionPhases) {
    for (final token in <String?>[_nextAccessToken, null]) {
      testWidgets('omitted hosts survive $phase tokenOmitted=${token == null}',
          (tester) async {
        final fixture = _Fixture();
        fixture.chat.chatContext
          ..accessToken = _firstAccessToken
          ..apiHost = _nextApiHost
          ..wsHost = _nextWsHost;
        final pending = _setCredentialPhase(fixture, phase);
        final cancelled = pending == null ? null : expectLater(pending.future,
            throwsA(isA<ConnectionCanceledException>()));
        final replacement = fixture.chat.connect(_userId, accessToken: token);
        await _flush(tester);
        if (cancelled != null) await cancelled;
        expect(fixture.starts, _one);
        expect(fixture.sockets.last.loginAccessToken, token);
        expect(fixture.chat.chatContext.apiHost, _nextApiHost);
        expect(fixture.chat.chatContext.wsHost, _nextWsHost);
        expect(fixture.sockets.last._url, startsWith(_nextWsHost));
        await fixture.sockets.last.login();
        await _flush(tester);
        final user = await replacement;
        expect(await fixture.chat.connect(_userId, accessToken: token), same(user));
        expect(fixture.starts, _one);
        fixture.dispose();
        await _flush(tester);
      });
    }


  }





  for (final replaceSocket in _cacheModes) {
    testWidgets('stale timeout checks request and socket identity socket=$replaceSocket',
        (tester) async {
      final fixture = _Fixture(useCache: true);
      final first = expectLater(fixture.chat.connect(_userId,
          accessToken: _firstAccessToken),
          throwsA(isA<ConnectionCanceledException>()));
      await _flush(tester);
      final pending = fixture.chat.chatContext.loginCompleter!;
      if (replaceSocket) {
        fixture.connection.webSocketClient =
            fixture.connection.createWebSocketClient();
      } else {
        fixture.chat.chatContext.loginCompleter = Completer<User>();
      }
      final closes = fixture.sockets.last.closes;
      await tester.pump(_loginTimeout);
      await first;
      expect(fixture.connection.isConnecting(), isTrue);
      expect(fixture.sockets.last.closes, closes);
      pending.complete(fixture.chat.chatContext.currentUser!);
      fixture.chat.chatContext.loginCompleter?.future
          .then<void>((_) {}, onError: (Object _, StackTrace __) {});
      await fixture.connection.doDisconnect(clear: true);
      fixture.dispose();
      await _flush(tester);
    });
  }

  testWidgets('orphaned old timeout leaves authenticated replacement connected',
      (tester) async {
    final fixture = _Fixture(useCache: true);
    final first = expectLater(fixture.chat.connect(_userId,
        accessToken: _firstAccessToken),
        throwsA(isA<ConnectionCanceledException>()));
    await _flush(tester);
    final orphaned = fixture.chat.chatContext.loginCompleter!;
    fixture.chat.chatContext.loginCompleter = null;
    final replacement = fixture.chat.connect(_userId, accessToken: _nextAccessToken);
    await _flush(tester);
    await fixture.sockets.last.login();
    await _flush(tester);
    final current = await replacement;
    final closes = fixture.sockets.last.closes;
    await tester.pump(_loginTimeout);
    await first;
    expect(fixture.connection.isConnected(), isTrue);
    expect(fixture.sockets.last.connected, isTrue);
    expect(fixture.sockets.last.closes, closes);
    expect(fixture.chat.chatContext.currentUser, same(current));
    orphaned.complete(current);
    fixture.dispose();
    await _flush(tester);
  });

}
