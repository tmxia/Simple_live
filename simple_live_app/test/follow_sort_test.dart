import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:simple_live_app/services/follow_service.dart';
import 'package:simple_live_shared/simple_live_shared.dart';

FollowUser _u(String name, {int status = 0, bool pinned = false}) {
  final user = FollowUser(
    id: "bilibili_$name",
    roomId: name,
    siteId: "bilibili",
    userName: name,
    face: "",
    addTime: DateTime(2026, 1, 1),
    isPinned: pinned,
  );
  user.liveStatus.value = status;
  return user;
}

void main() {
  test("关注列表排序：已开播永远在未开播前面，置顶只在同组内优先", () {
    final service = FollowService();
    // 添加顺序：老关注（未开播、置顶）在最前，直播中的是后来才关注的
    final pinnedOffline = _u("pinnedOffline", status: 1, pinned: true);
    final offline = _u("offline", status: 1);
    final unknown = _u("unknown"); // 还没查到状态
    final liveOld = _u("liveOld", status: 2);
    final livePinned = _u("livePinned", status: 2, pinned: true);

    service.followList.assignAll([
      pinnedOffline,
      offline,
      unknown,
      liveOld,
      livePinned,
    ]);
    service.filterData();

    expect(
      service.followList.map((e) => e.userName).toList(),
      // 直播中一组（组内置顶优先），未开播/未知一组（组内置顶优先，其余保持原顺序）
      ["livePinned", "liveOld", "pinnedOffline", "offline", "unknown"],
    );

    // 置顶的离线频道不会因为置顶就压住正在直播的
    expect(service.liveList.length, 2);
    // 未知状态不进「未开播」筛选，只留在「全部」里
    expect(service.notLiveList.length, 2);
  });

  test("关注列表排序：状态刷新后直播中的会上浮，其余保持相对顺序", () {
    final service = FollowService();
    final a = _u("a");
    final b = _u("b");
    final c = _u("c");
    service.followList.assignAll([a, b, c]);
    service.filterData();
    expect(service.followList.map((e) => e.userName).toList(), ["a", "b", "c"]);

    b.liveStatus.value = 2;
    service.filterData();
    expect(service.followList.map((e) => e.userName).toList(), ["b", "a", "c"]);
  });
}
