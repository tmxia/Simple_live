import 'package:get/get.dart';
import 'package:simple_live_core/simple_live_core.dart';

import '../local_storage_service.dart';

/// 斗鱼账号服务（双端共用逻辑）
///
/// 斗鱼网页端的登录态是**一组** Cookie：`acf_uid` + `acf_auth` + `acf_stamp`
/// 是核心凭证，`dy_auth` 只是其中一张票。实测只带 `dy_auth`（或干脆不带）时
/// 服务端返回的档位完全一样（都被压到「蓝光4M」且不报错），说明单靠 `dy_auth`
/// 根本没被当作登录态 —— 这也是“登录了却拿不到原画”的根因。
///
/// 因此这里保存**整条** Cookie 串（不再只抽一个字段），并在登录/粘贴时原样注入
/// [DouyuSite.cookie]；`dy_auth` 仍单独保存以兼容旧数据和同步。
///
/// 站点实例由子类提供（`Sites` 注册表在 App 层），文案也由子类按端覆盖。
abstract class DouyuAccountBase extends GetxService {
  DouyuAccountBase({required this.siteResolver});

  /// 取 core 的斗鱼站点；App 里通常是 `Sites.allSites[Constant.kDouyu]?.liveSite`
  final LiveSite? Function() siteResolver;

  /// 整条登录 Cookie（`acf_uid=...; acf_auth=...; dy_auth=...; dy_did=...`）
  var cookie = "";

  /// `dy_auth` 纯值（不含 `dy_auth=` 前缀），兼容旧逻辑与旧存储
  var auth = "";

  /// 是否已填写登录信息（不代表服务端已确认有效）
  var hasAuth = false.obs;

  /// 取流时被服务端拒绝/静默降档后置为 true，用于界面提示「授权可能已失效」
  var authInvalid = false.obs;

  /// 最近一次主动校验的结论：true 生效 / false 未生效 / null 未校验或无法判断
  var authOk = Rxn<bool>();

  /// 校验结论的一句话说明（带实测档位，例如「已生效：原画（原画2K60）」）
  var authCheckText = "".obs;

  /// 「未登录」状态文案（两端措辞不同，子类可覆盖）
  String get emptyStatusText => "未登录（登录后可取原画，匿名只给降档流）";

  /// 「登录态无效」状态文案（两端措辞不同，子类可覆盖）
  String get invalidStatusText => "登录态无效，建议重新登录";

  /// 从 Cookie 串里取一个键的值
  static String cookieValue(String cookieStr, String key) {
    for (var part in cookieStr.split(";")) {
      final kv = part.trim();
      final index = kv.indexOf("=");
      if (index <= 0) {
        continue;
      }
      if (kv.substring(0, index).trim() == key) {
        return kv.substring(index + 1).trim();
      }
    }
    return "";
  }

  /// 登录 UID（账号页展示用，取不到返回空串）
  String get loginUid {
    final fromCookie = cookieValue(cookie, "acf_uid");
    if (fromCookie.isNotEmpty) {
      return fromCookie;
    }
    return cookieValue(cookie, "uid");
  }

  @override
  void onInit() {
    cookie = LocalStorageService.instance
        .getValue(LocalStorageService.kDouyuCookie, "");
    auth = LocalStorageService.instance
        .getValue(LocalStorageService.kDouyuAuth, "");
    // 旧版本只存了 dy_auth：迁移成整条 Cookie 的写法，逻辑统一
    if (cookie.isEmpty && auth.isNotEmpty) {
      cookie = "dy_auth=$auth";
    }
    if (cookie.isNotEmpty) {
      // 旧版本把登录 WebView 的网页 JWT 也存进来了：它们在登录 7 天后过期，
      // 留着会让 getEncryption 判 902（见 [volatileWebJwtKeys]），这里顺手清掉。
      final cleaned = stripVolatileWebJwt(cookie);
      if (cleaned != cookie) {
        cookie = cleaned;
        LocalStorageService.instance
            .setValue(LocalStorageService.kDouyuCookie, cookie);
      }
      final fromCookie = cookieValue(cookie, "dy_auth");
      if (fromCookie.isNotEmpty) {
        auth = fromCookie;
      }
    }
    hasAuth.value = cookie.isNotEmpty || auth.isNotEmpty;
    applyToSite();
    super.onInit();
  }

  /// 只属于登录 WebView 的两枚网页 JWT：7 天过期，只服务网页自己的 XHR，
  /// App 的斗鱼接口都不用它们；过期后只要还在 Cookie 里，领密钥的
  /// `websec/getEncryption` 就会回 `902 登录信息已过期，请重新登录`，把网页
  /// 取流通道 V1 拖死（一起看房间只能退到 V0，被 `-6` 拒绝，提示「无法读取
  /// 播放清晰度」）。存和发都不该带它们。
  static const List<String> volatileWebJwtKeys = [
    "acf_jwt_token",
    "acf_dmjwt_token",
  ];

  /// 从整条 Cookie 里剔除网页短期 JWT，其余字段与顺序保持不变
  static String stripVolatileWebJwt(String cookieStr) {
    final kept = <String>[];
    for (var part in cookieStr.split(";")) {
      final kv = part.trim();
      final index = kv.indexOf("=");
      if (index <= 0) {
        continue;
      }
      final key = kv.substring(0, index).trim();
      if (volatileWebJwtKeys.contains(key)) {
        continue;
      }
      kept.add(kv);
    }
    return kept.join("; ");
  }

  /// 归一化登录 Cookie：支持整条 Cookie、`Cookie: a=1; b=2`、纯 `dy_auth` 值
  static String parseCookie(String input) {
    var value = input.trim();
    if (value.isEmpty) {
      return "";
    }
    value = value.replaceFirst(RegExp(r'^[Cc]ookie:\s*'), "");
    value = value.replaceAll(RegExp(r'[\r\n]+'), "; ");
    if (!value.contains("=")) {
      // 用户只贴了 dy_auth 的值
      final bare = _normalizeAuthValue(value);
      return bare.isEmpty ? "" : "dy_auth=$bare";
    }
    final ordered = <String, String>{};
    for (var part in value.split(";")) {
      final kv = part.trim();
      final index = kv.indexOf("=");
      if (index <= 0) {
        continue;
      }
      final key = kv.substring(0, index).trim();
      var val = kv.substring(index + 1).trim();
      if (key.isEmpty || val.isEmpty || volatileWebJwtKeys.contains(key)) {
        continue;
      }
      if (val.length >= 2) {
        final first = val[0];
        final last = val[val.length - 1];
        if ((first == '"' && last == '"') || (first == "'" && last == "'")) {
          val = val.substring(1, val.length - 1).trim();
        }
      }
      ordered.putIfAbsent(key, () => val);
    }
    return ordered.entries.map((e) => "${e.key}=${e.value}").join("; ");
  }

  /// 从输入中抽出 `dy_auth`：纯值、`dy_auth=xxx`、整条 Cookie 都支持
  static String parseAuth(String input) {
    var value = input.trim();
    if (value.isEmpty) {
      return "";
    }
    final match = RegExp(r'(?:^|[;\s])dy_auth=([^;\s]+)').firstMatch(value);
    if (match != null) {
      value = match.group(1)!;
    } else if (value.contains("=")) {
      // 是整条 Cookie 但没有 dy_auth：交给 cookie 侧判断，别把整串当票据
      return "";
    }
    return _normalizeAuthValue(value);
  }

  static String _normalizeAuthValue(String value) {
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

  /// 把整条 Cookie 与 dy_auth 注入 core 的斗鱼站点，所有取流请求都会带上
  void applyToSite() {
    final site = siteResolver();
    if (site is DouyuSite) {
      site.cookie = cookie;
      site.dyAuth = auth;
      site.onCookieRefreshed = _onCookieRefreshed;
    }
  }

  /// core 用长期凭据（LTP0 + dy_did）静默换到新票后的回写。
  ///
  /// 只落盘、不再注入：此刻站点实例已经用上新 Cookie 并在取流，重复注入没有
  /// 意义；网页短期 JWT 照旧剔除，避免下次启动又被 getEncryption 判 902。
  void _onCookieRefreshed(String refreshed) {
    final cleaned = stripVolatileWebJwt(refreshed);
    if (cleaned.isEmpty) {
      return;
    }
    cookie = cleaned;
    final fromCookie = cookieValue(cleaned, "dy_auth");
    if (fromCookie.isNotEmpty) {
      auth = fromCookie;
    }
    LocalStorageService.instance
        .setValue(LocalStorageService.kDouyuCookie, cookie);
    LocalStorageService.instance
        .setValue(LocalStorageService.kDouyuAuth, auth);
    hasAuth.value = true;
    // 续期成功说明账号本身没被踢，之前那次「取不到流」只是票过期。
    authInvalid.value = false;
  }

  /// 保存登录信息（内部会先解析、再持久化、再注入）
  void setAuth(String input, {bool markInvalid = false}) {
    final parsedCookie = parseCookie(input);
    var parsedAuth = parseAuth(input);
    if (parsedAuth.isEmpty) {
      parsedAuth = cookieValue(parsedCookie, "dy_auth");
    }
    if (parsedCookie.isEmpty && parsedAuth.isEmpty) {
      return;
    }
    cookie = parsedCookie.isNotEmpty ? parsedCookie : "dy_auth=$parsedAuth";
    auth = parsedAuth;
    LocalStorageService.instance
        .setValue(LocalStorageService.kDouyuCookie, cookie);
    LocalStorageService.instance
        .setValue(LocalStorageService.kDouyuAuth, auth);
    hasAuth.value = cookie.isNotEmpty || auth.isNotEmpty;
    authInvalid.value = markInvalid;
    authOk.value = null;
    authCheckText.value = "";
    applyToSite();
  }

  void clearAuth() {
    cookie = "";
    auth = "";
    LocalStorageService.instance
        .setValue(LocalStorageService.kDouyuCookie, "");
    LocalStorageService.instance
        .setValue(LocalStorageService.kDouyuAuth, "");
    hasAuth.value = false;
    authInvalid.value = false;
    authOk.value = null;
    authCheckText.value = "";
    applyToSite();
  }

  /// 取流时发现票据没生效，打上标记（只在有登录信息时才有意义）
  void markInvalid() {
    if (hasAuth.value) {
      authInvalid.value = true;
    }
  }

  void clearInvalid() {
    authInvalid.value = false;
  }

  /// 账号页直接显示的一句话状态（把「填了」和「真生效」分开）
  String get statusText {
    if (!hasAuth.value) {
      return emptyStatusText;
    }
    final detail = authCheckText.value;
    if (detail.isNotEmpty) {
      return detail;
    }
    if (authInvalid.value) {
      return invalidStatusText;
    }
    final uid = loginUid;
    if (uid.isNotEmpty) {
      return "已登录（UID $uid）";
    }
    return "只填写了 dy_auth，缺 acf_uid/acf_auth，原画大概率拿不到";
  }

  /// 用一个在播房间验证登录态：true 有效 / false 无效 / null 无法判断
  ///
  /// 走 [DouyuSite.probeAuthContrast]：签名由 core 自己取，请求带票据拿
  /// `rate`，拿到的是服务端**实际授予**的档位，而不是靠猜。结论会落到
  /// [authOk] / [authCheckText]，账号页直接显示，不再是「已填写（未验证）」。
  Future<bool?> verify({String? roomId}) async {
    final site = siteResolver();
    if (site is! DouyuSite || !hasAuth.value) {
      authOk.value = null;
      authCheckText.value = "";
      return false;
    }
    DouyuAuthProbe? probe;
    if (roomId != null && roomId.isNotEmpty) {
      probe = await site.probeAuthContrast(roomId);
    } else {
      try {
        final rooms = await site.getRecommendRooms();
        // 推荐列表第一个未必在播（在播房才会回 rate），最多试 3 个
        var tried = 0;
        for (final item in rooms.items) {
          if (item.roomId.isEmpty || tried >= 3) {
            continue;
          }
          tried++;
          final p = await site.probeAuthContrast(item.roomId);
          probe = p;
          // 有明确结论就停；房间本身区分不了（如匿名也给原画）就换下一个
          if (p.ok != null) {
            break;
          }
        }
      } catch (_) {
        // 推荐列表拿不到就直接放弃验证，不影响已保存的票据
      }
    }
    if (probe == null) {
      return null;
    }
    _applyProbe(probe);
    return probe.ok;
  }

  void _applyProbe(DouyuAuthProbe probe) {
    authOk.value = probe.ok;
    authCheckText.value = probe.message;
    if (probe.ok == false) {
      authInvalid.value = true;
    } else if (probe.ok == true) {
      authInvalid.value = false;
    }
  }
}
