import 'package:simple_live_core/src/playback/douyu_flv_policy.dart';
import 'package:test/test.dart';

void main() {
  group('DouyuFlvPolicy.isEligible', () {
    const flv =
        'https://hw1a.douyucdn2.cn/live/abc.flv?wsSecret=x&expire=3600';
    const hls =
        'https://hls.douyucdn2.cn/live/abc.m3u8?expire=3600';

    test('斗鱼 FLV 且开关打开、非回放、有 expire 才接管', () {
      expect(
        DouyuFlvPolicy.isEligible(
          siteId: 'douyu',
          url: flv,
          isVod: false,
          enabled: true,
        ),
        isTrue,
      );
    });

    test('开关关闭时不接管（默认关闭）', () {
      expect(
        DouyuFlvPolicy.isEligible(
          siteId: 'douyu',
          url: flv,
          isVod: false,
          enabled: false,
        ),
        isFalse,
      );
    });

    test('回放不接管', () {
      expect(
        DouyuFlvPolicy.isEligible(
          siteId: 'douyu',
          url: flv,
          isVod: true,
          enabled: true,
        ),
        isFalse,
      );
    });

    test('非斗鱼站点不接管', () {
      expect(
        DouyuFlvPolicy.isEligible(
          siteId: 'huya',
          url: flv,
          isVod: false,
          enabled: true,
        ),
        isFalse,
      );
    });

    test('HLS/m3u8 不接管', () {
      expect(
        DouyuFlvPolicy.isEligible(
          siteId: 'douyu',
          url: hls,
          isVod: false,
          enabled: true,
        ),
        isFalse,
      );
    });

    test('缺少正 expire 不接管', () {
      expect(
        DouyuFlvPolicy.isEligible(
          siteId: 'douyu',
          url: 'https://x/abc.flv?wsSecret=x',
          isVod: false,
          enabled: true,
        ),
        isFalse,
      );
      expect(
        DouyuFlvPolicy.isEligible(
          siteId: 'douyu',
          url: 'https://x/abc.flv?expire=0',
          isVod: false,
          enabled: true,
        ),
        isFalse,
      );
    });

    test('疑似绝对 Unix 时间戳（超过 30 天）不接管', () {
      expect(
        DouyuFlvPolicy.isEligible(
          siteId: 'douyu',
          url: 'https://x/abc.flv?expire=1893456000',
          isVod: false,
          enabled: true,
        ),
        isFalse,
      );
    });
  });

  group('DouyuFlvPolicy.lead', () {
    test('寿命一半并夹在 30~300 秒', () {
      expect(DouyuFlvPolicy.lead(const Duration(seconds: 600)).inSeconds, 300);
      expect(DouyuFlvPolicy.lead(const Duration(seconds: 100)).inSeconds, 50);
      expect(DouyuFlvPolicy.lead(const Duration(seconds: 20)).inSeconds, 30);
      expect(DouyuFlvPolicy.lead(const Duration(seconds: 6000)).inSeconds, 300);
    });
  });
}
