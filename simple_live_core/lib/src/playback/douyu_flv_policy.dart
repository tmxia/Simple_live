import '../common/live_stream_expiry.dart';

/// 斗鱼 HTTP-FLV「临近过期无缝续期」的启用判定与续期节奏（纯逻辑，可单测）。
///
/// 只在斗鱼、非回放、明确为 HTTP-FLV、URL 带正的相对过期秒数且开关打开时接管；
/// HLS / 虎牙 / B 站 / 抖音 / 回放等一律走原有直连路径。
class DouyuFlvPolicy {
  static const String siteId = 'douyu';

  /// 判定当前线路是否允许交给本地 FLV 代理。
  static bool isEligible({
    required String siteId,
    required String url,
    required bool isVod,
    required bool enabled,
  }) {
    if (!enabled || isVod || siteId != DouyuFlvPolicy.siteId) {
      return false;
    }
    // 斗鱼 expire 是相对秒数（<=30 天）；缺失、非正或疑似绝对时间戳时
    // LiveStreamExpiry 判为不可用，不接管，避免把 Unix 秒当成相对寿命。
    if (LiveStreamExpiry.expiresAt(
          url,
          siteId: siteId,
          fetchedAt: DateTime.now(),
        ) ==
        null) {
      return false;
    }
    final lower = url.toLowerCase();
    // 明确的 HLS / m3u8 不代理。
    if (lower.contains('.m3u8') || lower.contains('.hls')) {
      return false;
    }
    // 仅接管 FLV 封装（斗鱼直链通常为 .flv?wsSecret=...）。
    return lower.contains('.flv') || lower.contains('format=flv');
  }

  /// 与控制器既有 `_scheduleUrlRefresh` 完全一致的提前量：
  /// 寿命的一半，夹在 30~300 秒。
  static Duration lead(Duration lifetime) {
    final seconds = (lifetime.inSeconds ~/ 2).clamp(30, 300);
    return Duration(seconds: seconds);
  }
}
