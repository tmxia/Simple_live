import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_shared/simple_live_shared.dart';

/// 登录 WebView 抓的整条 Cookie 里带的两枚网页 JWT（`acf_jwt_token` /
/// `acf_dmjwt_token`）签发 7 天就过期，只服务网页自己的 XHR，App 的斗鱼接口
/// 都不用它们；但只要过期的 `acf_jwt_token` 还在 Cookie 里，领密钥的
/// `websec/getEncryption` 就回 `902 登录信息已过期，请重新登录`，网页取流通道
/// V1 连密钥都拿不到（一起看房间只能退到 V0 被 -6 拒绝 →「无法读取播放清晰度」）。
/// 所以存取两条路都必须把它们剔除。
void main() {
  test("parseCookie 剔除网页短期 JWT，其余登录字段原样保留", () {
    final cookie = DouyuAccountBase.parseCookie(
      "dy_did=abc123; acf_uid=435531143; acf_auth=authv; dy_auth=ticket; "
      "acf_jwt_token=eyJhbGciOiJtZDUifQ.eyJleHAiOjF9.sig; "
      "acf_dmjwt_token=eyJhbGciOiJtZDUifQ.eyJleHAiOjF9.dm; LTP0=q",
    );
    expect(cookie.contains("acf_jwt_token"), isFalse);
    expect(cookie.contains("acf_dmjwt_token"), isFalse);
    expect(cookie.contains("acf_uid=435531143"), isTrue);
    expect(cookie.contains("acf_auth=authv"), isTrue);
    expect(cookie.contains("dy_auth=ticket"), isTrue);
    expect(cookie.contains("dy_did=abc123"), isTrue);
    expect(cookie.contains("LTP0=q"), isTrue);
  });

  test("stripVolatileWebJwt 清理旧版本存下来的 Cookie", () {
    final cleaned = DouyuAccountBase.stripVolatileWebJwt(
      "dy_did=abc; acf_jwt_token=x.y.z; acf_uid=1; acf_dmjwt_token=a.b.c; dy_auth=t",
    );
    expect(cleaned, "dy_did=abc; acf_uid=1; dy_auth=t");
  });

  test("不含网页 JWT 的 Cookie 原样保留（含顺序）", () {
    const raw = "dy_did=abc; acf_uid=1; acf_auth=2; dy_auth=t";
    expect(DouyuAccountBase.parseCookie(raw), raw);
    expect(DouyuAccountBase.stripVolatileWebJwt(raw), raw);
  });
}