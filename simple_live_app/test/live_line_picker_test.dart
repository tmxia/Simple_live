import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_shared/simple_live_shared.dart';

/// 换线路的挑选规则：绝不能按 +1 顺序在坏线路上兜圈。
///
/// 「不停地换线路」的真实来源就是这里——虎牙地址过期后整批 URL 都是死链，
/// 顺序轮换会 1→2→3→1 一直跳，界面上线路号乱蹦。
void main() {
  final now = DateTime(2026, 12, 11, 12, 0, 0);

  String huya(String host, {String? wsTime}) {
    var query = wsTime == null ? "codec=264" : "wsTime=$wsTime&codec=264";
    return "https://$host/live/abc.flv?$query";
  }

  group("LiveLinePicker", () {
    test("跳过已失败的线路，取第一条可用的", () {
      var urls = [
        huya("a.huya.com"),
        huya("b.huya.com"),
        huya("c.huya.com"),
      ];
      var next = LiveLinePicker.pick(
        urls: urls,
        failed: {LiveLinePicker.identity(urls[0])},
        from: 0,
        siteId: "huya",
        fetchedAt: now,
        now: now,
      );
      expect(next, 1);
    });

    test("整批都失败时返回 -1，不再兜圈", () {
      var urls = [
        huya("a.huya.com"),
        huya("b.huya.com"),
        huya("c.huya.com"),
      ];
      var failed = urls.map(LiveLinePicker.identity).toSet();
      var next = LiveLinePicker.pick(
        urls: urls,
        failed: failed,
        from: 0,
        siteId: "huya",
        fetchedAt: now,
        now: now,
      );
      expect(next, -1, reason: "没有可用线路时应交给重新取流，而不是换回第 1 条");
    });

    test("跳过已过期的地址", () {
      // wsTime 是十六进制 Unix 秒：这里给一个过去的时刻
      var expired = (now.subtract(const Duration(minutes: 10)).millisecondsSinceEpoch ~/ 1000)
          .toRadixString(16);
      var fresh = (now.add(const Duration(minutes: 10)).millisecondsSinceEpoch ~/ 1000)
          .toRadixString(16);
      var urls = [
        huya("a.huya.com", wsTime: expired),
        huya("b.huya.com", wsTime: fresh),
      ];
      var next = LiveLinePicker.pick(
        urls: urls,
        failed: <String>{},
        from: 0,
        siteId: "huya",
        fetchedAt: now,
        now: now,
      );
      expect(next, 1);
    });

    test("线路标识忽略鉴权参数，同一 CDN 不会算成新线路", () {
      var a = LiveLinePicker.identity(
          "https://a.huya.com/live/abc.flv?wsSecret=111&wsTime=1");
      var b = LiveLinePicker.identity(
          "https://a.huya.com/live/abc.flv?wsSecret=222&wsTime=2");
      expect(a, b);
      expect(a, "a.huya.com/live/abc.flv");
    });

    test("单条线路失败后返回 -1（不能选回自己）", () {
      var urls = [huya("a.huya.com")];
      var next = LiveLinePicker.pick(
        urls: urls,
        failed: {LiveLinePicker.identity(urls[0])},
        from: 0,
        siteId: "huya",
        fetchedAt: now,
        now: now,
      );
      expect(next, -1);
    });
  });
}