import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:simple_live_shared/simple_live_shared.dart';
import 'package:simple_live_tv_app/app/constant.dart';
import 'package:simple_live_tv_app/app/sites.dart';

/// 哔哩哔哩账号服务（TV 端）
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
}
