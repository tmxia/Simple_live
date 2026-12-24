part of '../douyu_site.dart';

/// 进程内兜底设备号：App 层未注入时也保证同一进程内身份稳定。
final String _processFallbackDid = _generateHexDid(32);

String _generateHexDid(int length) {
  var random = Random.secure();
  return List.generate(
    length,
    (i) => random.nextInt(16).toRadixString(16),
  ).join();
}

/// 整条 Cookie 字符串的读写：续期、合并、取值都走这里，避免各处自己切分号。
///
/// 斗鱼的登录态是**一组** Cookie（`acf_uid` + `acf_auth` + `acf_stamp` +
/// `dy_auth`…），任何「只挑一个键」的写法都会把登录态挑坏。
class DouyuCookies {
  /// 取一个键的值（保留值里的 `=`，票据本身是 base64 风格）
  static String value(String cookie, String key) {
    for (var part in cookie.split(';')) {
      final kv = part.trim();
      final index = kv.indexOf('=');
      if (index > 0 && kv.substring(0, index).trim() == key) {
        return kv.substring(index + 1).trim();
      }
    }
    return "";
  }

  /// 以 [base] 为底，用 [overrides] 覆盖同名键（新增的键追加在最后）。
  ///
  /// 网页短期 JWT（`acf_jwt_token`/`acf_dmjwt_token`）一律不落回来：它们
  /// 7 天过期，留着会让领密钥的 `getEncryption` 回 902。
  static String merge(String base, Map<String, String> overrides) {
    final ordered = <String, String>{};
    void put(String key, String value) {
      if (key.isEmpty || value.isEmpty) {
        return;
      }
      if (DouyuAuthApi.volatileKeys.contains(key)) {
        return;
      }
      ordered[key] = value;
    }

    for (var part in base.split(';')) {
      final kv = part.trim();
      final index = kv.indexOf('=');
      if (index <= 0) {
        continue;
      }
      put(kv.substring(0, index).trim(), kv.substring(index + 1).trim());
    }
    overrides.forEach(put);
    return ordered.entries.map((e) => "${e.key}=${e.value}").join("; ");
  }
}

/// Cookie 组装与请求头：斗鱼所有取流接口都靠这里决定「带不带登录态」
extension DouyuAuthApi on DouyuSite {
  /// 从 cookie 字符串中解析指定键的值
  String _cookieValue(String key) {
    for (var part in cookie.split(';')) {
      var kv = part.trim().split('=');
      if (kv.length >= 2 && kv[0] == key) {
        return kv.sublist(1).join('=');
      }
    }
    return "";
  }
  /// 参与签名的设备号：优先登录 cookie 的 dy_did（网页播放器签名用的就是它），
  /// 其次 acf_did / acf_devid，再其次 App 注入的持久化 deviceId，最后进程内随机值。
  /// 三个来源必须与请求 Cookie 里的同一个键一致，否则签名身份和票据身份对不上，
  /// 服务端只当未登录处理（原画拿不到，但不会报错）。
  String get _deviceDid {
    for (var key in const ["dy_did", "acf_did", "acf_devid"]) {
      final value = _cookieValue(key);
      if (value.isNotEmpty) {
        return value;
      }
    }
    if (deviceId.trim().isNotEmpty) {
      return deviceId.trim();
    }
    return _processFallbackDid;
  }

  /// 真正的登录态与否：斗鱼网页登录的核心凭证是 `acf_uid` + `acf_auth`，
  /// 单给一个 `dy_auth` 时服务端按未登录处理（实测：只带 dy_auth 与完全不带
  /// Cookie 的取流结果一模一样，都是被压到「蓝光4M」，且没有任何报错）。
  bool get hasLoginCookie {
    if (_cookieValue("acf_uid").isNotEmpty &&
        _cookieValue("acf_auth").isNotEmpty) {
      return true;
    }
    return _cookieValue("dy_auth").isNotEmpty;
  }

  /// 登录 UID（展示用，取不到返回空串）
  String get loginUid {
    final uid = _cookieValue("acf_uid");
    if (uid.isNotEmpty) {
      return uid;
    }
    return _cookieValue("uid");
  }
  /// 登录态专属的 Cookie 键：做「带票/不带票」对照时必须整组摘掉，
  /// 只摘 dy_auth 会留下 acf_uid/acf_auth，等于对照实验里两边都是登录态。
  static const List<String> _loginCookieKeys = [
    "dy_auth",
    "acf_uid",
    "acf_auth",
    "acf_stamp",
    "uid",
    "uid_tt",
    "uid_tt_ss",
    "sid",
    "ssid",
    "token",
    "dysectoken",
    ..._webJwtCookieKeys,
  ];

  /// 登录 WebView 顺手抓下来的两枚网页 JWT。签发 7 天就过期，只给网页自己
  /// 的 XHR 用，App 的这些斗鱼接口一个都用不到；但只要 Cookie 里还带着过期
  /// 的 `acf_jwt_token`，领密钥的 `websec/getEncryption` 会把整条请求拒掉：
  /// `{"error":902,"msg":"登录信息已过期，请重新登录"}` —— 拿不到 data.key，
  /// 网页通道 V1 连请求都发不出去，只能退到 V0，而一起看房间 V0 固定
  /// `-6 获得流信息出错`，最终提示「无法读取播放清晰度」；退出登录不带
  /// Cookie 反而正常，就是因为匿名请求没有这枚 JWT。所以一律不发送。
  static const List<String> _webJwtCookieKeys = volatileKeys;

  /// 网页短期 JWT（对外可读，Cookie 合并时要排除）
  static const List<String> volatileKeys = [
    "acf_jwt_token",
    "acf_dmjwt_token",
  ];

  /// 组装请求 Cookie：登录 cookie 原样保留；缺失 dy_did/acf_did/acf_devid 时补上
  /// 与签名一致的设备号，保证匿名请求也带稳定设备身份。
  ///
  /// [withAuth] 为 false 时故意不带 `dy_auth`：票据校验要做「带票/不带票」
  /// 对照实验，靠参数控制而不是临时改 [dyAuth] 字段，避免影响并发的取流请求。
  String _cookieHeaderFor({required bool withAuth}) {
    final did = _deviceDid;
    // 按 cookie 串拆成有序键值对：整条登录 Cookie（acf_uid/acf_auth/acf_stamp/
    // dy_auth/登录 token…）原样保留，只做去重与设备号补齐。
    final ordered = <String, String>{};
    for (var part in cookie.split(";")) {
      final kv = part.trim();
      final index = kv.indexOf("=");
      if (index <= 0) {
        continue;
      }
      final key = kv.substring(0, index).trim();
      final value = kv.substring(index + 1).trim();
      if (key.isEmpty || value.isEmpty) {
        continue;
      }
      ordered.putIfAbsent(key, () => value);
    }
    // 网页短期 JWT 一律不带：过期后会让 getEncryption 直接 902 拒签，
    // 把整条网页取流通道（V1）拖死，见 [_webJwtCookieKeys]。
    for (var key in _webJwtCookieKeys) {
      ordered.remove(key);
    }
    if (!withAuth) {
      // 匿名对照组：整组登录凭证摘掉，否则对照两边都是登录态，实验无效。
      for (var key in _loginCookieKeys) {
        ordered.remove(key);
      }
    } else {
      final auth = _normalizeAuthValue(dyAuth);
      if (auth.isNotEmpty) {
        // 单独填了 dy_auth 时补进 Cookie（已有同名键以 Cookie 里的为准）
        ordered.putIfAbsent("dy_auth", () => auth);
      }
    }
    // 设备号与签名保持同一来源，避免"签名用 A、Cookie 给 B"
    ordered.putIfAbsent("dy_did", () => did);
    if (!ordered.containsKey("acf_did") && !ordered.containsKey("acf_devid")) {
      ordered["acf_did"] = did;
    }
    return ordered.entries.map((e) => "${e.key}=${e.value}").join("; ");
  }

  /// 清洗粘贴来的 dy_auth 值：去空白、去包裹引号、去结尾分号。
  /// 值本身是 base64 风格（可能含 `+` `/` `=` `.`），不做其它改写，
  /// 否则会破坏票据导致「填了却没效果」。
  String _normalizeAuthValue(String value) {
    var v = value.trim();
    if (v.length >= 2) {
      final first = v[0];
      final last = v[v.length - 1];
      if ((first == '"' && last == '"') || (first == "'" && last == "'")) {
        v = v.substring(1, v.length - 1).trim();
      }
    }
    while (v.endsWith(";")) {
      v = v.substring(0, v.length - 1).trim();
    }
    return v;
  }

  Map<String, String> get _requestHeaders => _requestHeadersFor(withAuth: true);

  Map<String, String> _requestHeadersFor({required bool withAuth}) => {
    'referer': 'https://www.douyu.com/',
    'user-agent': DouyuSite.kUserAgent,
    if (_cookieHeaderFor(withAuth: withAuth).isNotEmpty)
      'Cookie': _cookieHeaderFor(withAuth: withAuth),
  };

  Map<String, String> _playHeaders(String roomId, {bool withAuth = true}) => {
    ..._requestHeadersFor(withAuth: withAuth),
    'referer': 'https://www.douyu.com/$roomId',
  };
}
