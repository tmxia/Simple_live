import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_shared/simple_live_shared.dart';

/// 起播守卫：换地址后「什么都不发生」的那种卡死要能被发现，
/// 但三种正常情况一个都不能误伤
void main() {
  bool tripped({
    required bool everAdvanced,
    required bool hasPicture,
    required bool playing,
  }) =>
      PlaybackStallPolicy.startupGuardTripped(
        everAdvanced: everAdvanced,
        hasPicture: hasPicture,
        playing: playing,
      );

  test("无进度、无画面、仍在播 → 判卡死", () {
    expect(
      tripped(everAdvanced: false, hasPicture: false, playing: true),
      isTrue,
    );
  });

  test("已经在报位置 → 交给常规卡死判定，守卫不插手", () {
    expect(
      tripped(everAdvanced: true, hasPicture: true, playing: true),
      isFalse,
    );
    expect(
      tripped(everAdvanced: true, hasPicture: false, playing: true),
      isFalse,
    );
  });

  test("已经出画面只是不报 position → 不算卡死", () {
    expect(
      tripped(everAdvanced: false, hasPicture: true, playing: true),
      isFalse,
    );
  });

  test("用户暂停 / 后台挂起 → 不算卡死", () {
    expect(
      tripped(everAdvanced: false, hasPicture: false, playing: false),
      isFalse,
    );
  });
}