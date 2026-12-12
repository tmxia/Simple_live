import 'package:simple_live_core/simple_live_core.dart';

/// 自动换线路时的挑选规则（App / TV 共用）。
///
/// 两条铁律：
/// 1. 只在「这一轮还没失败过」的线路里挑，绝不按 +1 顺序无限兜圈。地址过期时
///    整批 URL 都是死链，顺序轮换会 1→2→3→1 一直跳，界面上看就是
///    「不停地换线路」。
/// 2. 地址已经过了有效期的不选（同一批地址重试也只是 403）。
///
/// 返回 -1 表示没有可换的线路，调用方该重新取流，而不是继续在坏线路上打转。
class LiveLinePicker {
  LiveLinePicker._();

  /// 线路标识：只取 host + path。
  /// CDN 的鉴权参数（虎牙 wsSecret/seqid、B 站过期时间）每次取流都会变，
  /// 直接比整条 URL 会把同一条线路当成新线路，失败记录就永远命中不了。
  static String identity(String url) {
    var uri = Uri.tryParse(url);
    if (uri == null) {
      return url;
    }
    return "${uri.host}${uri.path}";
  }

  /// 从 [from] 之后（环形）挑一条可用线路。
  ///
  /// [preferred] 是本次观看里真的播起来过的那条线路（标识）。重新取流后
  /// 线路顺序可能变，所以按标识找；它这一轮没失败、也没过期就先回它，
  /// 上次播得动说明这条 CDN 对当前网络是通的。
  ///
  /// [fetchedAt] 是这一批地址的取流时间，用来算 `expire` 是否已过；
  /// [now] 只为测试留口子，线上不传。
  static int pick({
    required List<String> urls,
    required Set<String> failed,
    required int from,
    required String siteId,
    required DateTime fetchedAt,
    String? preferred,
    DateTime? now,
  }) {
    if (urls.isEmpty) {
      return -1;
    }
    var at = now ?? DateTime.now();

    if (preferred != null &&
        preferred.isNotEmpty &&
        !failed.contains(preferred)) {
      for (var i = 0; i < urls.length; i++) {
        if (identity(urls[i]) != preferred) {
          continue;
        }
        if (_alive(urls[i], siteId: siteId, fetchedAt: fetchedAt, at: at)) {
          return i;
        }
      }
    }

    var start = from.clamp(0, urls.length - 1);
    for (var step = 1; step <= urls.length; step++) {
      var index = (start + step) % urls.length;
      var url = urls[index];
      if (failed.contains(identity(url))) {
        continue;
      }
      if (!_alive(url, siteId: siteId, fetchedAt: fetchedAt, at: at)) {
        continue;
      }
      return index;
    }
    return -1;
  }

  static bool _alive(
    String url, {
    required String siteId,
    required DateTime fetchedAt,
    required DateTime at,
  }) {
    var expiresAt = LiveStreamExpiry.expiresAt(
      url,
      siteId: siteId,
      fetchedAt: fetchedAt,
    );
    return expiresAt == null || expiresAt.isAfter(at);
  }
}