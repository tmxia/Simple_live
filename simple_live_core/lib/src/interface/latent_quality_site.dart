import '../model/live_play_quality.dart';
import '../model/live_room_detail.dart';
import 'live_site.dart';

/// 「清晰度档位会迟到」的站点能力。
///
/// 典型场景：斗鱼的转码档位是开播后逐步开出来的，刚进房往往只有「原画」一档，
/// 过一阵才有蓝光/超清/高清（实测同一房间 40 分钟内从 2 档补到 4 档）。
///
/// 以前这段策略写在双端播放页里，靠 `site.id == "douyu"` 分支，并且 15 秒间隔、
/// 最多 4 次、合并回填这些细节各抄了一份。现在把能力收进 core，播放页只判断
/// `site is LatentQualitySite`，间隔与次数由站点自己给，合并策略由
/// [refreshQualites] 负责（返回的是合并后的全量列表）。
abstract class LatentQualitySite implements LiveSite {
  /// 补拉间隔
  Duration get qualitesPollInterval;

  /// 最多补拉次数（避免长开房间无意义轮询）
  int get qualitesPollMaxTries;

  /// 重新拉一次档位并返回**合并后**的全量列表（可能和现有一样多）。
  Future<List<LivePlayQuality>> refreshQualites({
    required LiveRoomDetail detail,
  });
}
