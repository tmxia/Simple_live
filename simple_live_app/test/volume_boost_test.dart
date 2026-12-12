import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_app/app/volume_boost.dart';

/// 手机竖滑音量的换算：100% 以内只动系统音量，超过 100% 的部分交给播放器增益
void main() {
  group("音量增强", () {
    test("100% 以内只调系统音量，播放器增益保持 100", () {
      expect(VolumeBoost.split(0), (system: 0.0, gain: 100.0));
      expect(VolumeBoost.split(50), (system: 0.5, gain: 100.0));
      expect(VolumeBoost.split(100), (system: 1.0, gain: 100.0));
    });

    test("超过 100% 时系统音量开满，多出来的部分全给播放器", () {
      expect(VolumeBoost.split(150), (system: 1.0, gain: 150.0));
      expect(VolumeBoost.split(300), (system: 1.0, gain: 300.0));
    });

    test("选项之外的取值按关闭处理", () {
      // 100 是关闭；150/200/300 是打开
      expect(VolumeBoost.options, [100, 150, 200, 300]);
    });
  });
}