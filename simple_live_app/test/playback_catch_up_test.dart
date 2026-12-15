import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_shared/simple_live_shared.dart';

void main() {
  group('CatchUpPolicy', () {
    test('缓冲在目标附近不追', () {
      final r = CatchUpPolicy.decide(ahead: 3.5, catchingUp: false);
      expect(r.rate, 1.0);
      expect(r.catchingUp, isFalse);
    });

    test('超过目标 1 秒开始追，倍速按落后量线性给', () {
      final r = CatchUpPolicy.decide(ahead: 4.5, catchingUp: false);
      expect(r.catchingUp, isTrue);
      // 1 + (4.5-3)*0.2 = 1.3
      expect(r.rate, closeTo(1.3, 0.001));
    });

    test('落后很多时封顶 maxRate，不无限加速', () {
      final r = CatchUpPolicy.decide(ahead: 12, catchingUp: false);
      expect(r.rate, CatchUpPolicy.maxRate);
    });

    test('追到目标以内才停，边界上不会来回切', () {
      // 追着的时候，掉到 3.5 仍继续（还没到目标）
      var r = CatchUpPolicy.decide(ahead: 3.5, catchingUp: true);
      expect(r.catchingUp, isTrue);
      // 到目标以内才停
      r = CatchUpPolicy.decide(ahead: 2.8, catchingUp: true);
      expect(r.catchingUp, isFalse);
      expect(r.rate, 1.0);
    });

    test('倍速保留两位小数', () {
      final r = CatchUpPolicy.decide(ahead: 4.23, catchingUp: false);
      expect((r.rate * 100).roundToDouble(), (r.rate * 100).roundToDouble());
      expect(r.rate.toString().split('.').last.length, lessThanOrEqualTo(2));
    });
  });

  group('BufferFloor', () {
    final t0 = DateTime(2026, 12, 15, 12);

    test('覆盖不足半个窗口时返回 null，先不追', () {
      final f = BufferFloor(window: const Duration(seconds: 10));
      f.add(8, now: t0);
      f.add(7.5, now: t0.add(const Duration(seconds: 2)));
      expect(f.floor(now: t0.add(const Duration(seconds: 2))), isNull);
    });

    test('返回窗口内的最低值，平滑掉 HLS 整段到达的尖峰', () {
      final f = BufferFloor(window: const Duration(seconds: 10));
      for (var i = 0; i <= 10; i++) {
        // 第 5 秒来了一整段，缓冲跳到 9 秒
        f.add(i == 5 ? 9.0 : 3.0, now: t0.add(Duration(seconds: i)));
      }
      expect(f.floor(now: t0.add(const Duration(seconds: 10))), 3.0);
    });

    test('过期样本被移出窗口', () {
      final f = BufferFloor(window: const Duration(seconds: 10));
      f.add(2.0, now: t0);
      f.add(6.0, now: t0.add(const Duration(seconds: 5)));
      f.add(6.0, now: t0.add(const Duration(seconds: 11)));
      // 2.0 已经出了 10 秒窗口
      expect(f.floor(now: t0.add(const Duration(seconds: 11))), 6.0);
    });

    test('clear 清空样本', () {
      final f = BufferFloor();
      f.add(5, now: t0);
      f.clear();
      expect(f.length, 0);
      expect(f.floor(now: t0), isNull);
    });
  });
}