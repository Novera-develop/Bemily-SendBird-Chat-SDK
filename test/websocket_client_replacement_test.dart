import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sendbird_chat_sdk/sendbird_chat_sdk.dart';
import 'package:sendbird_chat_sdk/src/internal/main/chat/chat.dart';
import 'package:sendbird_chat_sdk/src/internal/network/websocket/websocket_client.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

const _firstUrl = 'wss://first.localhost';
const _secondUrl = 'wss://second.localhost';
const _serverCloseCode = 1011;
const _closeWait = Duration(seconds: 1);
const _testTimeout = Timeout(Duration(seconds: 60));

class _Channel implements WebSocketChannel {
  _Channel([this.readiness]);

  final Completer<void>? readiness;
  final incoming = StreamController<dynamic>();
  int sinkCloses = 0;
  @override
  int? closeCode;
  @override
  late final WebSocketSink sink = _Sink(this);
  @override
  Stream<dynamic> get stream => incoming.stream;
  @override
  Future<void> get ready => readiness?.future ?? Future.value();

  Future<void> closeByServer(int code) {
    closeCode = code;
    return incoming.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Sink implements WebSocketSink {
  _Sink(this.channel);

  final _Channel channel;
  @override
  Future<void> close([int? closeCode, String? closeReason]) async {
    channel.sinkCloses++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Harness {
  _Harness(List<_Channel> channels) {
    final chat = Chat(
        appId: 'replacement-app',
        options: SendbirdChatOptions(useCollectionCaching: false));
    final queue = List.of(channels);
    client = WebSocketClient(
      chat: chat,
      chatContext: chat.chatContext,
      onWebSocketConnected: () => connected++,
      onWebSocketData: (_) async {},
      onWebSocketClosed: ({int? unexpectedCloseCode}) =>
          closed.add(unexpectedCloseCode),
      onWebSocketError: (_) async {},
      channelFactory: (_) => queue.removeAt(0),
    );
  }

  late final WebSocketClient client;
  final closed = <int?>[];
  int connected = 0;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a replaced socket is closed and its late end is ignored',
      (tester) async {
    final first = _Channel(), second = _Channel();
    final harness = _Harness([first, second]);
    harness.client.connect(url: _firstUrl);
    await tester.pump();
    harness.client.connect(url: _secondUrl);
    await tester.pump();

    expect(first.sinkCloses, 1);
    unawaited(first.closeByServer(_serverCloseCode));
    await tester.pump();
    await tester.pump();
    expect(harness.closed, isEmpty);
    expect(harness.client.isConnected(), isTrue);

    final closing = harness.client.close();
    await tester.pump(_closeWait);
    await closing;
  }, timeout: _testTimeout);

  testWidgets('the socket that replaced another still reports its own close',
      (tester) async {
    final first = _Channel(), second = _Channel();
    final harness = _Harness([first, second]);
    harness.client.connect(url: _firstUrl);
    await tester.pump();
    harness.client.connect(url: _secondUrl);
    await tester.pump();

    unawaited(second.closeByServer(_serverCloseCode));
    await tester.pump();
    await tester.pump();
    expect(harness.closed, [_serverCloseCode]);
    expect(harness.client.isConnected(), isFalse);
  }, timeout: _testTimeout);

  testWidgets('a slow ready of a replaced socket does not mark it connected',
      (tester) async {
    final slow = Completer<void>();
    final first = _Channel(slow), second = _Channel(Completer<void>());
    final harness = _Harness([first, second]);
    harness.client.connect(url: _firstUrl);
    harness.client.connect(url: _firstUrl);
    slow.complete();
    await tester.pump();
    expect(harness.connected, 0);
    expect(harness.client.isConnected(), isFalse);

    final closing = harness.client.close();
    await tester.pump(_closeWait);
    await closing;
  }, timeout: _testTimeout);
}
