import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_shared/simple_live_shared.dart';

/// 账号校验三态的回归测试。
///
/// 背景：B 站 `x/member/web/account` 只要返回非 0 码，旧路径就 `logout()`，
/// 于是 -412 风控、-509 超频这些临时拒绝也会把本地 Cookie 抹掉，
/// 一次偶发失败用户就掉回匿名（搜索、1080P 全部降级）。
void main() {
  group('B 站凭证校验三态', () {
    test('code=0 判为有效', () {
      expect(AuthVerify.classifyBilibiliCode(0), AuthVerifyOutcome.valid);
      expect(AuthVerify.classifyBilibiliCode("0"), AuthVerifyOutcome.valid);
    });

    test('只有 -101 / -111 判为失效，且允许清登录态', () {
      for (final code in [-101, -111]) {
        final outcome = AuthVerify.classifyBilibiliCode(code);
        expect(outcome, AuthVerifyOutcome.invalid, reason: 'code=$code 应为明确失效');
        expect(AuthVerify.shouldClearCredential(outcome), isTrue,
            reason: 'code=$code 才允许 logout');
      }
    });

    test('风控 / 超频 / 限流等临时拒绝只算未校验，不得登出', () {
      for (final code in [-352, -412, -509, -799]) {
        final outcome = AuthVerify.classifyBilibiliCode(code);
        expect(outcome, AuthVerifyOutcome.unverified, reason: 'code=$code 不应被判失效');
        expect(AuthVerify.shouldClearCredential(outcome), isFalse,
            reason: 'code=$code 不得清登录态');
        expect(AuthVerify.isTransientBilibiliCode(code), isTrue);
      }
    });

    test('不认识的返回码一律按未校验处理', () {
      for (final code in [-400, 62002, 12002, 12345]) {
        expect(AuthVerify.classifyBilibiliCode(code),
            AuthVerifyOutcome.unverified,
            reason: 'code=$code 不在白名单，不能当成失效');
        expect(AuthVerify.isTransientBilibiliCode(code), isFalse);
      }
    });

    test('code 归一化：字符串、小数、null、垃圾值', () {
      expect(AuthVerify.codeValue("0"), 0);
      expect(AuthVerify.codeValue(" -101 "), -101);
      expect(AuthVerify.codeValue(0.0), 0);
      expect(AuthVerify.codeValue(-412.0), -412);
      expect(AuthVerify.codeValue("abc"), isNull);
      expect(AuthVerify.codeValue(null), isNull);
      expect(AuthVerify.classifyBilibiliCode("abc"), AuthVerifyOutcome.unverified);
      expect(AuthVerify.classifyBilibiliCode(null), AuthVerifyOutcome.unverified);
    });

    test('回归：成功与风控交替出现时，全程没有一次可登出结论', () {
      final sequence = <Object?>[0, -412, 0, -509, 0, "-352", 0];
      final clearable = sequence
          .map(AuthVerify.classifyBilibiliCode)
          .where(AuthVerify.shouldClearCredential);
      expect(clearable, isEmpty, reason: '任何一次风控都不应该把用户踢成匿名');
    });
  });
}
