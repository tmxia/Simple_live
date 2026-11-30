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
import 'package:simple_live_tv_app/services/douyu_account_service.dart';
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
  Timer? _douyuQualityTimer;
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

    super.onInit();
  }

  void refreshRoom() {
    

    liveDanmaku.stop();

    loadData().then((_) => _restoreFocus());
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

  /// 初始化播放器
  void getPlayQualites() async {
    final token = _roomToken;
    final loadSite = site;
    qualites.clear();
    currentQuality = -1;
    try {
      var playQualites =
          await loadSite.liveSite.getPlayQualites(detail: detail.value!);
      if (token != _roomToken || isClosed) {
        return;
      }

      if (playQualites.isEmpty) {
        SmartDialog.showToast("无法读取播放清晰度");
        return;
      }
      qualites.value = playQualites;
      _watchDouyuQualites();

      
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
    } catch (e) {
      Log.logPrint(e);
      SmartDialog.showToast("无法读取播放清晰度");
    }
  }

  /// 斗鱼的转码档位是**后来才开**的：刚开播/人少时只回「原画」，过一阵才有
  /// 蓝光/超清/高清（实测同一房间 40 分钟内从 2 档变 4 档）。进房只拿到一档时
  /// 定时再拉几次，出现新档位就补进列表（只追加，不动当前选择和播放）。
  void _watchDouyuQualites() {
    _douyuQualityTimer?.cancel();
    if (site.id != Constant.kDouyu) {
      return;
    }
    if (qualites.length > 1) {
      return;
    }
    final token = _roomToken;
    var attempt = 0;
    _douyuQualityTimer = Timer.periodic(const Duration(seconds: 15), (timer) async {
      attempt++;
      if (token != _roomToken || isClosed) {
        timer.cancel();
        return;
      }
      if (qualites.length > 1 || attempt > 4) {
        timer.cancel();
        return;
      }
      await tryRefreshDouyuQualites();
      if (qualites.length > 1) {
        timer.cancel();
      }
    });
  }

  /// 主动再拉一次斗鱼档位并合并进现有列表
  Future<void> tryRefreshDouyuQualites() async {
    if (site.id != Constant.kDouyu) {
      return;
    }
    // 档位已经很全（>=3 档）就不用每次开面板都去多等一次请求
    if (qualites.length > 2) {
      return;
    }
    final d = detail.value;
    final liveSite = site.liveSite;
    if (d == null || liveSite is! DouyuSite) {
      return;
    }
    final token = _roomToken;
    final playing = currentQuality >= 0 && currentQuality < qualites.length
        ? qualites[currentQuality].quality
        : "";
    try {
      final fresh = await liveSite
          .refreshPlayQualites(detail: d)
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

  void getPlayUrl() async {
    final token = _roomToken;
    final loadSite = site;
    playUrls.clear();
    currentQualityInfo.value = qualites[currentQuality].quality;
    currentLineInfo.value = "";
    currentLineIndex = -1;
    var playUrl;
    try {
      playUrl = await loadSite.liveSite
          .getPlayUrls(detail: detail.value!, quality: qualites[currentQuality]);
    } catch (e) {
      print("拉取播放地址异常: $e");
      SmartDialog.showToast("获取播放地址失败，请尝试切换线路");
      return;
    }
    // 线路是从旧房间拉的：丢掉，别把上一集的地址塞进新房间
    if (token != _roomToken || isClosed) {
      return;
    }
    if (playUrl.urls.isEmpty) {
      SmartDialog.showToast("无法读取播放地址");
      return;
    }
    _checkDouyuAuth();
    playUrls.value = playUrl.urls;
    playHeaders = playUrl.headers;
    // 恢复该站点上次使用的线路（两端各自记忆，互不影响）
    var lastLine = PlayerMemory.instance.lastLine(site.id);
    currentLineIndex = lastLine < playUrl.urls.length ? lastLine : 0;
    currentLineInfo.value = "线路${currentLineIndex + 1}";
    
    mediaErrorRetryCount = 0;
    _resetStallState();
    _pictureStep = 0;
    _softwareDecoded = false;
    setPlayer();
  }

  /// 斗鱼票据没生效时提示一次
  var _douyuAuthTipShown = false;

  /// 匿名看斗鱼只提示一次，别每进一个房间都弹
  static bool _douyuAnonymousTipShown = false;

  void _checkDouyuAuth() {
    if (site.id != Constant.kDouyu) {
      return;
    }
    final liveSite = site.liveSite;
    if (liveSite is! DouyuSite) {
      return;
    }
    final account = DouyuAccountService.instance;
    if (!account.hasAuth.value) {
      // 本来就没填票据：是「没登录」而不是「授权失效」。斗鱼对匿名把原画压成
      // 降档流是服务端行为，别再报「未生效」，说明怎么拿原画即可。
      if (_douyuAnonymousTipShown) {
        return;
      }
      _douyuAnonymousTipShown = true;
      final label = liveSite.lastDowngradeLabel;
      SmartDialog.showToast(
          "斗鱼未登录：匿名只给${label.isEmpty ? "降档" : "「$label」"}画质，登录后可看原画");
      return;
    }
    if (!liveSite.authNotEffective) {
      // 这次确实拿到了票据对应的原画：清掉「已失效」，不用重进设置页
      account.clearInvalid();
      return;
    }
    if (_douyuAuthTipShown) {
      return;
    }
    _douyuAuthTipShown = true;
    final label = liveSite.lastDowngradeLabel;
    SmartDialog.showToast(liveSite.lastAuthRejected
        ? "斗鱼授权已失效，已按未登录取流，请在设置中重新填写或从手机同步"
        : "斗鱼授权未生效，仅拿到${label.isEmpty ? "降档" : "「$label」"}画质");
    account.markInvalid();
  }

  void changePlayLine(int index) {
    currentLineIndex = index;
    PlayerMemory.instance.setLastLine(site.id, index);
    
    mediaErrorRetryCount = 0;
    _resetStallState();
    setPlayer();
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
        playReplayItem(qualities.first);
      } else {
        SmartDialog.showToast("无法获取地址");
      }
    } catch (e) {
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast("播放失败: $e");
    }
  }

  void playReplayItem(LivePlayQuality quality) {
    qualites.clear();
    qualites.add(quality);
    currentQuality = 0;
    isVod.value = true;
    
    var qData = quality.data;
    if (qData["pages"] != null) {
      vodPages.assignAll((qData["pages"] as List).map((e) => Map<String, dynamic>.from(e)).toList());
    }
    if (qData["bvid"] != null) {
      currentReplayBvid = qData["bvid"].toString();
    }

    String url = qData["url"].toString();
    playUrls.clear();
    playUrls.add(url);
    
    currentLineIndex = 0;
    currentLineInfo.value = "默认线路";
    setPlayer(); 
  }

  Future<void> changeVodPage(int index) async {
    if (!isVod.value || index < 0 || index >= vodPages.length) return;
    var targetCid = vodPages[index]["cid"].toString();
    SmartDialog.showLoading(msg: "加载选集...");
    
    try {
      if (site.liveSite is BiliBiliSite) {
        var url = await (site.liveSite as BiliBiliSite).getReplayUrlByCid(currentReplayBvid, targetCid);
        if (url.isNotEmpty) {
          playUrls.clear();
          playUrls.add(url);
          currentLineIndex = 0;
          vodCurrentIndex.value = index;
          await setPlayer();
          SmartDialog.dismiss(status: SmartStatus.loading);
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

    await prepareStream([url]);
    _pictureGuard.opened();

    await player.open(
      Media(
        url,
        httpHeaders: playHeaders,
      ),
    );

    Log.d("播放链接\r\n：$url");
  }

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
    if (mediaErrorRetryCount < 2) {
      Log.d("播放结束，尝试第${mediaErrorRetryCount + 1}次刷新");
      if (mediaErrorRetryCount == 1) {
        
        await Future.delayed(const Duration(seconds: 1));
      }
      mediaErrorRetryCount += 1;
      
      setPlayer();
      return;
    }

    Log.d("播放结束");
    
    if (playUrls.length - 1 == currentLineIndex) {
      liveStatus.value = false;
    } else {
      changePlayLine(currentLineIndex + 1);

      
    }
  }

  int mediaErrorRetryCount = 0;

  // ---- 静默卡死判定（缓冲超时 + 慢网宽限）----
  StreamSubscription<bool>? _bufferingSubscription;
  Timer? _stallTimer;
  Timer? _stableTimer;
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
        _armStableTimer();
      }
      return;
    }
    // 用户主动暂停时的缓冲不算卡死
    if (!player.state.playing) {
      return;
    }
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
      Log.d("卡死自动恢复已达上限，等待用户手动刷新");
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

  void _resetStallState() {
    _stallTimer?.cancel();
    _stallTimer = null;
    _stableTimer?.cancel();
    _stableTimer = null;
    _bufferingSince = null;
    _stallRecoveries = 0;
  }

  @override
  void mediaError(String error) async {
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
      errorMsg.value = "播放失败";
      SmartDialog.showToast("播放失败:$error");
    } else {
      
      
      changePlayLine(currentLineIndex + 1);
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
      isBackground = false;
    }
  }

  @override
  void onClose() {
    _douyuQualityTimer?.cancel();
    liveDanmaku.stop();

    _stallDisposed = true;
    _bufferingSubscription?.cancel();
    _pictureLogSubscription?.cancel();
    _resetStallState();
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
