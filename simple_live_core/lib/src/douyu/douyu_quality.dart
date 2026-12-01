part of '../douyu_site.dart';

/// 档位抓取与合并：斗鱼转码档位是开播后逐步开出来的
extension DouyuQualityApi on DouyuSite {
  List<LivePlayQuality> _rememberQualites(
    String roomId,
    List<LivePlayQuality> incoming,
  ) {
    final memo = _qualityMemo.putIfAbsent(roomId, () => <LivePlayQuality>[]);
    for (final item in incoming) {
      final rate = item.data is DouyuPlayData ? (item.data as DouyuPlayData).rate : null;
      final exists = memo.any(
        (e) => e.data is DouyuPlayData && (e.data as DouyuPlayData).rate == rate,
      );
      if (!exists) {
        memo.add(item);
      }
    }
    if (_qualityMemo.length > 60) {
      _qualityMemo.clear();
      _qualityMemo[roomId] = List<LivePlayQuality>.from(incoming);
    }
    return List<LivePlayQuality>.from(_qualityMemo[roomId]!);
  }

  Future<List<LivePlayQuality>> _fetchQualites(
    String roomId,
    Object? fallback,
  ) async {
    var data = await _getFreshPlayArgs(roomId, fallback: fallback);
    // 注意：这里**不能**带 `ive=1`。实测 `ive=1` 会让服务端把画质压到
    // 960×540/1029kbps（比任何一档都低），既不是原画也不是「不过期线路」，
    // 属于用画质换稳定，已彻底移除；地址到期由上层重签续播处理。
    data += "&cdn=&rate=-1&ver=Douyu_223061205&iar=1&hevc=0&fa=0";
    List<LivePlayQuality> qualities = [];
    var result = await HttpClient.instance.postJson(
      "https://www.douyu.com/lapi/live/getH5Play/$roomId",
      data: data,
      header: _playHeaders(roomId),
      formUrlEncoded: true,
    );
    final errorCode = result is Map ? result["error"] : null;
    final payload = result is Map ? result["data"] : null;
    if (errorCode != null && errorCode.toString() != "0") {
      throw CoreError("斗鱼播放质量请求失败：${result["msg"] ?? errorCode}");
    }
    if (payload is! Map ||
        payload["cdnsWithName"] is! List ||
        payload["multirates"] is! List) {
      throw CoreError("斗鱼返回了无效的播放质量");
    }

    var cdns = <String>[];
    for (var item in payload["cdnsWithName"]) {
      final cdnName = item["cdn"].toString();
      // scdn 为点对点/边缘缓存节点，无有效SSL证书且极易超时，剔除避免播放器切到死线路
      if (!cdnName.startsWith("scdn")) {
        cdns.add(cdnName);
      }
    }
    // 兜底：若剔除后无其他CDN，再保留原始CDN
    if (cdns.isEmpty) {
      for (var item in payload["cdnsWithName"]) {
        cdns.add(item["cdn"].toString());
      }
    }

    // hw-h5 排第一：原画授权在该线路最稳定，scdn* 已在上面剔除
    final hwIndex = cdns.indexWhere((e) => e.startsWith(DouyuSite.kPreferredCdn));
    if (hwIndex > 0) {
      cdns.insert(0, cdns.removeAt(hwIndex));
    }

    for (var item in payload["multirates"]) {
      qualities.add(
        LivePlayQuality(
          quality: item["name"].toString(),
          data: DouyuPlayData(item["rate"], cdns),
        ),
      );
    }
    return qualities;
  }
}
