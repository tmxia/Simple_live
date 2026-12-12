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

    test("优先回到上次真的播起来过的那条（不按 +1 从第 1 条重试）", () {
      var urls = [
        huya("a.huya.com"),
        huya("b.huya.com"),
        huya("c.huya.com"),
      ];
      // 上次播起来的是第 3 条；断流后从第 3 条起挑，仍然是它
      var next = LiveLinePicker.pick(
        urls: urls,
        failed: {},
        from: 2,
        siteId: "huya",
        fetchedAt: now,
        preferred: LiveLinePicker.identity(urls[2]),
        now: now,
      );
      expect(next, 2);

      // 重新取流后顺序变了：按标识找回同一条线路，而不是按序号
      var reordered = [
        huya("c.huya.com"),
        huya("a.huya.com"),
      ];
      var again = LiveLinePicker.pick(
        urls: reordered,
        failed: {},
        from: 0,
        siteId: "huya",
        fetchedAt: now,
        preferred: LiveLinePicker.identity(urls[2]),
        now: now,
      );
      expect(again, 0);
    });

    test("上次能播的线路这一轮已经失败或过期，就不再用它", () {
      var urls = [
        huya("a.huya.com"),
        huya("b.huya.com"),
      ];
      var preferred = LiveLinePicker.identity(urls[0]);

      // 失败过
      expect(
        LiveLinePicker.pick(
          urls: urls,
          failed: {preferred},
          from: 0,
          siteId: "huya",
          fetchedAt: now,
          preferred: preferred,
          now: now,
        ),
        1,
      );

      // 过期（虎牙 wsTime 是十六进制 Unix 秒，5E0BE100 是 2020 年）也不回它
      var expired = "https://a.huya.com/live/abc.flv?wsTime=5E0BE100&codec=264";
      var fresh = "https://b.huya.com/live/abc.flv?codec=264";
      var list = [expired, fresh];
      expect(
        LiveLinePicker.pick(
          urls: list,
          failed: {},
          from: 0,
          siteId: "huya",
          fetchedAt: DateTime(2026, 12, 11, 12, 0, 0),
          preferred: LiveLinePicker.identity(expired),
          now: DateTime(2026, 12, 11, 13, 0, 0),
        ),
        1,
      );
    });
  });
}