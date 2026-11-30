import 'dart:io';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:canvas_danmaku/canvas_danmaku.dart';
import 'package:remixicon/remixicon.dart';
import 'package:simple_live_app/app/app_style.dart';
import 'package:simple_live_app/app/constant.dart';
import 'package:simple_live_app/app/controller/app_settings_controller.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_app/app/utils.dart';
import 'package:simple_live_app/modules/live_room/live_room_controller.dart';
import 'package:simple_live_app/modules/settings/danmu_settings_page.dart';
import 'package:simple_live_app/services/follow_service.dart';
import 'package:simple_live_shared/simple_live_shared.dart';
import 'package:simple_live_app/widgets/desktop_refresh_button.dart';
import 'package:simple_live_app/widgets/follow_user_item.dart';
import 'package:window_manager/window_manager.dart';
import 'package:simple_live_app/widgets/superchat_card.dart';
import 'package:simple_live_core/simple_live_core.dart';

Widget playerControls(
  VideoState videoState,
  LiveRoomController controller,
) {
  return Obx(() {
    if (controller.fullScreenState.value) {
      return buildFullControls(videoState, controller);
    }
    return buildControls(videoState.context.orientation == Orientation.portrait, videoState, controller);
  });
}

Widget buildFullControls(VideoState videoState, LiveRoomController controller) {
  var padding = MediaQuery.of(videoState.context).padding;
  GlobalKey volumeButtonkey = GlobalKey();
  return DragToMoveArea(
    child: Stack(
      children: [
        Container(),
        buildDanmuView(videoState, controller),
        Obx(
          () => Visibility(
            visible: AppSettingsController.instance.playershowSuperChat.value &&
                ((!Platform.isAndroid && !Platform.isIOS) || controller.fullScreenState.value),
            child: Positioned(
              left: 24,
              bottom: 24,
              child: PlayerSuperChatOverlay(controller: controller),
            ),
          ),
        ),
        Center(
          child: StreamBuilder(
            stream: videoState.widget.controller.player.stream.buffering,
            initialData: videoState.widget.controller.player.state.buffering,
            builder: (_, s) => Visibility(
              visible: s.data ?? false,
              child: const Center(child: CircularProgressIndicator()),
            ),
          ),
        ),
        Positioned.fill(
          child: GestureDetector(
            onTap: controller.onTap,
            onDoubleTapDown: controller.onDoubleTap,
            onLongPress: () {
              if (controller.lockControlsState.value) return;
              showFollowUser(controller);
            },
            onHorizontalDragStart: controller.isVod.value ? controller.onHorizontalDragStart : null,
            onHorizontalDragUpdate: controller.isVod.value ? controller.onHorizontalDragUpdate : null,
            onHorizontalDragEnd: controller.isVod.value ? controller.onHorizontalDragEnd : null,
            onVerticalDragStart: controller.isVod.value ? null : controller.onVerticalDragStart,
            onVerticalDragUpdate: controller.isVod.value ? null : controller.onVerticalDragUpdate,
            onVerticalDragEnd: controller.isVod.value ? null : controller.onVerticalDragEnd,
            child: MouseRegion(
              onHover: (PointerHoverEvent event) {
                controller.onHover(event, videoState.context);
              },
              child: Container(
                width: double.infinity,
                height: double.infinity,
                color: Colors.transparent,
              ),
            ),
          ),
        ),
        Obx(
          () => AnimatedPositioned(
            left: 0,
            right: 0,
            top: (controller.showControlsState.value && !controller.lockControlsState.value)
                ? 0
                : -(48 + padding.top),
            duration: const Duration(milliseconds: 200),
            child: Container(
              height: 48 + padding.top,
              padding: EdgeInsets.only(left: padding.left + 12, right: padding.right + 12, top: padding.top),
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.bottomCenter,
                  end: Alignment.topCenter,
                  colors: [Colors.transparent, Colors.black87],
                ),
              ),
              child: Row(
                children: [
                  IconButton(
                    onPressed: () {
                      if (controller.smallWindowState.value) {
                        controller.exitSmallWindow();
                      } else {
                        controller.exitFull();
                      }
                    },
                    icon: const Icon(Icons.arrow_back, color: Colors.white, size: 24),
                  ),
                  AppStyle.hGap12,
                  Expanded(
                    child: Text(
                      "${controller.detail.value?.title} - ${controller.detail.value?.userName}",
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white, fontSize: 16),
                    ),
                  ),
                  AppStyle.hGap12,
                  IconButton(
                    onPressed: () => controller.saveScreenshot(),
                    icon: const Icon(Icons.camera_alt_outlined, color: Colors.white, size: 24),
                  ),
                  IconButton(
                    onPressed: () => showFollowUser(controller),
                    icon: const Icon(Remix.play_list_2_line, color: Colors.white, size: 24),
                  ),
                  Visibility(
                    visible: Platform.isAndroid,
                    child: IconButton(
                      onPressed: () => controller.enablePIP(),
                      icon: const Icon(Icons.picture_in_picture, color: Colors.white, size: 24),
                    ),
                  ),
                  IconButton(
                    onPressed: () => showPlayerSettings(controller),
                    icon: const Icon(Icons.more_horiz, color: Colors.white, size: 24),
                  ),
                ],
              ),
            ),
          ),
        ),
        Obx(
          () => AnimatedPositioned(
            left: 0,
            right: 0,
            bottom: (controller.showControlsState.value && !controller.lockControlsState.value)
                ? 0
                : -(110 + padding.bottom), 
            duration: const Duration(milliseconds: 200),
            child: Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Colors.black87],
                ),
              ),
              padding: EdgeInsets.only(left: padding.left + 12, right: padding.right + 12, bottom: padding.bottom),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  
                  buildVodProgressBar(videoState, controller),
                  Row(
                    children: [
                      IconButton(
                        onPressed: () {
                          controller.isVod.value = false;
                          controller.refreshRoom();
                        },
                        icon: const Icon(Remix.refresh_line, color: Colors.white),
                      ),
                      Offstage(
                        offstage: controller.showDanmakuState.value,
                        child: IconButton(
                          onPressed: () => controller.showDanmakuState.value = !controller.showDanmakuState.value,
                          icon: const ImageIcon(AssetImage('assets/icons/icon_danmaku_open.png'), size: 24, color: Colors.white),
                        ),
                      ),
                      Offstage(
                        offstage: !controller.showDanmakuState.value,
                        child: IconButton(
                          onPressed: () => controller.showDanmakuState.value = !controller.showDanmakuState.value,
                          icon: const ImageIcon(AssetImage('assets/icons/icon_danmaku_close.png'), size: 24, color: Colors.white),
                        ),
                      ),
                      IconButton(
                        onPressed: () => showDanmakuSettings(controller),
                        icon: const ImageIcon(AssetImage('assets/icons/icon_danmaku_setting.png'), size: 24, color: Colors.white),
                      ),
                      Obx(() {
                        if (controller.isVod.value) return buildVodPlaylistCapsule(controller);
                        return Padding(
                          padding: const EdgeInsets.only(left: 8.0),
                          child: Text(controller.liveDuration.value, style: const TextStyle(fontSize: 14, color: Colors.white)),
                        );
                      }),
                      const Expanded(child: Center()),
                      Visibility(
                        visible: !Platform.isAndroid && !Platform.isIOS,
                        child: IconButton(
                          key: volumeButtonkey,
                          onPressed: () => controller.showVolumeSlider(volumeButtonkey.currentContext!),
                          icon: const Icon(Icons.volume_down, size: 24, color: Colors.white),
                        ),
                      ),
                      TextButton(
                        onPressed: () => showQualitesInfo(controller),
                        child: Obx(
                          () => Text(
                            controller.currentQualityInfo.value,
                            style: const TextStyle(color: Colors.white, fontSize: 15),
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () => showLinesInfo(controller),
                        child: Text(
                          controller.currentLineInfo.value,
                          style: const TextStyle(color: Colors.white, fontSize: 15),
                        ),
                      ),
                      IconButton(
                        onPressed: () {
                          if (controller.smallWindowState.value) {
                            controller.exitSmallWindow();
                          } else {
                            controller.exitFull();
                          }
                        },
                        icon: const Icon(Remix.fullscreen_exit_fill, color: Colors.white),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
        Obx(
          () => AnimatedPositioned(
            top: 0,
            bottom: 0,
            right: controller.showControlsState.value ? padding.right + 12 : -(64 + padding.right),
            duration: const Duration(milliseconds: 200),
            child: buildLockButton(controller),
          ),
        ),
        Obx(
          () => AnimatedPositioned(
            top: 0,
            bottom: 0,
            left: controller.showControlsState.value ? padding.left + 12 : -(64 + padding.right),
            duration: const Duration(milliseconds: 200),
            child: buildLockButton(controller),
          ),
        ),
        Obx(
          () => Offstage(
            offstage: !controller.showGestureTip.value,
            child: Center(
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(color: Colors.grey.shade900, borderRadius: BorderRadius.circular(12)),
                child: Text(controller.gestureTipText.value, style: const TextStyle(fontSize: 18, color: Colors.white)),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

Widget buildLockButton(LiveRoomController controller) {
  return Center(
    child: InkWell(
      onTap: () => controller.setLockState(),
      child: Container(
        decoration: BoxDecoration(color: Colors.black45, borderRadius: AppStyle.radius8),
        width: 40,
        height: 40,
        child: Center(
          child: Icon(
            controller.lockControlsState.value ? Icons.lock_outline_rounded : Icons.lock_open_outlined,
            color: Colors.white,
            size: 20,
          ),
        ),
      ),
    ),
  );
}

Widget buildControls(bool isPortrait, VideoState videoState, LiveRoomController controller) {
  GlobalKey volumeButtonkey = GlobalKey();
  return Stack(
    children: [
      Container(),
      buildDanmuView(videoState, controller),
      Obx(
        () => Visibility(
          visible: AppSettingsController.instance.playershowSuperChat.value &&
              ((!Platform.isAndroid && !Platform.isIOS) || controller.fullScreenState.value),
          child: Positioned(
            left: 24,
            bottom: 24,
            child: PlayerSuperChatOverlay(controller: controller),
          ),
        ),
      ),
      Center(
        child: StreamBuilder(
          stream: videoState.widget.controller.player.stream.buffering,
          initialData: videoState.widget.controller.player.state.buffering,
          builder: (_, s) => Visibility(
            visible: s.data ?? false,
            child: const Center(child: CircularProgressIndicator()),
          ),
        ),
      ),
      Positioned.fill(
        child: GestureDetector(
          onTap: controller.onTap,
          onDoubleTapDown: controller.onDoubleTap,
          onHorizontalDragStart: controller.isVod.value ? controller.onHorizontalDragStart : null,
          onHorizontalDragUpdate: controller.isVod.value ? controller.onHorizontalDragUpdate : null,
          onHorizontalDragEnd: controller.isVod.value ? controller.onHorizontalDragEnd : null,
          onVerticalDragStart: controller.isVod.value ? null : controller.onVerticalDragStart,
          onVerticalDragUpdate: controller.isVod.value ? null : controller.onVerticalDragUpdate,
          onVerticalDragEnd: controller.isVod.value ? null : controller.onVerticalDragEnd,
          child: MouseRegion(
            onEnter: controller.onEnter,
            child: Container(
              width: double.infinity,
              height: double.infinity,
              color: Colors.transparent,
            ),
          ),
        ),
      ),
      Obx(
        () => AnimatedPositioned(
          left: 0,
          right: 0,
          bottom: controller.showControlsState.value ? 0 : -80,
          duration: const Duration(milliseconds: 200),
          child: Container(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.transparent, Colors.black87],
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                buildVodProgressBar(videoState, controller),
                Row(
                  children: [
                    IconButton(
                      onPressed: () {
                        controller.isVod.value = false;
                        controller.refreshRoom();
                      },
                      icon: const Icon(Remix.refresh_line, color: Colors.white),
                    ),
                    Offstage(
                      offstage: controller.showDanmakuState.value,
                      child: IconButton(
                        onPressed: () => controller.showDanmakuState.value = !controller.showDanmakuState.value,
                        icon: const ImageIcon(AssetImage('assets/icons/icon_danmaku_open.png'), size: 24, color: Colors.white),
                      ),
                    ),
                    Offstage(
                      offstage: !controller.showDanmakuState.value,
                      child: IconButton(
                        onPressed: () => controller.showDanmakuState.value = !controller.showDanmakuState.value,
                        icon: const ImageIcon(AssetImage('assets/icons/icon_danmaku_close.png'), size: 24, color: Colors.white),
                      ),
                    ),
                    IconButton(
                      onPressed: () => controller.showDanmuSettingsSheet(),
                      icon: const ImageIcon(AssetImage('assets/icons/icon_danmaku_setting.png'), size: 24, color: Colors.white),
                    ),
                    Obx(() {
                      if (controller.isVod.value) return buildVodPlaylistCapsule(controller);
                      return Padding(
                        padding: const EdgeInsets.only(left: 8.0),
                        child: Text(controller.liveDuration.value, style: const TextStyle(fontSize: 14, color: Colors.white)),
                      );
                    }),
                    const Expanded(child: Center()),
                    Visibility(
                      visible: !Platform.isAndroid && !Platform.isIOS,
                      child: IconButton(
                        key: volumeButtonkey,
                        onPressed: () => controller.showVolumeSlider(volumeButtonkey.currentContext!),
                        icon: const Icon(Icons.volume_down, size: 24, color: Colors.white),
                      ),
                    ),
                    Offstage(
                      offstage: isPortrait,
                      child: TextButton(
                        onPressed: () => controller.showQualitySheet(),
                        child: Obx(
                          () => Text(
                            controller.currentQualityInfo.value,
                            style: const TextStyle(color: Colors.white, fontSize: 15),
                          ),
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: () => controller
                          .setShowVideoStats(!controller.showVideoStats.value),
                      icon: Icon(
                        Remix.information_line,
                        color: controller.showVideoStats.value
                            ? Colors.lightBlueAccent
                            : Colors.white,
                        size: 22,
                      ),
                    ),
                    Offstage(
                      offstage: isPortrait,
                      child: TextButton(
                        onPressed: () => controller.showPlayUrlsSheet(),
                        child: Text(
                          controller.currentLineInfo.value,
                          style: const TextStyle(color: Colors.white, fontSize: 15),
                        ),
                      ),
                    ),
                    Visibility(
                      visible: !Platform.isAndroid && !Platform.isIOS,
                      child: IconButton(
                        onPressed: () => controller.enterSmallWindow(),
                        icon: const Icon(Icons.picture_in_picture, color: Colors.white, size: 24),
                      ),
                    ),
                    IconButton(
                      onPressed: () => controller.enterFullScreen(),
                      icon: const Icon(Remix.fullscreen_line, color: Colors.white),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
      Obx(
        () => Offstage(
          offstage: !controller.showGestureTip.value,
          child: Center(
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(color: Colors.grey.shade900, borderRadius: BorderRadius.circular(12)),
              child: Text(controller.gestureTipText.value, style: const TextStyle(fontSize: 18, color: Colors.white)),
            ),
          ),
        ),
      ),
    ],
  );
}

Widget buildDanmuView(VideoState videoState, LiveRoomController controller) {
  var padding = MediaQuery.of(videoState.context).padding;
  controller.danmakuView ??= DanmakuScreen(
    key: controller.globalDanmuKey,
    createdController: controller.initDanmakuController,
    option: DanmakuOption(
      fontSize: AppSettingsController.instance.danmuSize.value,
      area: AppSettingsController.instance.danmuArea.value,
      duration: AppSettingsController.instance.danmuSpeed.value.toInt(),
      opacity: AppSettingsController.instance.danmuOpacity.value,
      fontWeight: AppSettingsController.instance.danmuFontWeight.value,
    ),
  );
  return Positioned.fill(
    top: padding.top,
    bottom: padding.bottom,
    child: Obx(
      () => Offstage(
        offstage: !controller.showDanmakuState.value,
        child: Padding(
          padding: controller.fullScreenState.value
              ? EdgeInsets.only(
                  top: AppSettingsController.instance.danmuTopMargin.value,
                  bottom: AppSettingsController.instance.danmuBottomMargin.value,
                )
              : EdgeInsets.zero,
          child: controller.danmakuView!,
        ),
      ),
    ),
  );
}


  void showPlaylistSheet(LiveRoomController controller) {
    if (controller.vodPages.isEmpty) return;

    
    final isPortraitScreen = MediaQuery.of(Get.context!).orientation == Orientation.portrait;

    Widget buildVodList() {
      return Obx(() => ListView.builder(
        shrinkWrap: true,
        itemCount: controller.vodPages.length,
        itemBuilder: (_, i) {
          var title = controller.vodPages[i]["title"].toString();
          var isPlaying = controller.vodCurrentIndex.value == i;
          final primaryColor = Get.theme.colorScheme.primary;

          return ListTile(
            selected: isPlaying,
            selectedTileColor: primaryColor.withAlpha(20),
            title: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontWeight: isPlaying ? FontWeight.bold : FontWeight.normal,
                color: isPlaying ? primaryColor : null,
              ),
            ),
            trailing: isPlaying ? Icon(Icons.play_arrow, color: primaryColor, size: 20) : null,
            onTap: () {
              if (isPortraitScreen) {
                Get.back();
              } else {
                Utils.hideRightDialog();
              }
              controller.changeVodPage(i);
            }
          );
        }
      ));
    }

    if (isPortraitScreen) {
      
      Get.bottomSheet(
        backgroundColor: Colors.transparent,
        Container(
          height: Get.height * 0.6,
          decoration: const BoxDecoration(
            color: Colors.white, 
            borderRadius: BorderRadius.vertical(top: Radius.circular(20))
          ),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text("视频选集", style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                    IconButton(onPressed: () => Get.back(), icon: const Icon(Icons.close)),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(child: buildVodList()),
            ],
          ),
        ),
      );
    } else {
      
      Utils.showRightDialog(
        title: "视频选集",
        useSystem: true,
        child: buildVodList(),
      );
    }
  }

  Widget buildVodPlaylistCapsule(LiveRoomController controller) {
    return Obx(() {
      if (!controller.isVod.value || controller.vodPages.length <= 1) return const SizedBox.shrink();
      return GestureDetector(
        onTap: () => showPlaylistSheet(controller),
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 8),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(color: Colors.white.withOpacity(0.15), borderRadius: BorderRadius.circular(16), border: Border.all(color: Colors.white30, width: 0.5)),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.playlist_play, color: Colors.white, size: 16),
              const SizedBox(width: 4),
              Text("选集 ${controller.vodCurrentIndex.value + 1}/${controller.vodPages.length}", style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w500)),
            ],
          ),
        ),
      );
    });
  }

Widget buildVodProgressBar(VideoState videoState, LiveRoomController controller) {
  return Obx(() {
    if (!controller.isVod.value) return const SizedBox.shrink();
    return StreamBuilder<Duration>(
      stream: videoState.widget.controller.player.stream.position,
      initialData: videoState.widget.controller.player.state.position,
      builder: (context, snapshot) {
        final position = controller.isDragging ? controller.dragTargetPosition : (snapshot.data ?? Duration.zero);
        return StreamBuilder<Duration>(
          stream: videoState.widget.controller.player.stream.duration,
          initialData: videoState.widget.controller.player.state.duration,
          builder: (context, durationSnapshot) {
            final duration = durationSnapshot.data ?? Duration.zero;
            final max = duration.inSeconds > 0 ? duration.inSeconds.toDouble() : 1.0;
            String format(Duration d) => "${d.inMinutes.toString().padLeft(2, '0')}:${(d.inSeconds % 60).toString().padLeft(2, '0')}";
            
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8.0),
              child: Row(
                children: [
                  Text(format(position), style: const TextStyle(color: Colors.white, fontSize: 11)),
                  Expanded(
                    child: SliderTheme(
                      data: SliderThemeData(
                        trackHeight: 2.0,
                        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6.0),
                        overlayShape: const RoundSliderOverlayShape(overlayRadius: 12.0),
                        activeTrackColor: Theme.of(context).colorScheme.primary,
                        inactiveTrackColor: Colors.white30,
                        thumbColor: Theme.of(context).colorScheme.primary,
                      ),
                      child: Slider(
                        value: position.inSeconds.toDouble().clamp(0.0, max),
                        max: max,
                        onChanged: (value) {
                          controller.isDragging = true;
                          controller.dragTargetPosition = Duration(seconds: value.toInt());
                          videoState.widget.controller.player.seek(Duration(seconds: value.toInt()));
                        },
                        onChangeEnd: (value) {
                          controller.isDragging = false;
                        },
                      ),
                    ),
                  ),
                  Text(format(duration), style: const TextStyle(color: Colors.white, fontSize: 11)),
                ],
              ),
            );
          },
        );
      },
    );
  });
}

void showLinesInfo(LiveRoomController controller) {
  if (controller.isVertical.value) {
    controller.showPlayUrlsSheet();
    return;
  }
  Utils.showRightDialog(
    title: "线路",
    useSystem: true,
    child: ListView.builder(
      padding: EdgeInsets.zero,
      itemCount: controller.playUrls.length,
      itemBuilder: (_, i) {
        return ListTile(
          selected: controller.currentLineIndex == i,
          title: Text.rich(
            TextSpan(
              text: "线路${i + 1}",
              children: [
                WidgetSpan(
                  child: Container(
                    decoration: BoxDecoration(borderRadius: AppStyle.radius4, border: Border.all(color: Colors.grey)),
                    padding: AppStyle.edgeInsetsH4,
                    margin: AppStyle.edgeInsetsL8,
                    child: Text(
                      controller.playUrls[i].contains(".flv") ? "FLV" : "HLS",
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ),
                if (StreamLineLabel.node(controller.playUrls[i]).isNotEmpty)
                  WidgetSpan(
                    alignment: PlaceholderAlignment.middle,
                    child: Padding(
                      padding: AppStyle.edgeInsetsL8,
                      child: Text(
                        StreamLineLabel.node(controller.playUrls[i]),
                        style: const TextStyle(fontSize: 11, color: Colors.grey),
                      ),
                    ),
                  ),
              ],
            ),
            style: const TextStyle(fontSize: 14),
          ),
          minLeadingWidth: 16,
          onTap: () {
            Utils.hideRightDialog();
            controller.changePlayLine(i);
          },
        );
      },
    ),
  );
}

void showQualitesInfo(LiveRoomController controller) async {
  if (controller.isVertical.value) {
    controller.showQualitySheet();
    return;
  }
  // 斗鱼的档位可能刚刚才补开：打开面板前先补拉一次，别让用户看到过期的单档
  await controller.tryRefreshDouyuQualites();
  final douyuOnlyOne = controller.site.id == Constant.kDouyu &&
      controller.qualites.length == 1;
  Utils.showRightDialog(
    title: "清晰度",
    useSystem: true,
    child: ListView.builder(
      padding: EdgeInsets.zero,
      itemCount: controller.qualites.length + (douyuOnlyOne ? 1 : 0),
      itemBuilder: (_, i) {
        if (i >= controller.qualites.length) {
          return const Padding(
            padding: EdgeInsets.fromLTRB(16, 12, 16, 16),
            child: Text(
              "斗鱼当前只给这一档：主播没开转码，稍后会自动重新获取",
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
          );
        }
        var item = controller.qualites[i];
        return ListTile(
          selected: controller.currentQuality == i,
          title: Text(item.quality, style: const TextStyle(fontSize: 14)),
          minLeadingWidth: 16,
          onTap: () async {
            Utils.hideRightDialog();
            if (controller.isVod.value) {
              var url = controller.qualites[i].data["url"].toString();
              controller.currentQuality = i;
              controller.player.open(Media(url));
              controller.player.play();
            } else {
              await PlayerMemory.instance
                  .setLastQuality(controller.site.id, item.quality);
              controller.currentQuality = i;
              controller.getPlayUrl();
            }
          },
        );
      },
    ),
  );
}

void showDanmakuSettings(LiveRoomController controller) {
  if (controller.isVertical.value) {
    controller.showDanmuSettingsSheet();
    return;
  }
  Utils.showRightDialog(
    title: "弹幕设置",
    width: 400,
    useSystem: true,
    child: ListView(
      padding: AppStyle.edgeInsetsA12,
      children: [DanmuSettingsView(danmakuController: controller.danmakuController)],
    ),
  );
}

void showPlayerSettings(LiveRoomController controller) {
  if (controller.isVertical.value) {
    controller.showPlayerSettingsSheet();
    return;
  }
  Utils.showRightDialog(
    title: "设置",
    width: 320,
    useSystem: true,
    child: Obx(
      () => RadioGroup<int>(
        groupValue: AppSettingsController.instance.scaleMode.value,
        onChanged: (e) {
          AppSettingsController.instance.setScaleMode(e ?? 0);
          controller.updateScaleMode();
        },
        child: ListView(
          padding: AppStyle.edgeInsetsV12,
          children: [
            Padding(padding: AppStyle.edgeInsetsH16, child: Text("画面尺寸", style: Get.textTheme.titleMedium)),
            const RadioListTile<int>(value: 0, contentPadding: AppStyle.edgeInsetsH4, title: Text("适应"), visualDensity: VisualDensity.compact),
            const RadioListTile<int>(value: 1, contentPadding: AppStyle.edgeInsetsH4, title: Text("拉伸"), visualDensity: VisualDensity.compact),
            const RadioListTile<int>(value: 2, contentPadding: AppStyle.edgeInsetsH4, title: Text("铺满"), visualDensity: VisualDensity.compact),
            const RadioListTile<int>(value: 3, contentPadding: AppStyle.edgeInsetsH4, title: Text("16:9"), visualDensity: VisualDensity.compact),
            const RadioListTile<int>(value: 4, contentPadding: AppStyle.edgeInsetsH4, title: Text("4:3"), visualDensity: VisualDensity.compact),
          ],
        ),
      ),
    ),
  );
}

void showFollowUser(LiveRoomController controller) {
  if (controller.isVertical.value) {
    controller.showFollowUserSheet();
    return;
  }
  Utils.showRightDialog(
    title: "关注列表",
    width: 400,
    useSystem: true,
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
                    playing: controller.rxSite.value.id == item.siteId && controller.rxRoomId.value == item.roomId,
                    onTap: () {
                      Utils.hideRightDialog();
                      controller.resetRoom(Sites.allSites[item.siteId]!, item.roomId);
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

class PlayerSuperChatCard extends StatefulWidget {
  final LiveSuperChatMessage message;
  final VoidCallback onExpire;
  final int duration;
  const PlayerSuperChatCard({required this.message, required this.onExpire, required this.duration, Key? key}) : super(key: key);
  @override
  State<PlayerSuperChatCard> createState() => _PlayerSuperChatCardState();
}

class _PlayerSuperChatCardState extends State<PlayerSuperChatCard> {
  late Timer timer;
  late int countdown;
  @override
  void initState() {
    super.initState();
    countdown = widget.duration;
    timer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (countdown <= 1) {
        widget.onExpire();
        timer.cancel();
        return;
      }
      setState(() {
        countdown -= 1;
      });
    });
  }

  @override
  void dispose() {
    timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: 0.65,
      child: SuperChatCard(widget.message, onExpire: () {}, customCountdown: countdown),
    );
  }
}

class LocalDisplaySC {
  final LiveSuperChatMessage sc;
  final DateTime expireAt;
  final int duration;
  LocalDisplaySC(this.sc, this.expireAt, this.duration);
}

class PlayerSuperChatOverlay extends StatefulWidget {
  final LiveRoomController controller;
  const PlayerSuperChatOverlay({required this.controller, Key? key}) : super(key: key);
  @override
  State<PlayerSuperChatOverlay> createState() => _PlayerSuperChatOverlayState();
}

class _PlayerSuperChatOverlayState extends State<PlayerSuperChatOverlay> {
  final List<LocalDisplaySC> _displayed = [];
  final Map<LocalDisplaySC, Timer> _timers = {};
  late Worker _worker;

  void _addSC(LiveSuperChatMessage sc, {int? customSeconds}) {
    if (_displayed.any((e) => e.sc == sc)) return;
    int showSeconds = customSeconds ?? 15;
    final expireAt = DateTime.now().add(Duration(seconds: showSeconds));
    final localSC = LocalDisplaySC(sc, expireAt, showSeconds);
    _displayed.add(localSC);
    _timers[localSC] = Timer(Duration(seconds: showSeconds), () {
      setState(() {
        _displayed.remove(localSC);
        _timers.remove(localSC)?.cancel();
      });
    });
    setState(() {});
  }

  @override
  void initState() {
    super.initState();
    final now = DateTime.now().millisecondsSinceEpoch;
    for (var sc in widget.controller.superChats) {
      int remain = (sc.endTime.millisecondsSinceEpoch - now) ~/ 1000;
      if (remain > 0) _addSC(sc, customSeconds: remain < 15 ? remain : 15);
    }
    _worker = ever<List<LiveSuperChatMessage>>(widget.controller.superChats, (list) {
      for (var sc in list) {
        if (!_displayed.any((e) => e.sc == sc)) _addSC(sc);
      }
      _displayed.removeWhere((e) => !list.contains(e.sc));
      setState(() {});
    });
  }

  @override
  void dispose() {
    _worker.dispose();
    for (var t in _timers.values) {
      t.cancel();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final sorted = _displayed.toList()..sort((a, b) => a.sc.endTime.compareTo(b.sc.endTime));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var localSC in sorted)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: SizedBox(
              width: 240,
              child: PlayerSuperChatCard(message: localSC.sc, onExpire: () {}, duration: localSC.duration),
            ),
          ),
      ],
    );
  }
}
