import 'package:get/get.dart';
import 'package:simple_live_core/simple_live_core.dart';

import '../local_storage_service.dart';
import '../../models/bilibili_user_info.dart';
import '../../requests/http_client.dart';
import 'auth_verify.dart';

/// 哔哩哔哩账号服务（双端共用逻辑）
///
/// 与其它站点不同，B 站登录态是整条 Cookie 且需要 uid 才能拉取一些接口，
/// 所以这里除了保存 Cookie，还会请求一次 `x/member/web/account` 校验并记下
/// 昵称。
///
/// 校验结论分三态（见 [AuthVerify]）：只有 -101/-111 这类明确失效才清空登录态；
/// 风控、限流、网络异常一律保留 Cookie，避免一次偶发失败把人踢成匿名。
abstract class BiliBiliAccountBase extends GetxService {
  BiliBiliAccountBase({required this.siteResolver});

  final LiveSite? Function() siteResolver;

  var logined = false.obs;

  var cookie = "";

  var uid = 0;

  var name = "未登录".obs;

  @override
  void onInit() {
    cookie = LocalStorageService.instance
        .getValue(LocalStorageService.kBilibiliCookie, "");
    logined.value = cookie.isNotEmpty;
    loadUserInfo();
    super.onInit();
  }

  Future<void> loadUserInfo() async {
    if (cookie.isEmpty) {
      return;
    }
    try {
      var result = await HttpClient.instance.getJson(
        "https://api.bilibili.com/x/member/web/account",
        header: {
          "Cookie": cookie,
        },
      );
      // 三态判定：只有服务端明确说「未登录/凭证失效」才清本地登录态。
      // 风控(-412)、超频(-509)、风控校验(-352)、限流(-799) 这些临时拒绝
      // 以前也会走 else 分支被当成失效，一次偶发就把用户 Cookie 抹掉。
      final outcome = AuthVerify.classifyBilibiliCode(result["code"]);
      if (outcome == AuthVerifyOutcome.valid) {
        var info = BiliBiliUserInfoModel.fromJson(result["data"]);
        name.value = info.uname ?? "未登录";
        uid = info.mid ?? 0;
        setSite();
      } else if (AuthVerify.shouldClearCredential(outcome)) {
        onSessionExpired();
        logout();
      } else {
        onVerifyRejected(result["code"]);
      }
    } catch (e) {
      onLoadUserInfoFailed();
    }
  }

  void setSite() {
    final site = siteResolver();
    if (site is BiliBiliSite) {
      site.userId = uid;
      site.cookie = cookie;
    }
  }

  void setCookie(String cookie) {
    this.cookie = cookie;
    LocalStorageService.instance
        .setValue(LocalStorageService.kBilibiliCookie, cookie);
    logined.value = cookie.isNotEmpty;
  }

  void logout() async {
    cookie = "";
    uid = 0;
    name.value = "未登录";
    setSite();
    LocalStorageService.instance
        .setValue(LocalStorageService.kBilibiliCookie, "");
    logined.value = false;
    onAfterLogout();
  }

  /// 服务端判定 Cookie 失效时提示
  void onSessionExpired() {}

  /// 校验被服务端临时拒绝（风控/限流/未知返回码）：登录态保留，默认静默
  void onVerifyRejected(Object? code) {}

  /// 拉取用户信息失败时提示
  void onLoadUserInfoFailed() {}

  /// 退出登录后的额外清理
  void onAfterLogout() {}
}
