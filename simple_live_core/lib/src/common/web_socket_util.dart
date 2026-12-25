import 'dart:async';

import 'package:web_socket_channel/io.dart';

enum SocketStatus { connected, failed, closed }

typedef WebSocketConnector = FutureOr<IOWebSocketChannel> Function(
  String url, {
  Duration? connectTimeout,
  Map<String, dynamic>? headers,
});

class WebScoketUtils {
  SocketStatus status = SocketStatus.closed;

  /// 链接
  final String url;

  /// 备用链接
  final String? backupUrl;

  /// 备用链接列表
  final List<String> backupUrls;

  /// 心跳时间
  final int heartBeatTime;

  /// 接收到信息
  final Function(dynamic)? onMessage;

  /// 连接关闭
  final Function(String msg)? onClose;

  /// 尝试重连
  final Function()? onReconnect;

  /// 准备就绪
  final Function()? onReady;

  /// 心跳
  final Function()? onHeartBeat;

  /// 请求头
  Map<String, dynamic>? headers;

  /// 创建连接的方式（测试与自定义 socket 的注入点）
  final WebSocketConnector webSocketConnector;

  final Duration reconnectDelay;
  final Duration connectTimeout;

  WebScoketUtils({
    required this.url,
    required this.heartBeatTime,
    this.onMessage,
    this.onClose,
    this.onReconnect,
    this.onReady,
    this.onHeartBeat,
    this.headers,
    this.backupUrl,
    this.backupUrls = const [],
    WebSocketConnector? webSocketConnector,
    this.reconnectDelay = const Duration(seconds: 5),
    this.connectTimeout = const Duration(seconds: 10),
  }) : webSocketConnector = webSocketConnector ?? _connect;

  static IOWebSocketChannel _connect(
    String url, {
    Duration? connectTimeout,
    Map<String, dynamic>? headers,
  }) {
    return IOWebSocketChannel.connect(
      url,
      connectTimeout: connectTimeout,
      headers: headers,
    );
  }

  IOWebSocketChannel? webSocket;
  Timer? heartBeatTimer;

  /// 重连次数
  int reconnectTime = 0;
  Timer? reconnectTimer;

  /// 最大重连次数
  int maxReconnectTime = 5;

  StreamSubscription<dynamic>? streamSubscription;

  /// 连接代际：每次主动 connect（或 close）都会 +1。
  ///
  /// 旧连接迟到的 `onDone`/`onError`、以及还没握手完就已被取代的连接，回调里
  /// 带着旧代际号，一律丢弃 —— 否则「切房间 → 旧连接 onDone → 新连接又排一次
  /// 重连」会同时挂两条连接，消息串到新直播间。只用一个 bool 记「是否主动关闭」
  /// 挡不住这件事：新 connect 会把这个 bool 复位，旧回调又能进来。
  int _generation = 0;

  /// 是否处于「应该保持连接」的状态（close() 之后为 false）
  bool _active = false;

  /// 是否正在建连（防止 connect 重入建出两条连接）
  bool _connecting = false;

  List<String> get _connectUrls {
    final urls = <String>[url];
    if (backupUrl != null && backupUrl!.isNotEmpty) {
      urls.add(backupUrl!);
    }
    urls.addAll(backupUrls.where((u) => u.isNotEmpty));
    return urls.toSet().toList();
  }

  void connect({bool retry = false}) {
    // 这里是「我要连接」，不是「用户关掉了」：不能走 close()，否则重连彻底失效。
    _active = true;
    reconnectTime = 0;
    _generation++;
    _connecting = false;
    _cancelTimersAndTransport();
    status = SocketStatus.closed;
    unawaited(_connectGeneration(_generation, startWithBackup: retry));
  }

  Future<void> _connectGeneration(
    int generation, {
    bool startWithBackup = false,
  }) async {
    if (!_isCurrent(generation) || _connecting) {
      return;
    }
    _connecting = true;
    Object? lastError;
    StackTrace? lastStackTrace;
    // retry：刚失败的线路不再原地重打，直接从备用地址开始
    final primary = _connectUrls;
    final targets =
        startWithBackup && primary.length > 1 ? primary.skip(1).toList() : primary;

    try {
      for (final socketUrl in targets) {
        IOWebSocketChannel? candidate;
        try {
          candidate = await webSocketConnector(
            socketUrl,
            connectTimeout: connectTimeout,
            headers: headers,
          );
          if (!_isCurrent(generation)) {
            _discardCandidate(candidate);
            return;
          }
          await candidate.ready;
          if (!_isCurrent(generation)) {
            _discardCandidate(candidate);
            return;
          }
          webSocket = candidate;
          _ready(generation);
          return;
        } catch (e, s) {
          lastError = e;
          lastStackTrace = s;
          if (candidate != null) {
            if (candidate == webSocket) {
              _disposeTransport();
            } else {
              _discardCandidate(candidate);
            }
          }
          if (!_isCurrent(generation)) {
            return;
          }
        }
      }
    } finally {
      if (generation == _generation) {
        _connecting = false;
      }
    }

    if (_isCurrent(generation)) {
      _handleFailure(lastError ?? "WebSocket connection failed", lastStackTrace);
    }
  }

  bool _isCurrent(int generation) => _active && generation == _generation;

  /// 丢弃一条没用上的连接。
  ///
  /// 未监听的 stream 会让 `sink.close()` 一直等下去（socket 泄漏），所以先挂一个
  /// 空监听再关；握手失败的连接会在这条 stream 上报 error，直接忽略。
  void _discardCandidate(IOWebSocketChannel candidate) {
    candidate.stream.listen(
      (_) {},
      onError: (Object error, StackTrace stack) {},
    );
    unawaited(candidate.sink.close().catchError((Object error) {}));
  }

  /// 连接完成（保留为公开方法，兼容既有调用方）
  void ready() => _ready(_generation);

  void _ready(int generation) {
    if (!_isCurrent(generation) || webSocket == null) {
      return;
    }
    status = SocketStatus.connected;
    _connecting = false;
    // 连接成功后把重连计数与定时器清掉，否则下一轮故障会从上次的次数继续
    reconnectTimer?.cancel();
    reconnectTimer = null;

    streamSubscription = webSocket!.stream.listen(
      receiveMessage,
      onError: (Object error, StackTrace stackTrace) {
        _handleFailure(error, stackTrace, generation: generation);
      },
      onDone: () => _handleFailure(
        StateError("WebSocket closed"),
        null,
        generation: generation,
      ),
      cancelOnError: true,
    );

    onReady?.call();
    initHeartBeat();
  }

  void initHeartBeat() {
    // 旧心跳 timer 必须先取消，否则多次重连会叠加多份心跳
    heartBeatTimer?.cancel();
    heartBeatTimer = Timer.periodic(Duration(milliseconds: heartBeatTime), (
      timer,
    ) {
      onHeartBeat?.call();
    });
  }

  void receiveMessage(dynamic data) {
    //接受到一条信息才算重连成功
    reconnectTime = 0;
    onMessage?.call(data);
  }

  void onError(Object e, Object s) {
    _handleFailure(e, s is StackTrace ? s : null);
  }

  void onDone() => _handleFailure(StateError("WebSocket closed"), null);

  void _handleFailure(Object error, StackTrace? stackTrace, {int? generation}) {
    if (!_active || (generation != null && generation != _generation)) {
      return;
    }
    status = SocketStatus.failed;
    onClose?.call(error.toString());
    _disposeTransport();
    _scheduleReconnect();
  }

  void sendMessage(dynamic message) {
    if (status == SocketStatus.connected) {
      webSocket?.sink.add(message);
    }
  }

  /// 主动关闭：之后不再自动重连
  void close() {
    _active = false;
    _generation++;
    status = SocketStatus.closed;
    _connecting = false;
    _cancelTimersAndTransport();
  }

  void _cancelTimersAndTransport() {
    reconnectTimer?.cancel();
    reconnectTimer = null;
    _disposeTransport();
  }

  void _disposeTransport() {
    heartBeatTimer?.cancel();
    heartBeatTimer = null;
    final subscription = streamSubscription;
    streamSubscription = null;
    if (subscription != null) {
      unawaited(subscription.cancel());
    }
    final socket = webSocket;
    webSocket = null;
    if (socket != null) {
      // 已关闭的连接再 close 会抛异常，忽略即可
      unawaited(socket.sink.close().catchError((Object error) {}));
    }
  }

  /// 兼容旧调用点
  void reconnect() {
    if (!_active) {
      return;
    }
    _scheduleReconnect();
  }

  /// 排队一次重连（单次定时器；重连成功后由 [_ready] 清零）。
  void _scheduleReconnect() {
    if (!_active || reconnectTimer != null || _connecting) {
      return;
    }
    status = SocketStatus.closed;
    if (reconnectTime >= maxReconnectTime) {
      onClose?.call("重连超过最大次数，与服务器断开连接");
      close();
      return;
    }
    reconnectTime++;
    reconnectTimer = Timer(reconnectDelay, () {
      reconnectTimer = null;
      if (!_active) {
        return;
      }
      onReconnect?.call();
      unawaited(_connectGeneration(_generation));
    });
  }
}