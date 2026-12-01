import 'package:get/get.dart';

import '../local_storage_service.dart';

/// 「整条 Cookie 账号」类站点的公共骨架。
///
/// 手机端和 TV 端的 `*_account_service.dart` 原本各写一份：读存储 → 判断是否
/// 有登录态 → 注入站点 → 拉昵称 → 退出登录。四组账号服务合计 1129 行，其中
/// 双端差异只有包名、`Sites` 取站点的方式和几句 toast 文案。
///
/// 现在把「存取 + 登录态判定 + 注入 + 昵称」收在这里，`Sites` 注册表仍留在
/// 各 App（它本来就是 App 级的东西），子类只负责三件小事：
/// 用哪个存储键、怎么判断登录态、怎么把 Cookie 交给站点。
abstract class SiteCookieAccountService extends GetxService {
  /// 本地存储键（例如 [LocalStorageService.kDouyinCookie]）
  String get storageKey;

  /// 未登录时的展示名
  String get notLoggedInName => "未登录";

  /// 这段 Cookie 里是否带登录态
  bool hasLoginCookie(String value);

  /// 把当前 [cookie] 注入对应站点的 core 实现
  void applyToSite();

  /// 拉昵称（默认什么都不做，站点有稳定接口的子类再覆盖）
  Future<void> loadUserInfo() async {}

  var cookie = "";

  var logined = false.obs;

  var name = "未登录".obs;

  bool get hasCookie => cookie.isNotEmpty;

  @override
  void onInit() {
    cookie = LocalStorageService.instance.getValue(storageKey, "");
    logined.value = hasLoginCookie(cookie);
    applyToSite();
    if (logined.value) {
      loadUserInfo();
    }
    super.onInit();
  }

  /// 保存（或替换）整条 Cookie
  void setCookie(String value) {
    cookie = value;
    LocalStorageService.instance.setValue(storageKey, value);
    logined.value = hasLoginCookie(value);
    applyToSite();
  }

  /// 清空登录态
  void logout() {
    cookie = "";
    name.value = notLoggedInName;
    LocalStorageService.instance.setValue(storageKey, "");
    logined.value = false;
    applyToSite();
    onAfterLogout();
  }

  /// 退出登录后的额外清理（例如清 WebView 里的站点 Cookie）
  void onAfterLogout() {}
}
