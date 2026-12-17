import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_core/simple_live_core.dart';

/// 虎牙地址有效期：wsTime 是签发时刻 + 300 秒，过期即 403（实测三条 CDN）。
/// 这里守住解析口径，避免「过期地址被当成还能用」而白跑一次重试。
void main() {
  DateTime at(int sec) => DateTime.fromMillisecondsSinceEpoch(sec * 1000);

  test("虎牙 wsTime 十六进制解析成绝对时间", () {
    // 0x6b23e0da = 1797513434
    final url =
        "http://al-game.flv.huya.com/src/xxx.flv?wsSecret=abc&wsTime=6b23e0da";
    final expire = LiveStreamExpiry.expiresAt(
      url,
      siteId: "huya",
      fetchedAt: at(1797513134),
    );
    expect(expire, isNotNull);
    expect(expire!.millisecondsSinceEpoch ~/ 1000, 1797513434);
    // 签发到过期正好 5 分钟
    expect(expire.difference(at(1797513134)).inSeconds, 300);
  });

  test("txTime 同样按十六进制解释", () {
    final url = "http://x.flv.huya.com/src/a.flv?txTime=6b23e0da";
    final expire = LiveStreamExpiry.expiresAt(
      url,
      siteId: "huya",
      fetchedAt: at(1797513134),
    );
    expect(expire!.millisecondsSinceEpoch ~/ 1000, 1797513434);
  });

  test("过期的地址被判在过去（线路选择器据此跳过）", () {
    const url =
        "http://al-game.flv.huya.com/src/x.flv?wsTime=6b23e0da";
    final expire = LiveStreamExpiry.expiresAt(
      url,
      siteId: "huya",
      fetchedAt: at(1797513134),
    );
    expect(expire!.isBefore(at(1797513435)), isTrue);
    expect(expire.isBefore(at(1797513434)), isFalse);
  });

  test("损坏的 wsTime 不猜，返回 null", () {
    for (final bad in ["", "zzz", "123", "12ab"]) {
      expect(
        LiveStreamExpiry.expiresAt(
          "http://a.flv.huya.com/src/x.flv?wsTime=$bad",
          siteId: "huya",
          fetchedAt: at(1797513134),
        ),
        isNull,
        reason: bad,
      );
    }
  });
}