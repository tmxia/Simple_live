import 'dart:async';
import 'dart:collection';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:simple_live_tv_app/app/constant.dart';
import 'package:simple_live_tv_app/app/controller/app_settings_controller.dart';
import 'package:simple_live_tv_app/app/controller/base_controller.dart';
import 'package:simple_live_shared/simple_live_shared.dart';
import 'package:simple_live_tv_app/app/log.dart';
import 'package:simple_live_tv_app/app/sites.dart';
import 'package:simple_live_tv_app/app/utils.dart';
import 'package:simple_live_tv_app/services/db_service.dart';
import 'package:simple_live_core/simple_live_core.dart';

class FollowUserService extends BasePageController<FollowUser> {
  static FollowUserService get instance => Get.find<FollowUserService>();
  StreamSubscription<dynamic>? subscription;

  RxList<FollowUser> livingList = RxList<FollowUser>();
  Timer? updateTimer;
  bool needUpdate = true;
  @override
  void onInit() {
    subscription = EventBus.instance.listen(Constant.kUpdateFollow, (p0) {
      needUpdate = false;
      refreshData();
    });

    if (list.isEmpty) {
      refreshData();
    }
    initTimer();
    super.onInit();
  }

  void initTimer() {
    if (AppSettingsController.instance.autoUpdateFollowEnable.value) {
      updateTimer?.cancel();
      updateTimer = Timer.periodic(
        Duration(
          minutes:
              AppSettingsController.instance.autoUpdateFollowDuration.value,
        ),
        (timer) {
          Log.logPrint("Update Follow Timer");
          refreshData();
        },
      );
    } else {
      updateTimer?.cancel();
    }
  }

  var updating = false.obs;

  /// 正在进行的这轮状态刷新（重复触发时复用，不再并发开新的一轮）
  Future<void>? _statusUpdate;

  /// 本轮已排进队列的用户（按实例去重）/ 等待查询的队列
  final Set<FollowUser> _scheduledStatusUsers = Set<FollowUser>.identity();
  final List<FollowUser> _pendingStatusUsers = <FollowUser>[];
  @override
  Future<List<FollowUser>> getData(int page, int pageSize) async {
    if (page > 1) {
      return [];
    }

    var followList = DBService.instance.getFollowList();
    if (needUpdate) {
      startUpdateStatus(followList);
    }
    needUpdate = true;
    if (followList.isEmpty) {
      updating.value = false;
    }
    return followList;
  }

  void sortList() {
    // 置顶优先 -> 直播中优先 -> 其余保持原有顺序。
    // List.sort 不稳定，同状态的频道每次刷新都会互换位置，
    // 用原始下标兜底，避免「上一个/下一个频道」的列表顺序自己乱跳。
    final indexed = list.toList().asMap().entries.toList();
    indexed.sort((a, b) {
      if (a.value.isPinned != b.value.isPinned) {
        return a.value.isPinned ? -1 : 1;
      }
      final status =
          b.value.liveStatus.value.compareTo(a.value.liveStatus.value);
      if (status != 0) return status;
      return a.key.compareTo(b.key);
    });
    list.assignAll(indexed.map((entry) => entry.value));
    updateLivingList();
  }

  void updateLivingList() {
    livingList.assignAll(list.where((x) => x.liveStatus.value == 2));
  }

  /// 启动（或复用）关注状态刷新。
  /// 旧实现用 updatedCount >= list.length 判定结束：刷新途中列表长度一变
  /// （同步、取消关注、定时器再次触发）就永远追不平，updating 卡在 true，
  /// 遥控器里「关注列表刷新中」下不去；这里改成「队列跑完就收工」。
  Future<void> startUpdateStatus(List<FollowUser> followList) {
    _pendingStatusUsers.addAll(followList.where(_scheduledStatusUsers.add));
    final activeUpdate = _statusUpdate;
    if (activeUpdate != null) return activeUpdate;
    if (_pendingStatusUsers.isEmpty) return Future<void>.value();

    final update = Future<void>.microtask(_runStatusUpdate);
    _statusUpdate = update;
    updating.value = true;
    return update;
  }

  Future<void> _runStatusUpdate() async {
    try {
      while (_pendingStatusUsers.isNotEmpty) {
        final snapshot = interleaveByPlatform(_pendingStatusUsers);
        _pendingStatusUsers.clear();
        await _refreshStatuses(snapshot);
        if (_pendingStatusUsers.isEmpty) {
          sortList();
        }
      }
    } finally {
      _pendingStatusUsers.clear();
      _scheduledStatusUsers.clear();
      _statusUpdate = null;
      sortList();
      updating.value = false;
    }
  }

  Future<void> _refreshStatuses(List<FollowUser> snapshot) async {
    final threadCount =
        AppSettingsController.instance.updateFollowThreadCount.value
            .clamp(1, snapshot.length);
    final taskQueue = Queue<FollowUser>.from(snapshot);
    final followBox = DBService.instance.followBox;

    Future<void> worker() async {
      while (taskQueue.isNotEmpty) {
        final item = taskQueue.removeFirst();
        // 查询途中被取消关注的，不再回写状态
        if (identical(followBox.get(item.id), item)) {
          await updateLiveStatus(item);
        } else {
          _scheduledStatusUsers.remove(item);
        }
      }
    }

    await Future.wait(
      [for (var i = 0; i < threadCount; i++) worker()],
    );
  }

  /// 按平台交错排列，避免单一平台把队列堵住
  List<FollowUser> interleaveByPlatform(List<FollowUser> users) {
    final grouped = <String, Queue<FollowUser>>{};
    for (var item in users) {
      grouped.putIfAbsent(item.siteId, () => Queue<FollowUser>()).add(item);
    }
    final result = <FollowUser>[];
    while (grouped.values.any((queue) => queue.isNotEmpty)) {
      for (var queue in grouped.values) {
        if (queue.isNotEmpty) result.add(queue.removeFirst());
      }
    }
    return result;
  }

  Future<void> updateLiveStatus(FollowUser item) async {
    try {
      var site = Sites.allSites[item.siteId]!;
      // 抖音的 getLiveStatus 内部就是 getRoomDetail，旧写法对同一个房间请求两次；
      // 详情里已有状态和开播时间，一次拿全，减少风控概率。
      if (site.liveSite is DouyinSite) {
        var detail = await site.liveSite.getRoomDetail(roomId: item.roomId);
        item.liveStatus.value = detail.status ? 2 : 1;
        item.liveStartTime = detail.status ? detail.showTime : null;
        return;
      }
      item.liveStatus.value =
          (await site.liveSite.getLiveStatus(roomId: item.roomId)) ? 2 : 1;
      if (item.liveStatus.value == 2) {
        var detail = await site.liveSite.getRoomDetail(roomId: item.roomId);
        item.liveStartTime = detail.showTime;
      } else {
        item.liveStartTime = null;
      }
    } catch (e) {
      Log.logPrint(e);
      item.liveStatus.value = 0;
      item.liveStartTime = null;
    }
  }

    void togglePin(FollowUser item) async {
    item.isPinned = !item.isPinned;
    await DBService.instance.followBox.put(item.id, item);
    
    
    var index = list.indexWhere((e) => e.id == item.id);
    if (index != -1) {
      list[index] = item;
    }
    
    sortList();
    updateLivingList();
    SmartDialog.showToast(
      item.isPinned ? "已置顶" : "已取消置顶",
      alignment: Alignment.topCenter,
      displayTime: const Duration(seconds: 1),
    );
  }

  void removeItem(FollowUser item, {bool refresh = true}) async {
    var result =
        await Utils.showAlertDialog("确定要取消关注${item.userName}吗?", title: "取消关注");
    if (!result) {
      return;
    }
    await DBService.instance.followBox.delete(item.id);
    if (refresh) {
      refreshData();
    } else {
      list.remove(item);
      livingList.remove(item);
    }
  }

  @override
  void onClose() {
    updateTimer?.cancel();
    subscription?.cancel();

    super.onClose();
  }
}
