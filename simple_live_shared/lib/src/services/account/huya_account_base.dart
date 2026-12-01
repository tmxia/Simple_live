import 'package:simple_live_core/simple_live_core.dart';

import '../local_storage_service.dart';
import 'site_cookie_account_service.dart';

/// 虎牙账号服务（双端共用逻辑）
///
/// 虎牙网页登录成功后 Cookie 中会带上 `udb_uid`/`udb_passport` 等字段，
/// 这里负责保存、注入 [HuyaSite] 以及展示昵称。
abstract class HuyaAccountBase extends SiteCookieAccountService {
  HuyaAccountBase({required this.siteResolver});

  final LiveSite? Function() siteResolver;

  @override
  String get storageKey => LocalStorageService.kHuyaCookie;

  @override
  bool hasLoginCookie(String value) {
    if (value.isEmpty) {
      return false;
    }
    var map = parseCookie(value);
    var uid = map["udb_uid"] ?? "";
    if (uid.isNotEmpty && uid != "0" && uid != "-1") {
      return true;
    }
    for (var key in ["udb_passport", "udb_wession", "udb_uid"]) {
      if ((map[key] ?? "").isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  /// 把 Cookie 字符串解析成键值对
  static Map<String, String> parseCookie(String value) {
    var result = <String, String>{};
    for (var item in value.split(";")) {
      var index = item.indexOf("=");
      if (index <= 0) {
        continue;
      }
      var key = item.substring(0, index).trim();
      var val = item.substring(index + 1).trim();
      if (key.isEmpty) {
        continue;
      }
      result[key] = val;
    }
    return result;
  }

  @override
  void applyToSite() {
    final site = siteResolver();
    if (site is HuyaSite) {
      site.cookie = cookie;
    }
  }

  /// 虎牙没有稳定的公开用户信息接口，优先从 Cookie 里取昵称
  @override
  Future<void> loadUserInfo() async {
    if (cookie.isEmpty) {
      return;
    }
    var map = parseCookie(cookie);
    for (var key in ["udb_nick", "udb_username", "udb_nickname"]) {
      var nick = map[key] ?? "";
      if (nick.isNotEmpty) {
        try {
          name.value = Uri.decodeComponent(nick);
        } catch (_) {
          name.value = nick;
        }
        return;
      }
    }
    name.value = "已登录";
  }
}
