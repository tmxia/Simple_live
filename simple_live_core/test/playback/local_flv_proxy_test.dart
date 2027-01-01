import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:simple_live_core/src/playback/flv_parser.dart';
import 'package:simple_live_core/src/playback/local_flv_proxy.dart';

import 'flv_parser_test.dart' show buildFlvHeader, buildFlvTag;

/// 模拟斗鱼源站：每条连接共享同一时钟与帧序列，播一段时间后强制断开。
class _MockFlvCdnServer {
  _MockFlvCdnServer({
    required this.totalFrames,
    this.frameInterval = const Duration(milliseconds: 25),
    this.gopFrames = 6,
    this.maxFramesPerConnection = 18,
    this.redirectFirstRequest = false,
  });

  final int totalFrames;
  final Duration frameInterval;
  final int gopFrames;
  final int maxFramesPerConnection;
  final bool redirectFirstRequest;

  HttpServer? _server;
  final List<Map<String, String>> observedHeaders = [];
  int connectionCount = 0;
  int get activeConnections => _activeConnections;
  int _activeConnections = 0;
  int _lastIssuedFrame = 0;
  final List<HttpResponse> _openResponses = [];

  int get port => _server!.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen((request) {
      unawaited(_handle(request));
    });
  }

  Future<void> _handle(HttpRequest request) async {
    final headers = <String, String>{};
    request.headers.forEach((name, values) {
      headers[name] = values.join(', ');
    });
    observedHeaders.add(headers);

    if (redirectFirstRequest && request.uri.path == '/redirect.flv') {
      request.response.statusCode = HttpStatus.found;
      request.response.headers.set(
        HttpHeaders.locationHeader,
        'http://127.0.0.1:$port/stream.flv',
      );
      await request.response.close();
      return;
    }

    connectionCount += 1;
    _activeConnections += 1;
    final response = request.response;
    _openResponses.add(response);
    response.statusCode = HttpStatus.ok;
    response.headers.set(HttpHeaders.contentTypeHeader, 'video/x-flv');
    response.bufferOutput = false;

    final startFrame = connectionCount == 1
        ? 0
        : ((_lastIssuedFrame ~/ gopFrames) * gopFrames);
    var frame = startFrame;
    var sent = 0;

    response.add(buildFlvHeader());
    response.add(
      buildFlvTag(type: 18, timestamp: 0, payload: [0x02, 0x00, 0x01]),
    );
    response.add(
      buildFlvTag(type: 8, timestamp: 100, payload: [0xAF, 0x00, 0x11, 0x90]),
    );
    response.add(
      buildFlvTag(
        type: 9,
        timestamp: 100,
        payload: [0x17, 0x00, 0x00, 0x00, 0x00, 0x01],
      ),
    );

    final timer = Timer.periodic(frameInterval, (t) async {
      if (sent >= maxFramesPerConnection || frame >= totalFrames) {
        t.cancel();
        _openResponses.remove(response);
        _activeConnections -= 1;
        await response.close().catchError((_) {});
        return;
      }

      final ts = 10000 + frame * 33;
      final isKey = frame % gopFrames == 0;
      final videoPayload = [
        isKey ? 0x17 : 0x27,
        0x01,
        0x00,
        0x00,
        0x00,
        (frame >> 8) & 0xFF,
        frame & 0xFF,
      ];
      final audioPayload = [0xAF, 0x01, (frame >> 8) & 0xFF, frame & 0xFF];

      try {
        response.add(
          buildFlvTag(type: 9, timestamp: ts, payload: videoPayload),
        );
        response.add(
          buildFlvTag(type: 8, timestamp: ts + 10, payload: audioPayload),
        );
      } catch (_) {
        t.cancel();
        _openResponses.remove(response);
        _activeConnections -= 1;
        return;
      }

      if (frame > _lastIssuedFrame) {
        _lastIssuedFrame = frame;
      }
      frame += 1;
      sent += 1;
    });

    unawaited(
      response.done.then(
        (_) {
          if (timer.isActive) {
            timer.cancel();
            _openResponses.remove(response);
            _activeConnections -= 1;
          }
        },
        onError: (_) {
          if (timer.isActive) {
            timer.cancel();
            _openResponses.remove(response);
            _activeConnections -= 1;
          }
        },
      ),
    );
  }

  Future<void> close() async {
    for (final r in List<HttpResponse>.from(_openResponses)) {
      await r.close().catchError((_) {});
    }
    _openResponses.clear();
    await _server?.close(force: true);
  }
}

void main() {
  test(
    'proxy stitches multiple short-lived connections with 302 and preserved headers',
    () async {
      final cdn = _MockFlvCdnServer(
        totalFrames: 42,
        frameInterval: const Duration(milliseconds: 25),
        gopFrames: 5,
        maxFramesPerConnection: 20,
        redirectFirstRequest: true,
      );
      await cdn.start();
      addTearDown(cdn.close);

      var resolveCount = 0;
      final switchedTargets = <String>[];
      final proxy = LocalFlvProxy(
        initialTarget: FlvUpstreamTarget(
          url: 'http://127.0.0.1:${cdn.port}/redirect.flv?expire=300&v=0',
          headers: const {
            'referer': 'https://www.douyu.com/9999',
            'user-agent': 'SimpleLiveTest/1.0',
          },
          expireSeconds: 300,
        ),
        resolveNextTarget: () async {
          resolveCount += 1;
          return FlvUpstreamTarget(
            url:
                'http://127.0.0.1:${cdn.port}/stream.flv?expire=300&v=$resolveCount',
            headers: const {
              'referer': 'https://www.douyu.com/9999',
              'user-agent': 'SimpleLiveTest/1.0',
            },
            expireSeconds: 300,
          );
        },
        onTargetSwitched: (target) => switchedTargets.add(target.url),
        refreshIntervalOverride: const Duration(milliseconds: 220),
        handoverTimeout: const Duration(seconds: 3),
        retryDelay: const Duration(milliseconds: 100),
      );
      final uri = await proxy.start();
      addTearDown(proxy.close);

      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));

      final req = await client.getUrl(uri);
      final resp = await req.close();
      expect(resp.statusCode, HttpStatus.ok);
      expect(resp.headers.contentType?.mimeType, 'video/x-flv');

      final received = BytesBuilder();
      await for (final chunk in resp) {
        received.add(chunk);
      }

      final bytes = received.toBytes();
      final parser = FlvStreamParser();
      final tags = parser.addChunk(bytes);

      expect(parser.headerBytes, equals(buildFlvHeader()));
      expect(proxy.handoverCount, greaterThanOrEqualTo(2));
      expect(switchedTargets.length, proxy.handoverCount);

      // 302 重定向和后续请求都必须保留 referer 和 user-agent
      expect(cdn.observedHeaders.length, greaterThanOrEqualTo(3));
      for (final h in cdn.observedHeaders) {
        expect(h['referer'], 'https://www.douyu.com/9999');
        expect(h['user-agent'], 'SimpleLiveTest/1.0');
      }

      // 0 丢帧、0 重复帧，所有视频帧连续递增
      final videoIds = tags
          .where((t) => t.isVideo && t.isMediaData)
          .map((t) => (t.payload[5] << 8) | t.payload[6])
          .toList();
      expect(videoIds, List<int>.generate(42, (i) => i));

      // 时间戳严格单调递增
      final videoTs = tags
          .where((t) => t.isVideo && t.isMediaData)
          .map((t) => t.timestamp)
          .toList();
      for (var i = 1; i < videoTs.length; i++) {
        expect(flvTimestampDelta(videoTs[i], videoTs[i - 1]), greaterThan(0));
      }

      // 音频帧也应完整连续无重复
      final audioIds = tags
          .where((t) => t.isAudio && t.isMediaData)
          .map((t) => (t.payload[2] << 8) | t.payload[3])
          .toList();
      expect(audioIds, List<int>.generate(42, (i) => i));
    },
  );

  test(
    'proxy retries transient resolver failure without dropping stream',
    () async {
      final cdn = _MockFlvCdnServer(
        totalFrames: 30,
        frameInterval: const Duration(milliseconds: 25),
        gopFrames: 5,
        maxFramesPerConnection: 24,
      );
      await cdn.start();
      addTearDown(cdn.close);

      var attempts = 0;
      final proxy = LocalFlvProxy(
        initialTarget: FlvUpstreamTarget(
          url: 'http://127.0.0.1:${cdn.port}/stream.flv?expire=300&v=0',
          headers: const {'referer': 'https://www.douyu.com/1'},
          expireSeconds: 300,
        ),
        resolveNextTarget: () async {
          attempts += 1;
          if (attempts == 1) {
            throw StateError('transient API error');
          }
          return FlvUpstreamTarget(
            url: 'http://127.0.0.1:${cdn.port}/stream.flv?expire=300&v=1',
            headers: const {'referer': 'https://www.douyu.com/1'},
            expireSeconds: 300,
          );
        },
        refreshIntervalOverride: const Duration(milliseconds: 120),
        retryDelay: const Duration(milliseconds: 80),
        maxHandoverRetries: 3,
      );
      final uri = await proxy.start();
      addTearDown(proxy.close);

      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));

      final resp = await (await client.getUrl(uri)).close();
      final bytes = await resp.fold<List<int>>([], (acc, c) => acc..addAll(c));
      final tags = FlvStreamParser().addChunk(bytes);
      final videoIds = tags
          .where((t) => t.isVideo && t.isMediaData)
          .map((t) => (t.payload[5] << 8) | t.payload[6])
          .toList();

      expect(attempts, greaterThanOrEqualTo(2));
      expect(proxy.handoverCount, greaterThanOrEqualTo(1));
      expect(videoIds, List<int>.generate(30, (i) => i));
    },
  );

  test('closing client disconnects upstream cleanly', () async {
    final cdn = _MockFlvCdnServer(
      totalFrames: 1000,
      frameInterval: const Duration(milliseconds: 20),
      maxFramesPerConnection: 1000,
    );
    await cdn.start();
    addTearDown(cdn.close);

    final proxy = LocalFlvProxy(
      initialTarget: FlvUpstreamTarget(
        url: 'http://127.0.0.1:${cdn.port}/stream.flv?expire=300',
        headers: const {},
        expireSeconds: 300,
      ),
      resolveNextTarget: () async => null,
    );
    final uri = await proxy.start();
    addTearDown(proxy.close);

    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    addTearDown(() => client.close(force: true));

    final resp = await (await client.getUrl(uri)).close();
    final sub = resp.listen((_) {});
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(cdn.activeConnections, 1);

    await sub.cancel();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(cdn.activeConnections, 0);
  });

  test(
    'skips HTTP 200 non-FLV initial candidate and falls back to valid FLV URL',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      var fakeHits = 0;
      var goodHits = 0;
      server.listen((req) async {
        if (req.uri.path == '/fake.flv') {
          fakeHits += 1;
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(HttpHeaders.contentTypeHeader, 'text/html');
          req.response.write('<html>anti-hotlink error</html>');
          await req.response.close();
          return;
        }
        goodHits += 1;
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/x-flv');
        req.response.add(buildFlvHeader());
        req.response.add(
          buildFlvTag(type: 18, timestamp: 0, payload: [0x02, 0x00, 0x01]),
        );
        req.response.add(
          buildFlvTag(
            type: 9,
            timestamp: 0,
            payload: [0x17, 0x00, 0x00, 0x00, 0x00, 0x01],
          ),
        );
        req.response.add(
          buildFlvTag(
            type: 9,
            timestamp: 33,
            payload: [0x17, 0x01, 0x00, 0x00, 0x00, 0x00, 0x07],
          ),
        );
        await req.response.close();
      });

      final proxy = LocalFlvProxy(
        initialTarget: FlvUpstreamTarget(
          url: 'http://127.0.0.1:${server.port}/fake.flv?expire=300',
          headers: const {},
          expireSeconds: 300,
          fallbackUrls: ['http://127.0.0.1:${server.port}/good.flv?expire=300'],
        ),
        resolveNextTarget: () async => null,
      );
      final uri = await proxy.start();
      addTearDown(proxy.close);

      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));

      final resp = await (await client.getUrl(uri)).close();
      expect(resp.statusCode, HttpStatus.ok);
      final bytes = await resp.fold<List<int>>([], (acc, c) => acc..addAll(c));
      final parser = FlvStreamParser();
      final tags = parser.addChunk(bytes);

      expect(fakeHits, 1);
      expect(goodHits, 1);
      expect(parser.headerBytes, equals(buildFlvHeader()));
      final videoIds = tags
          .where((t) => t.isVideo && t.isMediaData)
          .map((t) => t.payload[6])
          .toList();
      expect(videoIds, [7]);
    },
  );

  test(
    'skips HTTP 200 non-FLV and deprioritizes mid-stream corrupt candidates during handover',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      var badHtmlHits = 0;
      var badMidHits = 0;
      var goodHits = 0;
      final requestOrder = <String>[];
      final openResponses = <HttpResponse>[];
      addTearDown(() async {
        for (final r in List<HttpResponse>.from(openResponses)) {
          await r.close().catchError((_) {});
        }
      });

      void emitStreamStart(HttpResponse response) {
        response.add(buildFlvHeader());
        response.add(
          buildFlvTag(type: 18, timestamp: 0, payload: [0x02, 0x00, 0x01]),
        );
        response.add(
          buildFlvTag(
            type: 8,
            timestamp: 100,
            payload: [0xAF, 0x00, 0x11, 0x90],
          ),
        );
        response.add(
          buildFlvTag(
            type: 9,
            timestamp: 100,
            payload: [0x17, 0x00, 0x00, 0x00, 0x00, 0x01],
          ),
        );
      }

      server.listen((req) async {
        final path = req.uri.path;
        requestOrder.add('${req.uri.path}?${req.uri.query}');
        final response = req.response;

        if (path == '/bad-html.flv') {
          badHtmlHits += 1;
          response.statusCode = HttpStatus.ok;
          response.headers.set(HttpHeaders.contentTypeHeader, 'text/html');
          response.write('<html>blocked</html>');
          await response.close();
          return;
        }

        if (path == '/bad-mid.flv') {
          badMidHits += 1;
          response.statusCode = HttpStatus.ok;
          response.headers.set(HttpHeaders.contentTypeHeader, 'video/x-flv');
          response.bufferOutput = false;
          emitStreamStart(response);
          await response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 30));
          // 首包合法后中途发送非法 Tag 长度触发 FormatException
          response.add([
            0x09,
            0xFF,
            0xFF,
            0xFF,
            0x00,
            0x00,
            0x00,
            0x00,
            0x00,
            0x00,
            0x00,
          ]);
          await response.close().catchError((_) {});
          return;
        }

        openResponses.add(response);
        response.statusCode = HttpStatus.ok;
        response.headers.set(HttpHeaders.contentTypeHeader, 'video/x-flv');
        response.bufferOutput = false;
        emitStreamStart(response);

        var frame = path == '/good.flv' ? 10 : 0;
        final endFrame = path == '/good.flv' ? 24 : 20;
        if (path == '/good.flv') {
          goodHits += 1;
        }

        final timer = Timer.periodic(const Duration(milliseconds: 25), (
          t,
        ) async {
          if (frame >= endFrame) {
            t.cancel();
            openResponses.remove(response);
            await response.close().catchError((_) {});
            return;
          }
          final ts = 10000 + frame * 33;
          final isKey = frame % 5 == 0;
          try {
            response.add(
              buildFlvTag(
                type: 9,
                timestamp: ts,
                payload: [
                  isKey ? 0x17 : 0x27,
                  0x01,
                  0x00,
                  0x00,
                  0x00,
                  0x00,
                  frame,
                ],
              ),
            );
            response.add(
              buildFlvTag(
                type: 8,
                timestamp: ts + 10,
                payload: [0xAF, 0x01, 0x00, frame],
              ),
            );
          } catch (_) {
            t.cancel();
            openResponses.remove(response);
            return;
          }
          frame += 1;
        });

        unawaited(
          response.done.then(
            (_) {
              timer.cancel();
              openResponses.remove(response);
            },
            onError: (_) {
              timer.cancel();
              openResponses.remove(response);
            },
          ),
        );
      });

      var resolveCalls = 0;
      final proxy = LocalFlvProxy(
        initialTarget: FlvUpstreamTarget(
          url: 'http://127.0.0.1:${server.port}/primary.flv?expire=300',
          headers: const {},
          expireSeconds: 300,
        ),
        resolveNextTarget: () async {
          resolveCalls += 1;
          if (resolveCalls == 1) {
            return FlvUpstreamTarget(
              url:
                  'http://127.0.0.1:${server.port}/bad-html.flv?expire=300&t=1',
              headers: const {},
              expireSeconds: 300,
              fallbackUrls: [
                'http://127.0.0.1:${server.port}/bad-mid.flv?expire=300&t=1',
              ],
            );
          }
          if (resolveCalls == 2) {
            // 即使查询 token 轮换，仍应将失败过的 bad-mid 降权排到最后
            return FlvUpstreamTarget(
              url: 'http://127.0.0.1:${server.port}/bad-mid.flv?expire=300&t=2',
              headers: const {},
              expireSeconds: 300,
              fallbackUrls: [
                'http://127.0.0.1:${server.port}/good.flv?expire=300&t=2',
              ],
            );
          }
          return null;
        },
        refreshIntervalOverride: const Duration(milliseconds: 100),
        retryDelay: const Duration(milliseconds: 50),
        handoverTimeout: const Duration(seconds: 2),
      );
      final uri = await proxy.start();
      addTearDown(proxy.close);

      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));

      final resp = await (await client.getUrl(uri)).close();
      final bytes = await resp.fold<List<int>>([], (acc, c) => acc..addAll(c));
      final tags = FlvStreamParser().addChunk(bytes);
      final videoIds = tags
          .where((t) => t.isVideo && t.isMediaData)
          .map((t) => t.payload[6])
          .toList();

      expect(badHtmlHits, 1);
      expect(badMidHits, 1);
      expect(goodHits, 1);
      expect(requestOrder.where((u) => u.contains('t=2')).toList(), [
        '/good.flv?expire=300&t=2',
      ]);
      expect(proxy.handoverCount, greaterThanOrEqualTo(1));
      expect(videoIds, List<int>.generate(24, (i) => i));
    },
  );

  test(
    'keeps retrying handover with backoff past maxHandoverRetries until recovery',
    () async {
      final cdn = _MockFlvCdnServer(
        totalFrames: 40,
        frameInterval: const Duration(milliseconds: 25),
        gopFrames: 5,
        maxFramesPerConnection: 36,
      );
      await cdn.start();
      addTearDown(cdn.close);

      var attempts = 0;
      final attemptTimes = <DateTime>[];
      final proxy = LocalFlvProxy(
        initialTarget: FlvUpstreamTarget(
          url: 'http://127.0.0.1:${cdn.port}/stream.flv?expire=300&v=0',
          headers: const {},
          expireSeconds: 300,
        ),
        resolveNextTarget: () async {
          attempts += 1;
          attemptTimes.add(DateTime.now());
          if (attempts < 5) {
            throw StateError('transient failure #$attempts');
          }
          return FlvUpstreamTarget(
            url: 'http://127.0.0.1:${cdn.port}/stream.flv?expire=300&v=5',
            headers: const {},
            expireSeconds: 300,
          );
        },
        refreshIntervalOverride: const Duration(milliseconds: 80),
        retryDelay: const Duration(milliseconds: 40),
        maxHandoverRetries: 2,
      );
      final uri = await proxy.start();
      addTearDown(proxy.close);

      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));

      final resp = await (await client.getUrl(uri)).close();
      final bytes = await resp.fold<List<int>>([], (acc, c) => acc..addAll(c));
      final tags = FlvStreamParser().addChunk(bytes);
      final videoIds = tags
          .where((t) => t.isVideo && t.isMediaData)
          .map((t) => (t.payload[5] << 8) | t.payload[6])
          .toList();

      expect(attempts, greaterThanOrEqualTo(5));
      expect(proxy.handoverCount, greaterThanOrEqualTo(1));
      // 第 4 次与第 5 次之间的退避应明显高于基础 retryDelay
      expect(
        attemptTimes[4].difference(attemptTimes[3]).inMilliseconds,
        greaterThanOrEqualTo(60),
      );
      expect(videoIds, List<int>.generate(40, (i) => i));
    },
  );

  test(
    'new HTTP GET after handover uses activeTarget instead of expired initialTarget',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      var v0Hits = 0;
      var v1Hits = 0;
      final openResponses = <HttpResponse>[];
      addTearDown(() async {
        for (final r in List<HttpResponse>.from(openResponses)) {
          await r.close().catchError((_) {});
        }
      });

      server.listen((req) async {
        if (req.uri.path == '/v0.flv') {
          v0Hits += 1;
          if (v0Hits > 1) {
            req.response.statusCode = HttpStatus.gone;
            await req.response.close();
            return;
          }
        } else if (req.uri.path == '/v1.flv') {
          v1Hits += 1;
        }

        final response = req.response;
        openResponses.add(response);
        response.statusCode = HttpStatus.ok;
        response.headers.set(HttpHeaders.contentTypeHeader, 'video/x-flv');
        response.bufferOutput = false;
        response.add(buildFlvHeader());
        response.add(
          buildFlvTag(type: 18, timestamp: 0, payload: [0x02, 0x00, 0x01]),
        );
        response.add(
          buildFlvTag(
            type: 8,
            timestamp: 100,
            payload: [0xAF, 0x00, 0x11, 0x90],
          ),
        );
        response.add(
          buildFlvTag(
            type: 9,
            timestamp: 100,
            payload: [0x17, 0x00, 0x00, 0x00, 0x00, 0x01],
          ),
        );

        var frame = 0;
        final timer = Timer.periodic(const Duration(milliseconds: 25), (
          t,
        ) async {
          if (frame >= 80) {
            t.cancel();
            openResponses.remove(response);
            await response.close().catchError((_) {});
            return;
          }
          final ts = 10000 + frame * 33;
          try {
            response.add(
              buildFlvTag(
                type: 9,
                timestamp: ts,
                payload: [
                  frame % 5 == 0 ? 0x17 : 0x27,
                  0x01,
                  0x00,
                  0x00,
                  0x00,
                  0x00,
                  frame,
                ],
              ),
            );
          } catch (_) {
            t.cancel();
            openResponses.remove(response);
            return;
          }
          frame += 1;
        });

        unawaited(
          response.done.then(
            (_) {
              timer.cancel();
              openResponses.remove(response);
            },
            onError: (_) {
              timer.cancel();
              openResponses.remove(response);
            },
          ),
        );
      });

      final proxy = LocalFlvProxy(
        initialTarget: FlvUpstreamTarget(
          url: 'http://127.0.0.1:${server.port}/v0.flv?expire=300',
          headers: const {},
          expireSeconds: 300,
        ),
        resolveNextTarget: () async => FlvUpstreamTarget(
          url: 'http://127.0.0.1:${server.port}/v1.flv?expire=300',
          headers: const {},
          expireSeconds: 300,
        ),
        refreshIntervalOverride: const Duration(milliseconds: 100),
        retryDelay: const Duration(milliseconds: 50),
      );
      final uri = await proxy.start();
      addTearDown(proxy.close);

      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));

      final resp1 = await (await client.getUrl(uri)).close();
      expect(resp1.statusCode, HttpStatus.ok);
      final sub1 = resp1.listen((_) {});

      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (proxy.handoverCount < 1 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(proxy.handoverCount, greaterThanOrEqualTo(1));
      expect(proxy.activeTarget.url, contains('/v1.flv'));

      await sub1.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final resp2 = await (await client.getUrl(uri)).close();
      expect(resp2.statusCode, HttpStatus.ok);
      final sub2 = resp2.listen((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await sub2.cancel();

      expect(v0Hits, 1);
      expect(v1Hits, greaterThanOrEqualTo(2));
    },
  );

  test('supports expireSeconds 1 and 2 without ArgumentError', () async {
    final cdn = _MockFlvCdnServer(
      totalFrames: 120,
      frameInterval: const Duration(milliseconds: 25),
      gopFrames: 5,
      maxFramesPerConnection: 100,
    );
    await cdn.start();
    addTearDown(cdn.close);

    final proxy = LocalFlvProxy(
      initialTarget: FlvUpstreamTarget(
        url: 'http://127.0.0.1:${cdn.port}/stream.flv?expire=1',
        headers: const {},
        expireSeconds: 1,
      ),
      resolveNextTarget: () async => FlvUpstreamTarget(
        url: 'http://127.0.0.1:${cdn.port}/stream.flv?expire=2',
        headers: const {},
        expireSeconds: 2,
      ),
    );
    expect(proxy.refreshDelayFor(0), isNull);
    expect(proxy.refreshDelayFor(1), const Duration(seconds: 1));
    expect(proxy.refreshDelayFor(2), const Duration(seconds: 1));
    expect(proxy.refreshDelayFor(3), const Duration(seconds: 3));
    expect(proxy.refreshDelayFor(300), const Duration(seconds: 240));

    final uri = await proxy.start();
    addTearDown(proxy.close);

    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    addTearDown(() => client.close(force: true));

    final resp = await (await client.getUrl(uri)).close();
    expect(resp.statusCode, HttpStatus.ok);
    final sub = resp.listen((_) {});

    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (proxy.handoverCount < 1 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    await sub.cancel();

    expect(proxy.handoverCount, greaterThanOrEqualTo(1));
    expect(proxy.activeTarget.expireSeconds, 2);
  });

  test(
    'reconnecting to activeTarget deducts elapsed lifetime and proactively refreshes when expired',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final hitCounts = <String, int>{'/v0.flv': 0, '/v1.flv': 0, '/v2.flv': 0};
      final openResponses = <HttpResponse>[];
      addTearDown(() async {
        for (final r in List<HttpResponse>.from(openResponses)) {
          await r.close().catchError((_) {});
        }
      });

      server.listen((req) {
        final path = req.uri.path;
        hitCounts[path] = (hitCounts[path] ?? 0) + 1;
        final response = req.response;
        openResponses.add(response);
        response.statusCode = HttpStatus.ok;
        response.headers.set(HttpHeaders.contentTypeHeader, 'video/x-flv');
        response.bufferOutput = false;
        response.add(buildFlvHeader());
        response.add(
          buildFlvTag(type: 18, timestamp: 0, payload: [0x02, 0x00, 0x01]),
        );
        response.add(
          buildFlvTag(
            type: 8,
            timestamp: 100,
            payload: [0xAF, 0x00, 0x11, 0x90],
          ),
        );
        response.add(
          buildFlvTag(
            type: 9,
            timestamp: 100,
            payload: [0x17, 0x00, 0x00, 0x00, 0x00, 0x01],
          ),
        );

        var frame = 0;
        final timer = Timer.periodic(const Duration(milliseconds: 25), (
          t,
        ) async {
          if (frame >= 80) {
            t.cancel();
            openResponses.remove(response);
            await response.close().catchError((_) {});
            return;
          }
          final ts = 10000 + frame * 33;
          try {
            response.add(
              buildFlvTag(
                type: 9,
                timestamp: ts,
                payload: [
                  frame % 5 == 0 ? 0x17 : 0x27,
                  0x01,
                  0x00,
                  0x00,
                  0x00,
                  0x00,
                  frame,
                ],
              ),
            );
          } catch (_) {
            t.cancel();
            openResponses.remove(response);
            return;
          }
          frame += 1;
        });

        unawaited(
          response.done.then(
            (_) {
              timer.cancel();
              openResponses.remove(response);
            },
            onError: (_) {
              timer.cancel();
              openResponses.remove(response);
            },
          ),
        );
      });

      final t0 = DateTime(2027, 1, 1, 12, 0, 0);
      var now = t0;
      var resolveIndex = 0;
      final proxy = LocalFlvProxy(
        initialTarget: FlvUpstreamTarget(
          url: 'http://127.0.0.1:${server.port}/v0.flv?expire=300',
          headers: const {},
          expireSeconds: 300,
          issuedAt: t0,
        ),
        clock: () => now,
        resolveNextTarget: () async {
          resolveIndex += 1;
          return FlvUpstreamTarget(
            url:
                'http://127.0.0.1:${server.port}/v$resolveIndex.flv?expire=300',
            headers: const {},
            expireSeconds: 300,
            issuedAt: now,
          );
        },
      );

      expect(
        proxy.refreshDelayFor(300, issuedAt: t0),
        const Duration(seconds: 240),
      );
      now = t0.add(const Duration(seconds: 100));
      expect(
        proxy.refreshDelayFor(300, issuedAt: t0),
        const Duration(seconds: 140),
      );
      now = t0.add(const Duration(seconds: 280));
      expect(proxy.refreshDelayFor(300, issuedAt: t0), Duration.zero);

      now = t0;
      final uri = await proxy.start();
      addTearDown(proxy.close);

      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));

      // Client 1 在 T0 建立首连，随后断开
      final resp1 = await (await client.getUrl(uri)).close();
      expect(resp1.statusCode, HttpStatus.ok);
      final sub1 = resp1.listen((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await sub1.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(proxy.handoverCount, 0);

      // 推进到 T0+280s（剩余 20s < 提前量 60s），Client 2 重连后应立即续期到 v1
      now = t0.add(const Duration(seconds: 280));
      final resp2 = await (await client.getUrl(uri)).close();
      expect(resp2.statusCode, HttpStatus.ok);
      final sub2 = resp2.listen((_) {});
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (proxy.handoverCount < 1 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      await sub2.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(proxy.handoverCount, greaterThanOrEqualTo(1));
      expect(proxy.activeTarget.url, contains('/v1.flv'));
      expect(proxy.activeTargetIssuedAt, now);

      final v1HitsBeforeClient3 = hitCounts['/v1.flv']!;

      // 再推进 310s，v1 已过期，Client 3 重连应先刷新为 v2 而不是先连过期 v1
      now = now.add(const Duration(seconds: 310));
      final resp3 = await (await client.getUrl(uri)).close();
      expect(resp3.statusCode, HttpStatus.ok);
      final sub3 = resp3.listen((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await sub3.cancel();

      expect(proxy.activeTarget.url, contains('/v2.flv'));
      expect(hitCounts['/v1.flv'], v1HitsBeforeClient3);
      expect(hitCounts['/v2.flv'], greaterThanOrEqualTo(1));
    },
  );

  test(
    'skips header-only immediate-EOF candidate on initial connect and handover',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      var headerOnlyHits = 0;
      var validHits = 0;
      final openResponses = <HttpResponse>[];
      addTearDown(() async {
        for (final r in List<HttpResponse>.from(openResponses)) {
          await r.close().catchError((_) {});
        }
      });

      server.listen((req) async {
        final path = req.uri.path;
        final response = req.response;
        if (path == '/header-only.flv') {
          headerOnlyHits += 1;
          response.statusCode = HttpStatus.ok;
          response.headers.set(HttpHeaders.contentTypeHeader, 'video/x-flv');
          response.add(buildFlvHeader());
          await response.close();
          return;
        }

        if (path == '/valid.flv') {
          validHits += 1;
        }

        openResponses.add(response);
        response.statusCode = HttpStatus.ok;
        response.headers.set(HttpHeaders.contentTypeHeader, 'video/x-flv');
        response.bufferOutput = false;
        response.add(buildFlvHeader());
        response.add(
          buildFlvTag(type: 18, timestamp: 0, payload: [0x02, 0x00, 0x01]),
        );
        response.add(
          buildFlvTag(
            type: 8,
            timestamp: 100,
            payload: [0xAF, 0x00, 0x11, 0x90],
          ),
        );
        response.add(
          buildFlvTag(
            type: 9,
            timestamp: 100,
            payload: [0x17, 0x00, 0x00, 0x00, 0x00, 0x01],
          ),
        );

        var frame = path == '/valid.flv' && req.uri.queryParameters['p'] == 'b'
            ? 5
            : 0;
        final endFrame = path == '/primary.flv' ? 12 : 16;
        final timer = Timer.periodic(const Duration(milliseconds: 25), (
          t,
        ) async {
          if (frame >= endFrame) {
            t.cancel();
            openResponses.remove(response);
            await response.close().catchError((_) {});
            return;
          }
          final ts = 10000 + frame * 33;
          try {
            response.add(
              buildFlvTag(
                type: 9,
                timestamp: ts,
                payload: [
                  frame % 5 == 0 ? 0x17 : 0x27,
                  0x01,
                  0x00,
                  0x00,
                  0x00,
                  0x00,
                  frame,
                ],
              ),
            );
          } catch (_) {
            t.cancel();
            openResponses.remove(response);
            return;
          }
          frame += 1;
        });

        unawaited(
          response.done.then(
            (_) {
              timer.cancel();
              openResponses.remove(response);
            },
            onError: (_) {
              timer.cancel();
              openResponses.remove(response);
            },
          ),
        );
      });

      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));

      // Part A: 首连跳过仅返回 FLV Header 后立刻 EOF 的候选
      final proxyA = LocalFlvProxy(
        initialTarget: FlvUpstreamTarget(
          url: 'http://127.0.0.1:${server.port}/header-only.flv?p=a',
          headers: const {},
          expireSeconds: 300,
          fallbackUrls: ['http://127.0.0.1:${server.port}/valid.flv?p=a'],
        ),
        resolveNextTarget: () async => null,
      );
      final uriA = await proxyA.start();
      addTearDown(proxyA.close);

      final respA = await (await client.getUrl(uriA)).close();
      expect(respA.statusCode, HttpStatus.ok);
      final bytesA = await respA.fold<List<int>>(
        [],
        (acc, c) => acc..addAll(c),
      );
      final tagsA = FlvStreamParser().addChunk(bytesA);
      final videoIdsA = tagsA
          .where((t) => t.isVideo && t.isMediaData)
          .map((t) => t.payload[6])
          .toList();
      expect(headerOnlyHits, 1);
      expect(validHits, 1);
      expect(videoIdsA, List<int>.generate(16, (i) => i));

      // Part B: 交接阶段同样在探测期跳过 header-only 候选，首轮即切换至 valid.flv
      var resolveCalls = 0;
      final proxyB = LocalFlvProxy(
        initialTarget: FlvUpstreamTarget(
          url: 'http://127.0.0.1:${server.port}/primary.flv?expire=300',
          headers: const {},
          expireSeconds: 300,
        ),
        resolveNextTarget: () async {
          resolveCalls += 1;
          if (resolveCalls > 1) {
            return null;
          }
          return FlvUpstreamTarget(
            url: 'http://127.0.0.1:${server.port}/header-only.flv?p=b',
            headers: const {},
            expireSeconds: 300,
            fallbackUrls: ['http://127.0.0.1:${server.port}/valid.flv?p=b'],
          );
        },
        refreshIntervalOverride: const Duration(milliseconds: 100),
        retryDelay: const Duration(milliseconds: 50),
      );
      final uriB = await proxyB.start();
      addTearDown(proxyB.close);

      final respB = await (await client.getUrl(uriB)).close();
      expect(respB.statusCode, HttpStatus.ok);
      final bytesB = await respB.fold<List<int>>(
        [],
        (acc, c) => acc..addAll(c),
      );
      final tagsB = FlvStreamParser().addChunk(bytesB);
      final videoIdsB = tagsB
          .where((t) => t.isVideo && t.isMediaData)
          .map((t) => t.payload[6])
          .toList();

      expect(headerOnlyHits, 2);
      expect(validHits, 2);
      // resolveCalls==1 时即在探测期跳过 header-only 并切到 valid；
      // 后续 refreshIntervalOverride 再次触发时返回 null 不再产生新请求。
      expect(proxyB.handoverCount, 1);
      expect(videoIdsB, List<int>.generate(16, (i) => i));
    },
  );
}
