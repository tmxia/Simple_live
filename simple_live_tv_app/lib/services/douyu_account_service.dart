import 'package:get/get.dart';
import 'package:simple_live_core/simple_live_core.dart';
import 'package:simple_live_shared/simple_live_shared.dart';
import 'package:simple_live_tv_app/app/constant.dart';
import 'package:simple_live_tv_app/app/sites.dart';

/// 斗鱼账号服务（TV 端）
///
/// 斗鱼网页端的登录态是**一组** Cookie：`acf_uid` + `acf_auth` + `acf_stamp`
/// 是核心凭证，`dy_auth` 只是其中一张票。实测只带 `dy_auth`（或干脆不带）
/// 时服务端返回的档位完全一样（都被压到「蓝光4M」且不报错），所以这里保存
/// **整条** Cookie，不再只抽一个字段。
///
/// TV 没有网页登录能力，登录信息来源：
/// 1. 局域网同步 `/sync/account/douyu`（手机端网页登录后整条 Cookie 同步过来）；
/// 2. 设置页手动粘贴整条 Cookie（只贴 dy_auth 也能存，但原画多半拿不到）。
class DouyuAccountService extends GetxService {
  static DouyuAccountService get instance => Get.find<DouyuAccountService>();

  /// 整条登录 Cookie
  var cookie = "";

  /// `dy_auth` 纯值（兼容旧存储与同步）
  var auth = "";

  var hasAuth = false.obs;
  var authInvalid = false.obs;

  /// 最近一次主动校验的结论：true 生效 / false 未生效 / null 未校验或无法判断
  var authOk = Rxn<bool>();

  /// 校验结论的一句话说明（带实测档位）
  var authCheckText = "".obs;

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
    if (cookie.isEmpty && auth.isNotEmpty) {
      cookie = "dy_auth=$auth";
    }
    if (cookie.isNotEmpty) {
      final fromCookie = cookieValue(cookie, "dy_auth");
      if (fromCookie.isNotEmpty) {
        auth = fromCookie;
      }
    }
    hasAuth.value = cookie.isNotEmpty || auth.isNotEmpty;
    applyToSite();
    super.onInit();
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
      if (key.isEmpty || val.isEmpty) {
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

  void applyToSite() {
    final site = Sites.allSites[Constant.kDouyu]?.liveSite;
    if (site is DouyuSite) {
      site.cookie = cookie;
      site.dyAuth = auth;
    }
  }

  void setAuth(String input) {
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
    authInvalid.value = false;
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

  void markInvalid() {
    if (hasAuth.value) {
      authInvalid.value = true;
    }
  }

  /// 取流确认票据生效时调用：清掉「已失效」，不重启也能恢复
  void clearInvalid() {
    authInvalid.value = false;
  }

  /// 设置页直接显示的一句话状态（把「填了」和「真生效」分开）
  String get statusText {
    if (!hasAuth.value) {
      return "未登录，点按粘贴整条 Cookie（匿名只给降档画质）";
    }
    final detail = authCheckText.value;
    if (detail.isNotEmpty) {
      return detail;
    }
    if (authInvalid.value) {
      return "登录态无效，建议重新填写或从手机同步";
    }
    final uid = loginUid;
    if (uid.isNotEmpty) {
      return "已登录（UID $uid），待实测档位";
    }
    return "只填写了 dy_auth，缺 acf_uid/acf_auth，原画大概率拿不到";
  }

  /// 用推荐列表里第一个在播房间实测登录态：true 生效 / false 未生效 / null 无法判断
  ///
  /// TV 端过去完全没有这一步，填完只能显示「已填写授权」，是不是真生效没人知道。
  Future<bool?> verify({String? roomId}) async {
    final site = Sites.allSites[Constant.kDouyu]?.liveSite;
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
        // 推荐列表拿不到就放弃校验，不影响已保存的票据
      }
    }
    if (probe == null) {
      return null;
    }
    authOk.value = probe.ok;
    authCheckText.value = probe.message;
    if (probe.ok == false) {
      authInvalid.value = true;
    } else if (probe.ok == true) {
      authInvalid.value = false;
    }
    return probe.ok;
  }
}
