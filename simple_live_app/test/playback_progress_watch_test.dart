import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_shared/simple_live_shared.dart';

void main() {
  group('PlaybackProgressWatch', () {
    test('停在首帧（位置恒为 0）不算真播', () {
      final watch = PlaybackProgressWatch();
      for (var i = 0; i < 20; i++) {
        expect(watch.feed(Duration.zero), isFalse);
      }
      expect(watch.confirmed, isFalse);
    });

    test('位置停在同一个值上不算真播', () {
      final watch = PlaybackProgressWatch();
      // 先有一次不可信的跳变，把基准挪到 30s（不构成确认）
      expect(watch.feed(const Duration(seconds: 30)), isFalse);
      // 之后一直报 30s：跨度 0，不能确认
      expect(watch.feed(const Duration(seconds: 30)), isFalse);
      expect(watch.feed(const Duration(seconds: 30)), isFalse);
      expect(watch.confirmed, isFalse);
    });

    test('位置递进即确认，且只上报一次', () {
      final watch = PlaybackProgressWatch();
      expect(watch.feed(const Duration(milliseconds: 200)), isTrue);
      expect(watch.confirmed, isTrue);
      expect(watch.feed(const Duration(milliseconds: 400)), isFalse);
      expect(watch.feed(const Duration(milliseconds: 600)), isFalse);
      expect(watch.confirmed, isTrue);
    });

    test('超大跨度（seek / 时间轴重置）不确认', () {
      final watch = PlaybackProgressWatch();
      expect(watch.feed(const Duration(seconds: 30)), isFalse);
      expect(watch.confirmed, isFalse);
      // 跳完之后恢复自然播放，可以正常确认
      expect(watch.feed(const Duration(milliseconds: 30200)), isTrue);
    });

    test('位置回零作废本轮，重新递进后再次确认', () {
      final watch = PlaybackProgressWatch();
      expect(watch.feed(const Duration(milliseconds: 300)), isTrue);
      // 换源后播放器把位置报回 0
      watch.feed(Duration.zero);
      expect(watch.confirmed, isFalse);
      expect(watch.feed(const Duration(milliseconds: 300)), isTrue);
    });

    test('everAdvanced 区分「不报位置」和「报位置但卡住」', () {
      final silent = PlaybackProgressWatch();
      silent.feed(Duration.zero);
      silent.feed(Duration.zero);
      expect(silent.everAdvanced, isFalse);

      final stuck = PlaybackProgressWatch();
      stuck.feed(const Duration(seconds: 30));
      expect(stuck.everAdvanced, isTrue);
      // 报过位置之后停住，就不能再走 30 秒兜底
      expect(stuck.feed(const Duration(seconds: 30)), isFalse);
      expect(stuck.confirmed, isFalse);
    });

    test('reset 清掉位置基准与确认状态', () {
      final watch = PlaybackProgressWatch();
      watch.feed(const Duration(milliseconds: 300));
      watch.reset();
      expect(watch.confirmed, isFalse);
      expect(watch.lastPosition, Duration.zero);
      // 若沿用旧基准，这里会算出 20s 的跨度而被当成跳变
      expect(watch.feed(const Duration(milliseconds: 200)), isTrue);
    });
  });
}