import 'dart:async';
import 'dart:io';

import 'package:canvas_danmaku/canvas_danmaku.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/material.dart';
import 'package:simple_live_tv_app/app/controller/base_controller.dart';
import 'package:get/get.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:simple_live_tv_app/app/controller/app_settings_controller.dart';
import 'package:simple_live_tv_app/app/log.dart';
import 'package:simple_live_shared/simple_live_shared.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

mixin PlayerMixin {
  GlobalKey<VideoState> globalPlayerKey = GlobalKey<VideoState>();
  RxInt videoRefreshTick = 0.obs;
  GlobalKey globalDanmuKey = GlobalKey();

  /// 视频信息浮层开关（左上角，每秒读一次 mpv 属性）
  RxBool showVideoStats = LocalStorageService.instance
      .getValue(LocalStorageService.kShowVideoStats, false)
      .obs;

  void setShowVideoStats(bool value) {
    showVideoStats.value = value;
    LocalStorageService.instance
        .setValue(LocalStorageService.kShowVideoStats, value);
  }

  /// 播放器实例
  late var player = _createPlayer();

  Player _createPlayer() {
    // 换了一个播放器实例，通用参数得重写一遍
    _baseTuningApplied = false;
    return Player(
      configuration: PlayerConfiguration(
        title: "Simple Live Player",
        // 缓冲区大小接设置项（此前 TV 写死 64MB，设置里的“缓冲大小”是死开关）
        bufferSize: AppSettingsController.instance.playerBufferSize.value *
            1024 *
            1024,
      ),
    );
  }

  /// 初始化播放器并写通用 mpv 属性
  ///
  /// 参数表在 shared 的 StreamTuning 里只有一份，两端写同一张表：
  /// TV 端此前缺过 mediacodec-surface-iostream（Android 零拷贝直贴 Surface）、
  /// back-bytes 上限、探测大小与 cache-pause-wait，大码率直播（抖音原画）
  /// 更容易掉帧——这类「一端有、一端没有」的走样以后不会再出现。
  /// 通用参数是否已写进**当前这个**播放器实例：换线路/换清晰度不再重写一遍，
  /// 底层播放器硬重建（_createPlayer）时复位
  bool _baseTuningApplied = false;

  Future<void> initializePlayer() async {
    var pp = player.platform as NativePlayer;

    if (_baseTuningApplied) {
      return;
    }
    // 键值互不依赖，逐条 await 等于把二十来次平台通道往返串起来。电视上单次
    // 往返十几毫秒，光写参数就要几百毫秒，都压在 open 之前 → 起播白等
    await Future.wait(
      StreamTuning.baseOptions(
        lowEnd: Platform.numberOfProcessors <= 4,
        android: Platform.isAndroid,
      ).entries.map((e) => pp.setProperty(e.key, e.value)),
    );
    _baseTuningApplied = true;
  }

  /// 写进 mpv 的解码器。真正的生效值靠 hwdec-current 读回核对：
  /// mpv 起不来会自己静默回退，写进去的字符串不等于实际在跑的那个
  String _currentHwdec = "";

  /// 花屏/解码失败自动切软解后置位：之后每次重开都按软解走，
  /// 否则按流类型补参数时会把 hwdec 又写回硬解
  bool softwareDecodeForced = false;

  /// 零拷贝在这台电视上没生效/失败过就不再试，避免每次开流都白试一遍。
  /// 记在本地存储里：controller 每个房间新建，只存实例字段等于每次进房都
  /// 重新试一次零拷贝、再重开一次，不支持的电视反而更慢
  static const String _kZeroCopyUnsupported = "decoderZeroCopyUnsupported";

  bool _zeroCopyDisabled =
      LocalStorageService.instance.getValue(_kZeroCopyUnsupported, false);

  /// 解码器生效校验计时器（开流 2.5 秒后读一次 hwdec-current）
  Timer? _hwdecCheckTimer;

  /// 改 hwdec 只对「下一个」解码器生效，要真降级必须把当前流重开一遍。
  /// 页面在 onInit 里把自己的重开入口注册进来（同一个 controller，不绕圈）
  Future<void> Function()? reopenStream;

  /// 兼容模式 = vo=mediacodec_embed：解码器解出的帧直接贴到 SurfaceView，
  /// 整条 vo_gpu 渲染管线被绕开。它只认非 copy 的 mediacodec，
  /// 写 mediacodec-copy / no 都是黑屏，所以这条通道上没有「降级」这一说
  bool get _embedSurface =>
      AppSettingsController.instance.playerCompatMode.value;

  /// 按直播流类型补参数（打开新地址前调用）：HLS 先攒缓冲再播，FLV 直接开播
  Future<void> applyStreamTuning(List<String> urls, {bool vod = false}) async {
    try {
      if (player.platform is! NativePlayer) {
        return;
      }
      final pp = player.platform as NativePlayer;
      final hls = StreamTuning.isHls(urls);
      // 同上：这些键互不依赖，并发写，别把通道往返串成一条队
      await Future.wait(
        StreamTuning.streamOptions(hls: hls)
            .entries
            .map((e) => pp.setProperty(e.key, e.value)),
      );
      await _applyHwdec(pp, hls: hls, vod: vod);
    } catch (e) {
      Log.logPrint("applyStreamTuning: $e");
    }
  }

  /// 按「VO 通道 + 流类型」选解码器，写完还要读回校验（见 _armHwdecCheck）。
  ///
  /// mpv 的三档解码，别把 copy 当成软解：
  /// · hwdec=no —— 软解。ffmpeg 在 CPU 解码，YUV 帧在内存里。
  /// · hwdec=mediacodec-copy —— 硬解 + 回拷。MediaCodec 解出的 YUV 拷回内存，
  ///   再由 vo_gpu 上传成纹理；兼容一切 VO/滤镜/截图，代价是每帧一次整帧回拷。
  /// · hwdec=mediacodec —— 硬解 + 零拷贝。帧留在 Surface，靠 EGL 互操作
  ///   （eglGetNativeClientBufferANDROID → EGLImage → GL 纹理）直接成纹理，
  ///   要求 vo=gpu + gpu-context=android，或者 vo=mediacodec_embed。
  /// 所以「不带 copy」不是软解，它是最省一次回拷的硬解；但零拷贝的互操作要在
  /// 这台电视的 EGL 上初始化，起不来时 mpv 会按 baseOptions 里的
  /// hwdec-software-fallback=1 静默退回软解继续播 —— 那才是「设了 mediacodec
  /// 却在软解」的来源，也正是 1080P HLS 在部分电视上卡的原因。不读回就无法区分。
  Future<void> _applyHwdec(
    NativePlayer pp, {
    required bool hls,
    required bool vod,
  }) async {
    _hwdecCheckTimer?.cancel();
    if (_embedSurface) {
      // 这一路不覆盖也不降级：mediacodec_embed 只认 mediacodec（非 copy）
      _currentHwdec = "mediacodec";
      return;
    }
    String target;
    if (softwareDecodeForced) {
      target = "no";
    } else if (!AppSettingsController.instance.hardwareDecode.value) {
      target = "no";
    } else if (!Platform.isAndroid) {
      target = "auto-safe";
    } else if (!_zeroCopyDisabled) {
      // 直播同样先试零拷贝。copy 通道每帧都要把整帧 YUV 拷回内存再上传纹理，
      // 电视的 CPU/内存带宽比手机紧得多：起播更慢、60 帧源更容易掉帧。手机端
      // 一直走的就是零拷贝（media_kit 在 Android 的默认 hwdec=mediacodec），
      // 这正是「同一个斗鱼源，电视进入正常播放明显比手机慢」的结构性来源。
      // 起不来时 mpv 会静默退回软解，读回 hwdec-current=no 就降级回 copy，
      // 判定时机见首帧探测 + _armHwdecCheck 的 3 秒兜底。
      target = "mediacodec";
    } else {
      target = "mediacodec-copy";
    }
    await pp.setProperty("hwdec", target);
    _currentHwdec = target;
    Log.d("解码器：$target（${hls ? "HLS" : "连续流"}${vod ? "/回放" : "/直播"}）");
    if (target == "mediacodec") {
      _hwdecProbedOnFirstFrame = false;
      _armHwdecCheck(pp);
    }
  }

  /// 首帧到达时读一次 hwdec-current：不支持的电视不必等满 3 秒才降级，
  /// 少一次「先卡 3 秒、再重开」的等待
  bool _hwdecProbedOnFirstFrame = false;

  Future<void> _probeHwdecOnFirstFrame() async {
    if (_embedSurface ||
        _hwdecProbedOnFirstFrame ||
        _currentHwdec != "mediacodec") {
      return;
    }
    final pp = player.platform;
    if (pp is! NativePlayer) {
      return;
    }
    _hwdecProbedOnFirstFrame = true;
    final actual = await _probeHwdec(pp);
    if (actual == "mediacodec") {
      Log.d("零拷贝解码已生效（首帧读回）");
      _hwdecCheckTimer?.cancel();
      return;
    }
    // 读到空值/别的值多半是上一路解码器还没换下来，交给 3 秒兜底再判
    if (actual != null && actual == "no") {
      _degradeZeroCopy(actual);
    }
  }

  /// 零拷贝到底有没有真的在跑：开流 3 秒后读 mpv 的 hwdec-current。
  /// 只有读到 no（mpv 明确退回软解）才降级；读到别的值多半是上一路解码器
  /// 还没换下来（比如刚从直播 copy 切到回放），再给 3 秒看一眼，不做判断
  void _armHwdecCheck(NativePlayer pp) {
    _hwdecCheckTimer = Timer(const Duration(seconds: 3), () async {
      if (_embedSurface || _currentHwdec != "mediacodec") {
        return;
      }
      final actual = await _probeHwdec(pp);
      if (actual == null) {
        return;
      }
      if (actual == "mediacodec") {
        Log.d("零拷贝解码已生效（hwdec-current=mediacodec）");
        return;
      }
      if (actual != "no") {
        _hwdecCheckTimer = Timer(const Duration(seconds: 3), () async {
          if (_embedSurface || _currentHwdec != "mediacodec") {
            return;
          }
          final again = await _probeHwdec(pp);
          if (again == null) {
            return;
          }
          if (again == "mediacodec") {
            Log.d("零拷贝解码已生效（hwdec-current=mediacodec）");
          } else if (again == "no") {
            _degradeZeroCopy(again);
          }
        });
        return;
      }
      _degradeZeroCopy(actual);
    });
  }

  /// 读 mpv 实际在用的解码器；拿不到（还没解出第一帧）返回 null
  Future<String?> _probeHwdec(NativePlayer pp) async {
    try {
      final value = (await pp.getProperty("hwdec-current")).trim();
      return value.isEmpty ? null : value;
    } catch (_) {
      return null;
    }
  }

  /// 零拷贝没生效：退回 copy 并且必须重开当前流（改属性只影响下一个解码器）
  void _degradeZeroCopy(String actual) {
    if (_embedSurface) {
      return;
    }
    _zeroCopyDisabled = true;
    LocalStorageService.instance.setValue(_kZeroCopyUnsupported, true);
    _currentHwdec = "mediacodec-copy";
    Log.w("零拷贝没生效（hwdec-current=$actual），退回 mediacodec-copy 并重开");
    (player.platform as NativePlayer)
        .setProperty("hwdec", "mediacodec-copy")
        .then((_) => reopenStream?.call());
  }

  /// 解码器打不开（有些电视的 MediaCodec 不接受这条通道）时的降级：
  /// 零拷贝 → copy → 软解，每次改属性都要重开当前流才生效
  void _fallbackHwdecOnCodecError() {
    if (_embedSurface) {
      // 兼容模式下没有合法降级（embed 只认 mediacodec），只能提示关掉它
      Log.w("兼容模式下解码失败：这台机型可能不支持直贴 Surface，建议关闭兼容模式");
      return;
    }
    final next = _currentHwdec == "mediacodec" ? "mediacodec-copy" : "no";
    if (next == "mediacodec-copy") {
      _zeroCopyDisabled = true;
      LocalStorageService.instance.setValue(_kZeroCopyUnsupported, true);
    } else {
      // 连 copy 都起不来就固定软解，别在每次重开时反复试硬解
      softwareDecodeForced = true;
    }
    _hwdecCheckTimer?.cancel();
    _currentHwdec = next;
    (player.platform as NativePlayer)
        .setProperty("hwdec", next)
        .then((_) => reopenStream?.call());
    Log.w("解码失败，已降级为 $next 并重开");
  }

  /// 打开一路流前的固定顺序：先建参数，再按流类型补参数。
  /// 两端入口都走这里，避免哪天顺序被改反（反了 HLS 首播会先出一帧再卡住）
  Future<void> prepareStream(List<String> urls, {bool vod = false}) async {
    await initializePlayer();
    await applyStreamTuning(urls, vod: vod);
  }

  /// 视频控制器
  late var videoController = _createVideoController();

  VideoController _createVideoController() {
    return VideoController(
      player,
      configuration: AppSettingsController.instance.playerCompatMode.value
          ? const VideoControllerConfiguration(
              vo: 'mediacodec_embed',
              hwdec: 'mediacodec',
              androidAttachSurfaceAfterVideoParameters: false,
              width: 1920,
              height: 1080,
            )
          : VideoControllerConfiguration(
              enableHardwareAcceleration:
                  AppSettingsController.instance.hardwareDecode.value,
              androidAttachSurfaceAfterVideoParameters: false,
              width: 1920,
              height: 1080,
            ),
    );
  }
}
mixin PlayerStateMixin on PlayerMixin {
  /// 是否显示弹幕
  RxBool showDanmakuState = false.obs;

  /// 是否显示控制器
  RxBool showControlsState = false.obs;

  /// 是否显示设置窗口
  RxBool showSettingState = false.obs;

  /// 是否显示弹幕设置窗口
  RxBool showDanmakuSettingState = false.obs;

  /// 是否处于锁定控制器状态
  RxBool lockControlsState = false.obs;

  /// 是否处于全屏状态
  RxBool fullScreenState = false.obs;

  /// 显示手势Tip
  RxBool showGestureTip = false.obs;

  /// 手势Tip文本
  RxString gestureTipText = "".obs;

  /// 显示提示底部Tip
  RxBool showBottomTip = false.obs;

  /// 提示底部Tip文本
  RxString bottomTipText = "".obs;

  /// 自动隐藏控制器计时器
  Timer? hideControlsTimer;

  /// 自动隐藏提示计时器
  Timer? hideSeekTipTimer;

  Widget? danmakuView;

  var showQualites = false.obs;
  var showLines = false.obs;

  /// 隐藏控制器
  void hideControls() {
    showControlsState.value = false;
    hideControlsTimer?.cancel();
  }

  void setLockState() {
    lockControlsState.value = !lockControlsState.value;
    if (lockControlsState.value) {
      showControlsState.value = false;
    } else {
      showControlsState.value = true;
    }
  }

  /// 显示控制器
  void showControls() {
    showControlsState.value = true;
    resetHideControlsTimer();
  }

  /// 开始隐藏控制器计时
  /// - 当点击控制器上时功能时需要重新计时
  void resetHideControlsTimer() {
    hideControlsTimer?.cancel();

    hideControlsTimer = Timer(
      const Duration(
        seconds: 5,
      ),
      hideControls,
    );
  }

  void updateScaleMode() {
    var boxFit = BoxFit.contain;
    double? aspectRatio;
    // 只有拿到有效的宽高才用真实比例；0 / 异常值一律交给 media_kit
    // 自己判断（传 null），否则会算出 NaN / Infinity 把画面撑坏。
    final width = player.state.width;
    final height = player.state.height;
    if (width != null && height != null && width > 0 && height > 0) {
      final ratio = width / height;
      if (ratio.isFinite && ratio > 0.1 && ratio < 10) {
        aspectRatio = ratio;
      }
    }

    if (AppSettingsController.instance.scaleMode.value == 0) {
      boxFit = BoxFit.contain;
    } else if (AppSettingsController.instance.scaleMode.value == 1) {
      boxFit = BoxFit.fill;
    } else if (AppSettingsController.instance.scaleMode.value == 2) {
      boxFit = BoxFit.cover;
    } else if (AppSettingsController.instance.scaleMode.value == 3) {
      boxFit = BoxFit.contain;
      aspectRatio = 16 / 9;
    } else if (AppSettingsController.instance.scaleMode.value == 4) {
      boxFit = BoxFit.contain;
      aspectRatio = 4 / 3;
    }
    globalPlayerKey.currentState?.update(
      aspectRatio: aspectRatio,
      fit: boxFit,
    );
  }
}
mixin PlayerDanmakuMixin on PlayerStateMixin {
  /// 弹幕控制器
  DanmakuController? danmakuController;

  void initDanmakuController(DanmakuController e) {
    danmakuController = e;
    
    
    
    
    
    
    
    
    
  }

  void updateDanmuOption(DanmakuOption? option) {
    if (danmakuController == null || option == null) return;
    danmakuController!.updateOption(option);
  }

  void disposeDanmakuController() {
    danmakuController?.clear();
  }

  void addDanmaku(List<DanmakuContentItem> items) {
    if (!showDanmakuState.value) {
      return;
    }
    for (var item in items) {
      danmakuController?.addDanmaku(item);
    }
  }
}
mixin PlayerSystemMixin on PlayerMixin, PlayerStateMixin, PlayerDanmakuMixin {
  final DeviceInfoPlugin deviceInfo = DeviceInfoPlugin();

  /// 初始化一些系统状态
  void initSystem() async {
    
    WakelockPlus.enable();

    
    resetHideControlsTimer();
  }

  /// 释放一些系统状态
  Future resetSystem() async {
    await WakelockPlus.disable();
  }

  /// 是否是IOS16以下
  Future<bool> beforeIOS16() async {
    if (Platform.isIOS) {
      var info = await deviceInfo.iosInfo;
      var version = info.systemVersion;
      var versionInt = int.tryParse(version.split('.').first) ?? 0;
      return versionInt < 16;
    } else {
      return false;
    }
  }
}

class PlayerController extends BaseController
    with PlayerMixin, PlayerStateMixin, PlayerDanmakuMixin, PlayerSystemMixin {
  @override
  void onInit() {
    initSystem();
    initStream();
    super.onInit();
  }

  var width = 0.obs;
  var height = 0.obs;

  StreamSubscription<String>? _errorSubscription;
  StreamSubscription? _completedSubscription;
  StreamSubscription? _widthSubscription;
  StreamSubscription? _heightSubscription;
  StreamSubscription? _logSubscription;

  void initStream() {
    _errorSubscription = player.stream.error.listen((event) {
      if (event.contains('Could not open codec') || event.contains('Failed to open')) {
        _fallbackHwdecOnCodecError();
      }
      
      if (event.contains('Could not open/initialize audio device') ||
          event.contains('audio device')) {
        Log.w("音频设备异常，尝试恢复: $event");
        (player.platform as NativePlayer).setProperty('ao', 'opensles');
      }
    
        if (event.contains('stream') || event.contains('HTTP') || event.contains('Connection')) {
          _attemptReconnect();
        }
      });

    _completedSubscription = player.stream.completed.listen((event) {
      if (event) {
        mediaEnd();
      }
    });
    _logSubscription = player.stream.log.listen((event) {
      Log.d("播放器日志：$event");
    });
    _widthSubscription = player.stream.width.listen((event) {
      Log.w(
          'width:$event  W:${(player.state.width)}  H:${(player.state.height)}');
      width.value = event ?? 0;
      if (event != null && event > 0) {
        _probeHwdecOnFirstFrame();
      }
    });
    _heightSubscription = player.stream.height.listen((event) {
      Log.w(
          'height:$event  W:${(player.state.width)}  H:${(player.state.height)}');
      height.value = event ?? 0;
      
      
    });
  }

  bool _isReconnecting = false;
    Future<void> _attemptReconnect() async {
      if (_isReconnecting) return;
      _isReconnecting = true;
      try {
        if (player.state.playlist.medias.isNotEmpty) {
          final currentUri = player.state.playlist.medias.first.uri;
          Log.w("检测到直播流中断，准备强制重连: $currentUri");
          await player.stop();
          await Future.delayed(const Duration(seconds: 2));
          await player.open(Media(currentUri));
          Log.i("重连成功");
        }
      } catch (e) {
        Log.e("重连失败: $e", StackTrace.current);
      } finally {
        _isReconnecting = false;
      }
    }

void disposeStream() {
    _errorSubscription?.cancel();
    _completedSubscription?.cancel();
    _widthSubscription?.cancel();
    _heightSubscription?.cancel();
    _logSubscription?.cancel();
  }

  void mediaEnd() {}

  void mediaError(String error) {
    WakelockPlus.disable();
    if (error.contains('audio device') || error.contains('Could not open codec')) return;
    if (_isReconnecting) return;
    _isReconnecting = true;
    Future(() async {
      try {
        if (player.state.playlist.medias.isNotEmpty) {
          final currentUri = player.state.playlist.medias.first.uri;
          Log.w("检测到直播流中断: $error, 准备彻底重建底层渲染器: $currentUri");
          
          // 播放列表先留一份：Media 对象里带着 httpHeaders（B 站 referer、
          // 虎牙 Cookie），重建后要原样播回去，否则平台侧 403 就是一直转圈
          final oldPlaylist = player.state.playlist;
          final oldPlayer = player;
          disposeStream();
          
          await oldPlayer.stop();
          await oldPlayer.dispose();
          
          player = _createPlayer();
          videoController = _createVideoController();
          
          initStream();
          update(); 
          
          await prepareStream(oldPlaylist.medias.map((e) => e.uri).toList());
          await player.open(Playlist(oldPlaylist.medias));
          Log.i("底层播放器硬重建成功");
        }
      } catch (e) {
        Log.e("重建播放器失败: $e", StackTrace.current);
      } finally {
        _isReconnecting = false;
      }
    });
  }

  @override
  void onClose() async {
    Log.w("TV播放器关闭");
    disposeStream();
    disposeDanmakuController();
    try {
      await player.stop();
    } catch (e) {
      
    }
    await player.dispose();
    await resetSystem();
    super.onClose();
  }
}
