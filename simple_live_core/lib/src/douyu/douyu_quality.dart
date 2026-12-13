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
    final payload = await _fetchPlayPayload(roomId, fallback);
    var cdns = <String>[];
    for (var item in payload["cdnsWithName"] as List) {
      final cdnName = item["cdn"].toString();
      // scdn 为点对点/边缘缓存节点，无有效SSL证书且极易超时，剔除避免播放器切到死线路
      if (!cdnName.startsWith("scdn")) {
        cdns.add(cdnName);
      }
    }
    // 兜底：若剔除后无其他CDN，再保留原始CDN
    if (cdns.isEmpty) {
      for (var item in payload["cdnsWithName"] as List) {
        cdns.add(item["cdn"].toString());
      }
    }

    // hw-h5 排第一：原画授权在该线路最稳定，scdn* 已在上面剔除
    final hwIndex = cdns.indexWhere((e) => e.startsWith(DouyuSite.kPreferredCdn));
    if (hwIndex > 0) {
      cdns.insert(0, cdns.removeAt(hwIndex));
    }

    List<LivePlayQuality> qualities = [];
    // 档位响应里自带默认档的直链（V1/V0 都有），记到对应档位上，
    // 播放时可以直接用，省掉一次取流请求。
    final direct = _webUrlOf(payload);
    final served = payload["rate"];
    final directRate = served is num ? served.toInt() : null;
    final now = DateTime.now();
    for (var item in payload["multirates"] as List) {
      final rate = item["rate"] is num ? (item["rate"] as num).toInt() : -1;
      qualities.add(
        LivePlayQuality(
          quality: item["name"].toString(),
          data: DouyuPlayData(
            rate,
            cdns,
            directUrl: (direct.isNotEmpty && rate == directRate) ? direct : "",
            directAt: now,
          ),
        ),
      );
    }
    return qualities;
  }

  /// 拿一份带 `multirates` / `cdnsWithName` 的取流响应。
  ///
  /// 优先走网页同款的 V1 通道：V0 `getH5Play` 对「一起看 / 影院」房间的配额
  /// 极低，一进房就 -6；网页通道则能正常返回。V1 全部失败才回退 V0。
  Future<Map<String, dynamic>> _fetchPlayPayload(
    String roomId,
    Object? fallback,
  ) async {
    // 只要原画档（实测成功率最高；`-1` 反而更容易被判频率）。
    // 固定要 hw-h5：不带 cdn 时服务端常把地址指派到 edgesrv 的 P2P 边缘
    // 节点（无有效证书、易超时），官方线路才是网页播放器实际在用的。
    final data = await getWebPlayData(
      roomId: roomId,
      rate: 0,
      cdn: DouyuSite.kPreferredCdn,
    );
    if (data != null &&
        data["multirates"] is List &&
        data["cdnsWithName"] is List) {
      return data;
    }
    try {
      return await _fetchPlayPayloadV0(roomId, fallback);
    } catch (e) {
      // 两条通道都被拒时，把网页通道的真实原因带出去，避免只报 V0 的
      // 「获得流信息出错」这种看不出问题在哪的文案。
      final webError = lastWebError;
      if (webError.isNotEmpty) {
        throw CoreError("斗鱼取流被拒绝：网页通道 $webError");
      }
      rethrow;
    }
  }

  /// V0 老通道（`getH5Play`），作为 V1 不可用时的兜底。
  Future<Map<String, dynamic>> _fetchPlayPayloadV0(
    String roomId,
    Object? fallback,
  ) async {
    var data = await _getFreshPlayArgs(roomId, fallback: fallback);
    // 注意：这里**不能**带 `ive=1`。实测 `ive=1` 会让服务端把画质压到
    // 960×540/1029kbps（比任何一档都低），既不是原画也不是「不过期线路」，
    // 属于用画质换稳定，已彻底移除；地址到期由上层重签续播处理。
    data += "&cdn=&rate=-1&ver=Douyu_223061205&iar=1&hevc=0&fa=0";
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
    return Map<String, dynamic>.from(payload);
  }
}
