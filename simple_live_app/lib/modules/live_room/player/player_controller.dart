import 'dart:async';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:floating/floating.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:image_gallery_saver_plus/image_gallery_saver_plus.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:canvas_danmaku/canvas_danmaku.dart';
import 'package:volume_controller/volume_controller.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:simple_live_app/app/controller/app_settings_controller.dart';
import 'package:simple_live_app/app/controller/base_controller.dart';
import 'package:simple_live_app/app/custom_throttle.dart';
import 'package:simple_live_app/app/log.dart';
import 'package:simple_live_app/app/volume_boost.dart';
import 'package:simple_live_shared/simple_live_shared.dart';
import 'package:simple_live_app/app/utils.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:window_manager/window_manager.dart';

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

  /// 通用参数是否已写进**当前这个**播放器实例：换线路/换清晰度不再重写一遍，
  /// 底层播放器硬重建（_createPlayer）时复位
  bool _baseTuningApplied = false;

  /// 播放器实例
  late var player = _createPlayer();

  Player _createPlayer() {
    // 换了一个播放器实例，通用参数得重写一遍
    _baseTuningApplied = false;
    return Player(
      configuration: PlayerConfiguration(
        title: "Simple Live Player",
        logLevel: AppSettingsController.instance.logEnable.value
            ? MPVLogLevel.info
            : MPVLogLevel.error,
        // 缓冲区大小接设置项（此前设置里的“缓冲大小”没有任何代码引用）
        bufferSize: AppSettingsController.instance.playerBufferSize.value *
            1024 *
            1024,
      ),
    );
  }

  /// 初始化播放器：先写端内自定的输出参数（ao），再按 shared 的参数表写通用项
  Future<void> initializePlayer() async {
    var pp = player.platform as NativePlayer;

    if (!_baseTuningApplied) {
      if (AppSettingsController.instance.customPlayerOutput.value) {
        await (player.platform as dynamic).setProperty(
          'ao',
          AppSettingsController.instance.audioOutputDriver.value,
        );
      }

      // 键值互不依赖，逐条 await 等于把二十来次平台通道往返串起来，全部压在
      // open 之前。并发写省下的就是起播前白等的那段时间
      await Future.wait(
        StreamTuning.baseOptions(
          lowEnd: Platform.numberOfProcessors <= 4,
          android: Platform.isAndroid,
        ).entries.map((e) => pp.setProperty(e.key, e.value)),
      );
      _baseTuningApplied = true;
    }

    // 音量增强：先放开 mpv 的音量上限，后面 setVolume 超过 100 才不会被截
    await VolumeBoost.apply(player);
    // 上限放开后补写一次：onInit 里写音量时 mpv 还是默认的 130
    await player.setVolume(
      AppSettingsController.instance.playerVolume.value,
    );
  }

  /// 按直播流类型补参数（打开新地址前调用）
  ///
  /// HLS 按整段（2~6 秒）下载：先攒够 `cache-pause-wait` 再播，避免「一开播卡一下」；
  /// FLV 是连续流，直接开播、尽快出画面，但缓冲与预读留足余量。
  Future<void> applyStreamTuning(List<String> urls) async {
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
    } catch (e) {
      Log.logPrint("applyStreamTuning: $e");
    }
  }

  /// 打开一路直播流前的固定顺序：先建参数，再按流类型补参数。
  /// 两端入口都走这里，避免哪天顺序被改反（反了 HLS 首播会先出一帧再卡住）
  Future<void> prepareStream(List<String> urls) async {
    await initializePlayer();
    await applyStreamTuning(urls);
    await prepareCompatSurface();
  }

  /// 兼容模式（vo=mediacodec_embed）必须先有 Surface 才能开解码器。
  ///
  /// 这里在开流前用同一个平台通道把 Surface 先按首帧尺寸建出来；之后真实视频
  /// 参数到了，包内逻辑照旧重新 SetSurfaceSize 调整尺寸。
  ///
  /// 两点已经在真机上核实（Mate 60 / 海思 kirin9000s 的日志）：
  /// 1. 以前 Surface 要等第一帧参数才建，而 embed 没 Surface 就出不了第一帧，
  ///    环形依赖 →「音频在走、分辨率/帧率/编码全是 -」。预建就是为了解开它。
  /// 2. 解开之后还有第二层：海思的 `OMX.hisi.video.decoder.avc` 带着
  ///    SurfaceProducer(ImageReader) 那块 Surface 时，MediaCodec.start() 直接抛
  ///    IllegalArgumentException("start failed")，解码器压根起不来。所以仓库内
  ///    对 media_kit_video 打了一个小补丁（packages/media_kit_video），把安卓侧
  ///    纹理换回 TextureRegistry.SurfaceTextureEntry —— 也就是 ExoPlayer 在华为
  ///    上一直走的那条老路。这段预建逻辑在两种 Surface 下都成立，不需要跟着改。
  Future<void> prepareCompatSurface() async {
    if (!AppSettingsController.instance.playerCompatMode.value ||
        compatUnavailable ||
        AppSettingsController.instance.customPlayerOutput.value) {
      return;
    }
    try {
      // 触发 VideoController 创建（构造函数内部会异步执行 VideoOutputManager.Create）
      final vc = videoController;
      for (var i = 0; i < 50; i++) {
        if (vc.notifier.value != null) {
          break;
        }
        await Future.delayed(const Duration(milliseconds: 40));
      }
      if (vc.notifier.value == null) {
        Log.w("兼容模式：VideoController 未就绪，跳过预建 Surface");
        return;
      }
      final handle = await player.handle;
      await const MethodChannel('com.alexmercerind/media_kit_video').invokeMethod(
        'VideoOutputManager.SetSurfaceSize',
        {
          'handle': handle.toString(),
          'width': '1920',
          'height': '1080',
        },
      );
      Log.d("兼容模式：已预建 Surface 1920x1080，embed 不等第一帧");
    } catch (e) {
      Log.e("兼容模式预建 Surface 失败: $e", StackTrace.current);
    }
  }

  /// 兼容模式在这台机型上确认出不了画面后置位：本次会话不再走 embed 通道。
  /// 播放器被硬重建时 _createVideoController 会重跑，没有这个标记就会
  /// 又按用户设置建回 mediacodec_embed，再黑一次。
  bool compatUnavailable = false;

  /// 视频控制器
  late var videoController = _createVideoController();

  VideoController _createVideoController() {
    return VideoController(
      player,
      configuration: AppSettingsController.instance.customPlayerOutput.value
          ? VideoControllerConfiguration(
              vo: AppSettingsController.instance.videoOutputDriver.value,
              hwdec: AppSettingsController.instance.videoHardwareDecoder.value,
            )
          : AppSettingsController.instance.playerCompatMode.value &&
                  !compatUnavailable
              // 兼容模式 = vo=mediacodec_embed：解码器解出的帧直接贴 Surface。
              // 参数与 TV 端保持一致（TV 是这条通道的已验证形态）：显式关掉
              // 「等视频参数出来再挂 Surface」，并给一个确定的首帧尺寸，
              // 否则万一起不来就是「有声音、没画面、HUD 全是 -」。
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
                ),
    );
  }
}

mixin PlayerStateMixin on PlayerMixin {
  bool isDragging = false;
  double dragStartX = 0.0;
  Duration dragStartPosition = Duration.zero;
  Duration dragTargetPosition = Duration.zero;
  ///音量控制条计时器
  Timer? hidevolumeTimer;

  /// 是否进入桌面端小窗
  RxBool smallWindowState = false.obs;

  /// 是否显示弹幕
  RxBool showDanmakuState = false.obs;

  /// 是否为点播(回放)模式
  RxBool isVod = false.obs;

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

  /// 是否为竖屏直播间
  var isVertical = false.obs;

  Widget? danmakuView;

  var showQualites = false.obs;
  var showLines = false.obs;

  /// 隐藏控制器
  void onHorizontalDragStart(DragStartDetails details) {
    if (!isVod.value) return;
    isDragging = true;
    dragStartX = details.globalPosition.dx;
    dragStartPosition = player.state.position;
    dragTargetPosition = dragStartPosition;
  }

  void onHorizontalDragUpdate(DragUpdateDetails details) {
    if (!isVod.value || !isDragging) return;
    final dx = details.globalPosition.dx - dragStartX;
    final screenWidth = Get.width;
    final seekSeconds = ((dx / screenWidth) * 120).toInt();
    dragTargetPosition = dragStartPosition + Duration(seconds: seekSeconds);
    if (dragTargetPosition < Duration.zero) dragTargetPosition = Duration.zero;
    if (dragTargetPosition > player.state.duration) dragTargetPosition = player.state.duration;
    
    showGestureTip.value = true;
    String format(Duration d) => "${d.inMinutes.toString().padLeft(2, '0')}:${(d.inSeconds % 60).toString().padLeft(2, '0')}";
    gestureTipText.value = "${seekSeconds >= 0 ? '快进' : '快退'}  ${format(dragTargetPosition)}";
  }

  void onHorizontalDragEnd(DragEndDetails details) {
    if (!isVod.value || !isDragging) return;
    isDragging = false;
    showGestureTip.value = false;
    player.seek(dragTargetPosition);
  }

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
    if (player.state.width != null && player.state.height != null) {
      aspectRatio = player.state.width! / player.state.height!;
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
  final pip = Floating();
  StreamSubscription<PiPStatus>? _pipSubscription;

  

  /// 初始化一些系统状态
  void initSystem() async {
    if (Platform.isAndroid || Platform.isIOS) {
      VolumeController.instance.showSystemUI = false;
    }

    
    

    
    resetHideControlsTimer();

    
    if (AppSettingsController.instance.autoFullScreen.value) {
      enterFullScreen();
    }
  }

  /// 释放一些系统状态
  Future resetSystem() async {
    _pipSubscription?.cancel();
    
    await SystemChrome.setEnabledSystemUIMode(
      SystemUiMode.edgeToEdge,
      overlays: SystemUiOverlay.values,
    );

    await setPortraitOrientation();
    if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
      
      try {
        await ScreenBrightness.instance.resetApplicationScreenBrightness();
      } catch (e) {
        Log.logPrint(e);
      }
    }

    await WakelockPlus.disable();
  }

  /// 进入全屏
  void enterFullScreen() {
    fullScreenState.value = true;
    if (Platform.isAndroid || Platform.isIOS) {
      
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
      if (!isVertical.value) {
        
        setLandscapeOrientation();
      }
    } else {
      windowManager.setFullScreen(true);
    }
    
  }

  /// 退出全屏
  void exitFull() {
    if (Platform.isAndroid || Platform.isIOS) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge,
          overlays: SystemUiOverlay.values);
      
      
      setPortraitOrientation();
      
      
      
      Future.delayed(const Duration(milliseconds: 250), () {
        fullScreenState.value = false;
      });
    } else {
      windowManager.setFullScreen(false);
      fullScreenState.value = false;
    }

    
  }

  Size? _lastWindowSize;
  Offset? _lastWindowPosition;

  ///小窗模式()
  void enterSmallWindow() async {
    if (!(Platform.isAndroid || Platform.isIOS)) {
      fullScreenState.value = true;
      smallWindowState.value = true;

      
      _lastWindowSize = await windowManager.getSize();
      _lastWindowPosition = await windowManager.getPosition();

      windowManager.setTitleBarStyle(TitleBarStyle.hidden);
      
      var width = player.state.width ?? 16;
      var height = player.state.height ?? 9;

      
      if (height > width) {
        var aspectRatio = width / height;
        windowManager.setSize(Size(400, 400 / aspectRatio));
      } else {
        var aspectRatio = height / width;
        windowManager.setSize(Size(280 / aspectRatio, 280));
      }

      windowManager.setAlwaysOnTop(true);
    }
  }

  ///退出小窗模式()
  void exitSmallWindow() {
    if (!(Platform.isAndroid || Platform.isIOS)) {
      fullScreenState.value = false;
      smallWindowState.value = false;
      windowManager.setTitleBarStyle(TitleBarStyle.normal);
      windowManager.setSize(_lastWindowSize!);
      windowManager.setPosition(_lastWindowPosition!);
      windowManager.setAlwaysOnTop(false);
      
    }
  }

  /// 设置横屏
  ///
  /// 只用 Flutter 自带的屏幕方向 API。原来 iOS < 16 走 auto_orientation_v2，
  /// 但那个包在 android/build.gradle 里写死了自己的 AGP + Kotlin classpath
  /// （AGP 9.x / Kotlin 2.4），Android 上又一行都用不到，却会把整个构建拖去
  /// 下载一套跟工程版本不一致的工具链 —— 官方 Maven 一次 429 就整个构建失败。
  Future setLandscapeOrientation() async {
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
  }

  /// 设置竖屏
  Future setPortraitOrientation() async {
    await SystemChrome.setPreferredOrientations(DeviceOrientation.values);
  }

  Future saveScreenshot() async {
    try {
      SmartDialog.showLoading(msg: "正在保存截图");
      
      var permission = await Utils.checkPhotoPermission();
      if (!permission) {
        SmartDialog.showToast("没有相册权限");
        SmartDialog.dismiss(status: SmartStatus.loading);
        return;
      }

      var imageData = await player.screenshot();
      if (imageData == null) {
        SmartDialog.showToast("截图失败,数据为空");
        SmartDialog.dismiss(status: SmartStatus.loading);
        return;
      }

      if (Platform.isIOS || Platform.isAndroid) {
        await ImageGallerySaverPlus.saveImage(
          imageData,
        );
        SmartDialog.showToast("已保存截图至相册");
      } else {
        
        var path = await FilePicker.platform.saveFile(
          allowedExtensions: ["jpg"],
          type: FileType.image,
          fileName: "${DateTime.now().millisecondsSinceEpoch}.jpg",
        );
        if (path == null) {
          SmartDialog.showToast("取消保存");
          SmartDialog.dismiss(status: SmartStatus.loading);
          return;
        }
        var file = File(path);
        await file.writeAsBytes(imageData);
        SmartDialog.showToast("已保存截图至${file.path}");
      }
    } catch (e) {
      Log.logPrint(e);
      SmartDialog.showToast("截图失败");
    } finally {
      SmartDialog.dismiss(status: SmartStatus.loading);
    }
  }

  /// 开启小窗播放前弹幕状态
  bool danmakuStateBeforePIP = false;

  Future enablePIP() async {
    if (!Platform.isAndroid) {
      return;
    }
    if (await pip.isPipAvailable == false) {
      SmartDialog.showToast("设备不支持小窗播放");
      return;
    }
    danmakuStateBeforePIP = showDanmakuState.value;
    
    if (AppSettingsController.instance.pipHideDanmu.value &&
        danmakuStateBeforePIP) {
      showDanmakuState.value = false;
    }
    danmakuController?.clear();
    
    showControlsState.value = false;

    
    var width = player.state.width ?? 0;
    var height = player.state.height ?? 0;
    Rational ratio = const Rational.landscape();
    if (height > width) {
      ratio = const Rational.vertical();
    } else {
      ratio = const Rational.landscape();
    }
    await pip.enable(
      ImmediatePiP(
        aspectRatio: ratio,
      ),
    );

    _pipSubscription ??= pip.pipStatusStream.listen((event) {
      if (event == PiPStatus.disabled) {
        danmakuController?.clear();
        showDanmakuState.value = danmakuStateBeforePIP;
      }
      Log.w(event.toString());
    });
  }
}
mixin PlayerGestureControlMixin
    on PlayerStateMixin, PlayerMixin, PlayerSystemMixin {
  /// 单击显示/隐藏控制器
  void onTap() {
    if (showControlsState.value) {
      hideControls();
    } else {
      showControls();
    }
  }

  
  void onEnter(PointerEnterEvent event) {
    if (!showControlsState.value) {
      showControls();
    }
  }

  void onExit(PointerExitEvent event) {
    if (showControlsState.value) {
      hideControls();
    }
  }

  void onHover(PointerHoverEvent event, BuildContext context) {
    final screenHeight = MediaQuery.of(context).size.height;
    final targetPosition = screenHeight * 0.25; 
    if (event.position.dy <= targetPosition ||
        event.position.dy >= targetPosition * 3) {
      if (!showControlsState.value) {
        showControls();
      }
    }
  }

  /// 双击全屏/退出全屏
  void onDoubleTap(TapDownDetails details) {
    if (lockControlsState.value) {
      return;
    }
    if (fullScreenState.value) {
      exitFull();
    } else {
      enterFullScreen();
    }
  }

  bool verticalDragging = false;
  bool leftVerticalDrag = false;
  var _currentVolume = 0.0;
  var _currentBrightness = 1.0;
  var verStartPosition = 0.0;

  DelayedThrottle? throttle;

  /// 竖向手势开始
  void onVerticalDragStart(DragStartDetails details) async {
    if (lockControlsState.value && fullScreenState.value) {
      return;
    }

    final dy = details.globalPosition.dy;
    
    if (dy < Get.height * 0.25 || dy > Get.height * 0.75) {
      return;
    }

    verStartPosition = dy;
    lastVolume = -1;
    leftVerticalDrag = details.globalPosition.dx < Get.width / 2;

    throttle = DelayedThrottle(200);

    verticalDragging = true;
    if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
      showGestureTip.value = true;
    }
    if (Platform.isAndroid || Platform.isIOS) {
      _currentVolume = await VolumeController.instance.getVolume();
    }
    if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
      _currentBrightness = await ScreenBrightness.instance.application;
    }
  }

  /// 竖向手势更新
  void onVerticalDragUpdate(DragUpdateDetails e) async {
    if (lockControlsState.value && fullScreenState.value) {
      return;
    }
    if (verticalDragging == false) return;
    if (!Platform.isAndroid && !Platform.isIOS) {
      return;
    }
    
    

    Log.logPrint("$verStartPosition/${e.globalPosition.dy}");

    if (leftVerticalDrag) {
      setGestureBrightness(e.globalPosition.dy);
    } else {
      setGestureVolume(e.globalPosition.dy);
    }
  }

  int lastVolume = -1;

  void setGestureVolume(double dy) {
    // 起点：系统音量；系统音量已经开满时算上播放器增益（开了音量增强才有），
    // 否则每次开滑都会从 100% 掉回去，想调 200% 得滑两次
    final start = VolumeBoost.dragStart(_currentVolume);
    double value = 0.0;
    double seek;
    if (dy > verStartPosition) {
      value = ((dy - verStartPosition) / (Get.height * 0.5));

      seek = start - value;
      if (seek < 0) {
        seek = 0;
      }
    } else {
      value = ((dy - verStartPosition) / (Get.height * 0.5));
      seek = value.abs() + start;
      if (seek > VolumeBoost.dragMax) {
        seek = VolumeBoost.dragMax;
      }
    }
    int volume = _convertVolume((seek * 100).round());
    if (volume == lastVolume) {
      return;
    }
    lastVolume = volume;

    gestureTipText.value = volume > 100 ? "音量 $volume%（增强）" : "音量 $volume%";
    throttle?.invoke(() async => await _realSetVolume(volume));
  }

  int _convertVolume(int volume) {
    return (volume / 5).round() * 5;
  }

  Future _realSetVolume(int volume) async {
    Log.logPrint(volume);
    // 100% 以内只动系统音量；超过时系统音量开满，多出来的交给播放器增益
    final split = VolumeBoost.split(volume);
    VolumeBoost.phoneGain = split.gain;
    final current = await VolumeController.instance.getVolume();
    if (current != split.system) {
      await VolumeController.instance.setVolume(split.system);
    }
    await player.setVolume(VolumeBoost.phoneOutput);
  }

  void setGestureBrightness(double dy) {
    double value = 0.0;
    if (dy > verStartPosition) {
      value = ((dy - verStartPosition) / (Get.height * 0.5));

      var seek = _currentBrightness - value;
      if (seek < 0) {
        seek = 0;
      }
      ScreenBrightness.instance.setApplicationScreenBrightness(seek);

      gestureTipText.value = "亮度 ${(seek * 100).toInt()}%";
      Log.logPrint(value);
    } else {
      value = ((dy - verStartPosition) / (Get.height * 0.5));
      var seek = value.abs() + _currentBrightness;
      if (seek > 1) {
        seek = 1;
      }

      ScreenBrightness.instance.setApplicationScreenBrightness(seek);
      gestureTipText.value = "亮度 ${(seek * 100).toInt()}%";
      Log.logPrint(value);
    }
  }

  /// 竖向手势完成
  void onVerticalDragEnd(DragEndDetails details) async {
    if (lockControlsState.value && fullScreenState.value) {
      return;
    }
    throttle = null;
    verticalDragging = false;
    leftVerticalDrag = false;
    showGestureTip.value = false;
  }
}

class PlayerController extends BaseController
    with
        PlayerMixin,
        PlayerStateMixin,
        PlayerDanmakuMixin,
        PlayerSystemMixin,
        PlayerGestureControlMixin {
  @override
  void onInit() {
    initSystem();
    initStream();

    // 每个直播间都从「系统音量」开始，播放器增益回到 100%
    VolumeBoost.phoneGain = 100;
    player.setVolume(AppSettingsController.instance.playerVolume.value);
    _watchVolumeBoost();
    super.onInit();
  }

  Worker? _volumeBoostWorker;

  /// 在直播间里改「音量增强」：开着的播放器立刻换上限，超出的音量降回来
  void _watchVolumeBoost() {
    _volumeBoostWorker?.dispose();
    _volumeBoostWorker = ever<int>(
      AppSettingsController.instance.volumeBoost,
      (_) async {
        await VolumeBoost.apply(player);
        if (VolumeBoost.phoneGain > VolumeBoost.max) {
          VolumeBoost.phoneGain = VolumeBoost.max;
        }
        var target = AppSettingsController.instance.playerVolume.value;
        if (target > VolumeBoost.max) {
          target = VolumeBoost.max;
        }
        await player.setVolume(target);
      },
    );
  }

  StreamSubscription<String>? _errorSubscription;
  StreamSubscription? _completedSubscription;
  StreamSubscription? _widthSubscription;
  StreamSubscription? _heightSubscription;
  StreamSubscription? _logSubscription;
  StreamSubscription? _playingSubscription;

  void initStream() {
    _errorSubscription = player.stream.error.listen((event) {
      Log.d("播放器错误：$event");
      
      
      if (event.contains('no sound.')) {
        return;
      }
      
      mediaError(event);
    });

    _playingSubscription = player.stream.playing.listen((event) {
      if (event) {
        WakelockPlus.enable();
        Log.d("Playing");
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
      Log.d(
          'width:$event  W:${(player.state.width)}  H:${(player.state.height)}');
      isVertical.value =
          (player.state.height ?? 9) > (player.state.width ?? 16);
    });
    _heightSubscription = player.stream.height.listen((event) {
      Log.d(
          'height:$event  W:${(player.state.width)}  H:${(player.state.height)}');
      isVertical.value =
          (player.state.height ?? 9) > (player.state.width ?? 16);
    });
  }

  void disposeStream() {
    _errorSubscription?.cancel();
    _completedSubscription?.cancel();
    _widthSubscription?.cancel();
    _heightSubscription?.cancel();
    _logSubscription?.cancel();
    _pipSubscription?.cancel();
    _playingSubscription?.cancel();
  }

  void mediaEnd() {
        WakelockPlus.disable();
        if (player.state.playlist.medias.isNotEmpty) {
            mediaError("stream completed");
        }
    }

  bool _isReconnecting = false;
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
          // Video 组件是用 controller.videoController 构建的，换实例必须让
          // 构建树重跑一次：只调 update() 时新控制器不会挂到界面上，
          // 表现就是「重建说成功了，但画面一直黑」
          videoRefreshTick.value++;
          
          initStream();
          player.setVolume(AppSettingsController.instance.playerVolume.value);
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
  void showDebugInfo() {
    Utils.showBottomSheet(
      title: "播放信息",
      child: ListView(
        children: [
          ListTile(
            title: const Text("Resolution"),
            subtitle: Text('${player.state.width}x${player.state.height}'),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text:
                      "Resolution\n${player.state.width}x${player.state.height}",
                ),
              );
            },
          ),
          ListTile(
            title: const Text("VideoParams"),
            subtitle: Text(player.state.videoParams.toString()),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text: "VideoParams\n${player.state.videoParams}",
                ),
              );
            },
          ),
          ListTile(
            title: const Text("AudioParams"),
            subtitle: Text(player.state.audioParams.toString()),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text: "AudioParams\n${player.state.audioParams}",
                ),
              );
            },
          ),
          ListTile(
            title: const Text("Media"),
            subtitle: Text(player.state.playlist.toString()),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text: "Media\n${player.state.playlist}",
                ),
              );
            },
          ),
          ListTile(
            title: const Text("AudioTrack"),
            subtitle: Text(player.state.track.audio.toString()),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text: "AudioTrack\n${player.state.track.audio}",
                ),
              );
            },
          ),
          ListTile(
            title: const Text("VideoTrack"),
            subtitle: Text(player.state.track.video.toString()),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text: "VideoTrack\n${player.state.track.audio}",
                ),
              );
            },
          ),
          ListTile(
            title: const Text("AudioBitrate"),
            subtitle: Text(player.state.audioBitrate.toString()),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text: "AudioBitrate\n${player.state.audioBitrate}",
                ),
              );
            },
          ),
          ListTile(
            title: const Text("Volume"),
            subtitle: Text(player.state.volume.toString()),
            onTap: () {
              Clipboard.setData(
                ClipboardData(
                  text: "Volume\n${player.state.volume}",
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  @override
  void onClose() async {
    Log.w("播放器关闭");
    _volumeBoostWorker?.dispose();
    _volumeBoostWorker = null;
    if (smallWindowState.value) {
      exitSmallWindow();
    }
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
