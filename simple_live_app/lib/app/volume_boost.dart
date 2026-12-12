import 'package:media_kit/media_kit.dart';
import 'package:simple_live_app/app/controller/app_settings_controller.dart';

/// 音量增强：播放器音量可以超过 100%，上限由「直播间设置 → 音量增强」决定，
/// 100 就是关闭（与旧版一致）。
///
/// 手机上 0–100% 仍然调系统音量，系统音量开满后继续上滑，加的是播放器增益
/// （mpv 的 volume，配合 volume-max 才能超过 100）。电脑端不涉及手势，
/// 只有弹层音量条能用到上限
class VolumeBoost {
  VolumeBoost._();

  /// 设置里的选项，100 是关闭
  static const List<int> options = AppSettingsController.volumeBoostOptions;

  /// 当前音量上限（%）
  static double get max {
    var value = AppSettingsController.instance.volumeBoost.value;
    return options.contains(value) ? value.toDouble() : 100;
  }

  static double clamp(double volume) => volume.clamp(0.0, max).toDouble();

  /// 竖滑的上限（1.0 = 100%）
  static double get dragMax => max / 100;

  /// 手机上叠在系统音量之上的播放器增益（100% 起），进直播间时回到 100
  static double phoneGain = 100;

  /// 手机上实际写给播放器的音量
  static double get phoneOutput => phoneGain.clamp(100.0, max).toDouble();

  /// 竖滑的起点：系统音量已经开满时把增益算进来，
  /// 否则一开滑就从 100% 掉回去，手感是「先变小再变大」
  static double dragStart(double system) =>
      system >= 0.995 ? phoneOutput / 100 : system;

  /// 竖滑到 [percent]：100 以内调系统音量、增益回 100%；
  /// 超过 100 就是系统音量开满、播放器增益拉到 [percent]
  static ({double system, double gain}) split(int percent) => percent <= 100
      ? (system: percent / 100, gain: 100)
      : (system: 1, gain: percent.toDouble());

  /// 写入 mpv 的 volume-max（mpv 默认 130，不写的话超过 130 会被截断）
  static Future<void> apply(Player player) async {
    try {
      if (player.platform is NativePlayer) {
        await (player.platform as NativePlayer)
            .setProperty('volume-max', max.round().toString());
      }
    } catch (_) {
      // 属性写不进去不影响正常音量，别让开播流程挂在这
    }
  }
}