part of '../douyu_site.dart';

/// 取流：签名刷新与逐 CDN 取地址
extension DouyuPlayApi on DouyuSite {
  /// 按清晰度逐 CDN 取流并去重；第一条成功的地址就足以判定是否被降档
  Future<List<String>> _fetchUrls(
    String roomId,
    DouyuPlayData data, {
    Object? fallback,
  }) async {
    final args = await _getFreshPlayArgs(roomId, fallback: fallback);
    final urls = <String>[];
    for (var cdn in data.cdns) {
      final url = await getPlayUrl(roomId, args, data.rate, cdn);
      if (url.isEmpty) {
        continue;
      }
      if (!urls.contains(url)) {
        urls.add(url);
      }
    }
    return urls;
  }
  Future<String> _getFreshPlayArgs(String roomId, {Object? fallback}) async {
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
        final signed = DouyuSign.getSign(script, roomId, _deviceDid);
        if (signed.isNotEmpty) {
          return signed;
        }
      }
    } catch (_) {
      // Keep the original arguments as a compatibility fallback for transient
      // failures; the subsequent playback response is validated below.
    }
    final value = fallback?.toString() ?? "";
    if (value.isEmpty) {
      throw CoreError("斗鱼播放签名刷新失败");
    }
    return value;
  }
}
