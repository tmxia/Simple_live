import 'dart:async';
import 'package:simple_live_shared/simple_live_shared.dart';

import 'package:canvas_danmaku/models/danmaku_content_item.dart';
import 'package:flutter/material.dart';
import 'package:simple_live_tv_app/app/app_focus_node.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:media_kit/media_kit.dart';
import 'package:simple_live_core/simple_live_core.dart';
import 'package:simple_live_tv_app/app/constant.dart';
import 'package:simple_live_tv_app/app/controller/app_settings_controller.dart';
import 'package:simple_live_tv_app/app/log.dart';
import 'package:simple_live_tv_app/app/sites.dart';
import 'package:simple_live_tv_app/app/utils.dart';
import 'package:simple_live_tv_app/modules/live_room/player/player_controller.dart';
import 'package:simple_live_tv_app/services/db_service.dart';
import 'package:simple_live_tv_app/services/follow_user_service.dart';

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
  }
  final FocusNode focusNode = FocusNode();
  final AppFocusNode replayFocusNode = AppFocusNode();
  late Rx<Site> rxSite;
  Site get site => rxSite.value;
  late Rx<String> rxRoomId;
  String get roomId => rxRoomId.value;

  Rx<LiveRoomDetail?> detail = Rx<LiveRoomDetail?>(null);

  /// 直播间加载代号：每次 loadData 自增。
  /// 切台后旧房间的请求可能晚到，代号对不上就整包丢弃，
  /// 否则旧房间的详情、清晰度、线路、弹幕会盖到新房间上（状态串台/双路弹幕）。
  int _roomToken = 0;

  /// 斗鱼档位补拉定时器：转码档位是后来才开的，进房只拿到一档时定时再拉
  LatentQualityWatcher? _qualityWatcher;
  var online = 0.obs;
  var followed = false.obs;

  /// 当前房间的关注备注（TV 只在这里编辑，列表/侧栏只读展示）
  var followNote = "".obs;
  var liveStatus = false.obs;

  /// 清晰度数据
  RxList<LivePlayQuality> qualites = RxList<LivePlayQuality>();

  /// 当前清晰度
  var currentQuality = -1;
  var currentQualityInfo = "".obs;

  /// 线路数据
  RxList<String> playUrls = RxList<String>();

  Map<String, String>? playHeaders;

  /// 当前线路
  var currentLineIndex = -1;
  var currentLineInfo = "".obs;

  /// 是否处于后台
  var isBackground = false;

  var datetime = "00:00".obs;
  
  
  RxBool isVod = false.obs;
  RxList<Map<String, dynamic>> vodPages = <Map<String, dynamic>>[].obs;
  var vodCurrentIndex = 0.obs;
  String currentReplayBvid = '';
  RxList<LiveReplayItem> replayList = <LiveReplayItem>[].obs;
  var replayLoading = false.obs;

  void initTimer() {
    Timer.periodic(const Duration(seconds: 1), (timer) {
      var now = DateTime.now();
      datetime.value =
          "${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}";
    });
  }

  /// 双击退出Flag
  bool doubleClickExit = false;

  /// 双击退出Timer
  Timer? doubleClickTimer;

  @override
  void onInit() {
    initTimer();
    showDanmakuState.value = AppSettingsController.instance.danmuEnable.value;
    followed.value = DBService.instance.getFollowExist("${site.id}_$roomId");
    loadFollowNote();

    loadData();

    // 静默卡死判定：媒体错误有回调，一直转圈没有
    _bufferingSubscription = player.stream.buffering.listen(_onBufferingChanged);
    // 画面花屏分级处理：只认视频解码持续出错（不认 duplicated MOOV）
    _pictureLogSubscription = player.stream.log.listen(_onPlayerLog);

    // 解码器降级要重开当前流才生效（改 hwdec 只影响下一个解码器），
    // 把本页的重开入口交给播放器，零拷贝没生效/解码失败时由它回调
    reopenStream = setPlayer;

    super.onInit();
  }

  /// 恢复弹幕滚动/绘制帧（canvas_danmaku 只暂停不自动恢复）。
  /// 弹幕开关关着时不碰，避免把用户关掉的弹幕又显示出来。
  void _resumeDanmaku() {
    if (showDanmakuState.value) {
      danmakuController?.resume();
    }
  }

  void refreshRoom() {
    

    liveDanmaku.stop();

    loadData().then((_) {
      _resumeDanmaku();
      _restoreFocus();
    });
  }

  /// 初始化弹幕接收事件
  void initDanmau() {
    liveDanmaku.onMessage = onWSMessage;
  }

  /// 接收到WebSocket信息
  void onWSMessage(LiveMessage msg) {
    if (msg.type == LiveMessageType.chat) {
      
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

      if (!liveStatus.value || isBackground) {
        return;
      }

      addDanmaku([
        DanmakuContentItem(
          msg.message,
          color: Color.fromARGB(255, msg.color.r, msg.color.g, msg.color.b),
        ),
      ]);
    } else if (msg.type == LiveMessageType.online) {
      online.value = msg.data;
    } else if (msg.type == LiveMessageType.superChat) {
      
    }
  }

  /// 加载直播间信息
  Future<void> loadData() async {
    final token = ++_roomToken;
    // 整个流程都用开工这一刻的站点/房间号，避免中途切台后混用
    final loadSite = site;
    final loadRoomId = roomId;
    try {
      SmartDialog.showLoading(msg: "");
      pageLoadding.value = true;
      final loaded = await loadSite.liveSite.getRoomDetail(roomId: loadRoomId);
      if (token != _roomToken || isClosed) {
        return;
      }
      detail.value = loaded;

      addHistory();
      online.value = detail.value!.online;
      liveStatus.value = detail.value!.status || detail.value!.isRecord;
      if (liveStatus.value) {
        getPlayQualites();
      }
      if (detail.value!.isRecord) {
        SmartDialog.showToast("当前主播未开播，正在轮播录像");
      }

      initDanmau();
      liveDanmaku.start(detail.value?.danmakuData);
    } catch (e) {
      if (token == _roomToken) {
        SmartDialog.showToast(e.toString());
      }
    } finally {
      // 只有最新那一次加载才收遮罩：旧请求晚到时不能把新一轮的加载状态关掉
      if (token == _roomToken) {
        // 等遮罩真的收起来再算加载结束：收起来之前焦点还在遮罩上
        try {
          await SmartDialog.dismiss(status: SmartStatus.loading);
        } catch (_) {}
        pageLoadding.value = false;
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
        currentQuality = lastIdx;
        getPlayUrl();
        return;
      }

      var qualityLevel = AppSettingsController.instance.qualityLevel.value;
      if (qualityLevel == 2) {
        
        currentQuality = 0;
      } else if (qualityLevel == 0) {
        
        currentQuality = playQualites.length - 1;
      } else {
        
        int idx = playQualites.indexWhere((q) =>
            q.quality.contains("蓝光") && q.quality.contains("10"));
        if (idx >= 0) {
          currentQuality = idx;
        } else {
          int middle = (playQualites.length / 2).floor();
          currentQuality = middle;
        }
      }

      getPlayUrl();
  }

  /// 站点「档位会迟到」时的补拉：能力来自 core 的 LatentQualitySite，
  /// 间隔与次数由站点自己给，这里只负责把新档位合进状态。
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

  /// 主动再拉一次档位并合并进现有列表
  Future<void> tryRefreshQualites() async {
    // 档位已经很全（>=3 档）就不用每次开面板都去多等一次请求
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
      Log.d("斗鱼档位补全：${fresh.map((e) => e.quality).join(" / ")}");
    } catch (_) {
      // 补拉失败不影响正在播的流
    }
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
    // 换房：立即释放上一房间的本地代理与端口。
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
        print("拉取播放地址异常: $e");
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
    // 恢复该站点上次使用的线路（两端各自记忆，互不影响）
    var lastLine = PlayerMemory.instance.lastLine(site.id);
    currentLineIndex = lastLine < playUrl.urls.length ? lastLine : 0;
    currentLineInfo.value = "线路${currentLineIndex + 1}";
    
    mediaErrorRetryCount = 0;
    _endRecoveries = 0;
    _resetStallState();
    _pictureStep = 0;
    _softwareDecoded = false;
    softwareDecodeForced = false;
    setPlayer();
  }

  /// [auto] 为 true 表示程序自己换的线路（断流、卡死恢复），不是用户点的：
  /// 不清失败记录，也不清零卡死恢复计数，否则会一直「卡住 → 换线 → 计数归零」转圈。
  void changePlayLine(int index, {bool auto = false}) {
    // 切线路：关闭旧代理；新线路是否重新接管由 setPlayer 按资格判定。
    unawaited(_closeDouyuProxy());
    currentLineIndex = index;
    PlayerMemory.instance.setLastLine(site.id, index);
    if (!auto && index >= 0 && index < playUrls.length) {
      _failedLines.remove(LiveLinePicker.identity(playUrls[index]));
    }

    mediaErrorRetryCount = 0;
    _endRecoveries = 0;
    _resetStallState(keepRecoveries: auto);
    setPlayer();
  }

  /// 从 [from] 往后挑一条「这一轮还没失败过、也没过期」的线路；-1 表示该重新取流
  int _pickNextLine({required int from}) {
    return LiveLinePicker.pick(
      urls: playUrls,
      failed: _failedLines,
      from: from,
      siteId: site.id,
      fetchedAt: _urlFetchedAt ?? DateTime.now(),
    );
  }

  
  Future<void> fetchReplays() async {
    if (replayLoading.value) return;
    replayLoading.value = true;
    replayList.clear();
    try {
      var res = await site.liveSite.getReplays(roomId: roomId, page: 1);
      replayList.assignAll(res.items);
    } catch (e) {
      SmartDialog.showToast("获取回放列表失败");
    } finally {
      replayLoading.value = false;
    }
  }

  void playReplay(LiveReplayItem item) async {
    SmartDialog.showLoading(msg: "正在获取流...");
    try {
      var qualities = await site.liveSite.getReplayQualities(videoId: item.id);
      SmartDialog.dismiss(status: SmartStatus.loading);
      if (qualities.isNotEmpty) {
        // 回放同样有多档（虎牙 1080P/720P/360P…），整张档位表一起交给播放页，
        // TV 上遇到高码率播不顺时可以直接切低档
        playReplayItem(qualities.first, playlist: qualities);
      } else {
        SmartDialog.showToast("无法获取地址");
      }
    } catch (e) {
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast("播放失败: $e");
    }
  }

  void playReplayItem(LivePlayQuality quality, {List<LivePlayQuality>? playlist}) {
    if (playlist != null && playlist.isNotEmpty) {
      qualites.assignAll(playlist);
    } else if (isVod.value && qualites.contains(quality)) {
      // 回放切档走的就是这条路：quality 本来就来自 qualites，不能再 clear，
      // 否则档位表被压成一条，用户就只剩当前这一档可看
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
    // 回放的 bilivideo 链接要 referer（大会员档还要 cookie），无 referer 直接 403
    if (qData["headers"] is Map) {
      playHeaders = (qData["headers"] as Map)
          .map((k, v) => MapEntry(k.toString(), v.toString()));
    }

    String url = qData["url"].toString();
    playUrls.clear();
    playUrls.add(url);
    
    currentLineIndex = 0;
    currentLineInfo.value = "默认线路";
    setPlayer(); 
    _attachDashAudio(quality.quality, qData);
  }

  /// B站 DASH 档只有视频轨，音频是单独一条 m4s。
  ///
  /// 坑（实测）：bilivideo 对音轨也校验 Referer，裸请求 403；audio-add 是「另开
  /// 一个文件」，setPlayer 里 Media(httpHeaders) 只作用于主文件，音轨拿不到 ——
  /// 表现就是画面正常、没声音。所以 audio-add 前要把 referrer/cookie 重新写给 mpv。
  Future<void> _attachDashAudio(String label, Map qData) async {
    var audioUrl = qData["audioUrl"]?.toString();
    if (audioUrl == null || audioUrl.isEmpty) return;
    if (player.platform is! NativePlayer) return;
    final pp = player.platform as NativePlayer;

    try {
      // 等主文件真正载入：mpv 还没载入文件时 audio-add 会直接报错
      for (var i = 0; i < 60; i++) {
        if (player.state.duration > Duration.zero) break;
        await Future.delayed(const Duration(milliseconds: 100));
      }

      final referer = playHeaders?["referer"];
      if (referer != null && referer.isNotEmpty) {
        await pp.setProperty("referrer", referer);
      }
      final ua = playHeaders?["user-agent"];
      if (ua != null && ua.isNotEmpty) {
        await pp.setProperty("user-agent", ua);
      }
      final cookie = playHeaders?["cookie"] ?? "";
      if (cookie.isNotEmpty) {
        await pp.setProperty("http-header-fields", "Cookie: $cookie");
      }
    } catch (e) {
      Log.e("回放音轨请求头设置失败: $e", StackTrace.current);
    }

    // audio-add 成功但 mpv 内部 403 时不会有异常，用「有没有真的音轨」复核一次
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        await pp.command(["audio-add", audioUrl, "select"]);
        await Future.delayed(const Duration(milliseconds: 1200));
        final hasAudio = player.state.tracks.audio
            .any((t) => t.id != "auto" && t.id != "no");
        if (hasAudio) {
          Log.d("DASH 分轨：$label 已挂上音频轨");
          return;
        }
        Log.w("DASH 分轨：$label 第 ${attempt + 1} 次挂载后仍无音轨，重试");
      } catch (e) {
        Log.e("合并音频失败: $e", StackTrace.current);
        return;
      }
    }
  }

  Future<void> changeVodPage(int index) async {
    if (!isVod.value || index < 0 || index >= vodPages.length) return;
    var targetCid = vodPages[index]["cid"].toString();
    SmartDialog.showLoading(msg: "加载选集...");
    
    try {
      if (site.liveSite is BiliBiliSite) {
        // 选集同样按 DASH 最高档取，避免切集从 1080P 掉回 720P
        var stream = await (site.liveSite as BiliBiliSite)
            .getReplayStreamByCid(currentReplayBvid, targetCid);
        var url = stream?["url"]?.toString() ?? "";
        if (url.isNotEmpty) {
          if (stream!["headers"] is Map) {
            playHeaders = (stream["headers"] as Map)
                .map((k, v) => MapEntry(k.toString(), v.toString()));
          }
          playUrls.clear();
          playUrls.add(url);
          currentLineIndex = 0;
          vodCurrentIndex.value = index;
          await setPlayer();
          SmartDialog.dismiss(status: SmartStatus.loading);
          _attachDashAudio("第 ${index + 1} 集", stream);
        } else {
          SmartDialog.dismiss(status: SmartStatus.loading);
          SmartDialog.showToast("获取地址失败");
        }
      } else {
        SmartDialog.dismiss(status: SmartStatus.loading);
        SmartDialog.showToast("暂不支持选集");
      }
    } catch (e) {
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast("加载失败");
    }
  }

  Future<void> setPlayer() async {
    currentLineInfo.value = "线路${currentLineIndex + 1}";
    errorMsg.value = "";
    var url = playUrls[currentLineIndex];
    url = await _maybeRelay(url);

    // 斗鱼 HTTP-FLV 临近过期无缝代理（默认关闭）。每次开流先释放旧代理；
    // 不满足资格（HLS/虎牙/B站/回放/冷却）时保持原直连路径。
    await _closeDouyuProxy();
    String? proxyUri;
    if (!isVod.value && _douyuProxyEligible(url)) {
      proxyUri = await _douyuProxy.start(
        url: url,
        headers: playHeaders,
        expireSeconds: FlvUpstreamTarget.parseExpireSeconds(url),
        fallbackUrls:
            playUrls.where((u) => u != url).toList(growable: false),
      );
      if (proxyUri == null) {
        _enterDouyuProxyCooldown();
      }
    }
    final openUrl = proxyUri ?? url;
    final openHeaders =
        proxyUri != null ? const <String, String>{} : playHeaders;

    // 回放的 HLS 与直播分开选解码器（回放走零拷贝，见 applyStreamTuning）
    await prepareStream([openUrl], vod: isVod.value);
    _pictureGuard.opened();

    // open 失败不能让后面的监测全部落空：setPlayer 是 fire-and-forget 的，
    // 这里抛出的异常没人接，这个流就再没有计时器看着它，界面只剩转圈。
    try {
      await player.open(
        Media(
          openUrl,
          httpHeaders: openHeaders,
        ),
      );
    } catch (e, s) {
      Log.e("打开播放地址失败: $e", s);
    }
    if (!isVod.value) {
      _armStartupGuard();
      _armStallFromCurrentState();
      if (_douyuProxy.isActive) {
        _scheduleDouyuProxyRefresh();
      }
    }

    Log.d("播放链接\r\n：$openUrl");
  }

  /// 虎牙 H.265 档退档。
  ///
  /// 虎牙的原画档常是 H.265（老式 FLV，视频 codecId=12）。电视的硬件解码器
  /// 未必支持，且不支持时没有明确报错——只是永远没有画面，换线路也一样，
  /// 因为问题在编码不在 CDN。这种情况退到同房间最好的 H.264 档。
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
    // 退到「同房间最好的 H.264 档」，不能随手挑到流畅档。
    // 虎牙原画的 bitRate 是 0，按约定它比任何带码率的档都高。
    int score(int i) {
      final br =
          int.tryParse(qualites[i].data["bitRate"]?.toString() ?? "") ?? 0;
      return br == 0 ? 1 << 30 : br;
    }

    candidates.sort((a, b) => score(b).compareTo(score(a)));
    final idx = candidates.first;
    final name = qualites[idx].quality;
    Log.d("H.265 档起不来，自动退到「$name」");
    SmartDialog.showToast("当前清晰度是 H.265，播放器解不出来，已切换到「$name」");
    currentQuality = idx;
    currentQualityInfo.value = name;
    mediaErrorRetryCount = 0;
    _stallRecoveries = 0;
    _failedLines.clear();
    getPlayUrl();
    return true;
  }

  static int _codecTypeOf(LivePlayQuality q) =>
      int.tryParse(q.data["codecType"]?.toString() ?? "") ?? 0;

  // ------- B 站 HLS 本机中转 -------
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
    if (_stallDisposed || isVod.value || playUrls.isEmpty) {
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
    setPlayer();
  }

  // ------- 画面花屏分级处理 -------
  StreamSubscription<PlayerLog>? _pictureLogSubscription;
  final PictureGuard _pictureGuard = PictureGuard();
  int _pictureStep = 0;
  DateTime? _pictureLastFix;
  bool _softwareDecoded = false;

  void _onPlayerLog(PlayerLog e) {
    if (_stallDisposed || isVod.value || playUrls.isEmpty) {
      return;
    }
    if (_pictureGuard.onLog(e.prefix, e.level, e.text) != PictureFault.corrupt) {
      return;
    }
    _fixPicture();
  }

  /// 花屏按级处理：重新打开 → 换线路 → 软件解码 → 放弃。三分钟内没再触发就从头开始
  Future<void> _fixPicture() async {
    if (_stallDisposed || isVod.value || playUrls.isEmpty) {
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
        Log.d("画面花屏：重新打开");
        _resetStallState();
        setPlayer();
      case PictureFix.nextLine:
        var next = (line + 1) % playUrls.length;
        Log.d("画面花屏：换到线路${next + 1}");
        changePlayLine(next);
      case PictureFix.software:
        if (AppSettingsController.instance.playerCompatMode.value) {
          // 兼容模式是 vo=mediacodec_embed，只认非 copy 的 mediacodec，
          // 这里写 hwdec=no 只会把画面写成黑的；软件解码只能退出兼容模式再用
          Log.w("兼容模式下不切软件解码（embed 通道只认 mediacodec）");
          SmartDialog.showToast("兼容模式不支持软解，画面仍异常请先关闭兼容模式");
          return;
        }
        _softwareDecoded = true;
        softwareDecodeForced = true;
        SmartDialog.showToast("画面持续花屏，已改用软件解码");
        try {
          if (player.platform is NativePlayer) {
            await (player.platform as NativePlayer).setProperty('hwdec', 'no');
          }
        } catch (e) {
          Log.logPrint("切换软件解码失败：$e");
        }
        _resetStallState();
        setPlayer();
      case PictureFix.giveUp:
        var previous = PictureGuard.fixFor(
          _pictureStep - 1,
          canSoftware: !_softwareDecoded,
          lineCount: playUrls.length,
        );
        if (previous != PictureFix.giveUp) {
          SmartDialog.showToast("画面一直花屏，可能是直播源本身的问题");
        }
    }
  }

  @override
  void mediaEnd() async {
    // 主动重新取流会先关掉旧流，这次「播放结束」是预期内的
    if (_refreshingPlayUrl) {
      Log.d("播放结束来自主动换源，忽略");
      return;
    }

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

    // 直播「自然结束」基本是 CDN 断流 / 地址过期，不是主播下播。
    // 旧逻辑走到最后一条线路就把 liveStatus 置 false，房间瞬间变成「未开播」。
    if (mediaErrorRetryCount < 1) {
      mediaErrorRetryCount += 1;
      // 虎牙：CDN 掐连接时旧签名往往已经跟连接一起作废，重开旧地址只会
      // 403 一次再被记成坏线路。所以先换新签名、留在本线路。
      if (_claimBreakRefresh() && await _refreshPlayUrlAndResume()) {
        Log.d("播放中断，已用新签名在同一条线路上恢复");
        setPlayer();
        return;
      }
      Log.d("播放中断，重开当前线路");
      setPlayer();
      return;
    }
    // 换线路前先记失败，并按「未失败且未过期」挑下一条：
    // 顺序 +1 在整批地址过期时会 1→2→3→1 绕圈，外面看到的就是不停换线路
    var broken = currentLineIndex.clamp(0, playUrls.length - 1);
    _failedLines.add(LiveLinePicker.identity(playUrls[broken]));
    var next = _pickNextLine(from: broken);
    if (next >= 0) {
      Log.d("播放中断，切换到线路${next + 1}");
      changePlayLine(next, auto: true);
      return;
    }
    // 最后一条线路也结束了：先重新取流（TV 之前完全没有这个能力，地址一过期换线也是死链）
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

  /// 本轮取流中已被证实失效的线路标识，避免在坏线路上来回打转
  final Set<String> _failedLines = <String>{};

  /// 斗鱼 HTTP-FLV 临近过期无缝代理（默认关闭，见设置项）。
  /// TV 端没有通用的主动续期定时器，这里仅在代理激活时安排到期交接；
  /// 代理内部 EOF 退避仍由 core 代理负责，不另起冲突循环。
  late final DouyuFlvProxySession _douyuProxy = DouyuFlvProxySession(
    resolveNextTarget: () => _resolveDouyuRenewal(),
    onTargetSwitched: (target) => _onDouyuTargetSwitched(target),
  );
  DateTime? _douyuProxyCooldownUntil;
  Timer? _douyuRefreshTimer;
  bool _douyuDisposed = false;

  /// 这一批播放地址的取流时间（算 expire 用）
  DateTime? _urlFetchedAt;

  /// 上次「断流即重取」的时刻，见 [_claimBreakRefresh]
  DateTime? _breakRefreshAt;

  /// 这次断流是否值得「先换新签名」，而不是先重开旧地址。
  ///
  /// 虎牙的直链签名跟着连接一起作废（`wsTime` 只有 300 秒，CDN 还会主动
  /// 掐连接），重放旧签名只会 403，然后这条线路被记成坏的——电视上表现
  /// 就是「隔一阵就自动换线路、越换越少」。斗鱼这类长有效期直链重开旧
  /// 地址更快，不跟。H.265 档起不来是解码器的事，交给退档。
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

  /// 是否正在重新取流，避免并发
  bool _refreshingPlayUrl = false;

  /// 「播放结束但房间仍在播」的连续重连次数
  int _endRecoveries = 0;

  /// 保持当前画质与线路重新取流并续播，返回是否成功
  Future<bool> _refreshPlayUrlAndResume() async {
    if (_refreshingPlayUrl ||
        detail.value == null ||
        playUrls.isEmpty ||
        qualites.isEmpty ||
        currentQuality < 0) {
      return false;
    }
    _refreshingPlayUrl = true;
    var keepLine = currentLineIndex;
    try {
      final playUrl = await site.liveSite.getPlayUrls(
        detail: detail.value!,
        quality: qualites[currentQuality],
      );
      if (playUrl.urls.isEmpty) {
        return false;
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
      await setPlayer();
      return true;
    } catch (e) {
      Log.d("重新取流失败: $e");
      return false;
    } finally {
      _refreshingPlayUrl = false;
    }
  }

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

  void _enterDouyuProxyCooldown() {
    _douyuProxyCooldownUntil =
        DateTime.now().add(const Duration(seconds: 30));
    Log.d("斗鱼 FLV 代理不可用，30s 内降级直连");
  }

  Future<void> _closeDouyuProxy() async {
    _douyuRefreshTimer?.cancel();
    _douyuRefreshTimer = null;
    await _douyuProxy.close();
  }

  /// 取最新斗鱼线路，复用初始取流的 -6 3~30s 退避与 token/关闭守卫。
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

  Future<FlvUpstreamTarget?> _resolveDouyuRenewal() async {
    if (_douyuDisposed ||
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

  void _onDouyuTargetSwitched(FlvUpstreamTarget target) {
    if (_douyuDisposed) {
      return;
    }
    _urlFetchedAt = DateTime.now();
    currentLineInfo.value = "线路${currentLineIndex + 1}";
    Log.d("斗鱼 FLV 代理已在关键帧边界切换到新地址");
  }

  /// 三态：true 已交接并重新排期；null 取流失败（保留代理，不原地补枪）；
  /// false 代理失效，调用方降级直连重开。
  Future<bool?> _renewDouyuProxy() async {
    if (_refreshingPlayUrl ||
        _douyuDisposed ||
        isVod.value ||
        !_douyuProxy.isActive) {
      return false;
    }
    _refreshingPlayUrl = true;
    try {
      final target = await _resolveDouyuRenewal();
      if (target == null) {
        return null;
      }
      final ok = await _douyuProxy.renew(target);
      if (!ok) {
        _enterDouyuProxyCooldown();
        return false;
      }
      _scheduleDouyuProxyRefresh();
      return true;
    } catch (e) {
      Log.d("斗鱼 FLV 代理续期异常: $e");
      _enterDouyuProxyCooldown();
      return false;
    } finally {
      _refreshingPlayUrl = false;
    }
  }

  /// 仅在代理激活时，按地址寿命一半（夹 30~300s）安排临近过期交接。
  void _scheduleDouyuProxyRefresh() {
    _douyuRefreshTimer?.cancel();
    if (_douyuDisposed || isVod.value || !_douyuProxy.isActive) {
      return;
    }
    if (currentLineIndex < 0 || currentLineIndex >= playUrls.length) {
      return;
    }
    final url = playUrls[currentLineIndex];
    final expire = FlvUpstreamTarget.parseExpireSeconds(url);
    if (expire <= 0) {
      return;
    }
    final lead = DouyuFlvPolicy.lead(Duration(seconds: expire));
    final fetched = _urlFetchedAt ?? DateTime.now();
    final expiresAt = fetched.add(Duration(seconds: expire));
    var delay = expiresAt.subtract(lead).difference(DateTime.now());
    if (delay <= Duration.zero) {
      delay = const Duration(seconds: 1);
    }
    Log.d("安排 ${delay.inSeconds} 秒后斗鱼代理续期，线路${currentLineIndex + 1}");
    _douyuRefreshTimer = Timer(delay, () async {
      if (_douyuDisposed || isVod.value || !_douyuProxy.isActive) {
        return;
      }
      final handled = await _renewDouyuProxy();
      if (handled == false) {
        await _refreshPlayUrlAndResume();
      }
    });
  }

  /// 房间状态探测：true=在播，false=已下播，null=查不到
  Future<bool?> _probeLiveStatus() async {
    try {
      if (roomId.isEmpty) {
        return null;
      }
      return await site.liveSite.getLiveStatus(roomId: roomId);
    } catch (e) {
      Log.d("房间状态探测失败: $e");
      return null;
    }
  }

  int mediaErrorRetryCount = 0;

  // ---- 静默卡死判定（缓冲超时 + 慢网宽限）----
  StreamSubscription<bool>? _bufferingSubscription;
  Timer? _stallTimer;
  Timer? _stableTimer;
  Timer? _stallCreditTimer;
  Timer? _startupGuardTimer;
  DateTime? _bufferingSince;
  int _stallRecoveries = 0;
  bool _stallDisposed = false;

  void _onBufferingChanged(bool buffering) {
    if (_stallDisposed) {
      return;
    }
    if (!buffering) {
      _stallTimer?.cancel();
      _stallTimer = null;
      _bufferingSince = null;
      if (player.state.playing) {
        _armStallCreditTimer();
        _armStableTimer();
      }
      return;
    }
    // 用户主动暂停时的缓冲不算卡死
    if (!player.state.playing) {
      return;
    }
    _stallCreditTimer?.cancel();
    _stallCreditTimer = null;
    _bufferingSince ??= DateTime.now();
    _armStallTimer(PlaybackStallPolicy.stallTimeout, _bufferingSince!);
  }

  void _armStallTimer(Duration timeout, DateTime since) {
    _stallTimer?.cancel();
    _stallTimer = Timer(timeout, () async {
      if (_stallDisposed) {
        return;
      }
      if (!(player.state.buffering && player.state.playing)) {
        return;
      }
      final speed = await _cacheSpeed();
      final waited = DateTime.now().difference(since);
      if (PlaybackStallPolicy.keepWaiting(speed, waited)) {
        Log.d("缓冲中但仍有数据(${speed?.toStringAsFixed(0)}B/s)，"
            "再等 ${PlaybackStallPolicy.slowNetworkStep.inSeconds}s");
        _armStallTimer(PlaybackStallPolicy.slowNetworkStep, since);
        return;
      }
      _recoverFromStall(speed);
    });
  }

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
      // 以前这里只写日志：界面上就是无限转圈、什么都不说。若当前档是 H.265
      // 而电视解不动，换多少条线路都一样，退档才是唯一出路。
      if (_tryFallbackFromHevc()) {
        return;
      }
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
    // 复用现有的错误恢复链路：同线路重试 → 换线路
    mediaError("播放卡住太久");
    _stallTimer?.cancel();
    _armStallTimer(PlaybackStallPolicy.stallTimeout, _bufferingSince!);
  }

  void _armStableTimer() {
    _stableTimer?.cancel();
    _stableTimer = Timer(PlaybackStallPolicy.stableDuration, () {
      mediaErrorRetryCount = 0;
      _stallRecoveries = 0;
    });
  }

  /// 自救次数的归还通道。
  ///
  /// 不能只靠 [_armStableTimer]：它要求「不缓冲且playing」，而转圈时缓冲一直
  /// 是真，永远挂不上。于是三次用尽后彻底躺平，表现就是无限转圈、再不救。
  void _armStallCreditTimer() {
    _stallCreditTimer?.cancel();
    _stallCreditTimer = Timer(PlaybackStallPolicy.stableDuration, () {
      _stallRecoveries = 0;
    });
  }

  /// 起播守卫：开流后无条件计时一次。
  ///
  /// 电视上最常见的一种卡法是「没有画面、也不进缓冲」——mpv 卡在建连或
  /// 解封装，任何状态事件都不来，只看 buffering 的回调就永远发现不了。
  void _armStartupGuard() {
    _startupGuardTimer?.cancel();
    _startupGuardTimer = Timer(_startupGuardTimeout, () {
      _startupGuardTimer = null;
      if (_stallDisposed || isVod.value) {
        return;
      }
      if (_hasPicture) {
        return;
      }
      if (!player.state.playing) {
        return;
      }
      // H.265 档不必走「重试→换线→重新取流」那一圈：这类档的封装 ffmpeg
      // 就解不出来，换多少条线路都一样，直接退到能播的档
      if (_isHevcQuality && _tryFallbackFromHevc()) {
        return;
      }
      Log.d("起播 ${_startupGuardTimeout.inSeconds} 秒仍无画面，按卡死处理");
      _recoverFromStall(null);
    });
  }

  /// H.265 档给更短的起播耐心：起不来是确定性的，等满 20 秒只是多转一圈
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

  /// 换地址后按当前状态补挂卡死计时。
  ///
  /// 自动换线是从「正在转圈」发起的，buffering 一直是 true，换流后没有
  /// false→true 的边沿，[_onBufferingChanged] 不会再触发；而 [_resetStallState]
  /// 已经把旧计时器清掉，换完就没人看着这个流了。
  void _armStallFromCurrentState() {
    if (_stallDisposed || isVod.value) {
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

  void _resetStallState({bool keepRecoveries = false}) {
    _stallTimer?.cancel();
    _stallTimer = null;
    _startupGuardTimer?.cancel();
    _startupGuardTimer = null;
    _stallCreditTimer?.cancel();
    _stallCreditTimer = null;
    _stableTimer?.cancel();
    _stableTimer = null;
    _bufferingSince = null;
    if (!keepRecoveries) {
      _stallRecoveries = 0;
    }
  }

  @override
  void mediaError(String error) async {
    // 虎牙断流大多是 CDN 掐连接，旧签名一起作废：前两次「重开旧地址」
    // 注定白等两个来回（约 2 秒黑屏 + 两次失败），先换新签名直接回来。
    if (_claimBreakRefresh()) {
      mediaErrorRetryCount = 0;
      if (await _refreshPlayUrlAndResume()) {
        Log.d("播放失败，已用新签名在同一条线路上恢复");
        return;
      }
    }
    if (mediaErrorRetryCount < 2) {
      Log.d("播放失败，尝试第${mediaErrorRetryCount + 1}次刷新");
      if (mediaErrorRetryCount == 1) {
        
        await Future.delayed(const Duration(seconds: 1));
      }
      mediaErrorRetryCount += 1;
      
      setPlayer();
      return;
    }

    if (playUrls.length - 1 == currentLineIndex) {
      // 最后一条线路也报错：地址过期/断流时旧 URL 换线同样是死链，先重新取流
      _endRecoveries++;
      mediaErrorRetryCount = 0;
      if (_endRecoveries <= 3 && await _refreshPlayUrlAndResume()) {
        return;
      }
      final stillLive = await _probeLiveStatus();
      if (stillLive != false) {
        Log.d("播放失败但房间未确认下播(stillLive=$stillLive)");
      }
      if (_tryFallbackFromHevc()) {
        return;
      }
      errorMsg.value = "播放失败";
      SmartDialog.showToast("播放失败:$error");
    } else {
      var current = currentLineIndex.clamp(0, playUrls.length - 1);
      _failedLines.add(LiveLinePicker.identity(playUrls[current]));
      var next = _pickNextLine(from: current);
      if (next >= 0) {
        changePlayLine(next, auto: true);
        return;
      }
      // 没有可换的线路：直接重新取流，别在坏线路上继续转
      _endRecoveries++;
      mediaErrorRetryCount = 0;
      if (_endRecoveries <= 3 && await _refreshPlayUrlAndResume()) {
        return;
      }
      if (_tryFallbackFromHevc()) {
        return;
      }
      errorMsg.value = "播放失败";
      SmartDialog.showToast("播放失败:$error");
    }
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

  /// 读当前房间的关注备注（未关注为空）
  void loadFollowNote() {
    followNote.value =
        DBService.instance.followBox.get("${site.id}_$roomId")?.note ?? "";
  }

  /// 编辑备注：入口在菜单键打开的设置里「关注用户」下面
  Future<void> editFollowNote() async {
    final id = "${site.id}_$roomId";
    final follow = DBService.instance.followBox.get(id);
    if (follow == null) {
      SmartDialog.showToast("先在设置里打开「关注用户」，才能加备注");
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
    // 关注页与侧栏共用同一批对象，重算一遍避免还显示旧备注
    FollowUserService.instance.refreshData();
    EventBus.instance.emit(Constant.kUpdateFollow, id);
    SmartDialog.showToast(text.isEmpty ? "已清除备注" : "备注已保存");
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
    SmartDialog.showToast("已关注");
  }

  /// 取消关注用户
  void removeFollowUser() async {
    if (detail.value == null) {
      return;
    }
    
    
    

    var id = "${site.id}_$roomId";
    DBService.instance.deleteFollow(id);
    followed.value = false;
    EventBus.instance.emit(Constant.kUpdateFollow, id);
    SmartDialog.showToast("已取消关注");
  }

  void resetRoom(Site site, String roomId) async {
    await resetRoomAndWait(site, roomId);
  }

  Future<void> resetRoomAndWait(Site site, String roomId) async {
    if (this.site == site && this.roomId == roomId) {
      return;
    }

    rxSite.value = site;
    rxRoomId.value = roomId;
    // 立刻作废旧房间还没回来的请求，别等 loadData 才作废
    _roomToken++;

    
    liveDanmaku.stop();

    danmakuController?.clear();

    
    liveDanmaku = site.liveSite.getDanmaku();

    
    // stop/open 都加超时兜底：万一播放器内部卡住，不能让切换流程永远挂着，
    // 否则后续按键会被"正在切换"守卫吞掉，感觉又变成只能切一次
    await player.stop().timeout(const Duration(seconds: 5), onTimeout: () {});

    await loadData().timeout(const Duration(seconds: 12), onTimeout: () {});
    _resumeDanmaku();
    // 关键：加载遮罩一出现就把键盘焦点抢走了，遮罩关闭后焦点落在根节点，
    // 遥控器的上/下再按就没人接收 —— 表现就是"频道只能切一次"。
    _restoreFocus();
  }

  /// 把键盘焦点还给播放页；有弹窗在上面时让给弹窗
  void _restoreFocus() {
    if (isClosed) return;
    void restore() {
      if (isClosed) return;
      if (Get.isDialogOpen ?? false) return;
      focusNode.requestFocus();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => restore());
    // 遮罩收起有动画，稍后再补一次，确保焦点真的回到播放页
    Future.delayed(const Duration(milliseconds: 400), restore);
  }

  /// 频道切换游标：上一次切到的房间 id。
  /// 以前每次都用 indexWhere 在当前列表里找"自己"，一旦当前房间不在这个列表
  /// 里（从历史/搜索进来、或者开播状态还没刷新完），index 就是 -1，
  /// 于是每次都被顶回同一个频道 —— 表现就是"只能切一次"。
  String _channelCursorId = "";

  /// 可切换的频道：以「我的关注」全量为准（不再只看正在直播的），
  /// 关注为空时退回观看记录。这样关注里有几十个频道时能一路翻下去。
  List<_ChannelRef> _channelCandidates() {
    final follows = FollowUserService.instance.list;
    if (follows.isNotEmpty) {
      return follows
          .map((e) => _ChannelRef(e.id, e.siteId, e.roomId))
          .toList();
    }
    return DBService.instance
        .getHistores()
        .map((e) => _ChannelRef(e.id, e.siteId, e.roomId))
        .toList();
  }

  void nextChannel() => _switchChannel(1);

  void prevChannel() => _switchChannel(-1);

  /// step = 1 下一个，-1 上一个。切换后把游标记下来，
  /// 下次即使当前房间不在列表里，也能从上次的位置继续走。
  bool _switching = false;

  void _switchChannel(int step) async {
    if (_switching) {
      return;
    }
    final channels = _channelCandidates();
    if (channels.isEmpty) {
      SmartDialog.showToast("关注列表为空，暂时没有可切换的频道");
      return;
    }
    if (channels.length == 1) {
      SmartDialog.showToast("只有一个频道，无法切换");
      return;
    }
    var index =
        channels.indexWhere((e) => e.id == "${site.id}_$roomId");
    if (index < 0) {
      index = channels.indexWhere((e) => e.id == _channelCursorId);
    }
    if (index < 0) {
      // 当前房间和游标都不在列表里：下一个从第一个开始，上一个从最后一个开始
      index = step > 0 ? -1 : 0;
    }
    index = (index + step) % channels.length;
    if (index < 0) {
      index += channels.length;
    }
    final target = channels[index];
    if (target.id == "${site.id}_$roomId") {
      SmartDialog.showToast("只有一个频道，无法切换");
      return;
    }
    final targetSite = Sites.allSites[target.siteId];
    if (targetSite == null) {
      SmartDialog.showToast("该频道所属平台已下线");
      return;
    }
    _channelCursorId = target.id;
    _switching = true;
    try {
      await resetRoomAndWait(targetSite, target.roomId);
    } finally {
      _switching = false;
      _restoreFocus();
    }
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
      // 弹幕组件只在 paused 时停帧、不会自己恢复，回前台必须显式 resume
      _resumeDanmaku();
      isBackground = false;
    }
  }

  @override
  void onClose() {
    _qualityWatcher?.stop();
    liveDanmaku.stop();

    _stallDisposed = true;
    _douyuDisposed = true;
    _bufferingSubscription?.cancel();
    _pictureLogSubscription?.cancel();
    _resetStallState();
    unawaited(_closeDouyuProxy());
    danmakuController = null;
    super.onClose();
  }
}

/// 频道切换用的轻量引用：关注列表和历史记录都能转成它
class _ChannelRef {
  final String id;
  final String siteId;
  final String roomId;

  const _ChannelRef(this.id, this.siteId, this.roomId);
}
