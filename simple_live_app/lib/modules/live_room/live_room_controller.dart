import 'package:simple_live_shared/simple_live_shared.dart';
import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:media_kit/media_kit.dart';
import 'package:canvas_danmaku/canvas_danmaku.dart';
import 'package:share_plus/share_plus.dart';
import 'package:simple_live_app/app/app_style.dart';
import 'package:simple_live_app/app/constant.dart';
import 'package:simple_live_app/app/controller/app_settings_controller.dart';
import 'package:simple_live_app/app/log.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_app/app/utils.dart';
import 'package:simple_live_app/app/volume_boost.dart';
import 'package:simple_live_app/modules/live_room/player/player_controller.dart';
import 'package:simple_live_app/modules/settings/danmu_settings_page.dart';
import 'package:simple_live_app/services/db_service.dart';
import 'package:simple_live_app/services/follow_service.dart';
import 'package:simple_live_app/widgets/desktop_refresh_button.dart';
import 'package:simple_live_app/widgets/follow_user_item.dart';
import 'package:simple_live_core/simple_live_core.dart';
import 'package:url_launcher/url_launcher_string.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

class LiveRoomController extends PlayerController with WidgetsBindingObserver {
  final Site pSite;
  final String pRoomId;
  late LiveDanmaku liveDanmaku;
  LiveRoomController({
    required this.pSite,
    required this.pRoomId,
  }) {
    rxSite = pSite.obs;
    rxRoomId = pRoomId.obs;
    liveDanmaku = site.liveSite.getDanmaku();
    
    if (site.id == "douyin") {
      isVertical.value = true;
    }
  }

  late Rx<Site> rxSite;
  Site get site => rxSite.value;
  late Rx<String> rxRoomId;
  String get roomId => rxRoomId.value;

  Rx<LiveRoomDetail?> detail = Rx<LiveRoomDetail?>(null);
  var online = 0.obs;
  var followed = false.obs;

  /// 当前房间的关注备注（只读展示用；编辑走「更多」菜单里的编辑备注）
  var followNote = "".obs;
  var liveStatus = false.obs;
  RxList<LiveSuperChatMessage> superChats = RxList<LiveSuperChatMessage>();

  /// 滚动控制
  final ScrollController scrollController = ScrollController();

  /// 聊天信息
  RxList<LiveMessage> messages = RxList<LiveMessage>();

  /// 清晰度数据
  RxList<LivePlayQuality> qualites = RxList<LivePlayQuality>();

  /// 当前清晰度
  var currentQuality = -1;
  var currentQualityInfo = "".obs;

  /// 线路数据
  RxList<String> playUrls = RxList<String>();
  RxList<Map<String, dynamic>> vodPages = <Map<String, dynamic>>[].obs;
  var vodCurrentIndex = 0.obs;
  String currentReplayBvid = '';

  Map<String, String>? playHeaders;

  /// 当前线路
  var currentLineIndex = -1;
  var currentLineInfo = "".obs;

  /// 退出倒计时
  var countdown = 60.obs;

  Timer? autoExitTimer;

  /// 设置的自动关闭时间（分钟）
  var autoExitMinutes = 60.obs;

  ///是否延迟自动关闭
  var delayAutoExit = false.obs;

  /// 是否启用自动关闭
  var autoExitEnable = false.obs;

  /// 是否禁用自动滚动聊天栏
  /// - 当用户向上滚动聊天栏时，不再自动滚动
  var disableAutoScroll = false.obs;

  /// 是否处于后台
  var isBackground = false;

  /// 直播间加载失败
  var loadError = false.obs;

  /// 直播间加载代号：每次 loadData 自增。
  /// 切台后旧房间的请求可能晚到，代号对不上就整包丢弃，
  /// 否则旧房间的详情、清晰度、线路、弹幕会盖到新房间上（状态串台/双路弹幕）。
  int _roomToken = 0;

  /// 斗鱼档位补拉定时器：转码档位是后来才开的，进房只拿到一档时定时再拉
  LatentQualityWatcher? _qualityWatcher;

  Error? error;

  
  var liveDuration = "00:00:00".obs;
  Timer? _liveDurationTimer;

  @override
  void onInit() {
    WidgetsBinding.instance.addObserver(this);
    if (FollowService.instance.followList.isEmpty) {
      FollowService.instance.loadData();
    }
    initAutoExit();
    showDanmakuState.value = AppSettingsController.instance.danmuEnable.value;
    followed.value = DBService.instance.getFollowExist("${site.id}_$roomId");
    loadFollowNote();
    loadData();

    scrollController.addListener(scrollListener);

    // 静默卡死判定：mediaError 只在播放器报错/结束时触发，一直转圈不会回调
    _bufferingSubscription = player.stream.buffering.listen(_onBufferingChanged);
    // 真播判定：位置真的往前走了才算这一轮恢复成功
    _positionSubscription = player.stream.position.listen(_onPositionChanged);
    // 画面花屏分级处理：只认视频解码持续出错（不认 duplicated MOOV）
    _pictureLogSubscription = player.stream.log.listen(_onPlayerLog);

    super.onInit();
  }

  void scrollListener() {
    if (scrollController.position.userScrollDirection ==
        ScrollDirection.forward) {
      disableAutoScroll.value = true;
    }
  }

  /// 初始化自动关闭倒计时
  void initAutoExit() {
    if (AppSettingsController.instance.autoExitEnable.value) {
      autoExitEnable.value = true;
      autoExitMinutes.value =
          AppSettingsController.instance.autoExitDuration.value;
      setAutoExit();
    } else {
      autoExitMinutes.value =
          AppSettingsController.instance.roomAutoExitDuration.value;
    }
  }

  void setAutoExit() {
    if (!autoExitEnable.value) {
      autoExitTimer?.cancel();
      return;
    }
    autoExitTimer?.cancel();
    countdown.value = autoExitMinutes.value * 60;
    autoExitTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
      countdown.value -= 1;
      if (countdown.value <= 0) {
        timer = Timer(const Duration(seconds: 10), () async {
          await WakelockPlus.disable();
          exit(0);
        });
        autoExitTimer?.cancel();
        var delay = await Utils.showAlertDialog("定时关闭已到时,是否延迟关闭?",
            title: "延迟关闭", confirm: "延迟", cancel: "关闭", selectable: true);
        if (delay) {
          timer.cancel();
          delayAutoExit.value = true;
          showAutoExitSheet();
          setAutoExit();
        } else {
          delayAutoExit.value = false;
          await WakelockPlus.disable();
          exit(0);
        }
      }
    });
  }
  

  void refreshRoom() {
    
    superChats.clear();
    liveDanmaku.stop();

    loadData();
    _resumeDanmaku();
  }

  /// 恢复弹幕滚动/绘制帧。
  ///
  /// canvas_danmaku 只在 `paused` 时暂停、不会自己 resume，所以「切后台回来」
  /// 和「刷新/切房间」都必须由这里显式恢复；弹幕开关关着时不动它，否则会
  /// 把用户关掉的弹幕重新显示出来。
  void _resumeDanmaku() {
    if (showDanmakuState.value) {
      danmakuController?.resume();
    }
  }

  /// 聊天栏始终滚动到底部
  void chatScrollToBottom() {
    if (scrollController.hasClients) {
      
      if (disableAutoScroll.value) {
        return;
      }
      scrollController.jumpTo(scrollController.position.maxScrollExtent);
    }
  }

  /// 初始化弹幕接收事件
  void initDanmau() {
    liveDanmaku.onMessage = onWSMessage;
    liveDanmaku.onClose = onWSClose;
    liveDanmaku.onReady = onWSReady;
  }

  /// 接收到WebSocket信息
  void onWSMessage(LiveMessage msg) {
    if (msg.type == LiveMessageType.chat) {
      if (messages.length > 200 && !disableAutoScroll.value) {
        messages.removeAt(0);
      }

      
      for (var keyword in AppSettingsController.instance.shieldList) {
        Pattern? pattern;
        if (Utils.isRegexFormat(keyword)) {
          String removedSlash = Utils.removeRegexFormat(keyword);
          try {
            pattern = RegExp(removedSlash);
          } catch (e) {
            
            Log.d("关键词：$keyword 正则格式错误");
          }
        } else {
          pattern = keyword;
        }
        if (pattern != null && msg.message.contains(pattern)) {
          Log.d("关键词：$keyword\n已屏蔽消息内容：${msg.message}");
          return;
        }
      }

      messages.add(msg);

      WidgetsBinding.instance.addPostFrameCallback(
        (_) => chatScrollToBottom(),
      );
      if (!liveStatus.value || isBackground) {
        return;
      }

      addDanmaku([
        DanmakuContentItem(
          msg.message,
          color: Color.fromARGB(
            255,
            msg.color.r,
            msg.color.g,
            msg.color.b,
          ),
        ),
      ]);
    } else if (msg.type == LiveMessageType.online) {
      online.value = msg.data;
    } else if (msg.type == LiveMessageType.superChat) {
      superChats.add(msg.data);
    }
  }

  /// 添加一条系统消息
  void addSysMsg(String msg) {
    messages.add(
      LiveMessage(
        type: LiveMessageType.chat,
        userName: "LiveSysMessage",
        message: msg,
        color: LiveMessageColor.white,
      ),
    );
  }

  /// 接收到WebSocket关闭信息
  void onWSClose(String msg) {
    addSysMsg(msg);
  }

  /// WebSocket准备就绪
  void onWSReady() {
    addSysMsg("弹幕服务器连接正常");
  }

  /// 加载直播间信息
  void loadData() async {
    final token = ++_roomToken;
    // 整个流程都用开工这一刻的站点/房间号，避免中途切台后混用
    final loadSite = site;
    final loadRoomId = roomId;
    try {
      SmartDialog.showLoading(msg: "");
      loadError.value = false;
      error = null;
      update();
      addSysMsg("正在读取直播间信息");
      final loaded = await loadSite.liveSite.getRoomDetail(roomId: loadRoomId);
      if (token != _roomToken || isClosed) {
        return;
      }
      detail.value = loaded;

      if (loadSite.id == Constant.kDouyin) {
        
        
        
        if (detail.value!.roomId != loadRoomId) {
          var oldId = loadRoomId;
          rxRoomId.value = detail.value!.roomId;
          if (followed.value) {
            
            DBService.instance.deleteFollow("${site.id}_$oldId");
            DBService.instance.addFollow(
              FollowUser(
                id: "${site.id}_$roomId",
                roomId: roomId,
                siteId: site.id,
                userName: detail.value!.userName,
                face: detail.value!.userAvatar,
                addTime: DateTime.now(),
              ),
            );
          } else {
            followed.value =
                DBService.instance.getFollowExist("${site.id}_$roomId");
          }
        }
      }

      getSuperChatMessage();

      addHistory();
      
      followed.value = DBService.instance.getFollowExist("${site.id}_$roomId");
      loadFollowNote();
      online.value = detail.value!.online;
      liveStatus.value = detail.value!.status || detail.value!.isRecord;
      if (liveStatus.value) {
        getPlayQualites();
      }
      if (detail.value!.isRecord) {
        addSysMsg("当前主播未开播，正在轮播录像");
      }
      addSysMsg("开始连接弹幕服务器");
      initDanmau();
      liveDanmaku.start(detail.value?.danmakuData);
      startLiveDurationTimer(); 
    } catch (e) {
      Log.logPrint(e);
      if (token == _roomToken) {
        loadError.value = true;
        error = e as Error;
      }
    } finally {
      // 只有最新那一次加载才收遮罩：旧请求晚到时不能把新一轮的加载状态关掉
      if (token == _roomToken) {
        SmartDialog.dismiss(status: SmartStatus.loading);
      }
    }
  }

  /// 斗鱼 `-6 获得流信息出错` 后的重试间隔（双端同款）。
  ///
  /// 真机日志（12-23 09:13 手机端）：同一会话里 V1 成功 3 次（:11、:46、
  /// 09:14:02）、失败 4 次，失败与成功交错——`-6` 是服务端按时间片给的
  /// 瞬时拒绝，并不是房间/账号/密钥属性；core 每次 `-6` 会作废连接池与
  /// 密钥，下一次重试走新连接+新密钥。失败后等几秒再打可能过也可能还
  /// 不过（09:14:02 成功后 5s 又失败、15s 后又失败），所以前几拍密一点
  /// （3~8s）尽早撞上好时间片，后几拍拉长到 10~30s，全程约 3 分钟；
  /// 期间不弹错，用完才提示失败；换房/退房立即中止。
  static const List<Duration> _playQualitesRetryDelays = [
    Duration(seconds: 3),
    Duration(seconds: 4),
    Duration(seconds: 5),
    Duration(seconds: 6),
    Duration(seconds: 8),
    Duration(seconds: 10),
    Duration(seconds: 12),
    Duration(seconds: 15),
    Duration(seconds: 15),
    Duration(seconds: 20),
    Duration(seconds: 20),
    Duration(seconds: 25),
    Duration(seconds: 30),
  ];

  static bool _isPlayRateLimited(Object e) =>
      e.toString().contains("获得流信息");

  /// 初始化播放器
  void getPlayQualites() async {
    final token = _roomToken;
    final loadSite = site;
    qualites.clear();
    currentQuality = -1;

    List<LivePlayQuality>? playQualites;
    for (var attempt = 0; attempt <= _playQualitesRetryDelays.length; attempt++) {
      try {
        playQualites =
            await loadSite.liveSite.getPlayQualites(detail: detail.value!);
      } catch (e) {
        Log.logPrint(e);
        if (token != _roomToken || isClosed) {
          return;
        }
        if (!_isPlayRateLimited(e) ||
            attempt >= _playQualitesRetryDelays.length) {
          SmartDialog.showToast("无法读取播放清晰度");
          return;
        }
        final wait = _playQualitesRetryDelays[attempt];
        Log.w(
            "斗鱼取流被拒（获得流信息出错），${wait.inSeconds} 秒后重试（${attempt + 1}/${_playQualitesRetryDelays.length}）");
        await Future.delayed(wait);
        if (token != _roomToken || isClosed) {
          return;
        }
        continue;
      }
      if (token != _roomToken || isClosed) {
        return;
      }
      break;
    }

    if (playQualites == null || playQualites.isEmpty) {
      SmartDialog.showToast("无法读取播放清晰度");
      return;
    }
    qualites.value = playQualites;
      _watchLatentQualites();

      
      var lastQualityName = PlayerMemory.instance.lastQuality(site.id);
      Log.d("历史清晰度读取: $lastQualityName");
      
      int lastIdx = -1;
      if (lastQualityName.isNotEmpty) {
        lastIdx = playQualites.indexWhere((q) => q.quality == lastQualityName);
        if (lastIdx < 0) {
          lastIdx = playQualites.indexWhere((q) =>
              q.quality.contains(lastQualityName) ||
              lastQualityName.contains(q.quality));
        }
      }

      if (lastIdx >= 0) {
        Log.d("匹配到历史清晰度索引: $lastIdx");
        currentQuality = lastIdx;
        getPlayUrl();
        return;
      }

      var qualityLevel = await getQualityLevel();
      if (qualityLevel == 2) {
        
        currentQuality = 0;
      } else if (qualityLevel == 0) {
        
        currentQuality = playQualites.length - 1;
      } else {
        
        int middle = (playQualites.length / 2).floor();
        currentQuality = middle;
      }

      getPlayUrl();
  }

  /// 站点「档位会迟到」时的补拉：能力来自 core 的 LatentQualitySite，
  /// 间隔与次数由站点自己给（斗鱼 15 秒 × 4 次），这里只负责把新档位合进状态。
  void _watchLatentQualites() {
    _qualityWatcher?.stop();
    final liveSite = site.liveSite;
    if (liveSite is! LatentQualitySite) {
      return;
    }
    if (qualites.length > 1) {
      return;
    }
    final token = _roomToken;
    _qualityWatcher = LatentQualityWatcher(site: liveSite);
    _qualityWatcher!.start(
      isComplete: () => token != _roomToken || isClosed || qualites.length > 1,
      onTick: tryRefreshQualites,
    );
  }

  /// 主动再拉一次档位并合并进现有列表；打开清晰度面板前也会调一次
  Future<void> tryRefreshQualites() async {
    // 档位已经很全（>=3 档）就不用每次开面板都多等一次请求
    if (qualites.length > 2) {
      return;
    }
    final d = detail.value;
    final liveSite = site.liveSite;
    if (d == null || liveSite is! LatentQualitySite) {
      return;
    }
    final token = _roomToken;
    final playing = currentQuality >= 0 && currentQuality < qualites.length
        ? qualites[currentQuality].quality
        : "";
    try {
      final fresh = await liveSite
          .refreshQualites(detail: d)
          .timeout(const Duration(seconds: 4));
      if (token != _roomToken || isClosed) {
        return;
      }
      if (fresh.length <= qualites.length) {
        return;
      }
      qualites.value = fresh;
      final idx = qualites.indexWhere((q) => q.quality == playing);
      if (idx >= 0) {
        currentQuality = idx;
      }
      Log.d("档位补全：${fresh.map((e) => e.quality).join(" / ")}");
    } catch (_) {
      // 补拉失败不影响正在播的流
    }
  }

  Future<int> getQualityLevel() async {
    var qualityLevel = AppSettingsController.instance.qualityLevel.value;
    try {
      var connectivityResult = await (Connectivity().checkConnectivity());
      if (connectivityResult.first == ConnectivityResult.mobile) {
        qualityLevel =
            AppSettingsController.instance.qualityLevelCellular.value;
      }
    } catch (e) {
      Log.logPrint(e);
    }
    return qualityLevel;
  }

  /// 取线路阶段是否值得退避重试：和档位阶段同源的 `-6`（V1 被拒后 V0
  /// 一起失败，core 抛「未获取到任何可用线路」）。
  static bool _isPlayUrlRetryable(Object e) {
    final text = e.toString();
    return text.contains("获得流信息") || text.contains("未获取到任何可用线路");
  }

  void getPlayUrl() async {
    final token = _roomToken;
    final loadSite = site;
    playUrls.clear();
    // 换房：立即释放上一房间的本地代理与端口，避免在取流期间继续服务旧地址。
    unawaited(_closeDouyuProxy());
    currentQualityInfo.value = qualites[currentQuality].quality;
    currentLineInfo.value = "";
    currentLineIndex = -1;
    LivePlayUrl? playUrl;
    for (var attempt = 0; attempt <= _playQualitesRetryDelays.length; attempt++) {
      try {
        playUrl = await loadSite.liveSite
            .getPlayUrls(detail: detail.value!, quality: qualites[currentQuality]);
      } catch (e) {
        Log.d("拉取播放地址异常: $e");
        if (token != _roomToken || isClosed) {
          return;
        }
        if (!_isPlayUrlRetryable(e) ||
            attempt >= _playQualitesRetryDelays.length) {
          SmartDialog.showToast("获取播放地址失败，请尝试切换线路");
          return;
        }
        final wait = _playQualitesRetryDelays[attempt];
        Log.w(
            "斗鱼取线路被拒，${wait.inSeconds} 秒后重试（${attempt + 1}/${_playQualitesRetryDelays.length}）");
        await Future.delayed(wait);
        if (token != _roomToken || isClosed) {
          return;
        }
        continue;
      }
      if (token != _roomToken || isClosed) {
        return;
      }
      break;
    }
    if (playUrl == null || playUrl.urls.isEmpty) {
      SmartDialog.showToast("无法读取播放地址");
      return;
    }
    playUrls.value = playUrl.urls;
    playHeaders = playUrl.headers;
    _urlFetchedAt = DateTime.now();
    _failedLines.clear();
    _recoveryRounds = 0;
    // 恢复该站点上次使用的线路（两端各自记忆，互不影响）
    var lastLine = PlayerMemory.instance.lastLine(site.id);
    currentLineIndex = lastLine < playUrl.urls.length ? lastLine : 0;
    currentLineInfo.value = "线路${currentLineIndex + 1}";

    mediaErrorRetryCount = 0;
    _endRecoveries = 0;
    _resetStallState();
    _pictureStep = 0;
    _softwareDecoded = false;
    initPlaylist();
    _scheduleUrlRefresh();
  }

  /// [auto] 为 true 表示这是程序自己换的线路（断流、卡死、花屏恢复），
  /// 不是用户点的：不清失败记录、也不清零卡死恢复计数，否则会一直在
  /// 「卡住 → 换线路 → 计数归零 → 又卡住 → 再换」里转圈。
  void changePlayLine(int index, {bool auto = false}) {
    // 切线路：关闭旧代理；新线路是否重新接管由 initPlaylist 按资格判定。
    unawaited(_closeDouyuProxy());
    currentLineIndex = index;
    PlayerMemory.instance.setLastLine(site.id, index);
    // 用户主动选的线路，允许重试此前被判失败的同一线路
    if (!auto && index >= 0 && index < playUrls.length) {
      _failedLines.remove(_lineIdentity(playUrls[index]));
    }

    mediaErrorRetryCount = 0;
    _endRecoveries = 0;
    _resetStallState(keepRecoveries: auto);
    setPlayer();
    _scheduleUrlRefresh();
  }

  
  void playReplayItem(LivePlayQuality quality, {List<LivePlayQuality>? playlist}) {
    // 回放同样有多档（虎牙 1080P/720P/360P…）：整张档位表留在 qualites 里，
    // 「切换清晰度」才能在回放中生效；切档时传进来的 quality 本就来自 qualites，
    // 这时候再 clear 会把列表压成一条，等于又变回只能看一档。
    if (playlist != null && playlist.isNotEmpty) {
      qualites.assignAll(playlist);
    } else if (isVod.value && qualites.contains(quality)) {
      // 保留已有档位表
    } else {
      qualites.clear();
      qualites.add(quality);
    }
    final idx = qualites.indexOf(quality);
    currentQuality = idx >= 0 ? idx : 0;
    isVod.value = true;

    var qData = quality.data;
    if (qData["pages"] != null) {
      vodPages.assignAll((qData["pages"] as List).map((e) => Map<String, dynamic>.from(e)).toList());
    }
    if (qData["bvid"] != null) {
      currentReplayBvid = qData["bvid"].toString();
    }
    // 回放的 bilivideo 链接同样要 referer（+ 大会员档要 cookie），无 referer 直接 403。
    // 以前只有直播取流会写 playHeaders，从回放列表直接进 VOD 时这里是空的。
    if (qData["headers"] is Map) {
      playHeaders = (qData["headers"] as Map)
          .map((k, v) => MapEntry(k.toString(), v.toString()));
    }

    String url = qData["url"].toString();
    
    playUrls.clear();
    playUrls.add(url);

    currentLineIndex = 0;
    currentLineInfo.value = "默认线路";
    initPlaylist();

    _attachReplayAudio(quality.quality, qData);
  }

  /// DASH 档的音轨是独立一条 m4s，得让 mpv 用 audio-add 挂上去。
  ///
  /// 坑（实测）：bilivideo 对音轨也校验 Referer，裸请求直接 403；而 audio-add 是
  /// 「另开一个文件」，media_kit 在 on_load 里写的 http-header-fields 只作用于当前
  /// 那个视频文件，新开的音轨拿不到请求头 —— 表现就是画面 1080P 正常、音频轨为空。
  /// 所以必须在 audio-add 之前把 referrer / UA / cookie 重新写给 mpv 一遍。
  Future<void> _attachReplayAudio(String label, Map qData) async {
    var audioUrl = qData["audioUrl"]?.toString();
    if (audioUrl == null || audioUrl.isEmpty) return;
    if (player.platform is! NativePlayer) return;
    _lastVodAudioUrl = audioUrl;
    final pp = player.platform as NativePlayer;

    final headers = <String, String>{...?playHeaders};

    // 等主文件真正载入：mpv 在还没载入文件时执行 audio-add 会直接报错
    for (var i = 0; i < 60; i++) {
      if (_disposed) return;
      if (player.state.duration > Duration.zero) break;
      await Future.delayed(const Duration(milliseconds: 100));
    }
    if (_disposed) return;

    try {
      final referer = headers["referer"];
      if (referer != null && referer.isNotEmpty) {
        await pp.setProperty("referrer", referer);
      }
      final ua = headers["user-agent"];
      if (ua != null && ua.isNotEmpty) {
        await pp.setProperty("user-agent", ua);
      }
      final cookie = headers["cookie"] ?? "";
      if (cookie.isNotEmpty) {
        await pp.setProperty("http-header-fields", "Cookie: $cookie");
      }
    } catch (e) {
      Log.e("回放音轨请求头设置失败: $e", StackTrace.current);
    }

    // audio-add 成功但 mpv 内部 403 时不会有异常，所以用「有没有真的音轨」复核一次
    for (var attempt = 0; attempt < 2; attempt++) {
      if (_disposed) return;
      try {
        await pp.command(["audio-add", audioUrl, "select"]);
      } catch (e) {
        Log.e("合并音频失败: $e", StackTrace.current);
      }
      await Future.delayed(const Duration(milliseconds: 1200));
      if (_disposed) return;
      final hasAudio = player.state.tracks.audio
          .any((t) => t.id != "auto" && t.id != "no");
      if (hasAudio) {
        Log.d("DASH 分轨：$label 已挂上音频轨");
        return;
      }
      Log.w("DASH 分轨：$label 第 ${attempt + 1} 次挂载后仍无音轨，重试");
    }
  }

  Future<void> initPlaylist() async {
    currentLineInfo.value = "线路${currentLineIndex + 1}";
    errorMsg.value = "";

    var tunedUrls = <String>[];
    for (var url in playUrls) {
      var finalUrl = url;
      if (AppSettingsController.instance.playerForceHttps.value &&
          !finalUrl.contains("huya.com")) {
        finalUrl = finalUrl.replaceAll("http://", "https://");
      }
      tunedUrls.add(await _maybeRelay(finalUrl));
    }

    // 斗鱼 HTTP-FLV 临近过期续期：默认关闭。每次开流先释放上一代理，避免
    // 冷却/换线/不满足资格时残留端口与在途连接；满足条件再新建。
    await _closeDouyuProxy();
    var proxyIndex = currentLineIndex;
    if (proxyIndex < 0 || proxyIndex >= tunedUrls.length) {
      proxyIndex = 0;
    }
    String? proxyUri;
    if (!isVod.value &&
        _douyuProxyEligible(tunedUrls[proxyIndex])) {
      final candidate = tunedUrls[proxyIndex];
      proxyUri = await _douyuProxy.start(
        url: candidate,
        headers: playHeaders,
        expireSeconds: FlvUpstreamTarget.parseExpireSeconds(candidate),
        fallbackUrls:
            tunedUrls.where((u) => u != candidate).toList(growable: false),
      );
      if (proxyUri == null) {
        _enterDouyuProxyCooldown();
      }
    }

    final mediaList = <Media>[];
    for (var i = 0; i < tunedUrls.length; i++) {
      var url = tunedUrls[i];
      var headers = playHeaders;
      if (proxyUri != null && i == proxyIndex) {
        url = proxyUri;
        // 代理自行向上游携带原始请求头，播放器到本机的头无需再发。
        headers = const {};
      }
      mediaList.add(Media(url, httpHeaders: headers));
    }

    await prepareStream(mediaList.map((e) => e.uri).toList());
    _pictureGuard.opened();
    // 换地址了，上一条流的位置不再代表这一条的进度
    _resetProgressWatch();

    // 直播只把当前线路交给播放器。
    // 以前是把 playUrls 整表塞进 playlist：mpv 播到某条流 EOF（CDN 断流、
    // 地址过期都很常见）会自己跳到下一条，界面线路号一动不动，人看到的就是
    // 「莫名其妙一直在换线路」，而且这段切换根本不经过我们的代码。
    // 回放要留整表（分集靠 jump）。
    // open 失败不能让后面的监测全部落空：`setPlayer()` 是 fire-and-forget 的，
    // 这里抛出的异常没人接，等于这个流再没有任何计时器看着它，界面就只剩转圈。
    try {
      if (isVod.value) {
        await player.open(Playlist(mediaList));
      } else {
        var index = currentLineIndex;
        if (index < 0 || index >= mediaList.length) {
          index = 0;
          currentLineIndex = 0;
          currentLineInfo.value = "线路1";
        }
        await player.open(Playlist([mediaList[index]]));
      }
    } catch (e, s) {
      Log.e("打开播放地址失败: $e", s);
    }
    // 有的源从头到尾不进缓冲，等不到 buffering 事件，这里先挂上兜底计时：
    // 30 秒内位置一直不递进、但确实在播，就按稳定处理。
    if (!isVod.value) {
      _armStableTimerIfSettled();
      // 卡死监测不能只等 buffering 的状态变化事件，见两个函数里的说明
      _armStartupGuard();
      _armStallFromCurrentState();
      // 每次开流都重排一次续期/静默刷新：mediaError 一进来就先 cancel 掉了
      // 定时器，而它的重试路径（setPlayer）不经过 getPlayUrl，不在这里补就
      // 永远不会再安排下一次刷新
      _scheduleUrlRefresh();
    }
    _armCompatCheck(isVod.value ? "回放" : "直播");
  }

  /// 兼容模式（vo=mediacodec_embed）是否可能生效
  bool get _inCompatMode =>
      !AppSettingsController.instance.customPlayerOutput.value &&
      AppSettingsController.instance.playerCompatMode.value &&
      !compatUnavailable;

  /// 兼容模式的黑屏保险。
  ///
  /// 主因（Surface 建得太晚）已经在 prepareCompatSurface 里拆掉；这里再留一道
  /// 保险：embed 通道要么整条链路成立，要么静默失败——mpv 只抛一句
  /// "Could not open codec"，而 mediaError 里这句历来是被忽略的。所以开流后
  /// 主动查视频参数，仍拿不到就地切回普通渲染，绝不停在黑屏上。
  void _armCompatCheck(String scene) {
    _compatCheckTimer?.cancel();
    _compatChecks = 0;
    if (!_inCompatMode || _disposed) {
      return;
    }
    _compatCheckTimer =
        Timer(const Duration(seconds: 6), () => _checkCompatPicture(scene));
  }

  Future<void> _checkCompatPicture(String scene) async {
    if (_disposed || !_inCompatMode) {
      return;
    }
    final width = player.state.width ?? 0;
    final height = player.state.height ?? 0;
    if (width > 0 && height > 0) {
      return;
    }
    // 音频都没起来说明可能只是加载慢（HLS 首包、跨境线路），再看一轮
    final hasAudio =
        (player.state.audioBitrate ?? 0) > 0 || player.state.playing;
    if (!hasAudio && _compatChecks < 2) {
      _compatChecks++;
      _compatCheckTimer = Timer(
          const Duration(seconds: 6), () => _checkCompatPicture(scene));
      return;
    }
    await _recoverFromCompatMode(
        "$scene：6 秒后仍无视频参数（w=$width h=$height，音频${hasAudio ? "在播" : "未起"}）");
  }

  /// 兼容模式没出画面时的兜底：就地换回 vo=gpu + mediacodec-copy。
  ///
  /// 只改属性不重开没有用：mpv 的 VO 与解码器只在下一次开流时重建，所以先
  /// 就地在当前位置 seek 一下触发重建（不重取流、不重开音轨，画面最多黑一下，
  /// 不会跳回起点）。4 秒还出不来画面，才退回「重开当前流」这条重手段。
  Future<void> _recoverFromCompatMode(String why) async {
    if (_disposed || compatUnavailable) {
      return;
    }
    compatUnavailable = true;
    _compatCheckTimer?.cancel();
    Log.w("兼容模式未出画面（$why），就地切回普通渲染");
    try {
      final pp = player.platform;
      if (pp is NativePlayer) {
        await pp.setProperty(
          'hwdec',
          AppSettingsController.instance.hardwareDecode.value
              ? 'mediacodec-copy'
              : 'no',
        );
        await pp.setProperty('vo', 'gpu');
        await pp.setProperty('vid', 'auto');
        await player.seek(player.state.position);
      }
    } catch (e) {
      Log.e("切回普通渲染失败: $e", StackTrace.current);
    }
    for (var i = 0; i < 40; i++) {
      if (_disposed) {
        return;
      }
      if ((player.state.width ?? 0) > 0) {
        Log.d("兼容模式已就地切回普通渲染，画面恢复");
        return;
      }
      await Future.delayed(const Duration(milliseconds: 100));
    }
    Log.w("就地切回仍无画面，重开当前流");
    SmartDialog.showToast("这台机型不支持兼容模式，已切回普通渲染");
    mediaErrorRetryCount = 0;
    if (isVod.value) {
      if (playUrls.isEmpty) {
        return;
      }
      final media = Media(playUrls.first, httpHeaders: playHeaders);
      await player.open(Playlist([media]));
      final audio = _lastVodAudioUrl;
      if (audio.isNotEmpty) {
        await _attachReplayAudio("重开", {"audioUrl": audio});
      }
      return;
    }
    await initPlaylist();
  }

  
  Future<void> changeVodPage(int index) async {
    if (!isVod.value || index < 0 || index >= vodPages.length) return;
    if (vodCurrentIndex.value == index) return;
    
    var targetCid = vodPages[index]["cid"].toString();

    
    if (targetCid.startsWith("durl_")) {
      vodCurrentIndex.value = index;
      await player.jump(index);
      return;
    }

    errorMsg.value = "正在加载第 ${index + 1} 集...";
    SmartDialog.showLoading(msg: "正在加载选集...");
    
    try {
      
      if (site.liveSite is BiliBiliSite) {
        // 选集也按「DASH 最高档 + 独立音轨」取，否则切一集就从 1080P 掉回 720P
        var stream = await (site.liveSite as BiliBiliSite)
            .getReplayStreamByCid(currentReplayBvid, targetCid);
        var url = stream?["url"]?.toString() ?? "";
        
        SmartDialog.dismiss(status: SmartStatus.loading);
        if (url.isNotEmpty) {
          if (stream!["headers"] is Map) {
            playHeaders = (stream["headers"] as Map)
                .map((k, v) => MapEntry(k.toString(), v.toString()));
          }
          playUrls.clear();
          playUrls.add(url);
          currentLineIndex = 0;
          vodCurrentIndex.value = index;
          
          final media = Media(url, httpHeaders: playHeaders);
          await player.open(Playlist([media]));
          _attachReplayAudio("第 ${index + 1} 集", stream);
          errorMsg.value = "";
        } else {
          SmartDialog.showToast("获取播放地址失败");
          errorMsg.value = "获取播放地址失败";
        }
      } else {
        SmartDialog.dismiss(status: SmartStatus.loading);
        SmartDialog.showToast("非B站平台，暂不支持选集");
      }
    } catch (e) {
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast("加载失败: $e");
      errorMsg.value = "加载失败";
    }
  }

  void setPlayer() async {
    currentLineInfo.value = "线路${currentLineIndex + 1}";
    errorMsg.value = "";

    // 直播的播放列表里只有当前这一条地址（见 initPlaylist），切线路只能重开，
    // jump 到不存在的下标会让播放器直接停在空列表上。回放是整表，照旧 jump。
    if (!isVod.value) {
      await initPlaylist();
      return;
    }
    await player.jump(currentLineIndex);
  }

  @override
  void mediaEnd() async {
    // 不调用基类 mediaEnd：它会把「播放结束」转成 mediaError 并硬重建渲染器、
    // 重开旧 playlist。对虎牙这种地址 5 分钟就过期的源，重开旧地址必然 403，
    // 只会在「重建 → 失败 → 重建」里打转，还会把房间刷成未开播。
    WakelockPlus.disable();
    // 主动换源会先关掉旧流，这一次「播放结束」是预期内的，不能当成主播下播
    if (_refreshingPlayUrl ||
        (_lastUrlRefreshAt != null &&
            DateTime.now().difference(_lastUrlRefreshAt!) <
                const Duration(seconds: 5))) {
      Log.d("播放结束来自主动换源，忽略");
      return;
    }
    _cancelUrlRefresh();

    // 回放 / 录像：播完就是播完
    if (isVod.value) {
      if (mediaErrorRetryCount < 2) {
        Log.d("回放结束，尝试第${mediaErrorRetryCount + 1}次刷新");
        if (mediaErrorRetryCount == 1) {
          await Future.delayed(const Duration(seconds: 1));
        }
        mediaErrorRetryCount += 1;
        setPlayer();
        return;
      }
      liveStatus.value = false;
      return;
    }

    // 直播里播放器「自然结束」绝大多数是 CDN 断流 / 地址过期，不是主播下播。
    // 旧逻辑走到最后一条线路就把 liveStatus 置 false，房间会瞬间变成「未开播」，
    // 而主播其实还在播——这就是「播着播着停掉、显示未开播」的来源。
    //
    // 地址已经过了服务端有效期时，重开这条线路必然 403（虎牙实测三条 CDN
    // 全 403），这一步纯属空转：直接重新取流，少一次黑屏。
    if (_currentUrlExpired) {
      Log.d("当前线路地址已过期，跳过重试直接重新取流");
      mediaErrorRetryCount = 0;
      if (await _refreshPlayUrlAndResume()) {
        return;
      }
    }
    if (mediaErrorRetryCount < 1) {
      mediaErrorRetryCount += 1;
      // 虎牙：CDN 会主动掐长连接，而旧签名往往随连接一起作废，重开旧地址
      // 只会 403 一次再被记成坏线路。所以先换新签名、留在本线路。
      if (_claimBreakRefresh() && await _refreshPlayUrlAndResume()) {
        Log.d("播放中断，已用新签名在同一条线路上恢复");
        return;
      }
      Log.d("播放中断，重开当前线路");
      await initPlaylist();
      _scheduleUrlRefresh();
      return;
    }
    // 换线路前先把这条记成失败，并按「未失败且未过期」挑下一条。
    // 原来是简单的 +1：虎牙地址过期后整批都是断流地址，就会 1→2→3→1 绕圈，
    // 人在外面看到的正是「不停地换线路」。
    var broken = currentLineIndex.clamp(0, playUrls.length - 1);
    _failedLines.add(_lineIdentity(playUrls[broken]));
    var next = _pickNextLine(from: broken);
    if (next >= 0) {
      Log.d("播放中断，切换到线路${next + 1}");
      changePlayLine(next, auto: true);
      return;
    }
    // 最后一条线路也结束了：先重新取流续播，取流失败再去问房间状态
    _endRecoveries++;
    mediaErrorRetryCount = 0;
    if (_endRecoveries <= 5) {
      Log.d("播放结束疑似断流，重新取流（第$_endRecoveries次）");
      await Future.delayed(
          Duration(milliseconds: _endRecoveries == 1 ? 400 : 1200));
      if (await _refreshPlayUrlAndResume()) {
        return;
      }
    }
    // 只有房间状态明确「已下播」才显示未开播；查不到就保留播放器并提示重连
    final stillLive = await _probeLiveStatus();
    if (stillLive == false) {
      Log.d("播放结束，房间已下播");
      liveStatus.value = false;
      return;
    }
    Log.d("播放结束但房间未确认下播(stillLive=$stillLive)，不置未开播");
    errorMsg.value = "直播流中断，点刷新可重连";
    SmartDialog.showToast("直播流中断，正在重连");
  }

  int mediaErrorRetryCount = 0;

  // ---- 静默卡死判定（缓冲超时 + 慢网宽限）----
  StreamSubscription<bool>? _bufferingSubscription;

  // ---- 真播判定（位置递进，而不是 playing 事件）----
  // media_kit 在还没解出画面时就会先发 playing=true，甚至先把 position 报成 0。
  // 只认 playing 会把「停在首帧的假播放」当成功：重试预算被清零、卡死计数被清零，
  // 下一轮失败又从零开始算，于是线路一条条换下去却始终起不来。
  StreamSubscription<Duration>? _positionSubscription;
  final PlaybackProgressWatch _progressWatch = PlaybackProgressWatch();
  Timer? _settleFallbackTimer;
  Timer? _stallCreditTimer;
  // ---- B 站 HLS 本机中转（分段并行下载，避免过期被跳过）----
  DateTime? _relayRestartAt;

  /// B 站 HLS 直播走本机中转：判断与登记在 shared 的 BiliHlsRelay 里，
  /// 「初始化分段变了要重开」的节流仍在本端（两端重开时机不同）
  Future<String> _maybeRelay(String url) {
    return BiliHlsRelay.maybeRegister(
      url: url,
      isVod: isVod.value,
      isBiliBili: site.id == Constant.kBiliBili,
      headers: playHeaders,
      onRestart: _onRelayRestart,
    );
  }

  /// 中转发现初始化分段换了（主播重新推流）：必须重新打开，
  /// 否则 ffmpeg 会忽略新的初始化分段、按旧参数一直解码（表现为一直花屏）
  void _onRelayRestart() {
    if (_disposed || isVod.value || playUrls.isEmpty) {
      return;
    }
    var now = DateTime.now();
    var last = _relayRestartAt;
    if (last != null && now.difference(last) < const Duration(seconds: 8)) {
      return;
    }
    _relayRestartAt = now;
    Log.d("HLS 中转：初始化分段变化，重新打开");
    _resetStallState();
    initPlaylist();
  }

  // ---- 画面花屏分级处理 ----
  StreamSubscription<PlayerLog>? _pictureLogSubscription;
  final PictureGuard _pictureGuard = PictureGuard();
  int _pictureStep = 0;
  DateTime? _pictureLastFix;
  bool _softwareDecoded = false;

  void _onPlayerLog(PlayerLog e) {
    if (_disposed || isVod.value || playUrls.isEmpty) {
      return;
    }
    if (_pictureGuard.onLog(e.prefix, e.level, e.text) != PictureFault.corrupt) {
      return;
    }
    _fixPicture();
  }

  /// 花屏按级处理：重新拉流 → 换线路 → 软件解码 → 放弃。三分钟内没有再次触发就从头开始
  Future<void> _fixPicture() async {
    if (_disposed || isVod.value || playUrls.isEmpty) {
      return;
    }
    var now = DateTime.now();
    var last = _pictureLastFix;
    if (last != null && now.difference(last) > const Duration(minutes: 3)) {
      _pictureStep = 0;
    }
    _pictureLastFix = now;
    _pictureStep++;
    var line = currentLineIndex < 0 ? 0 : currentLineIndex;
    var fix = PictureGuard.fixFor(
      _pictureStep,
      canSoftware: !_softwareDecoded,
      lineCount: playUrls.length,
    );
    switch (fix) {
      case PictureFix.reopen:
        Log.d("画面花屏：重新拉流");
        _resetStallState();
        initPlaylist();
      case PictureFix.nextLine:
        var next = (line + 1) % playUrls.length;
        Log.d("画面花屏：换到线路${next + 1}");
        changePlayLine(next, auto: true);
      case PictureFix.software:
        if (AppSettingsController.instance.playerCompatMode.value) {
          // 兼容模式是 vo=mediacodec_embed，只认非 copy 的 mediacodec，
          // 写 hwdec=no 只会黑屏；软解只能退出兼容模式后再用
          Log.w("兼容模式下不切软件解码（embed 通道只认 mediacodec）");
          SmartDialog.showToast("兼容模式不支持软解，画面仍异常请先关闭兼容模式");
          return;
        }
        _softwareDecoded = true;
        SmartDialog.showToast("画面持续花屏，已改用软件解码");
        try {
          if (player.platform is NativePlayer) {
            await (player.platform as NativePlayer).setProperty('hwdec', 'no');
          }
        } catch (e) {
          Log.logPrint("切换软件解码失败：$e");
        }
        _resetStallState();
        initPlaylist();
      case PictureFix.giveUp:
        var previous = PictureGuard.fixFor(
          _pictureStep - 1,
          canSoftware: !_softwareDecoded,
          lineCount: playUrls.length,
        );
        if (previous != PictureFix.giveUp) {
          SmartDialog.showToast(
              "画面一直花屏，重新拉流、换线路、软件解码都无效，可能是直播源本身的问题");
        }
    }
  }

  Timer? _stallTimer;
  Timer? _stableTimer;
  DateTime? _bufferingSince;
  int _stallRecoveries = 0;

  /// 起播守卫（见 [_armStartupGuard]）：从 open 时刻起算的兜底计时
  Timer? _startupGuardTimer;

  /// 位置真的往前走了才算「这一轮播起来了」。
  ///
  /// 只认 playing 会漏掉一类源：解码器打开、playing=true、但画面停在首帧不动，
  /// 既不报错也不进 buffering。这种假播放会让稳定计时器照常跑完、把重试预算清零，
  /// 于是「换线 → 假播放 → 预算清零 → 再失败 → 再换线」可以无限循环，
  /// 界面上就是线路号一直在跳、画面始终不活。
  ///
  /// 判定口径：位置递增 0～3 秒视为真播；位置回退（重开/换源）或跨度超过 3 秒
  /// （seek、时间轴重置）只更新基准，不算进度。
  void _onPositionChanged(Duration position) {
    if (_disposed || isVod.value) {
      return;
    }
    if (!_progressWatch.feed(position)) {
      return;
    }
    // 刚确认这一轮真的在走：允许「稳定一段时间后清零失败计数」
    if (player.state.playing && !player.state.buffering) {
      _armStableTimer();
    }
  }

  /// 每次 open 新地址前重置判定，避免上一条流的位置被当成新流的进度
  void _resetProgressWatch() {
    _progressWatch.reset();
    _settleFallbackTimer?.cancel();
    _settleFallbackTimer = null;
  }

  void _onBufferingChanged(bool buffering) {
    if (_disposed || isVod.value) {
      return;
    }
    if (!buffering) {
      _stallTimer?.cancel();
      _stallTimer = null;
      _bufferingSince = null;
      if (player.state.playing) {
        // 缓冲结束并持续在播，就把这次卡死用掉的恢复次数还回来
        _armStallCreditTimer();
        _armStableTimerIfSettled();
      }
      return;
    }
    // 用户主动暂停时的缓冲不算卡死
    if (!player.state.playing) {
      return;
    }
    // 又开始缓冲了：position 判定作废，等这次真正播起来再说
    _settleFallbackTimer?.cancel();
    _settleFallbackTimer = null;
    _stallCreditTimer?.cancel();
    _stallCreditTimer = null;
    _bufferingSince ??= DateTime.now();
    _armStallTimer(PlaybackStallPolicy.stallTimeout, _bufferingSince!);
  }

  /// 稳定计时器的启动闸门。
  ///
  /// 正常情况要看到位置递进；但有少数源（部分 HLS 切片、某些壳播放器）直播态
  /// position 一直是 0，永远等不到递进。所以再留一条兜底，但只对「从来没报过
  /// 位置」的源生效：一旦见过位置变化又停住，那是假播放/真卡死，不能放过。
  void _armStableTimerIfSettled() {
    if (_progressWatch.confirmed) {
      _settleFallbackTimer?.cancel();
      _settleFallbackTimer = null;
      _armStableTimer();
      return;
    }
    if (_progressWatch.everAdvanced) {
      // 源在报位置却不动：等它真的动起来，不要兜底放行
      _settleFallbackTimer?.cancel();
      _settleFallbackTimer = null;
      return;
    }
    if (_settleFallbackTimer != null) {
      return;
    }
    _settleFallbackTimer = Timer(const Duration(seconds: 30), () {
      _settleFallbackTimer = null;
      if (_disposed || isVod.value) {
        return;
      }
      if (_progressWatch.confirmed || _progressWatch.everAdvanced) {
        return;
      }
      if (!player.state.playing || player.state.buffering) {
        return;
      }
      Log.d("30 秒内从未收到位置变化，按稳定处理（该源不报 position）");
      _armStableTimer();
    });
  }

  void _armStallTimer(Duration timeout, DateTime since) {
    _stallTimer?.cancel();
    _stallTimer = Timer(timeout, () async {
      if (_disposed) {
        return;
      }
      if (!(player.state.buffering && player.state.playing)) {
        return;
      }
      final speed = await _cacheSpeed();
      final waited = DateTime.now().difference(since);
      if (PlaybackStallPolicy.keepWaiting(speed, waited)) {
        // 数据还在进来，只是慢：重连会丢掉已缓冲内容，继续等
        Log.d("缓冲中但仍有数据(${speed?.toStringAsFixed(0)}B/s)，"
            "再等 ${PlaybackStallPolicy.slowNetworkStep.inSeconds}s");
        _armStallTimer(PlaybackStallPolicy.slowNetworkStep, since);
        return;
      }
      _recoverFromStall(speed);
    });
  }

  /// 换地址后按「当前状态」补挂卡死计时。
  ///
  /// 自动换线路是从「正在转圈」发起的：buffering 一直是 true，换流之后没有
  /// false→true 的边沿，`_onBufferingChanged` 根本不会再触发一次。而
  /// [changePlayLine] 会先把旧计时器清掉，于是换完线路再没有任何人在看这个
  /// 流——界面就无限转圈，且永远等不到第一次自救。手动换线路通常从稳定态
  /// 发起，边沿是存在的，所以这个问题只在自动换线时出现。
  void _armStallFromCurrentState() {
    if (_disposed || isVod.value) {
      return;
    }
    if (_bufferingSince != null || _stallTimer != null) {
      return;
    }
    if (!player.state.buffering) {
      return;
    }
    _bufferingSince = DateTime.now();
    _armStallTimer(PlaybackStallPolicy.stallTimeout, _bufferingSince!);
  }

  /// 起播守卫：换地址后无条件计时一次。
  ///
  /// 上面那条补挂依赖 buffering 恰好为 true；还有一种更隐蔽的卡法——播放器
  /// 既没进缓冲、也没出画面（mpv 卡在建连/解封装，状态位一个都不动），
  /// 任何事件都不会来。这里从 open 时刻起算，到期仍「没进度、没画面、
  /// 也没被用户暂停」就按卡死处理，保证最多等一个阈值必定自救一次。
  void _armStartupGuard() {
    _startupGuardTimer?.cancel();
    _startupGuardTimer = Timer(_startupGuardTimeout, () {
      _startupGuardTimer = null;
      if (_disposed || isVod.value) {
        return;
      }
      final tripped = PlaybackStallPolicy.startupGuardTripped(
        everAdvanced: _progressWatch.everAdvanced,
        hasPicture: _hasPicture,
        playing: player.state.playing,
      );
      if (!tripped) {
        return;
      }
      // H.265 档不必走「重试→换线→重新取流」那一圈：这类档的封装 ffmpeg
      // 就解不出来，换多少条线路都一样，直接退到能播的档
      if (_isHevcQuality && _tryFallbackFromHevc()) {
        return;
      }
      Log.d("起播 ${_startupGuardTimeout.inSeconds} 秒仍无进度无画面，按卡死处理");
      _recoverFromStall(null);
    });
  }

  /// H.265 档给更短的起播耐心：这类档起不来是确定性的，等满 20 秒只是让
  /// 人多看一圈转圈
  Duration get _startupGuardTimeout => _isHevcQuality
      ? const Duration(seconds: 8)
      : PlaybackStallPolicy.stallTimeout;

  /// 当前档是不是虎牙的 H.265 档
  bool get _isHevcQuality {
    if (site.id != Constant.kHuya || isVod.value) {
      return false;
    }
    if (currentQuality < 0 || currentQuality >= qualites.length) {
      return false;
    }
    return _codecTypeOf(qualites[currentQuality]) == 1;
  }

  bool get _hasPicture =>
      (player.state.width ?? 0) > 0 && (player.state.height ?? 0) > 0;

  Future<double?> _cacheSpeed() async {
    final platform = player.platform;
    if (platform is NativePlayer) {
      try {
        final raw = await platform.getProperty('cache-speed');
        return double.tryParse(raw.trim());
      } catch (_) {}
    }
    return null;
  }

  void _recoverFromStall(double? speed) {
    if (_stallRecoveries >= PlaybackStallPolicy.maxRecoveriesPerPlaylist) {
      // 以前这里只写日志，界面上就是无限转圈、什么都不说
      Log.d("卡死自动恢复已达上限，等待用户手动刷新");
      if (errorMsg.value.isEmpty) {
        errorMsg.value = "直播流一直加载不出来，请手动刷新或切换线路";
        SmartDialog.showToast("直播流一直加载不出来，请刷新或切换线路");
      }
      return;
    }
    _stallRecoveries++;
    Log.d("播放卡住超过阈值，开始恢复(第$_stallRecoveries次, "
        "speed=${speed?.toStringAsFixed(0) ?? "-"})");
    _bufferingSince = DateTime.now();
    // 复用现有的错误恢复链路：同线路重试 → 换未失败线路 → 重新取流
    mediaError("播放卡住太久");
    _stallTimer?.cancel();
    _armStallTimer(PlaybackStallPolicy.stallTimeout, _bufferingSince!);
  }

  void _armStableTimer() {
    _stableTimer?.cancel();
    _stableTimer = Timer(PlaybackStallPolicy.stableDuration, () {
      mediaErrorRetryCount = 0;
    });
  }

  /// 卡死恢复次数的归还通道。
  ///
  /// 这一步**不能**绑在「位置递进」上：转圈本身就意味着位置不动，
  /// 拿它当条件会让转圈场景永远还不回次数，用完 3 次就彻底躺平，
  /// 表现就是一直转圈、也不再自救。所以只要求「非缓冲 + 在播」持续一段时间。
  void _armStallCreditTimer() {
    _stallCreditTimer?.cancel();
    _stallCreditTimer = Timer(PlaybackStallPolicy.stableDuration, () {
      _stallRecoveries = 0;
    });
  }

  void _resetStallState({bool keepRecoveries = false}) {
    _stallTimer?.cancel();
    _stallTimer = null;
    _startupGuardTimer?.cancel();
    _startupGuardTimer = null;
    _stableTimer?.cancel();
    _stableTimer = null;
    _bufferingSince = null;
    _settleFallbackTimer?.cancel();
    _settleFallbackTimer = null;
    _stallCreditTimer?.cancel();
    _stallCreditTimer = null;
    if (!keepRecoveries) {
      _stallRecoveries = 0;
    }
  }

  /// 最近一次成功取到播放地址的时间（按 URL 里的 expire 安排主动续期）
  DateTime? _urlFetchedAt;

  /// 主动续期定时器
  Timer? _urlRefreshTimer;

  /// 本轮取流中已被证实失效的线路标识，避免在坏线路上来回打转
  final Set<String> _failedLines = <String>{};

  /// 斗鱼 HTTP-FLV 临近过期无缝代理（默认关闭，见设置项）。
  /// 主动续期仍由 [_scheduleUrlRefresh] 驱动，代理只负责关键帧边界交接。
  late final DouyuFlvProxySession _douyuProxy = DouyuFlvProxySession(
    resolveNextTarget: () => _resolveDouyuRenewal(),
    onTargetSwitched: (target) => _onDouyuTargetSwitched(target),
  );

  /// 代理启动/首包/续期失败后的直连冷却截止时间，避免短时间反复重建代理。
  DateTime? _douyuProxyCooldownUntil;

  /// 重新取流的轮次，防止无限循环
  int _recoveryRounds = 0;

  /// 是否正在重新取流（避免续期定时器与 mediaError 并发取流）
  bool _refreshingPlayUrl = false;

  /// 上一次成功换源的时间：换源瞬间旧流会报一次「播放结束」，要放过
  DateTime? _lastUrlRefreshAt;

  /// 上次「断流即重取」的时刻，见 [_claimBreakRefresh]
  DateTime? _breakRefreshAt;

  /// 「播放结束但房间仍在播」的连续重连次数
  int _endRecoveries = 0;

  bool _disposed = false;

  /// 兼容模式黑屏守卫（见 _armCompatCheck）
  Timer? _compatCheckTimer;
  int _compatChecks = 0;

  /// 当前回放挂过的音轨地址：兼容模式救回重开时要重新挂一次
  String _lastVodAudioUrl = "";

  /// 线路标识：只取 host + path（规则见 [LiveLinePicker]）。
  String _lineIdentity(String url) => LiveLinePicker.identity(url);

  /// 从 [from] 往后挑一条「这一轮还没失败过、也没过期」的线路。
  /// 返回 -1 表示当前画质已经没有可换的线路（该重新取流了）。
  /// 断流（mediaEnd）和解码/网络错误（mediaError）共用同一套判断，
  /// 避免一边记失败、另一边按 +1 顺序绕圈。
  int _pickNextLine({required int from}) {
    return LiveLinePicker.pick(
      urls: playUrls,
      failed: _failedLines,
      from: from,
      siteId: site.id,
      fetchedAt: _urlFetchedAt ?? DateTime.now(),
    );
  }

  /// 按当前线路 URL 的 expire 时间，安排到期前主动续期。
  /// 未知格式（拿不到有效期）不猜，交给 mediaError 的故障恢复处理。
  void _scheduleUrlRefresh() {
    _urlRefreshTimer?.cancel();
    _urlRefreshTimer = null;
    if (_disposed || isVod.value || playUrls.isEmpty || currentLineIndex < 0) {
      return;
    }
    var index = currentLineIndex.clamp(0, playUrls.length - 1);
    var fetchedAt = _urlFetchedAt ?? DateTime.now();
    var expiresAt = LiveStreamExpiry.expiresAt(
      playUrls[index],
      siteId: site.id,
      fetchedAt: fetchedAt,
    );
    if (expiresAt == null) {
      return;
    }
    var lifetime = expiresAt.difference(fetchedAt);
    // 已过期或参数损坏的交给真实故障恢复，不构造「每 20 秒换源」的死循环
    if (lifetime <= Duration.zero) {
      Log.d("直播地址期限已过，不安排周期性换源");
      return;
    }
    // 虎牙 flv 地址的 wsTime 严格等于签发时刻 + 300 秒，过期后新连接一律 403
    // （实测 AL / HS / TX 三条 CDN 全部 403，没有宽限）。但已经建立的连接常常
    // 能撑过这个点（实测 261s / 300s 才被服务端关闭），主动重开反而会把正在
    // 播的流打断。所以这里只静默换掉地址池：不动当前连接，等它被 CDN 关掉或
    // 用户换线时，用的就是新鲜地址。
    if (site.id == Constant.kHuya) {
      var kunLead = Duration(seconds: (lifetime.inSeconds ~/ 3).clamp(30, 120));
      var kunDelay = expiresAt.subtract(kunLead).difference(DateTime.now());
      if (kunDelay <= Duration.zero) {
        return;
      }
      Log.d("安排 ${kunDelay.inSeconds} 秒后静默刷新虎牙地址池");
      _urlRefreshTimer = Timer(kunDelay, () {
        if (_disposed || isVod.value) {
          return;
        }
        Log.d("虎牙地址池静默刷新触发");
        _silentRefreshPool();
      });
      return;
    }
    var lead = Duration(seconds: (lifetime.inSeconds ~/ 2).clamp(30, 300));
    var delay = expiresAt.subtract(lead).difference(DateTime.now());
    if (delay <= Duration.zero) {
      return;
    }
    Log.d("安排 ${delay.inSeconds} 秒后主动续期，平台=${site.id}，线路${index + 1}");
    _urlRefreshTimer = Timer(delay, () async {
      if (_disposed || isVod.value) {
        return;
      }
      Log.d("主动续期触发");
      if (_douyuProxy.isActive) {
        // 代理激活时只把新目标推给代理做关键帧交接；仅在代理失效时降级直连，
        // 取流失败（null）保留代理，不重复取流、不原地补枪。
        final handled = await _renewDouyuProxy();
        if (handled == false) {
          await _refreshPlayUrlAndResume();
        }
      } else {
        _refreshPlayUrlAndResume();
      }
    });
  }

  void _cancelUrlRefresh() {
    _urlRefreshTimer?.cancel();
    _urlRefreshTimer = null;
  }

  /// 当前线路地址是否已过服务端有效期。
  /// 过期地址重试必然 403，重试和换线都是空转，应该直接重新取流。
  bool get _currentUrlExpired {
    if (playUrls.isEmpty || currentLineIndex < 0) {
      return false;
    }
    var index = currentLineIndex.clamp(0, playUrls.length - 1);
    var expiresAt = LiveStreamExpiry.expiresAt(
      playUrls[index],
      siteId: site.id,
      fetchedAt: _urlFetchedAt ?? DateTime.now(),
    );
    return expiresAt != null && !expiresAt.isAfter(DateTime.now());
  }

  /// 这次断流是否值得「先换新签名」，而不是先重开旧地址。
  ///
  /// 只对签名寿命以分钟计的站点（虎牙）成立：它的地址跟着连接一起作废，
  /// 重放旧签名只会 403 一次，然后这条线路就被记成坏的——「老是自动换
  /// 线路、可用线路越换越少」就是这么来的。斗鱼这类长有效期直链重开旧
  /// 地址更快，也不吃它 V1 接口的房间级频次限制，不跟。
  ///
  /// H.265 档起不来是解码器的事，换多少次签名都一样，交给退档逻辑。
  /// 冷却期挡住「重取成功但流仍播不了」的空转。
  bool _claimBreakRefresh() {
    if (isVod.value || playUrls.isEmpty || _isHevcQuality) {
      return false;
    }
    if (!PlaybackBreakPolicy.preferFreshUrlOnBreak(site.id)) {
      return false;
    }
    final last = _breakRefreshAt;
    if (last != null &&
        DateTime.now().difference(last) <
            PlaybackBreakPolicy.breakRefreshCooldown) {
      return false;
    }
    _breakRefreshAt = DateTime.now();
    return true;
  }

  /// 静默刷新地址池：只换 `playUrls`，不动正在播的连接。
  ///
  /// 虎牙这种「地址 5 分钟过期、但已建立的连接能撑更久」的平台只能这么做：
  /// 主动重开会把正在播的流打断，不刷新又会在下一次 CDN 断流时撞上废地址。
  /// 刷新后按 host+path 找到当前线路在新池里的位置，避免线路号乱跳。
  Future<void> _silentRefreshPool() async {
    if (_refreshingPlayUrl || _disposed || isVod.value) {
      return;
    }
    if (detail.value == null || qualites.isEmpty || currentQuality < 0) {
      return;
    }
    _refreshingPlayUrl = true;
    final keepIdentity = currentLineIndex >= 0 && currentLineIndex < playUrls.length
        ? _lineIdentity(playUrls[currentLineIndex])
        : "";
    try {
      var playUrl = await site.liveSite.getPlayUrls(
        detail: detail.value!,
        quality: qualites[currentQuality],
      );
      if (playUrl.urls.isEmpty) {
        throw CoreError("静默刷新返回空地址");
      }
      playUrls.value = playUrl.urls;
      playHeaders = playUrl.headers;
      _urlFetchedAt = DateTime.now();
      _failedLines.clear();
      var idx = playUrl.urls.indexWhere((u) => _lineIdentity(u) == keepIdentity);
      if (idx >= 0) {
        currentLineIndex = idx;
      } else if (currentLineIndex >= playUrl.urls.length) {
        currentLineIndex = playUrl.urls.length - 1;
      }
      currentLineInfo.value = "线路${currentLineIndex + 1}";
      Log.d("虎牙地址池已静默刷新，${playUrl.urls.length} 条线路，"
          "当前线路=${currentLineIndex + 1}");
      _scheduleUrlRefresh();
    } catch (e) {
      Log.d("地址池静默刷新失败: $e");
      // 失败不能就此罢手：过一会儿再试，否则池子会一直停在废地址上
      if (!_disposed && !isVod.value) {
        _urlRefreshTimer?.cancel();
        _urlRefreshTimer = Timer(const Duration(seconds: 20), () {
          if (_disposed || isVod.value) {
            return;
          }
          _silentRefreshPool();
        });
      }
    } finally {
      _refreshingPlayUrl = false;
    }
  }

  /// 保持当前画质与线路重新取流并续播。
  /// 返回是否换源成功；失败不弹窗，交给 mediaEnd / mediaError 继续重试。
  Future<bool> _refreshPlayUrlAndResume() async {
    if (_refreshingPlayUrl || _disposed) {
      return false;
    }
    if (detail.value == null || qualites.isEmpty || currentQuality < 0) {
      return false;
    }
    _refreshingPlayUrl = true;
    var keepLine = currentLineIndex;
    try {
      var playUrl = await site.liveSite.getPlayUrls(
        detail: detail.value!,
        quality: qualites[currentQuality],
      );
      if (playUrl.urls.isEmpty) {
        throw CoreError("重新取流返回空地址");
      }
      playUrls.value = playUrl.urls;
      playHeaders = playUrl.headers;
      _urlFetchedAt = DateTime.now();
      _failedLines.clear();
      currentLineIndex = keepLine >= 0 && keepLine < playUrl.urls.length
          ? keepLine
          : 0;
      currentLineInfo.value = "线路${currentLineIndex + 1}";
      mediaErrorRetryCount = 0;
      _endRecoveries = 0;
      await initPlaylist();
      _lastUrlRefreshAt = DateTime.now();
      _scheduleUrlRefresh();
      return true;
    } catch (e) {
      Log.d("主动续期失败: $e");
      return false;
    } finally {
      _refreshingPlayUrl = false;
    }
  }

  /// 斗鱼 FLV 代理是否可在当前线路启用（站点/格式/回放/开关/冷却）。
  bool _douyuProxyEligible(String url) {
    if (isVod.value || !DouyuFlvProxySession.enabled) {
      return false;
    }
    if (DateTime.now().isBefore(_douyuProxyCooldownUntil ?? DateTime(0))) {
      return false;
    }
    return DouyuFlvPolicy.isEligible(
      siteId: site.id,
      url: url,
      isVod: isVod.value,
      enabled: true,
    );
  }

  /// 代理不可用（启动失败/首包失败/续期失败/异常）时进入直连冷却，
  /// 这是正常降级，不是超时重试兜底。
  void _enterDouyuProxyCooldown() {
    _douyuProxyCooldownUntil =
        DateTime.now().add(const Duration(seconds: 30));
    Log.d("斗鱼 FLV 代理不可用，30s 内降级直连");
  }

  Future<void> _closeDouyuProxy() async {
    await _douyuProxy.close();
  }

  /// 只取最新斗鱼线路（含 -6 的 3~30s 退避），不重开播放器。
  /// 与 [getPlayUrl] 共用同一套 [_isPlayUrlRetryable]、[_playQualitesRetryDelays]
  /// 与房间 token/关闭守卫，避免另起退避循环。
  Future<LivePlayUrl?> _fetchFreshPlayUrl() async {
    final token = _roomToken;
    LivePlayUrl? playUrl;
    for (var attempt = 0;
        attempt <= _playQualitesRetryDelays.length;
        attempt++) {
      try {
        playUrl = await site.liveSite.getPlayUrls(
          detail: detail.value!,
          quality: qualites[currentQuality],
        );
      } catch (e) {
        Log.d("斗鱼代理续期取流异常: $e");
        if (token != _roomToken || isClosed) {
          return null;
        }
        if (!_isPlayUrlRetryable(e) ||
            attempt >= _playQualitesRetryDelays.length) {
          return null;
        }
        final wait = _playQualitesRetryDelays[attempt];
        Log.w(
            "斗鱼代理续期被拒，${wait.inSeconds} 秒后重试（${attempt + 1}/${_playQualitesRetryDelays.length}）");
        await Future.delayed(wait);
        if (token != _roomToken || isClosed) {
          return null;
        }
        continue;
      }
      if (token != _roomToken || isClosed) {
        return null;
      }
      break;
    }
    if (playUrl == null || playUrl.urls.isEmpty) {
      return null;
    }
    return playUrl;
  }

  /// 把新取到的线路应用到状态（保留当前线路下标），供代理续期与内部 EOF 交接使用。
  void _applyFreshPlayUrl(LivePlayUrl playUrl, {required int keepLine}) {
    playUrls.value = playUrl.urls;
    playHeaders = playUrl.headers;
    _urlFetchedAt = DateTime.now();
    _failedLines.clear();
    currentLineIndex =
        keepLine >= 0 && keepLine < playUrl.urls.length ? keepLine : 0;
    currentLineInfo.value = "线路${currentLineIndex + 1}";
    mediaErrorRetryCount = 0;
    _endRecoveries = 0;
  }

  /// 代理内部 EOF/断流时的静默重取：取新地址并交给代理在关键帧边界交接。
  Future<FlvUpstreamTarget?> _resolveDouyuRenewal() async {
    if (_disposed ||
        isVod.value ||
        detail.value == null ||
        qualites.isEmpty ||
        currentQuality < 0) {
      return null;
    }
    final fresh = await _fetchFreshPlayUrl();
    if (fresh == null) {
      return null;
    }
    _applyFreshPlayUrl(fresh, keepLine: currentLineIndex);
    final url = playUrls[currentLineIndex];
    return FlvUpstreamTarget(
      url: url,
      headers: playHeaders ?? const {},
      expireSeconds: FlvUpstreamTarget.parseExpireSeconds(url),
      fallbackUrls:
          playUrls.where((u) => u != url).toList(growable: false),
    );
  }

  /// 代理在关键帧边界完成目标切换后的簿记（不重开播放器、不改变播放节奏）。
  void _onDouyuTargetSwitched(FlvUpstreamTarget target) {
    if (_disposed) {
      return;
    }
    _urlFetchedAt = DateTime.now();
    currentLineInfo.value = "线路${currentLineIndex + 1}";
    Log.d("斗鱼 FLV 代理已在关键帧边界切换到新地址");
  }

  /// 控制器既有续期定时器触发：把新目标推给代理。
  /// 返回：
  /// - true：已交接并重新排期；
  /// - null：取流失败（含 -6 退避耗尽），代理仍存活，不重开、不原地补枪，
  ///   交由代理内部 EOF 退避与既有断流恢复处理；
  /// - false：代理已关闭/失效或异常，调用方降级到既有直连重开路径。
  Future<bool?> _renewDouyuProxy() async {
    if (_refreshingPlayUrl ||
        _disposed ||
        isVod.value ||
        !_douyuProxy.isActive) {
      return false;
    }
    _refreshingPlayUrl = true;
    try {
      final target = await _resolveDouyuRenewal();
      if (target == null) {
        // 取流失败（含 -6 退避耗尽）：保留旧代理，等代理 EOF 退避或下一轮。
        return null;
      }
      final ok = await _douyuProxy.renew(target);
      if (!ok) {
        _enterDouyuProxyCooldown();
        return false;
      }
      _scheduleUrlRefresh();
      return true;
    } catch (e) {
      Log.d("斗鱼 FLV 代理续期异常: $e");
      _enterDouyuProxyCooldown();
      return false;
    } finally {
      _refreshingPlayUrl = false;
    }
  }

  /// 房间状态探测：true=在播，false=已下播，null=查不到（网络/接口异常）
  Future<bool?> _probeLiveStatus() async {
    try {
      final id = rxRoomId.value;
      if (id.isEmpty) {
        return null;
      }
      return await site.liveSite.getLiveStatus(roomId: id);
    } catch (e) {
      Log.d("房间状态探测失败: $e");
      return null;
    }
  }

  @override
  void mediaError(String error) async {
    if (_disposed) {
      return;
    }
    // 解码器/音频设备类错误重试没有意义，直接透出。
    // 但「解码器打不开」在兼容模式下就是黑屏本身（embed 通道只认非 copy 的
    // mediacodec），以前一律 return，界面就停在一张黑图上没有任何提示。
    if (error.contains('Could not open codec')) {
      if (_inCompatMode) {
        await _recoverFromCompatMode("解码器打不开：$error");
      }
      return;
    }
    if (error.contains('audio device')) {
      return;
    }
    _cancelUrlRefresh();
    if (playUrls.isEmpty || isVod.value) {
      super.mediaEnd();
      return;
    }

    // 地址已过期：同线路重试和换线路都是拿废地址打空转（虎牙实测过期后
    // 所有 CDN 一律 403），直接重新取流，少一次黑屏
    if (_currentUrlExpired) {
      Log.d("当前线路地址已过期，跳过重试直接重新取流");
      mediaErrorRetryCount = 0;
      if (await _refreshPlayUrlAndResume()) {
        return;
      }
    }

    // 1) 同一条线路先重试 1 次，覆盖网络抖动
    //    虎牙例外：CDN 掐连接时旧签名多半已废，先用新签名留在本线路
    if (_claimBreakRefresh()) {
      mediaErrorRetryCount = 0;
      if (await _refreshPlayUrlAndResume()) {
        Log.d("播放失败，已用新签名在同一条线路上恢复");
        return;
      }
    }
    if (mediaErrorRetryCount < 1) {
      mediaErrorRetryCount++;
      Log.d("播放失败，当前线路重试 1 次: $error");
      await Future.delayed(const Duration(milliseconds: 800));
      setPlayer();
      return;
    }

    // 2) 记下失败线路，轮换到「未失败且未过期」的线路
    var currentIndex = currentLineIndex.clamp(0, playUrls.length - 1);
    _failedLines.add(_lineIdentity(playUrls[currentIndex]));
    var next = _pickNextLine(from: currentIndex);
    if (next >= 0) {
      mediaErrorRetryCount = 0;
      Log.d("自动切换到线路${next + 1}");
      changePlayLine(next, auto: true);
      return;
    }

    // 3) 当前画质所有线路都失效 → 重新取流，最多 2 轮
    _recoveryRounds++;
    if (_recoveryRounds > 2) {
      // 虎牙 2K 档是 H.265（老式 FLV CodecID=12），解码器挑食时会一直起不来，
      // 与其卡在这一档反复重试，不如退到同房间的 H.264 档
      if (_tryFallbackFromHevc()) {
        return;
      }
      mediaErrorRetryCount = 0;
      errorMsg.value = "当前画质的所有线路均不可用，请刷新或切换清晰度";
      SmartDialog.showToast("播放失败：当前清晰度所有线路均不可用");
      return;
    }
    mediaErrorRetryCount = 0;
    Log.d("当前画质线路全部失效，重新取流（第$_recoveryRounds轮）");
    await _refreshPlayUrlAndResume();
  }

  /// 虎牙 H.265 档退档。
  ///
  /// 虎牙的 2K 档在 `codec=265` 下给的是老式 FLV（视频 codecId=12），
  /// 不是标准的 Enhanced FLV。解码器/硬件不支持时不会有明确报错，
  /// 表现就是一直转圈，换线路也一样——因为问题在编码不在 CDN。
  /// 这种情况退到同房间的 H.264 档，播放体验比死守 2K 好。
  bool _tryFallbackFromHevc() {
    if (site.id != "huya" || isVod.value) {
      return false;
    }
    if (currentQuality < 0 || currentQuality >= qualites.length) {
      return false;
    }
    if (_codecTypeOf(qualites[currentQuality]) != 1) {
      return false;
    }
    final candidates = <int>[];
    for (var i = 0; i < qualites.length; i++) {
      if (i != currentQuality && _codecTypeOf(qualites[i]) != 1) {
        candidates.add(i);
      }
    }
    if (candidates.isEmpty) {
      return false;
    }
    // 退档要退到「同房间最好的 H.264 档」，不能随手挑到流畅档。
    // 虎牙原画的 bitRate 是 0，按约定它比任何带码率的档都高。
    int score(int i) {
      final br =
          int.tryParse(qualites[i].data["bitRate"]?.toString() ?? "") ?? 0;
      return br == 0 ? 1 << 30 : br;
    }

    candidates.sort((a, b) => score(b).compareTo(score(a)));
    final idx = candidates.first;
    final name = qualites[idx].quality;
    Log.d("H.265 档恢复失败，自动退到「$name」");
    SmartDialog.showToast("当前清晰度是 H.265，播放器解不出来，已切换到「$name」");
    currentQuality = idx;
    _recoveryRounds = 0;
    mediaErrorRetryCount = 0;
    _failedLines.clear();
    getPlayUrl();
    return true;
  }

  static int _codecTypeOf(LivePlayQuality q) =>
      int.tryParse(q.data["codecType"]?.toString() ?? "") ?? 0;

  /// 读取SC
  void getSuperChatMessage() async {
    try {
      var sc =
          await site.liveSite.getSuperChatMessage(roomId: detail.value!.roomId);
      superChats.addAll(sc);
    } catch (e) {
      Log.logPrint(e);
      addSysMsg("SC读取失败");
    }
  }

  /// 移除掉已到期的SC
  void removeSuperChats() async {
    var now = DateTime.now().millisecondsSinceEpoch;
    superChats.value = superChats
        .where((x) => x.endTime.millisecondsSinceEpoch > now)
        .toList();
  }

  /// 添加历史记录
  void addHistory() {
    if (detail.value == null) {
      return;
    }
    var id = "${site.id}_$roomId";
    var history = DBService.instance.getHistory(id);
    if (history != null) {
      history.updateTime = DateTime.now();
    }
    history ??= History(
      id: id,
      roomId: roomId,
      siteId: site.id,
      userName: detail.value?.userName ?? "",
      face: detail.value?.userAvatar ?? "",
      updateTime: DateTime.now(),
    );

    DBService.instance.addOrUpdateHistory(history);
  }

  /// 关注用户
  void followUser() {
    if (detail.value == null) {
      return;
    }
    var id = "${site.id}_$roomId";
    DBService.instance.addFollow(
      FollowUser(
        id: id,
        roomId: roomId,
        siteId: site.id,
        userName: detail.value?.userName ?? "",
        face: detail.value?.userAvatar ?? "",
        addTime: DateTime.now(),
      ),
    );
    followed.value = true;
    loadFollowNote();
    EventBus.instance.emit(Constant.kUpdateFollow, id);
  }

  /// 取消关注用户
  void removeFollowUser() async {
    if (detail.value == null) {
      return;
    }
    if (!await Utils.showAlertDialog("确定要取消关注该用户吗？", title: "取消关注")) {
      return;
    }

    var id = "${site.id}_$roomId";
    DBService.instance.deleteFollow(id);
    followed.value = false;
    EventBus.instance.emit(Constant.kUpdateFollow, id);
  }

  /// 读当前房间的关注备注（未关注时为空）
  void loadFollowNote() {
    followNote.value =
        DBService.instance.followBox.get("${site.id}_$roomId")?.note ?? "";
  }

  /// 编辑备注：入口在「更多」菜单里刷新下面一项。
  /// 取消不改动；留空即清除备注。
  Future<void> editFollowNote() async {
    final id = "${site.id}_$roomId";
    final follow = DBService.instance.followBox.get(id);
    if (follow == null) {
      SmartDialog.showToast("先关注该主播，才能给这个频道加备注");
      return;
    }
    final input = await Utils.showEditTextDialog(
      follow.note,
      title: "频道备注",
      hintText: "例如：主机游戏 / 深夜杂谈（最多 12 字）",
      maxLength: 12,
    );
    if (input == null) {
      return;
    }
    final text = input.trim();
    if (text == follow.note) {
      return;
    }
    follow.note = text;
    await DBService.instance.followBox.put(id, follow);
    loadFollowNote();
    // 关注列表、侧栏都拿同一批对象，统一重算一遍，避免列表里还显示旧备注
    FollowService.instance.filterData();
    EventBus.instance.emit(Constant.kUpdateFollow, id);
    SmartDialog.showToast(text.isEmpty ? "已清除备注" : "备注已保存");
  }

  void share() {
    if (detail.value == null) {
      return;
    }
    SharePlus.instance.share(ShareParams(uri: Uri.parse(detail.value!.url)));
  }

  void copyUrl() {
    if (detail.value == null) {
      return;
    }
    Utils.copyToClipboard(detail.value!.url);
    SmartDialog.showToast("已复制直播间链接");
  }

  /// 复制新生成的直播流
  void copyPlayUrl() async {
    
    if (!liveStatus.value) {
      return;
    }
    var playUrl = await site.liveSite
        .getPlayUrls(detail: detail.value!, quality: qualites[currentQuality]);
    if (playUrl.urls.isEmpty) {
      SmartDialog.showToast("无法读取播放地址");
      return;
    }
    Utils.copyToClipboard(playUrl.urls.first);
    SmartDialog.showToast("已复制播放直链");
  }

  /// 底部打开播放器设置
  void showDanmuSettingsSheet() {
    Utils.showBottomSheet(
      title: "弹幕设置",
      child: ListView(
        padding: AppStyle.edgeInsetsA12,
        children: [
          DanmuSettingsView(
            danmakuController: danmakuController,
            onTapDanmuShield: () {
              Get.back();
              showDanmuShield();
            },
          ),
        ],
      ),
    );
  }

  void showVolumeSlider(BuildContext targetContext) {
    SmartDialog.showAttach(
      targetContext: targetContext,
      alignment: Alignment.topCenter,
      displayTime: const Duration(seconds: 3),
      maskColor: const Color(0x00000000),
      builder: (context) {
        return Container(
          decoration: BoxDecoration(
            borderRadius: AppStyle.radius12,
            color: Theme.of(context).cardColor,
          ),
          padding: AppStyle.edgeInsetsA4,
          child: Obx(
            () => SizedBox(
              width: 200,
              child: Slider(
                min: 0,
                // 开了音量增强才允许拖过 100%，否则上限还是 100
                max: VolumeBoost.max,
                value: AppSettingsController.instance.playerVolume.value
                    .clamp(0.0, VolumeBoost.max),
                onChanged: (newValue) {
                  player.setVolume(newValue);
                  AppSettingsController.instance.setPlayerVolume(newValue);
                },
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> showQualitySheet() async {
    // 斗鱼档位可能刚补开：开面板前先补拉一次，避免展示过期的单档
    await tryRefreshQualites();
    final onlyOneQuality =
        site.liveSite is LatentQualitySite && qualites.length == 1;
    Utils.showBottomSheet(
      title: "切换清晰度",
      child: RadioGroup(
        groupValue: currentQuality,
        onChanged: (e) {
          Get.back();
          currentQuality = e ?? 0;
          if (isVod.value) {
            
            playReplayItem(qualites[currentQuality]);
          } else {
            getPlayUrl();
          }
        },
        child: ListView.builder(
          itemCount: qualites.length + (onlyOneQuality ? 1 : 0),
          itemBuilder: (_, i) {
            if (i >= qualites.length) {
              return const Padding(
                padding: EdgeInsets.fromLTRB(16, 12, 16, 16),
                child: Text(
                  "斗鱼当前只给这一档：主播没开转码，稍后会自动重新获取",
                  style: TextStyle(fontSize: 12, color: Colors.grey),
                ),
              );
            }
            var item = qualites[i];
            return RadioListTile(
              value: i,
              title: Text(item.quality),
            );
          },
        ),
      ),
    );
  }

  void showPlayUrlsSheet() {
    Utils.showBottomSheet(
      title: "切换线路",
      child: RadioGroup(
        groupValue: currentLineIndex,
        onChanged: (e) {
          Get.back();
          
          
          changePlayLine(e ?? 0);
        },
        child: ListView.builder(
          itemCount: playUrls.length,
          itemBuilder: (_, i) {
            return RadioListTile(
              value: i,
              title: Text("线路${i + 1}"),
              secondary: Text(
                StreamLineLabel.node(playUrls[i]).isEmpty
                    ? (playUrls[i].contains(".flv") ? "FLV" : "HLS")
                    : "${playUrls[i].contains(".flv") ? "FLV" : "HLS"} · ${StreamLineLabel.node(playUrls[i])}",
              ),
            );
          },
        ),
      ),
    );
  }

  void showPlayerSettingsSheet() {
    Utils.showBottomSheet(
      title: "画面尺寸",
      child: Obx(
        () => RadioGroup(
          groupValue: AppSettingsController.instance.scaleMode.value,
          onChanged: (e) {
            AppSettingsController.instance.setScaleMode(e ?? 0);
            updateScaleMode();
          },
          child: ListView(
            padding: AppStyle.edgeInsetsV12,
            children: const [
              RadioListTile(
                value: 0,
                title: Text("适应"),
                visualDensity: VisualDensity.compact,
              ),
              RadioListTile(
                value: 1,
                title: Text("拉伸"),
                visualDensity: VisualDensity.compact,
              ),
              RadioListTile(
                value: 2,
                title: Text("铺满"),
                visualDensity: VisualDensity.compact,
              ),
              RadioListTile(
                value: 3,
                title: Text("16:9"),
                visualDensity: VisualDensity.compact,
              ),
              RadioListTile(
                value: 4,
                title: Text("4:3"),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
        ),
      ),
    );
  }

  void showDanmuShield() {
    TextEditingController keywordController = TextEditingController();

    void addKeyword() {
      if (keywordController.text.isEmpty) {
        SmartDialog.showToast("请输入关键词");
        return;
      }

      AppSettingsController.instance
          .addShieldList(keywordController.text.trim());
      keywordController.text = "";
    }

    Utils.showBottomSheet(
      title: "关键词屏蔽",
      child: ListView(
        padding: AppStyle.edgeInsetsA12,
        children: [
          TextField(
            controller: keywordController,
            decoration: InputDecoration(
              contentPadding: AppStyle.edgeInsetsH12,
              border: const OutlineInputBorder(),
              hintText: "请输入关键词",
              suffixIcon: TextButton.icon(
                onPressed: addKeyword,
                icon: const Icon(Icons.add),
                label: const Text("添加"),
              ),
            ),
            onSubmitted: (e) {
              addKeyword();
            },
          ),
          AppStyle.vGap12,
          Obx(
            () => Text(
              "已添加${AppSettingsController.instance.shieldList.length}个关键词（点击移除）",
              style: Get.textTheme.titleSmall,
            ),
          ),
          AppStyle.vGap12,
          Obx(
            () => Wrap(
              runSpacing: 12,
              spacing: 12,
              children: AppSettingsController.instance.shieldList
                  .map(
                    (item) => InkWell(
                      borderRadius: AppStyle.radius24,
                      onTap: () {
                        AppSettingsController.instance.removeShieldList(item);
                      },
                      child: Container(
                        decoration: BoxDecoration(
                          border: Border.all(color: Colors.grey),
                          borderRadius: AppStyle.radius24,
                        ),
                        padding: AppStyle.edgeInsetsH12.copyWith(
                          top: 4,
                          bottom: 4,
                        ),
                        child: Text(
                          item,
                          style: Get.textTheme.bodyMedium,
                        ),
                      ),
                    ),
                  )
                  .toList(),
            ),
          ),
        ],
      ),
    );
  }

  void showFollowUserSheet() {
    Utils.showBottomSheet(
      title: "关注列表",
      child: Obx(
        () => Stack(
          children: [
            RefreshIndicator(
              onRefresh: FollowService.instance.loadData,
              child: ListView.builder(
                itemCount: FollowService.instance.liveList.length,
                itemBuilder: (_, i) {
                  var item = FollowService.instance.liveList[i];
                  return Obx(
                    () => FollowUserItem(
                      item: item,
                      playing: rxSite.value.id == item.siteId &&
                          rxRoomId.value == item.roomId,
                      onTap: () {
                        Get.back();
                        resetRoom(
                          Sites.allSites[item.siteId]!,
                          item.roomId,
                        );
                      },
                    ),
                  );
                },
              ),
            ),
            if (Platform.isLinux || Platform.isWindows || Platform.isMacOS)
              Positioned(
                right: 12,
                bottom: 12,
                child: Obx(
                  () => DesktopRefreshButton(
                    refreshing: FollowService.instance.updating.value,
                    onPressed: FollowService.instance.loadData,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  void showAutoExitSheet() {
    if (AppSettingsController.instance.autoExitEnable.value &&
        !delayAutoExit.value) {
      SmartDialog.showToast("已设置了全局定时关闭");
      return;
    }
    Utils.showBottomSheet(
      title: "定时关闭",
      child: ListView(
        children: [
          Obx(
            () => SwitchListTile(
              title: Text(
                "启用定时关闭",
                style: Get.textTheme.titleMedium,
              ),
              value: autoExitEnable.value,
              onChanged: (e) {
                autoExitEnable.value = e;

                setAutoExit();
                
              },
            ),
          ),
          Obx(
            () => ListTile(
              enabled: autoExitEnable.value,
              title: Text(
                "自动关闭时间：${autoExitMinutes.value ~/ 60}小时${autoExitMinutes.value % 60}分钟",
                style: Get.textTheme.titleMedium,
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () async {
                var value = await showTimePicker(
                  context: Get.context!,
                  initialTime: TimeOfDay(
                    hour: autoExitMinutes.value ~/ 60,
                    minute: autoExitMinutes.value % 60,
                  ),
                  initialEntryMode: TimePickerEntryMode.inputOnly,
                  builder: (_, child) {
                    return MediaQuery(
                      data: Get.mediaQuery.copyWith(
                        alwaysUse24HourFormat: true,
                      ),
                      child: child!,
                    );
                  },
                );
                if (value == null || (value.hour == 0 && value.minute == 0)) {
                  return;
                }
                var duration =
                    Duration(hours: value.hour, minutes: value.minute);
                autoExitMinutes.value = duration.inMinutes;
                AppSettingsController.instance
                    .setRoomAutoExitDuration(autoExitMinutes.value);
                
                setAutoExit();
              },
            ),
          ),
        ],
      ),
    );
  }

  void openNaviteAPP() async {
    var naviteUrl = "";
    var webUrl = "";
    if (site.id == Constant.kBiliBili) {
      naviteUrl = "bilibili://live/${detail.value?.roomId}";
      webUrl = "https://live.bilibili.com/${detail.value?.roomId}";
    } else if (site.id == Constant.kDouyin) {
      var args = detail.value?.danmakuData as DouyinDanmakuArgs;
      naviteUrl = "snssdk1128://webcast_room?room_id=${args.roomId}";
      webUrl = "https://live.douyin.com/${args.webRid}";
    } else if (site.id == Constant.kHuya) {
      var args = detail.value?.danmakuData as HuyaDanmakuArgs;
      naviteUrl =
          "yykiwi://homepage/index.html?banneraction=https%3A%2F%2Fdiy-front.cdn.huya.com%2Fzt%2Ffrontpage%2Fcc%2Fupdate.html%3Fhyaction%3Dlive%26channelid%3D${args.subSid}%26subid%3D${args.subSid}%26liveuid%3D${args.subSid}%26screentype%3D1%26sourcetype%3D0%26fromapp%3Dhuya_wap%252Fclick%252Fopen_app_guide%26&fromapp=huya_wap/click/open_app_guide";
      webUrl = "https://www.huya.com/${detail.value?.roomId}";
    } else if (site.id == Constant.kDouyu) {
      naviteUrl =
          "douyulink://?type=90001&schemeUrl=douyuapp%3A%2F%2Froom%3FliveType%3D0%26rid%3D${detail.value?.roomId}";
      webUrl = "https://www.douyu.com/${detail.value?.roomId}";
    }
    try {
      await launchUrlString(naviteUrl, mode: LaunchMode.externalApplication);
    } catch (e) {
      Log.logPrint(e);
      SmartDialog.showToast("无法打开APP，将使用浏览器打开");
      await launchUrlString(webUrl, mode: LaunchMode.externalApplication);
    }
  }

  void resetRoom(Site site, String roomId) async {
    if (this.site == site && this.roomId == roomId) {
      return;
    }

    rxSite.value = site;
    rxRoomId.value = roomId;
    // 立刻作废旧房间还没回来的请求，别等 loadData 才作废
    _roomToken++;

    
    liveDanmaku.stop();
    messages.clear();
    superChats.clear();
    danmakuController?.clear();

    
    liveDanmaku = site.liveSite.getDanmaku();

    
    await player.stop();

    
    loadData();
    _resumeDanmaku();
  }

  void copyErrorDetail() {
    Utils.copyToClipboard('''直播平台：${rxSite.value.name}
房间号：${rxRoomId.value}
错误信息：
${error?.toString()}
----------------
${error?.stackTrace}''');
    SmartDialog.showToast("已复制错误信息");
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);

    if (state == AppLifecycleState.paused) {
      Log.d("进入后台");
      
      danmakuController?.clear();
      isBackground = true;
    } else
    
    if (state == AppLifecycleState.resumed) {
      Log.d("返回前台");
      // 弹幕组件只在自己收到 paused 时停帧，回前台不会自己恢复（canvas_danmaku
      // 的 didChangeAppLifecycleState 只处理 paused），不显式 resume 就一直停着
      _resumeDanmaku();
      isBackground = false;
    }
  }

  
  void startLiveDurationTimer() {
    
    if (!(detail.value?.status ?? false) || detail.value?.showTime == null) {
      liveDuration.value = "00:00:00"; 
      _liveDurationTimer?.cancel();
      return;
    }

    try {
      int startTimeStamp = int.parse(detail.value!.showTime!);
      
      _liveDurationTimer?.cancel();
      
      _liveDurationTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        int currentTimeStamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        int durationInSeconds = currentTimeStamp - startTimeStamp;

        int hours = durationInSeconds ~/ 3600;
        int minutes = (durationInSeconds % 3600) ~/ 60;
        int seconds = durationInSeconds % 60;

        String formattedDuration =
            '${hours.toString().padLeft(2, '0')}:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
        liveDuration.value = formattedDuration;
      });
    } catch (e) {
      liveDuration.value = "--:--:--"; 
    }
  }

  @override
  void onClose() {
    WidgetsBinding.instance.removeObserver(this);
    scrollController.removeListener(scrollListener);
    autoExitTimer?.cancel();

    liveDanmaku.stop();
    danmakuController = null;
    _liveDurationTimer?.cancel();
    _qualityWatcher?.stop();
    _disposed = true;
    _compatCheckTimer?.cancel();
    _cancelUrlRefresh();
    unawaited(_closeDouyuProxy());
    _bufferingSubscription?.cancel();
    _pictureLogSubscription?.cancel();
    _positionSubscription?.cancel();
    _resetStallState();
    super.onClose();
  }
}
