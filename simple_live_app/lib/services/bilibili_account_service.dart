import 'dart:io';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:simple_live_app/app/constant.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_shared/simple_live_shared.dart';

/// 哔哩哔哩账号服务（手机端）
class BiliBiliAccountService extends BiliBiliAccountBase {
  BiliBiliAccountService()
      : super(siteResolver: () => Sites.allSites[Constant.kBiliBili]?.liveSite);

  static BiliBiliAccountService get instance =>
      Get.find<BiliBiliAccountService>();

  @override
  void onSessionExpired() {
    SmartDialog.showToast("哔哩哔哩登录已失效，请重新登录");
  }

  @override
  void onLoadUserInfoFailed() {
    SmartDialog.showToast("获取哔哩哔哩用户信息失败，可前往账号管理重试");
  }

  /// 手机端退出后要顺手清掉 WebView 里的站点 Cookie，否则重申还是旧登录态
  @override
  void onAfterLogout() {
    if (Platform.isAndroid || Platform.isIOS) {
      CookieManager.instance().deleteAllCookies();
    }
  }
}
