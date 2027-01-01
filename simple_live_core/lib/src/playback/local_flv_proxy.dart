import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:simple_live_core/src/playback/flv_parser.dart';
import 'package:simple_live_core/src/playback/flv_stream_stitcher.dart';

/// 单个上游 FLV 播放目标。
class FlvUpstreamTarget {
  const FlvUpstreamTarget({
    required this.url,
    required this.headers,
    required this.expireSeconds,
    this.fallbackUrls = const [],
    this.metadata,
    this.issuedAt,
  });

  final String url;
  final Map<String, String> headers;
  final int expireSeconds;
  final List<String> fallbackUrls;
  final Object? metadata;
  final DateTime? issuedAt;

  /// 按顺序返回去重后的主地址与备选线路地址。
  List<String> get candidateUrls {
    final seen = <String>{};
    final result = <String>[];
    for (final candidate in [url, ...fallbackUrls]) {
      if (candidate.isNotEmpty && seen.add(candidate)) {
        result.add(candidate);
      }
    }
    return result;
  }

  /// 从 URL 查询参数解析 `expire`（秒）。
  static int parseExpireSeconds(String url) {
    return int.tryParse(Uri.tryParse(url)?.queryParameters['expire'] ?? '') ??
        0;
  }
}

typedef FlvTargetResolver = Future<FlvUpstreamTarget?> Function();
typedef FlvTargetSwitchedCallback = void Function(FlvUpstreamTarget target);

/// 纯 Dart 本地 HTTP FLV 无缝拼接代理。
///
/// 播放器始终只 `open` 一次 `127.0.0.1` 的代理地址；代理在旧流过期前
/// 静默获取新流地址并在 FLV Tag 级完成关键帧无感切换，全程不打断播放器管线。
class LocalFlvProxy {
  LocalFlvProxy({
    required FlvUpstreamTarget initialTarget,
    required FlvTargetResolver resolveNextTarget,
    FlvTargetSwitchedCallback? onTargetSwitched,
    Duration? refreshIntervalOverride,
    DateTime Function()? clock,
    Duration connectTimeout = const Duration(seconds: 10),
    Duration handoverTimeout = const Duration(seconds: 15),
    Duration retryDelay = const Duration(seconds: 5),
    int maxHandoverRetries = 3,
    bool scheduleRefresh = true,
  }) : _now = clock ?? DateTime.now,
       _activeTarget = initialTarget,
       _activeTargetIssuedAt =
           initialTarget.issuedAt ?? (clock ?? DateTime.now)(),
       _resolveNextTarget = resolveNextTarget,
       _onTargetSwitched = onTargetSwitched,
       _refreshIntervalOverride = refreshIntervalOverride,
       _connectTimeout = connectTimeout,
       _handoverTimeout = handoverTimeout,
       _retryDelay = retryDelay,
       _maxHandoverRetries = maxHandoverRetries,
       _scheduleRefresh = scheduleRefresh;

  static const int _maxRedirects = 5;
  static const Duration _awaitingPrimaryCloseTimeout = Duration(seconds: 5);

  final FlvTargetResolver _resolveNextTarget;
  final FlvTargetSwitchedCallback? _onTargetSwitched;
  final Duration? _refreshIntervalOverride;
  final DateTime Function() _now;
  final Duration _connectTimeout;
  final Duration _handoverTimeout;
  final Duration _retryDelay;
  final int _maxHandoverRetries;

  /// 是否由代理内部按过期时间主动排程续期。
  /// 外部（播放器控制器）已用自己的续期计时器驱动时置 false，避免两套定时循环。
  final bool _scheduleRefresh;

  FlvUpstreamTarget _activeTarget;
  DateTime _activeTargetIssuedAt;
  HttpServer? _server;
  HttpClient? _client;
  String? _path;
  Uri? _streamUri;
  _ProxySession? _activeSession;
  bool _closed = false;
  int _handoverCount = 0;

  FlvUpstreamTarget get activeTarget => _activeTarget;

  DateTime get activeTargetIssuedAt => _activeTargetIssuedAt;

  bool _isTargetExpired(FlvUpstreamTarget target, DateTime issuedAt) {
    return target.expireSeconds > 0 &&
        _now().difference(issuedAt) >= Duration(seconds: target.expireSeconds);
  }

  Uri? get streamUri => _streamUri;
  bool get isClosed => _closed;
  int get handoverCount => _handoverCount;

  /// 启动本地回环监听并返回供播放器打开的 URL。
  Future<Uri> start() async {
    if (_closed) {
      throw StateError('LocalFlvProxy is already closed');
    }
    if (_streamUri != null) {
      return _streamUri!;
    }

    final random = Random.secure();
    final tokenBytes = List<int>.generate(12, (_) => random.nextInt(256));
    final token = tokenBytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    _path = '/live_$token.flv';

    final client = HttpClient()
      ..autoUncompress = false
      ..connectionTimeout = _connectTimeout
      ..findProxy = (uri) => _isLoopbackHost(uri.host)
          ? 'DIRECT'
          : HttpClient.findProxyFromEnvironment(uri);
    _client = client;

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    _streamUri = Uri.parse('http://127.0.0.1:${server.port}$_path');

    server.listen(_handleRequest, onError: (_) {}, cancelOnError: false);

    return _streamUri!;
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final response = request.response;
    _UpstreamStream? opened;
    _ProxySession? createdSession;
    try {
      if (_closed || request.uri.path != _path) {
        response.statusCode = HttpStatus.notFound;
        await response.close().catchError((_) {});
        return;
      }

      if (request.method == 'HEAD') {
        response.statusCode = HttpStatus.ok;
        response.headers.set(HttpHeaders.contentTypeHeader, 'video/x-flv');
        response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
        await response.close().catchError((_) {});
        return;
      }

      if (request.method != 'GET') {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close().catchError((_) {});
        return;
      }

      final previousSession = _activeSession;
      _activeSession = null;
      if (previousSession != null) {
        await previousSession.close();
      }

      if (_closed) {
        response.statusCode = HttpStatus.serviceUnavailable;
        await response.close().catchError((_) {});
        return;
      }

      var sessionTarget = _activeTarget;
      var sessionTargetIssuedAt = _activeTargetIssuedAt;
      var triedResolveFresh = false;
      if (_isTargetExpired(sessionTarget, sessionTargetIssuedAt)) {
        triedResolveFresh = true;
        FlvUpstreamTarget? fresh;
        try {
          fresh = await _resolveNextTarget();
        } catch (_) {
          fresh = null;
        }
        if (fresh != null && !_closed) {
          final freshIssuedAt = fresh.issuedAt ?? _now();
          opened = await _openCandidateUpstream(fresh);
          if (opened != null && !_closed) {
            _activeTarget = fresh;
            _activeTargetIssuedAt = freshIssuedAt;
            sessionTarget = fresh;
            sessionTargetIssuedAt = freshIssuedAt;
            _onTargetSwitched?.call(fresh);
          }
        }
      }

      if (opened == null && !_closed) {
        opened = await _openCandidateUpstream(sessionTarget);
      }
      if (opened == null && !_closed && !triedResolveFresh) {
        FlvUpstreamTarget? fresh;
        try {
          fresh = await _resolveNextTarget();
        } catch (_) {
          fresh = null;
        }
        if (fresh != null && !_closed) {
          final freshIssuedAt = fresh.issuedAt ?? _now();
          opened = await _openCandidateUpstream(fresh);
          if (opened != null && !_closed) {
            _activeTarget = fresh;
            _activeTargetIssuedAt = freshIssuedAt;
            sessionTarget = fresh;
            sessionTargetIssuedAt = freshIssuedAt;
            _onTargetSwitched?.call(fresh);
          }
        }
      }

      if (opened == null || _closed) {
        if (opened != null) {
          await opened.cancel();
          opened = null;
        }
        response.statusCode = _closed
            ? HttpStatus.serviceUnavailable
            : HttpStatus.badGateway;
        await response.close().catchError((_) {});
        return;
      }

      response.statusCode = HttpStatus.ok;
      response.headers.set(HttpHeaders.contentTypeHeader, 'video/x-flv');
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      response.bufferOutput = false;

      createdSession = _ProxySession(
        proxy: this,
        response: response,
        initialTarget: sessionTarget,
        initialTargetIssuedAt: sessionTargetIssuedAt,
        initialUpstream: opened,
      );
      opened = null;
      _activeSession = createdSession;
      createdSession.start();
    } catch (_) {
      if (createdSession != null) {
        await createdSession.close();
      } else if (opened != null) {
        await opened.cancel();
      }
      try {
        response.statusCode = HttpStatus.internalServerError;
      } catch (_) {}
      await response.close().catchError((_) {});
    }
  }

  static String _candidateKey(String rawUrl) {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null || !uri.hasScheme) {
      return rawUrl;
    }
    return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}:${uri.port}${uri.path}';
  }

  Future<_UpstreamStream?> _openCandidateUpstream(
    FlvUpstreamTarget target, {
    Set<String> deprioritizedKeys = const {},
    void Function(String url)? onCandidateFailed,
  }) async {
    final preferred = <String>[];
    final deprioritized = <String>[];
    for (final candidateUrl in target.candidateUrls) {
      if (deprioritizedKeys.contains(_candidateKey(candidateUrl))) {
        deprioritized.add(candidateUrl);
      } else {
        preferred.add(candidateUrl);
      }
    }
    for (final candidateUrl in [...preferred, ...deprioritized]) {
      if (_closed) {
        return null;
      }
      final stream = await _openUpstreamUrl(candidateUrl, target.headers);
      if (stream != null) {
        return stream;
      }
      onCandidateFailed?.call(candidateUrl);
    }
    return null;
  }

  Future<_UpstreamStream?> _openUpstreamUrl(
    String rawUrl,
    Map<String, String> headers,
  ) async {
    final client = _client;
    if (client == null || _closed) {
      return null;
    }

    final initialUri = Uri.tryParse(rawUrl);
    if (initialUri == null || !initialUri.hasScheme) {
      return null;
    }
    var currentUri = initialUri;

    for (var hops = 0; hops <= _maxRedirects; hops++) {
      if (_closed) {
        return null;
      }
      HttpClientRequest? request;
      HttpClientResponse? response;
      try {
        request = await client.getUrl(currentUri).timeout(_connectTimeout);
        request.followRedirects = false;
        headers.forEach((key, value) {
          final lower = key.toLowerCase();
          if (lower == HttpHeaders.hostHeader ||
              lower == HttpHeaders.acceptEncodingHeader) {
            return;
          }
          request!.headers.set(key, value);
        });
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');

        response = await request.close().timeout(_connectTimeout);
        final status = response.statusCode;

        if (status == HttpStatus.movedPermanently ||
            status == HttpStatus.found ||
            status == HttpStatus.seeOther ||
            status == HttpStatus.temporaryRedirect ||
            status == HttpStatus.permanentRedirect) {
          final location = response.headers.value(HttpHeaders.locationHeader);
          await _discardResponse(response);
          if (location == null || location.isEmpty || hops == _maxRedirects) {
            return null;
          }
          currentUri = currentUri.resolve(location);
          continue;
        }

        if (status < 200 || status >= 300) {
          await _discardResponse(response);
          return null;
        }

        return _probeFlvStream(
          response: response,
          candidateUrl: rawUrl,
          resolvedUrl: currentUri.toString(),
        );
      } catch (_) {
        if (response != null) {
          await _discardResponse(response);
        } else {
          request?.abort();
        }
        return null;
      }
    }

    return null;
  }

  static bool _hasValidMediaOrSequenceTag(List<FlvTag> tags) {
    return tags.any((t) => t.isVideo || t.isAudio);
  }

  Future<_UpstreamStream?> _probeFlvStream({
    required HttpClientResponse response,
    required String candidateUrl,
    required String resolvedUrl,
  }) async {
    final stream = _UpstreamStream(
      response: response,
      candidateUrl: candidateUrl,
      resolvedUrl: resolvedUrl,
      parser: FlvStreamParser(),
    );
    final ready = Completer<bool>();
    void finish(bool ok) {
      if (!ready.isCompleted) {
        ready.complete(ok);
      }
    }

    StreamSubscription<List<int>>? subscription;
    subscription = response.listen(
      (chunk) {
        if (_closed) {
          subscription?.pause();
          finish(false);
          return;
        }
        if (chunk.isEmpty) {
          return;
        }
        try {
          final tags = stream.parser.addChunk(chunk);
          if (tags.isNotEmpty) {
            stream.initialTags.addAll(tags);
          }
        } on FormatException {
          subscription?.pause();
          finish(false);
          return;
        }
        if (stream.parser.headerBytes != null &&
            _hasValidMediaOrSequenceTag(stream.initialTags)) {
          subscription?.pause();
          finish(true);
        }
      },
      onError: (_) {
        stream.endedBeforeAttach = true;
        finish(false);
      },
      onDone: () {
        stream.endedBeforeAttach = true;
        finish(
          stream.parser.headerBytes != null &&
              _hasValidMediaOrSequenceTag(stream.initialTags),
        );
      },
      cancelOnError: true,
    );
    stream.subscription = subscription;

    final ok = await ready.future.timeout(
      _connectTimeout,
      onTimeout: () => false,
    );
    if (!ok ||
        _closed ||
        stream.parser.headerBytes == null ||
        !_hasValidMediaOrSequenceTag(stream.initialTags)) {
      await stream.cancel();
      return null;
    }
    return stream;
  }

  Future<void> _discardResponse(HttpClientResponse response) async {
    try {
      final sub = response.listen((_) {}, onError: (_) {});
      await sub.cancel();
    } catch (_) {}
  }

  Duration? refreshDelayFor(int expireSeconds, {DateTime? issuedAt}) =>
      _refreshDelayFor(expireSeconds, issuedAt: issuedAt);

  /// 外部控制器在地址临近过期时推送已取好的新目标，由代理在 FLV 关键帧边界
  /// 静默交接，播放器连接不中断。
  ///
  /// 没有活跃播放会话时（播放器尚未连上或已断开），只更新当前目标，下一次
  /// GET 直接使用它。返回 false 表示代理已关闭，调用方应降级为现有直连重开。
  Future<bool> renew(FlvUpstreamTarget target) async {
    if (_closed) {
      return false;
    }
    final issuedAt = target.issuedAt ?? _now();
    final session = _activeSession;
    if (session == null) {
      _activeTarget = target;
      _activeTargetIssuedAt = issuedAt;
      return true;
    }
    return session.startHandoverWith(target);
  }

  Duration? _refreshDelayFor(int expireSeconds, {DateTime? issuedAt}) {
    final override = _refreshIntervalOverride;
    if (override != null) {
      return override;
    }
    if (expireSeconds <= 0) {
      return null;
    }
    final lead = (expireSeconds ~/ 4).clamp(15, 60).toInt();
    final minWait = expireSeconds < 3 ? 1 : 3;
    final baseWaitSeconds = (expireSeconds - lead)
        .clamp(minWait, expireSeconds)
        .toInt();
    if (issuedAt == null) {
      return Duration(seconds: baseWaitSeconds);
    }
    final elapsed = _now().difference(issuedAt);
    final remainingWait = Duration(seconds: baseWaitSeconds) - elapsed;
    return remainingWait <= Duration.zero ? Duration.zero : remainingWait;
  }

  static bool _isLoopbackHost(String host) {
    final normalized = host.toLowerCase();
    return normalized == '127.0.0.1' ||
        normalized == 'localhost' ||
        normalized == '::1';
  }

  /// 幂等释放代理监听端口、活跃会话与全部后台连接。
  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;

    final session = _activeSession;
    _activeSession = null;
    if (session != null) {
      await session.close();
    }

    final client = _client;
    _client = null;
    client?.close(force: true);

    final server = _server;
    _server = null;
    if (server != null) {
      await server.close(force: true);
    }
  }
}

class _UpstreamStream {
  _UpstreamStream({
    required this.response,
    required this.candidateUrl,
    required this.resolvedUrl,
    required this.parser,
  });

  final HttpClientResponse response;
  final String candidateUrl;
  final String resolvedUrl;
  final FlvStreamParser parser;
  final List<FlvTag> initialTags = [];
  StreamSubscription<List<int>>? subscription;
  bool endedBeforeAttach = false;
  bool _cancelled = false;

  Future<void> cancel() async {
    if (_cancelled) {
      return;
    }
    _cancelled = true;
    final sub = subscription;
    subscription = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    } else {
      try {
        final tempSub = response.listen((_) {}, onError: (_) {});
        await tempSub.cancel();
      } catch (_) {}
    }
  }
}

class _ProxySession {
  _ProxySession({
    required LocalFlvProxy proxy,
    required HttpResponse response,
    required FlvUpstreamTarget initialTarget,
    required DateTime initialTargetIssuedAt,
    required _UpstreamStream initialUpstream,
  }) : _proxy = proxy,
       _response = response,
       _currentTarget = initialTarget,
       _currentTargetIssuedAt = initialTargetIssuedAt,
       _primary = initialUpstream;

  final LocalFlvProxy _proxy;
  final HttpResponse _response;
  final FlvStreamStitcher _stitcher = FlvStreamStitcher();

  FlvUpstreamTarget _currentTarget;
  DateTime _currentTargetIssuedAt;
  FlvUpstreamTarget? _secondaryTarget;
  DateTime? _secondaryTargetIssuedAt;
  final Set<String> _failedHandoverCandidateKeys = <String>{};
  _UpstreamStream? _primary;
  _UpstreamStream? _secondary;

  Timer? _refreshTimer;
  Timer? _handoverTimer;
  Timer? _retryTimer;

  bool _closed = false;
  bool _handingOver = false;
  bool _awaitingSecondaryAfterPrimaryClose = false;
  int _handoverRetries = 0;

  void start() {
    unawaited(_response.done.then((_) => close(), onError: (_) => close()));

    final primary = _primary;
    if (primary == null) {
      unawaited(close());
      return;
    }
    _attachUpstream(primary);
    _scheduleNextRefresh(_currentTarget.expireSeconds, _currentTargetIssuedAt);
  }

  void _attachUpstream(_UpstreamStream stream) {
    final isPrimary = identical(stream, _primary);
    final isSecondary = identical(stream, _secondary);
    if (_closed || (!isPrimary && !isSecondary)) {
      unawaited(stream.cancel());
      return;
    }

    if (isPrimary && stream.parser.headerBytes != null) {
      final headerResult = _stitcher.onPrimaryHeader(
        stream.parser.headerBytes!,
      );
      _emit(headerResult.chunksToEmit);
    }

    if (stream.initialTags.isNotEmpty) {
      final tags = List<FlvTag>.from(stream.initialTags);
      stream.initialTags.clear();
      final keepGoing = _processParsedTags(stream, tags);
      if (!keepGoing ||
          _closed ||
          (!identical(stream, _primary) && !identical(stream, _secondary))) {
        return;
      }
    }

    if (stream.endedBeforeAttach) {
      _onUpstreamEnded(stream);
      return;
    }

    final sub = stream.subscription;
    if (sub == null) {
      stream.subscription = stream.response.listen(
        (chunk) => _onChunk(stream, chunk),
        onError: (_) => _onUpstreamEnded(stream),
        onDone: () => _onUpstreamEnded(stream),
        cancelOnError: true,
      );
      return;
    }

    sub.onData((chunk) => _onChunk(stream, chunk));
    sub.onError((Object _, StackTrace _) => _onUpstreamEnded(stream));
    sub.onDone(() => _onUpstreamEnded(stream));
    sub.resume();
  }

  void _onChunk(_UpstreamStream stream, List<int> chunk) {
    if (_closed || chunk.isEmpty) {
      return;
    }
    final isPrimary = identical(stream, _primary);
    final isSecondary = identical(stream, _secondary);
    if (!isPrimary && !isSecondary) {
      return;
    }

    final List<FlvTag> tags;
    try {
      tags = stream.parser.addChunk(chunk);
    } on FormatException {
      _onUpstreamEnded(stream);
      return;
    }

    _processParsedTags(stream, tags);
  }

  bool _processParsedTags(_UpstreamStream stream, List<FlvTag> tags) {
    for (final tag in tags) {
      if (_closed) {
        return false;
      }
      if (identical(stream, _primary)) {
        final result = _stitcher.onPrimaryTag(tag);
        _emit(result.chunksToEmit);
        if (result.promotedSecondary) {
          _promoteSecondaryToPrimary(closeOldPrimary: true);
          return false;
        }
        if (result.closePrimary) {
          _closePrimaryWaitForSecondary();
          return false;
        }
      } else if (identical(stream, _secondary)) {
        final result = _stitcher.onSecondaryTag(tag);
        _emit(result.chunksToEmit);
        if (result.abortSecondary) {
          _abortSecondary(allowRetry: true);
          return false;
        }
        if (result.promotedSecondary) {
          _promoteSecondaryToPrimary(closeOldPrimary: result.closePrimary);
          // 同一分片中后续 tag 将因 identical(stream, _primary) 自动走主路径
          continue;
        }
      } else {
        return false;
      }
    }
    return true;
  }

  void _onUpstreamEnded(_UpstreamStream stream) {
    if (_closed) {
      return;
    }

    if (identical(stream, _primary)) {
      unawaited(stream.cancel());
      _primary = null;

      final eofResult = _stitcher.onPrimaryEof();
      _emit(eofResult.chunksToEmit);
      if (eofResult.promotedSecondary) {
        _promoteSecondaryToPrimary(closeOldPrimary: false);
        return;
      }

      if (_handingOver && _secondary != null) {
        _awaitingSecondaryAfterPrimaryClose = true;
        _armHandoverTimeout(LocalFlvProxy._awaitingPrimaryCloseTimeout);
        return;
      }

      unawaited(close());
      return;
    }

    if (identical(stream, _secondary)) {
      unawaited(stream.cancel());
      if (_awaitingSecondaryAfterPrimaryClose) {
        _secondary = null;
        _secondaryTarget = null;
        unawaited(close());
        return;
      }
      _abortSecondary(allowRetry: true);
    }
  }

  void _closePrimaryWaitForSecondary() {
    final oldPrimary = _primary;
    _primary = null;
    if (oldPrimary != null) {
      unawaited(oldPrimary.cancel());
    }
    _awaitingSecondaryAfterPrimaryClose = true;
    _armHandoverTimeout(LocalFlvProxy._awaitingPrimaryCloseTimeout);
  }

  void _promoteSecondaryToPrimary({required bool closeOldPrimary}) {
    _handoverTimer?.cancel();
    _handoverTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;

    final oldPrimary = _primary;
    final nextPrimary = _secondary;
    final nextTarget = _secondaryTarget;
    final nextTargetIssuedAt = _secondaryTargetIssuedAt ?? _proxy._now();
    _secondary = null;
    _secondaryTarget = null;
    _secondaryTargetIssuedAt = null;
    _primary = nextPrimary;
    _handingOver = false;
    _awaitingSecondaryAfterPrimaryClose = false;
    _handoverRetries = 0;
    _failedHandoverCandidateKeys.clear();
    _currentTargetIssuedAt = nextTargetIssuedAt;

    if (closeOldPrimary && oldPrimary != null) {
      unawaited(oldPrimary.cancel());
    }

    if (nextTarget != null) {
      _currentTarget = nextTarget;
      _proxy._activeTarget = nextTarget;
      _proxy._activeTargetIssuedAt = nextTargetIssuedAt;
      _proxy._handoverCount += 1;
      _proxy._onTargetSwitched?.call(nextTarget);
    }

    _scheduleNextRefresh(_currentTarget.expireSeconds, _currentTargetIssuedAt);
  }

  void _abortSecondary({required bool allowRetry}) {
    _handoverTimer?.cancel();
    _handoverTimer = null;

    final oldSecondary = _secondary;
    _secondary = null;
    _secondaryTarget = null;
    _secondaryTargetIssuedAt = null;
    _handingOver = false;
    if (oldSecondary != null) {
      _failedHandoverCandidateKeys.add(
        LocalFlvProxy._candidateKey(oldSecondary.candidateUrl),
      );
      unawaited(oldSecondary.cancel());
    }

    if (_awaitingSecondaryAfterPrimaryClose) {
      unawaited(close());
      return;
    }

    _stitcher.cancelHandover();
    if (allowRetry) {
      _scheduleRetry();
    }
  }

  void _scheduleNextRefresh(int expireSeconds, DateTime issuedAt) {
    _refreshTimer?.cancel();
    _refreshTimer = null;
    if (_closed) {
      return;
    }
    // 外部控制器用自己的续期计时器驱动时，代理不另起主动续期定时器。
    if (!_proxy._scheduleRefresh) {
      return;
    }
    final delay = _proxy._refreshDelayFor(expireSeconds, issuedAt: issuedAt);
    if (delay == null) {
      return;
    }
    _refreshTimer = Timer(delay, () {
      unawaited(_startHandover());
    });
  }

  void _scheduleRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
    if (_closed || _primary == null) {
      return;
    }
    _handoverRetries += 1;
    Duration delay;
    if (_handoverRetries <= _proxy._maxHandoverRetries) {
      delay = _proxy._retryDelay;
    } else {
      final overflow = (_handoverRetries - _proxy._maxHandoverRetries)
          .clamp(1, 3)
          .toInt();
      final multiplier = min(4, 1 << overflow);
      delay = _proxy._retryDelay * multiplier;
    }
    if (_proxy._refreshIntervalOverride == null &&
        _currentTarget.expireSeconds > 0) {
      final elapsed = _proxy._now().difference(_currentTargetIssuedAt);
      final remaining =
          Duration(seconds: _currentTarget.expireSeconds) - elapsed;
      final halfRemaining = remaining ~/ 2;
      if (remaining > _proxy._retryDelay && delay > halfRemaining) {
        delay = halfRemaining > _proxy._retryDelay
            ? halfRemaining
            : _proxy._retryDelay;
      }
    }
    _retryTimer = Timer(delay, () {
      unawaited(_startHandover());
    });
  }

  void _armHandoverTimeout(Duration duration) {
    _handoverTimer?.cancel();
    _handoverTimer = Timer(duration, () {
      if (_closed) {
        return;
      }
      if (_awaitingSecondaryAfterPrimaryClose) {
        unawaited(close());
      } else {
        _abortSecondary(allowRetry: true);
      }
    });
  }

  /// 外部已取到新地址时，直接用它发起关键帧边界交接，不再调用 resolver。
  /// 返回是否成功进入交接（无活跃会话/正在交接/已关闭时为 false）。
  Future<bool> startHandoverWith(FlvUpstreamTarget target) async {
    if (_closed || _handingOver || _primary == null) {
      return false;
    }
    await _startHandover(preset: target);
    return true;
  }

  Future<void> _startHandover({FlvUpstreamTarget? preset}) async {
    if (_closed || _handingOver) {
      return;
    }
    _handingOver = true;

    FlvUpstreamTarget? nextTarget = preset;
    if (nextTarget == null) {
      try {
        nextTarget = await _proxy._resolveNextTarget();
      } catch (_) {
        if (_closed) {
          return;
        }
        _handingOver = false;
        _scheduleRetry();
        return;
      }
    }

    if (_closed) {
      return;
    }
    if (nextTarget == null) {
      _handingOver = false;
      return;
    }
    final nextTargetIssuedAt = nextTarget.issuedAt ?? _proxy._now();

    final opened = await _proxy._openCandidateUpstream(
      nextTarget,
      deprioritizedKeys: _failedHandoverCandidateKeys,
      onCandidateFailed: (url) =>
          _failedHandoverCandidateKeys.add(LocalFlvProxy._candidateKey(url)),
    );
    if (_closed) {
      if (opened != null) {
        await opened.cancel();
      }
      return;
    }
    if (opened == null) {
      _handingOver = false;
      _scheduleRetry();
      return;
    }

    _secondary = opened;
    _secondaryTarget = nextTarget;
    _secondaryTargetIssuedAt = nextTargetIssuedAt;
    _stitcher.beginHandover();
    _armHandoverTimeout(_proxy._handoverTimeout);
    _attachUpstream(opened);
  }

  void _emit(List<Uint8List> chunks) {
    if (_closed || chunks.isEmpty) {
      return;
    }
    try {
      for (final chunk in chunks) {
        if (chunk.isNotEmpty) {
          _response.add(chunk);
        }
      }
    } catch (_) {
      unawaited(close());
    }
  }

  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;

    _refreshTimer?.cancel();
    _refreshTimer = null;
    _handoverTimer?.cancel();
    _handoverTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;

    final primary = _primary;
    _primary = null;
    final secondary = _secondary;
    _secondary = null;
    _secondaryTarget = null;

    if (identical(_proxy._activeSession, this)) {
      _proxy._activeSession = null;
    }

    if (primary != null) {
      await primary.cancel();
    }
    if (secondary != null) {
      await secondary.cancel();
    }

    try {
      await _response.close();
    } catch (_) {}
  }
}
