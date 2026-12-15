/// 直播追帧：缓冲多出来的那部分延迟，用略高于 1 倍的播放速度吃掉。
///
/// 直播越看越落后是很常见的：解码器要留一段缓冲才敢播，网络一抖又补一段，
/// 这些多出来的缓存不会自己消失，只会一直堆在那里，于是画面离实时越来越远。
/// 追帧就是趁缓冲有余量时把播放速度提到 1.x 倍，把多余部分消耗掉。
///
/// 两条硬约束：
/// - 只在「缓冲比目标多出至少 [startMargin]」时开始，追到目标以内就停，
///   否则会在临界点来回切倍速，听感上就是声音一抖一抖；
/// - 速度按落后量线性给，封顶 [maxRate]，1.3 倍以内人耳基本无感。
class CatchUpPolicy {
  CatchUpPolicy._();

  /// 想保留的目标缓冲（秒）。低于它就是在为网络抖动留余地，不能追。
  static const double targetBuffer = 3.0;

  /// 超过目标这么多才开始加速，避免边界抖动
  static const double startMargin = 1.0;

  /// 每多落后 1 秒，额外加多少倍速
  static const double gain = 0.2;

  /// 倍速上限
  static const double maxRate = 1.3;

  /// 给出当前缓冲余量 [ahead]（秒）与上一轮状态，返回这轮该怎么放。
  static ({double rate, bool catchingUp}) decide({
    required double ahead,
    required bool catchingUp,
  }) {
    var on = catchingUp;
    if (!on && ahead > targetBuffer + startMargin) {
      on = true;
    } else if (on && ahead <= targetBuffer) {
      on = false;
    }
    if (!on) {
      return (rate: 1.0, catchingUp: false);
    }
    final raw = 1 + (ahead - targetBuffer) * gain;
    final rate = raw.clamp(1.01, maxRate).toDouble();
    return (rate: (rate * 100).round() / 100, catchingUp: true);
  }
}

/// 一段时间窗口内缓冲余量的最低值。
///
/// 分段的流（HLS）是整段整段来的：每来一段缓冲就跳高几秒，随后慢慢降下去。
/// 用当前值判断会在每段到达时加速、把缓冲耗光又卡住，所以要看窗口内的谷底，
/// 那才是「稳定多出来」的那部分延迟。连续的流（FLV）谷底≈当前值，用它也无害。
class BufferFloor {
  BufferFloor({this.window = const Duration(seconds: 10)});

  /// 统计窗口，要比一个分段的时长更长
  final Duration window;

  final List<(DateTime, double)> _samples = [];

  /// 已攒到的样本数，便于测试与日志
  int get length => _samples.length;

  void add(double ahead, {DateTime? now}) {
    final stamp = now ?? DateTime.now();
    _samples.add((stamp, ahead));
    final cutoff = stamp.subtract(window);
    _samples.removeWhere((e) => e.$1.isBefore(cutoff));
  }

  /// 窗口内的最低值；刚开始播放（覆盖不足窗口一半）时返回 null，先不追。
  double? floor({DateTime? now}) {
    if (_samples.isEmpty) {
      return null;
    }
    final stamp = now ?? DateTime.now();
    final covered = stamp.difference(_samples.first.$1);
    if (covered * 2 < window) {
      return null;
    }
    return _samples.map((e) => e.$2).reduce((a, b) => a < b ? a : b);
  }

  void clear() => _samples.clear();
}