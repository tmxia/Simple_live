part of '../douyu_site.dart';

/// 斗鱼**网页端**取流通道（`getH5PlayV1`）的签名与请求。
///
/// 为什么需要它：App 一直用的是 V0 `getH5Play`。这个接口对「一起看 / 影院」
/// 这类房间（cate 208）的调用配额极低——同一台机器、同一个 IP，网页能正常
/// 出图，App 第一次请求就返回 `-6 获得流信息出错`。两者差的不是设备指纹、
/// 不是 Cookie、也不是请求次数，而是**接口本身**：网页播放器走的是另一条
/// 通道，先领一份密钥再签 `auth`，然后请求 `getH5PlayV1`。
///
/// 完整链路（与网页 JS 一致）：
///
/// ```text
/// GET  /wgapi/livenc/liveweb/websec/getEncryption?did=<did>
///      -> {key, rand_str, enc_time, is_special, enc_data}
/// auth = md5^enc_time(rand_str + key) 之后再 md5(auth + key + (rid + ts))
/// POST /lapi/live/getH5PlayV1/<rid>
///      enc_data=&tt=&did=&auth=&cdn=&ver=Douyu_new&rate=&hevc=0&fa=0&ive=0
/// ```
///
/// 返回结构和 V0 完全一致（`multirates` / `cdnsWithName` / `rtmp_url` +
/// `rtmp_live` / `rate`），所以只是换了一条请求通道，解析与播放无需改动。
/// 实测被 V0 拒到 -6 的房间，在 V1 上 `error=0` 且拿到 `video/x-flv` 真流。
extension DouyuWebSecApi on DouyuSite {
  /// 领一份（或复用）`getEncryption` 的密钥材料。
  ///
  /// 服务端给的 `expire_at` 是 10 分钟，这里按 8 分钟复用，避免每次取流都
  /// 多花一个 RTT；did 变了（切换登录态）就强制重领。
  Future<Map<String, dynamic>?> _webSecKey({bool force = false}) async {
    final did = _deviceDid;
    final now = DateTime.now();
    if (!force &&
        _webKey != null &&
        _webKeyDid == did &&
        now.difference(_webKeyAt) < const Duration(minutes: 8)) {
      return _webKey;
    }
    lastWebError = "";
    try {
      final text = await HttpClient.instance.getText(
        "https://www.douyu.com/wgapi/livenc/liveweb/websec/getEncryption",
        queryParameters: {"did": did},
        header: _requestHeaders,
      );
      final decoded = json.decode(text);
      final payload = decoded is Map ? decoded["data"] : null;
      if (payload is Map &&
          payload["key"] != null &&
          payload["enc_data"] != null) {
        _webKey = Map<String, dynamic>.from(payload);
        _webKeyDid = did;
        _webKeyAt = now;
        return _webKey;
      }
      // 被服务端明确拒绝时（如 `902 登录信息已过期，请重新登录`）把原文留下，
      // 日志里才能看出是「密钥接口拒签」还是「网络抖动拿不到」。
      if (decoded is Map && decoded["msg"] != null) {
        lastWebError = decoded["msg"].toString();
      }
    } catch (_) {
      // 领不到密钥就当作 V1 不可用，由调用方回退 V0。
    }
    return null;
  }

  /// 按网页算法算出 `auth`。[ts] 是**秒级**时间戳，与 `tt` 必须一致。
  String _webSecAuth(Map<String, dynamic> key, String roomId, int ts) {
    final secret = key["key"].toString();
    final rand = key["rand_str"]?.toString() ?? "";
    final times = key["enc_time"] is num ? (key["enc_time"] as num).toInt() : 1;
    var value = rand;
    for (var i = 0; i < times; i++) {
      value = _md5Hex("$value$secret");
    }
    // is_special=1 的房间不参与 rid 绑定（网页里同样拼空串）
    final special = key["is_special"] is num &&
        (key["is_special"] as num).toInt() == 1;
    final prefix = special ? "" : "$roomId$ts";
    return _md5Hex("$value$secret$prefix");
  }

  String _md5Hex(String input) =>
      crypto.md5.convert(utf8.encode(input)).toString();

  /// 走 V1 通道取流。
  ///
  /// `-6 获得流信息出错` 与「哪条连接/哪个出口在打」强相关：云主机单一
  /// 出口永远成功，手机上同一会话同一 did 同一密钥却时好时坏（2 分钟里
  /// 偶尔成功一次）。所以命中后不原地死磕旧连接，而是**扔掉连接池和旧
  /// 密钥**（`enc_data` 里签了领密钥那一刻的 ip/ua/ts，换连接后必须重新
  /// 领），再按**网页播放器原样参数**补一枪：官网播放器发的就是
  /// `cdn=`（空）、`rate=-1`（服务端自选档位/线路）。两枪都失败才返回
  /// null，由上层决定是否回退 V0 / 退避重试。
  Future<Map<String, dynamic>?> getWebPlayData({
    required String roomId,
    required int rate,
    String cdn = "",
  }) async {
    final first = await _postV1(roomId: roomId, rate: rate, cdn: cdn);
    if (first != null) {
      return first;
    }
    if (!lastWebError.contains("获得流信息")) {
      return null;
    }
    HttpClient.instance.resetConnections();
    _webKey = null;
    return _postV1(roomId: roomId, rate: -1, cdn: "");
  }

  Future<Map<String, dynamic>?> _postV1({
    required String roomId,
    required int rate,
    String cdn = "",
  }) async {
    final key = await _webSecKey();
    if (key == null) {
      if (lastWebError.isEmpty) {
        lastWebError = "密钥获取失败";
      }
      return null;
    }
    // tt 是签进 auth 里的时间戳，服务端会按自己的钟校验：设备时钟漂了就被
    // 判「时间戳错误」。用斗鱼那边的钟（HttpClient 顺手记的 Date）算。
    final ts =
        ServerClock.now("www.douyu.com").millisecondsSinceEpoch ~/ 1000;
    final auth = _webSecAuth(key, roomId, ts);
    final body = "enc_data=${key["enc_data"]}"
        "&tt=$ts"
        "&did=${_deviceDid}"
        "&auth=$auth"
        "&cdn=$cdn"
        "&ver=Douyu_new"
        "&rate=$rate"
        "&hevc=0&fa=0&ive=0";
    try {
      final result = await HttpClient.instance.postJson(
        "https://www.douyu.com/lapi/live/getH5PlayV1/$roomId",
        data: body,
        header: {
          ..._playHeaders(roomId),
          'origin': 'https://www.douyu.com',
        },
        formUrlEncoded: true,
      );
      if (result is! Map) {
        lastWebError = "响应不是 JSON";
        return null;
      }
      final error = result["error"];
      if (error != null && error.toString() != "0") {
        lastWebError = result["msg"]?.toString() ?? error.toString();
        return null;
      }
      final payload = result["data"];
      if (payload is Map) {
        lastWebError = "";
        return Map<String, dynamic>.from(payload);
      }
      lastWebError = "响应缺少 data";
    } catch (e) {
      lastWebError = e.toString();
    }
    return null;
  }

  /// 从 V1/V0 的 `data` 里拼出可播地址。
  String _webUrlOf(Map<String, dynamic> data) {
    final rtmpUrl = data["rtmp_url"]?.toString() ?? "";
    final rtmpLive = data["rtmp_live"]?.toString() ?? "";
    if (rtmpUrl.isEmpty || rtmpLive.isEmpty) {
      return "";
    }
    final served = data["rate"];
    if (served is num && lastServedRate == null) {
      lastServedRate = served.toInt();
    }
    return "$rtmpUrl/${HtmlUnescape().convert(rtmpLive)}";
  }
}