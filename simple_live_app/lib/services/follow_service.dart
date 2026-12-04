import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:path_provider/path_provider.dart';
import 'package:simple_live_app/app/constant.dart';
import 'package:simple_live_app/app/controller/app_settings_controller.dart';
import 'package:simple_live_shared/simple_live_shared.dart';
import 'package:simple_live_app/app/log.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_app/app/utils.dart';
import 'package:simple_live_app/services/db_service.dart';
import 'package:simple_live_core/simple_live_core.dart';

class FollowService extends GetxService {
  StreamSubscription<dynamic>? subscription;
  static FollowService get instance => Get.find<FollowService>();

  final StreamController _updatedListController = StreamController.broadcast();
  Stream get updatedListStream => _updatedListController.stream;

  /// 关注用户列表
  RxList<FollowUser> followList = RxList<FollowUser>();

  /// 直播中的用户列表
  RxList<FollowUser> liveList = RxList<FollowUser>();

  /// 未直播的用户列表
  RxList<FollowUser> notLiveList = RxList<FollowUser>();

  /// 用户自定义的tag
  RxList<FollowUserTag> followTagList = RxList<FollowUserTag>();

  /// 当前tag的用户列表
  RxList<FollowUser> curTagFollowList = RxList<FollowUser>();

  /// 是否正在更新
  var updating = false.obs;

  /// 正在进行的这轮状态刷新（重复触发时复用同一个 future，不再并发开新的一轮）
  Future<void>? _statusUpdate;

  /// 状态回写后的重排防抖：一轮刷新里可能连开几十个请求，
  /// 每条都重排会让列表一直跳，攒 600ms 排一次就够
  Timer? _sortDebounce;

  /// 本轮已排进队列的用户（按实例去重）/ 等待查询的队列
  final Set<FollowUser> _scheduledStatusUsers = Set<FollowUser>.identity();
  final List<FollowUser> _pendingStatusUsers = <FollowUser>[];

  Timer? updateTimer;

  @override
  void onInit() {
    subscription = EventBus.instance.listen(Constant.kUpdateFollow, (p0) {
      loadData(updateStatus: false);
    });
    initTimer();
    super.onInit();
  }

  
  Future<void> addFollowUserTag(String tag) async {
    var name = FollowTagRules.normalize(tag);
    if (!FollowTagRules.isValid(name)) {
      return;
    }
    // 与已有标签（含同步进来的）按去空格后的名字判重
    if (followTagList.any((item) => item.tag.trim() == name)) {
      SmartDialog.showToast("标签「$name」已存在");
      return;
    }
    FollowUserTag item = await DBService.instance.addFollowTag(name);
    if (!followTagList.any((e) => e.id == item.id)) {
      followTagList.add(item);
    }
    SmartDialog.showToast("已添加标签「$name」");
  }

  
  Future<void> delFollowUserTag(FollowUserTag tag) async {
    followTagList.remove(tag);
    await DBService.instance.deleteFollowTag(tag.id);
  }

  
  void getAllTagList() {
    var list = DBService.instance.getFollowTagList();
    followTagList.assignAll(list);
  }

  
  void updateFollowUserTag(FollowUserTag tag) {
    DBService.instance.updateFollowTag(tag);
    
    var index = followTagList.indexWhere((oTag) => oTag.id == tag.id);
    followTagList[index] = tag;
  }

  
  void filterDataByTag(FollowUserTag tag) {
    curTagFollowList.clear();
    
    List<String> toRemove = [];
    for (var id in tag.userId) {
      if (followList.any((x) => x.id == id)) {
        
        curTagFollowList.add(followList.firstWhere((x) => x.id == id));
      } else {
        
        toRemove.add(id);
      }
    }
    
    
    tag.userId.removeWhere((id) => toRemove.contains(id));
    
    if (toRemove.isNotEmpty) {
      DBService.instance.updateFollowTag(tag);
    }
    
    curTagFollowList.assignAll(_sortedFollowUsers(curTagFollowList));
  }

  
  Future<void> addFollow(FollowUser follow) async {
    await DBService.instance.addFollow(follow);
  }

  void initTimer() {
    if (AppSettingsController.instance.autoUpdateFollowEnable.value) {
      updateTimer?.cancel();
      updateTimer = Timer.periodic(
        Duration(
            minutes:
                AppSettingsController.instance.autoUpdateFollowDuration.value),
        (timer) {
          Log.logPrint("Update Follow Timer");
          loadData();
        },
      );
    } else {
      updateTimer?.cancel();
    }
  }

  Future<void> loadData({bool updateStatus = true}) async {
    var list = DBService.instance.getFollowList();
    getAllTagList();
    if (list.isEmpty) {
      updating.value = false;
      followList.assignAll(list);
      return;
    }
    // Hive 的对象是缓存实例，内容没变时不要 assignAll 触发整页重建
    final currentUsers = followList.toSet();
    if (list.length != currentUsers.length ||
        !list.every(currentUsers.contains)) {
      followList.assignAll(list);
      // 同步/导入里删掉的关注，要能从当前标签里立刻消失
      final loadedUsers = list.toSet();
      curTagFollowList.removeWhere((user) => !loadedUsers.contains(user));
      filterData();
    }
    if (updateStatus) {
      startUpdateStatus();
    }
  }

  /// 获取最优并发数
  /// 根据 CPU 核心数和用户设置自动计算
  int getOptimalConcurrency() {
    var userSetting = AppSettingsController.instance.updateFollowThreadCount.value;

    
    if (userSetting == 0) {
      var cpuCount = Platform.numberOfProcessors;
      
      var optimal = (cpuCount * 2.5).round();
      
      return optimal.clamp(4, 20);
    }

    return userSetting;
  }

  /// 按平台交错排列，避免单一平台阻塞
  List<FollowUser> interleaveByPlatform(List<FollowUser> list) {
    
    var grouped = <String, Queue<FollowUser>>{};
    for (var item in list) {
      grouped.putIfAbsent(item.siteId, () => Queue<FollowUser>()).add(item);
    }

    
    var result = <FollowUser>[];
    while (grouped.values.any((queue) => queue.isNotEmpty)) {
      for (var queue in grouped.values) {
        if (queue.isNotEmpty) {
          result.add(queue.removeFirst());
        }
      }
    }

    return result;
  }

  /// 启动（或复用）关注状态刷新。
  /// 旧实现用 updatedCount >= followList.length 判定结束：刷新途中列表长度一变
  /// （同步、取消关注、定时器再次触发）就永远追不平，updating 一直为 true，
  /// 界面转圈不停、也不会有结果；这里改成「队列跑完就收工」。
  Future<void> startUpdateStatus() {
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
        if (_pendingStatusUsers.isEmpty) filterData();
      }
    } finally {
      _sortDebounce?.cancel();
      _pendingStatusUsers.clear();
      _scheduledStatusUsers.clear();
      _statusUpdate = null;
      filterData();
      updating.value = false;
    }
  }

  Future<void> _refreshStatuses(List<FollowUser> snapshot) async {
    final concurrency = getOptimalConcurrency().clamp(1, snapshot.length);
    Log.logPrint("开始更新关注状态，并发数: $concurrency，总数: ${snapshot.length}");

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
      [for (var i = 0; i < concurrency; i++) worker()],
    );

    Log.logPrint("关注状态更新完成");
  }

  Future<void> updateLiveStatus(FollowUser item) async {
    try {
      var site = Sites.allSites[item.siteId]!;
      // 抖音的 getLiveStatus 内部就是 getRoomDetail，旧写法「先查状态、直播中再查详情」
      // 对同一个房间要请求两次，慢且更容易被风控；详情里已有状态和开播时间，一次拿全。
      if (site.liveSite is DouyinSite) {
        var detail = await site.liveSite.getRoomDetail(roomId: item.roomId);
        item.liveStatus.value = detail.status ? 2 : 1;
        item.liveStartTime = detail.status ? detail.showTime : null;
        return;
      }
      var isLiving = await site.liveSite.getLiveStatus(roomId: item.roomId);
      item.liveStatus.value = isLiving ? 2 : 1;
      if (isLiving) {
        var detail = await site.liveSite.getRoomDetail(roomId: item.roomId);
        item.liveStartTime = detail.showTime;
      } else {
        item.liveStartTime = null;
      }
    } catch (e) {
      Log.logPrint(e);
      item.liveStatus.value = 0;
      item.liveStartTime = null;
    } finally {
      // 查到一条就攒一次重排，别等整队跑完（见 _scheduleSort）
      _scheduleSort();
    }
  }

  /// 一轮刷新途中就按已知状态重排。
  /// 旧实现只在整队跑完之后 filterData() 一次：关注多的时候要等最后一条查完，
  /// 期间已经确认在播的也不会往前排，看起来就是「排序没把已开播放到前面」。
  void _scheduleSort() {
    _sortDebounce?.cancel();
    _sortDebounce = Timer(const Duration(milliseconds: 600), () {
      // 收尾那一次由 _runStatusUpdate 的 finally 负责，这里只处理刷新途中
      if (_statusUpdate == null) return;
      filterData();
    });
  }

  /// 直播中优先 -> 同状态内置顶优先 -> 其余保持原有顺序。
  /// 旧实现是「置顶优先 -> 直播中」，一个置顶的离线频道会一直压在正在播的
  /// 上面，看着就像排序没生效；关注页要的是「谁在播谁靠前」，所以把直播状态
  /// 提到第一关键字，置顶只决定同一组里的先后。
  /// List.sort 本身不稳定，同状态的用户每次刷新都会自己乱跳，这里用原始下标兜底。
  List<FollowUser> _sortedFollowUsers(Iterable<FollowUser> users) {
    final indexed = users.toList().asMap().entries.toList();
    indexed.sort((a, b) {
      // 2=直播中，1=未开播，0=未知（还没查到）：未知跟未开播同一组，
      // 这样刷新途中已知的直播中往上浮，其余保持原位，不会来回跳。
      final aRank = a.value.liveStatus.value == 2 ? 0 : 1;
      final bRank = b.value.liveStatus.value == 2 ? 0 : 1;
      if (aRank != bRank) return aRank.compareTo(bRank);
      if (a.value.isPinned != b.value.isPinned) {
        return a.value.isPinned ? -1 : 1;
      }
      return a.key.compareTo(b.key);
    });
    return indexed.map((entry) => entry.value).toList();
  }

  void filterData() {
    followList.assignAll(_sortedFollowUsers(followList));
    liveList.assignAll(followList.where((x) => x.liveStatus.value == 2));
    notLiveList.assignAll(followList.where((x) => x.liveStatus.value == 1));
    _updatedListController.add(0);
  }

  void exportFile() async {
    if (followList.isEmpty) {
      SmartDialog.showToast("列表为空");
      return;
    }

    try {
      var status = await Utils.checkStorgePermission();
      if (!status) {
        SmartDialog.showToast("无权限");
        return;
      }

      var dir = "";
      if (Platform.isIOS) {
        dir = (await getApplicationDocumentsDirectory()).path;
      } else {
        dir = await FilePicker.platform.getDirectoryPath() ?? "";
      }

      if (dir.isEmpty) {
        return;
      }
      var jsonFile = File(
          '$dir/SimpleLive_${DateTime.now().millisecondsSinceEpoch ~/ 1000}.json');
      var jsonText = generateJson();
      await jsonFile.writeAsString(jsonText);
      SmartDialog.showToast("已导出关注列表");
    } catch (e) {
      Log.logPrint(e);
      SmartDialog.showToast("导出失败：$e");
    }
  }

  void inputFile() async {
    try {
      var status = await Utils.checkStorgePermission();
      if (!status) {
        SmartDialog.showToast("无权限");
        return;
      }
      var file = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json'],
      );
      if (file == null) {
        return;
      }
      var jsonFile = File(file.files.single.path!);
      await inputJson(await jsonFile.readAsString());
      SmartDialog.showToast("导入成功");
    } catch (e) {
      Log.logPrint(e);
      SmartDialog.showToast("导入失败:$e");
    } finally {
      loadData();
    }
  }

  void exportText() {
    if (followList.isEmpty) {
      SmartDialog.showToast("列表为空");
      return;
    }
    var content = generateJson();
    Get.dialog(
      AlertDialog(
        title: const Text("导出为文本"),
        content: TextField(
          controller: TextEditingController(text: content),
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
          ),
          minLines: 5,
          maxLines: 8,
        ),
        actions: [
          TextButton(
            onPressed: () {
              Get.back();
            },
            child: const Text("关闭"),
          ),
          TextButton(
            onPressed: () {
              Utils.copyToClipboard(content);
              Get.back();
            },
            child: const Text("复制"),
          ),
        ],
      ),
    );
  }

  void inputText() async {
    final TextEditingController textController = TextEditingController();
    await Get.dialog(
      AlertDialog(
        title: const Text("从文本导入"),
        content: TextField(
          controller: textController,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            hintText: "请输入内容",
          ),
          minLines: 5,
          maxLines: 8,
        ),
        actions: [
          TextButton(
            onPressed: () {
              Get.back();
            },
            child: const Text("关闭"),
          ),
          TextButton(
            onPressed: () async {
              var content = await Utils.getClipboard();
              if (content != null) {
                textController.text = content;
              }
            },
            child: const Text("粘贴"),
          ),
          TextButton(
            onPressed: () async {
              if (textController.text.isEmpty) {
                SmartDialog.showToast("内容为空");
                return;
              }
              try {
                await inputJson(textController.text);
                SmartDialog.showToast("导入成功");
                Get.back();
                loadData();
              } catch (e) {
                SmartDialog.showToast("导入失败，请检查内容是否正确");
              }
            },
            child: const Text("导入"),
          ),
        ],
      ),
    );
  }

  String generateJson() {
    var data = followList
        .map(
          (item) => {
            "siteId": item.siteId,
            "id": item.id,
            "roomId": item.roomId,
            "userName": item.userName,
            "face": item.face,
            "addTime": item.addTime.toString(),
            "tag": item.tag,
            "isPinned": item.isPinned,
            // 备注要跟着走，否则导出/导入文本或文件后再同步就丢了
            "note": item.note,
          },
        )
        .toList();
    return jsonEncode(data);
  }

  Future inputJson(String content) async {
    var data = jsonDecode(content);

    for (var item in data) {
      var follow = FollowUser.fromJson(item);
      
      if (follow.tag != "全部") {
        
        var tag = await DBService.instance.addFollowTag(follow.tag);
        
        tag.userId.addIf(!tag.userId.contains(follow.id), follow.id);
        await DBService.instance.updateFollowTag(tag);
      }
      await DBService.instance.addFollow(follow);
    }
  }

  @override
  void onClose() {
    _sortDebounce?.cancel();
    updateTimer?.cancel();
    subscription?.cancel();
    super.onClose();
  }
}
