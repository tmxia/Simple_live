import 'dart:io' as io;

import 'package:simple_live_core/src/common/core_log.dart';

/// 按服务器的时间算的当前时间。
///
/// 有的接口把「时间」签进请求里，和服务器差得多就不给（斗鱼取流回
/// “时间戳错误”）。设备时钟不准很常见——电视盒子、长期待机的手机，
/// 主板电池没电或异常关机都会漂。这里照响应头 `Date` 记下差多少，
/// 签名时补上，本地时间偏差就不再是故障源。
///
/// 差的在 [tolerance] 以内时不补：`Date` 只精确到秒，请求路上也要时间，
/// 拿到几十毫秒级的差去校正反而是在制造抖动。
class ServerClock {
  ServerClock._();

  /// 差这么多以内不补
  static const Duration tolerance = Duration(seconds: 30);

  static final Map<String, Duration> _offsets = {};

  /// 收到 [host] 的响应时调用。[date] 是响应头 `Date`，[age] 是 `Age`：
  /// 命中缓存时 `Date` 是存进去的时刻，`Age` 是存了多久
  static void note(String host, String? date, {String? age, DateTime? now}) {
    if (host.isEmpty || date == null || date.isEmpty) {
      return;
    }
    DateTime server;
    try {
      server = io.HttpDate.parse(date);
    } catch (_) {
      return;
    }
    var stored = int.tryParse(age?.trim() ?? "") ?? 0;
    if (stored > 0) {
      server = server.add(Duration(seconds: stored));
    }
    var offset = server.difference(now ?? DateTime.now());
    if (offset.abs() < tolerance) {
      offset = Duration.zero;
    }
    var before = _offsets[host] ?? Duration.zero;
    _offsets[host] = offset;
    if ((offset - before).abs() >= tolerance) {
      CoreLog.w(offset == Duration.zero
          ? "设备时间和 $host 一致，签名不用补时间"
          : "设备时间比 $host ${offset.isNegative ? "快" : "慢"} "
              "${offset.inSeconds.abs()} 秒，签名按服务器时间算");
    }
  }

  /// [host] 那边的当前时间；没收到过它的响应时就是设备时间。
  /// [now] 只在测试里用来固定“设备时间”
  static DateTime now(String host, {DateTime? now}) {
    var offset = _offsets[host];
    var time = now ?? DateTime.now();
    return offset == null ? time : time.add(offset);
  }

  /// 是否已经学到 [host] 的非零偏差（等于服务器时间时不算，便于日志/测试判断）
  static bool known(String host) =>
      (_offsets[host] ?? Duration.zero) != Duration.zero;

  /// 测试用：清掉记下的偏差
  static void debugReset() => _offsets.clear();
}
