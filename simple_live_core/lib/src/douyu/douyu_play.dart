part of '../douyu_site.dart';

/// 取流：签名刷新与逐 CDN 取地址
extension DouyuPlayApi on DouyuSite {
  /// 按清晰度在所有 CDN 上**并发**取流并去重。
  ///
  /// 旧实现是 `for (cdn in data.cdns) await getPlayUrl(...)`：每多一条线路就多
  /// 一个完整 RTT，进房耗时随 CDN 数线性增长（实测 2 条线路就吃掉 ~200ms，
  /// 弱网一跳 100ms+）。改成并发后总耗时等于最慢的一条。
  Future<List<String>> _fetchUrls(
    String roomId,
    DouyuPlayData data, {
    Object? fallback,
    bool forceArgs = false,
  }) async {
    // 先走网页通道（V1）：它和网页播放器同源，不参与 V0 的房间级限流，
    // 一起看 / 影院房也只有这条能稳定拿到流。失败再回退 V0。
    final webUrls = await _fetchUrlsV1(roomId, data);
    if (webUrls.isNotEmpty) {
      return webUrls;
    }

    var args = await _getFreshPlayArgs(
      roomId,
      fallback: fallback,
      force: forceArgs,
    );
    var urls = await _fetchUrlsWithArgs(roomId, args, data);

    // 复用缓存签名时若刚好过期（tt 到点），所有线路会一起返回空：
    // 强制重签一次再试，避免「一次空结果 = 直接黑屏」。
    if (urls.isEmpty && !forceArgs) {
      args = await _getFreshPlayArgs(roomId, fallback: fallback, force: true);
      urls = await _fetchUrlsWithArgs(roomId, args, data);
    }
    return urls;
  }

  /// 用 V1（网页）通道按当前档位取流。
  ///
  /// 只打**一条**请求：V1 同样受房间级频次限制（实测连打 9 次后全 -6），
  /// 按 CDN 并发只会更快用光配额。取回的那条地址就是网页播放器在用的地址。
  Future<List<String>> _fetchUrlsV1(String roomId, DouyuPlayData data) async {
    final payload = await getWebPlayData(
      roomId: roomId,
      rate: data.rate,
      cdn: data.cdns.isEmpty ? "" : data.cdns.first,
    );
    if (payload == null) {
      return const [];
    }
    final url = _webUrlOf(payload);
    return url.isEmpty ? const [] : [url];
  }

  Future<List<String>> _fetchUrlsWithArgs(
    String roomId,
    String args,
    DouyuPlayData data,
  ) async {
    final results = await Future.wait(
      data.cdns.map((cdn) => getPlayUrl(roomId, args, data.rate, cdn)),
    );
    final urls = <String>[];
    for (final url in results) {
      if (url.isEmpty) {
        continue;
      }
      if (!urls.contains(url)) {
        urls.add(url);
      }
    }
    return urls;
  }

  /// 取（或复用）一份可用的播放签名。
  ///
  /// [force] 为 true 时跳过缓存，强制重新拉脚本并签名（探测与重试用）。
  Future<String> _getFreshPlayArgs(
    String roomId, {
    Object? fallback,
    bool force = false,
  }) async {
    final now = DateTime.now();
    if (!force &&
        _argsRoom == roomId &&
        _argsValue.isNotEmpty &&
        now.difference(_argsAt) < DouyuSite._argsTtl) {
      return _argsValue;
    }
    try {
      final jsEncResult = await HttpClient.instance.getText(
        "https://www.douyu.com/swf_api/homeH5Enc?rids=$roomId",
        queryParameters: {},
        header: {
          ..._requestHeaders,
          'referer': 'https://www.douyu.com/$roomId',
        },
      );
      final decoded = json.decode(jsEncResult);
      final payload = decoded is Map ? decoded["data"] : null;
      final script = payload is Map ? payload["room$roomId"] : null;
      if (script is String && script.isNotEmpty) {
        final signed = DouyuSign.getSign(
          script,
          roomId,
          _deviceDid,
          ServerClock.now("www.douyu.com"),
        );
        if (signed.isNotEmpty) {
          _argsRoom = roomId;
          _argsValue = signed;
          _argsAt = now;
          return signed;
        }
      }
    } catch (_) {
      // Keep the original arguments as a compatibility fallback for transient
      // failures; the subsequent playback response is validated below.
    }
    // 拉脚本失败、但同房间上一份签名还没太旧：先用它兜住，别让一次网络抖动
    // 打断整条进房链路（服务端对 tt 的容忍远大于这里的复用窗口）。
    if (_argsRoom == roomId &&
        _argsValue.isNotEmpty &&
        now.difference(_argsAt) < const Duration(minutes: 2)) {
      return _argsValue;
    }
    final value = fallback?.toString() ?? "";
    if (value.isEmpty) {
      throw CoreError("斗鱼播放签名刷新失败");
    }
    return value;
  }
}
