/// 凭证校验的三态结论。
///
/// 账号校验不能用布尔值：网络异常、风控拦截、限流都不是「凭证失效」，
/// 拿它当失效去清本地登录态，一次偶发失败就会让用户从已登录掉回匿名。
enum AuthVerifyOutcome {
  /// 服务端确认凭证有效
  valid,

  /// 服务端明确判定凭证失效（只有这种才可以清本地登录态）
  invalid,

  /// 未能校验（网络/超时/风控/限流/返回码不认识），登录态必须保留
  unverified,
}

/// 账号校验结论的判定规则（纯逻辑，不依赖网络、存储与 UI）。
///
/// 单独拆出来是为了能被单测直接覆盖：这里每多认一个「失效码」，
/// 用户就会多掉一次登录态，所以判定标准必须写死、可回归。
class AuthVerify {
  AuthVerify._();

  /// B 站明确表示「Cookie 已经不能用」的返回码。
  ///
  /// -101 账号未登录、-111 csrf 校验失败。
  static const Set<int> bilibiliInvalidCodes = {-101, -111};

  /// B 站「临时拒绝，过一会再试」的返回码（仅用于文案/日志区分，不等于失效）。
  ///
  /// -352 风控校验失败、-412 请求被拦截、-509 请求超频、-799 请求过于频繁。
  static const Set<int> bilibiliTransientCodes = {-352, -412, -509, -799};

  /// 把接口里的 code 归一化成 int：可能是 int、double，也可能是字符串。
  static int? codeValue(Object? rawCode) {
    if (rawCode is int) {
      return rawCode;
    }
    if (rawCode is num) {
      return rawCode.toInt();
    }
    if (rawCode is String) {
      return int.tryParse(rawCode.trim());
    }
    return null;
  }

  /// B 站接口 code → 校验结论
  static AuthVerifyOutcome classifyBilibiliCode(Object? rawCode) {
    final code = codeValue(rawCode);
    if (code == null) {
      return AuthVerifyOutcome.unverified;
    }
    if (code == 0) {
      return AuthVerifyOutcome.valid;
    }
    if (bilibiliInvalidCodes.contains(code)) {
      return AuthVerifyOutcome.invalid;
    }
    return AuthVerifyOutcome.unverified;
  }

  /// 是否允许清除本地登录态：只有明确失效才允许。
  static bool shouldClearCredential(AuthVerifyOutcome outcome) =>
      outcome == AuthVerifyOutcome.invalid;

  /// 该 code 是否属于「临时拒绝」（风控/限流），用于给用户换一句文案
  static bool isTransientBilibiliCode(Object? rawCode) {
    final code = codeValue(rawCode);
    return code != null && bilibiliTransientCodes.contains(code);
  }
}
