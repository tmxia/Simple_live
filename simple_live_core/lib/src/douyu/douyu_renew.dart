part of '../douyu_site.dart';

/// 斗鱼登录票据的静默续期。
///
/// `dy_auth` 是一张**短期播放票**，会随网页会话轮换、也会自己过期。票一过期，
/// 带票取流就会被服务端静默压到「蓝光4M」，再往后连线路都取不到，只能让用户
/// 重新扫码登录 —— 电视盒子没有扫码这一步，等于整端失效。
///
/// 斗鱼 passport 自己有一条「用长票换短票」的路，浏览器每次打开斗鱼都在走它：
///
///   1. `GET passport.douyu.com/lapi/passport/iframe/safeAuth?client_id=1&t=<ms>`
///      带上长期凭据 `LTP0` + `dy_did`，回 302，并下发一枚**新的** `LTP0`；
///   2. 跟着 302 到 `www.douyu.com/api/passport/login?...&loginType=safeAuth`，
///      这时才下发整套登录 Cookie（`dy_auth`、`acf_uid`、`acf_auth`…）。
///
/// 两跳之间必须把新的 `LTP0` 带进第二跳：旧 `LTP0` 在上一步已经轮换掉，
/// 用它请求只会拿到 `PHPSESSID`，没有 `dy_auth`（实测）。
///
/// 这条通道不需要 WebView，也不需要用户交互，因此双端（含电视）都能用。
class DouyuRenewal {
  static const String _safeAuthUrl =
      "https://passport.douyu.com/lapi/passport/iframe/safeAuth";

  /// 长期凭据：登录过一次就会长期留在 Cookie 里，是续期的唯一入口。
  static const List<String> _longKeys = ["LTP0", "dy_did"];

  /// 续期要用的登录 Cookie 键（其余键（埋点、Hm_*）原样沿用旧值）
  static const Set<String> _issuedKeys = {
    "dy_auth",
    "acf_uid",
    "acf_auth",
    "acf_stamp",
    "acf_ct",
    "acf_ltkid",
    "acf_biz",
    "acf_stk",
    "acf_username",
    "acf_nickname",
    "acf_avatar",
    "acf_own_room",
    "acf_groupid",
    "acf_phonestatus",
    "PHPSESSID",
  };

  /// 用 [cookie] 里的长期凭据换一张新票。
  ///
  /// 成功返回**合并后的整条 Cookie**（新的 `dy_auth`/`acf_*` 覆盖旧值，其余
  /// 原样保留，网页短期 JWT 照旧剔除）；续期不成功（长期凭据缺失、账号已被
  /// 踢下线、服务端没给新票）返回 null，调用方照旧走降级游客。
  static Future<String?> renew(String cookie) async {
    final long = <String, String>{};
    for (final key in _longKeys) {
      final value = DouyuCookies.value(cookie, key);
      if (value.isEmpty) {
        return null;
      }
      long[key] = value;
    }
    final oldAuth = DouyuCookies.value(cookie, "dy_auth");
    try {
      final stamp = DateTime.now().millisecondsSinceEpoch.toString();
      final url = Uri.parse(_safeAuthUrl).replace(queryParameters: {
        "client_id": "1",
        "t": stamp,
        "_": stamp,
        "callback": "axiosJsonpCallback",
      });
      var cookies = Map<String, String>.of(long);
      var target = url;
      var auth = "";
      for (var hop = 0; hop < 4; hop++) {
        final response = await HttpClient.instance.dio.getUri<String>(
          target,
          options: Options(
            followRedirects: false,
            receiveDataWhenStatusError: false,
            validateStatus: (status) => status != null && status < 400,
            headers: {
              "user-agent": DouyuSite.kUserAgent,
              "accept": "*/*",
              "referer": "https://www.douyu.com/",
              "origin": "https://www.douyu.com",
              if (cookies.isNotEmpty)
                "cookie":
                    cookies.entries.map((e) => "${e.key}=${e.value}").join("; "),
            },
          ),
        );
        // 只收长期凭据与本套登录 Cookie；其余（埋点、风控）不接管。
        for (final raw in response.headers["set-cookie"] ?? const <String>[]) {
          final pair = raw.split(";").first;
          final index = pair.indexOf("=");
          if (index <= 0) {
            continue;
          }
          final name = pair.substring(0, index).trim();
          final value = pair.substring(index + 1).trim();
          if (_longKeys.contains(name)) {
            cookies[name] = value;
          } else if (_issuedKeys.contains(name) && value.isNotEmpty) {
            cookies[name] = value;
            if (name == "dy_auth") {
              auth = value;
            }
          }
        }
        final location = response.headers.value("location");
        if (location == null || location.isEmpty || auth.isNotEmpty) {
          break;
        }
        target = location.startsWith("//")
            ? Uri.parse("https:$location")
            : location.startsWith("http")
                ? Uri.parse(location)
                : Uri.parse("https://www.douyu.com$location");
      }
      // 没拿到新票、或拿回来的还是同一张（等于没续），都不算成功。
      if (auth.isEmpty || auth == oldAuth) {
        return null;
      }
      return DouyuCookies.merge(cookie, cookies);
    } catch (_) {
      // 续期是「有则更好」的一步：任何异常都交回调用方走降级路径，不额外
      // 打日志（电视端日志对用户没有意义，失败只看最终能不能播）。
      return null;
    }
  }
}