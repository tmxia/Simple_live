import 'dart:async';

import 'package:simple_live_core/simple_live_core.dart';

/// 「档位会迟到」站点的统一补拉器。
///
/// 以前这段策略（15 秒一次、最多 4 次、拿到就停）在手机端和 TV 端的播放页里
/// 各写了一遍，并且都靠 `site.id == "douyu"` 判断。现在间隔与次数来自
/// [LatentQualitySite]，两端只需要一个 watcher 实例。
class LatentQualityWatcher {
  LatentQualityWatcher({required this.site});

  final LatentQualitySite site;

  Timer? _timer;
  int _tries = 0;
  bool _running = false;

  bool get running => _running;

  /// 开始定时补拉。
  ///
  /// [isComplete] 返回 true 时停止（例如已切房间、页面已关闭、档位已经补齐）；
  /// [onTick] 每轮做一次实际的补拉与合并。
  void start({
    required bool Function() isComplete,
    required Future<void> Function() onTick,
  }) {
    stop();
    _tries = 0;
    _running = true;
    _timer = Timer.periodic(site.qualitesPollInterval, (timer) async {
      if (!_running || isComplete()) {
        stop();
        return;
      }
      _tries++;
      if (_tries > site.qualitesPollMaxTries) {
        stop();
        return;
      }
      try {
        await onTick();
      } catch (_) {
        // 单次补拉失败不打断正在播放的流，下一轮继续
      }
      if (isComplete()) {
        stop();
      }
    });
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _running = false;
  }
}
