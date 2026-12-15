import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_app/modules/mine/account/douyu/login_controller.dart';

/// 判失效后重新登录时，不能把那张废票据当成「刚登录成功」
void main() {
  const stale = "abc123def456";

  bool same({
    required bool invalid,
    required String baseline,
    required String collected,
  }) =>
      DouyuLoginController.isSameRejectedAuth(
        authInvalid: invalid,
        baseline: baseline,
        collected: collected,
      );

  test("失效状态下抓到同一张票据 → 拦截", () {
    expect(
      same(
        invalid: true,
        baseline: stale,
        collected: "dy_auth=$stale; acf_uid=88888; acf_auth=xyz",
      ),
      isTrue,
    );
  });

  test("失效状态下抓到新票据 → 放行", () {
    expect(
      same(
        invalid: true,
        baseline: stale,
        collected: "dy_auth=ffff0000; acf_uid=88888; acf_auth=xyz",
      ),
      isFalse,
    );
  });

  test("票据本身有效时抓同一张 → 放行（只是想刷新其它字段）", () {
    expect(
      same(
        invalid: false,
        baseline: stale,
        collected: "dy_auth=$stale; acf_uid=88888",
      ),
      isFalse,
    );
  });

  test("首次登录没有基线 → 放行", () {
    expect(
      same(invalid: true, baseline: "", collected: "dy_auth=$stale"),
      isFalse,
    );
  });

  test("只抓到设备号、没有 dy_auth → 放行（交给上层判空）", () {
    expect(
      same(
        invalid: true,
        baseline: stale,
        collected: "dy_did=123456; acf_uid=88888",
      ),
      isFalse,
    );
  });

  test("裸票据值同样能识别", () {
    expect(
      same(invalid: true, baseline: stale, collected: stale),
      isTrue,
    );
  });
}