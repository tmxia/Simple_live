import 'package:simple_live_core/src/bilibili_site.dart';
import 'package:test/test.dart';

/// B 站回放（普通投稿）档位命名的回归。
///
/// 背景：回放接口 `x/player/playurl` 之前是匿名请求（只给 referer + UA），
/// 1080P 只出现在 accept_quality 里、实际只下发 720P（qn=64），而代码把档位
/// 名写死成「1080P 高清」，日志还写「合并到 1080P 视频中」，等于把 720P
/// 冒充成 1080P。档位名必须跟着接口真实下发的 qn 走。
void main() {
  group("B站回放档位命名", () {
    test("1080P 及以下按 qn 精确命名", () {
      expect(BiliBiliSite.replayQualityName(80), "1080P 高清");
      expect(BiliBiliSite.replayQualityName(74), "720P 60帧");
      expect(BiliBiliSite.replayQualityName(64), "720P 高清");
      expect(BiliBiliSite.replayQualityName(32), "480P 标清");
      expect(BiliBiliSite.replayQualityName(16), "360P 流畅");
    });

    test("大会员档位单独命名，不与 1080P 混淆", () {
      expect(BiliBiliSite.replayQualityName(112), "1080P+");
      expect(BiliBiliSite.replayQualityName(116), "1080P 60帧");
      expect(BiliBiliSite.replayQualityName(120), "4K 超清");
      expect(BiliBiliSite.replayQualityName(125), "HDR 真彩");
    });

    test("未知 qn 不冒充任何档位", () {
      expect(BiliBiliSite.replayQualityName(0), "画质 (0)");
      expect(BiliBiliSite.replayQualityName(999), "画质 (999)");
    });
  });
}
