import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_shared/simple_live_shared.dart';

void main() {
  group('PlaybackBreakPolicy 断流第一步动作', () {
    test('虎牙：签名跟着连接一起作废，断流要先换新签名', () {
      expect(PlaybackBreakPolicy.preferFreshUrlOnBreak('huya'), isTrue);
    });

    test('长有效期直链站点不跟：重开旧地址更快，斗鱼 V1 还有频次限制', () {
      expect(PlaybackBreakPolicy.preferFreshUrlOnBreak('douyu'), isFalse);
      expect(PlaybackBreakPolicy.preferFreshUrlOnBreak('bilibili'), isFalse);
      expect(PlaybackBreakPolicy.preferFreshUrlOnBreak('douyin'), isFalse);
      expect(PlaybackBreakPolicy.preferFreshUrlOnBreak(''), isFalse);
    });

    test('冷却窗口够长，挡住「重取→还是播不了→再重取」的空转', () {
      expect(
        PlaybackBreakPolicy.breakRefreshCooldown.inSeconds,
        greaterThanOrEqualTo(60),
      );
    });
  });
}
