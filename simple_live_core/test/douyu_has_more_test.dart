import 'package:test/test.dart';
import 'package:simple_live_core/simple_live_core.dart';

/// 斗鱼首页（apinc/allpage）的 pgcnt 实测恒为 0，若直接拿它当总页数，
/// 首页永远只有第一页、翻不出去；分类（mixList）的 pgcnt 是真总页数。
void main() {
  group("douyuHasMore", () {
    test("首页 pgcnt 为 0 时按这一页有没有直播间判断", () {
      var data = {
        "pgcnt": 0,
        "rl": List.generate(40, (i) => {"rid": i}),
      };
      expect(douyuHasMore(data, 1), isTrue);
      expect(douyuHasMore(data, 2), isTrue);
    });

    test("首页读到空页时停下", () {
      expect(douyuHasMore({"pgcnt": 0, "rl": []}, 3), isFalse);
    });

    test("分类按总页数判断", () {
      var data = {"pgcnt": 2, "rl": List.generate(120, (i) => {"rid": i})};
      expect(douyuHasMore(data, 1), isTrue);
      expect(douyuHasMore(data, 2), isFalse);
      expect(douyuHasMore(data, 3), isFalse);
    });

    test("字段缺失或类型不对时不抛异常", () {
      expect(douyuHasMore(null, 1), isFalse);
      expect(douyuHasMore({}, 1), isFalse);
      expect(douyuHasMore({"pgcnt": "2"}, 1), isFalse);
    });
  });
}