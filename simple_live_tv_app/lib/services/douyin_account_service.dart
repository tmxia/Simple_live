import 'package:get/get.dart';
import 'package:simple_live_shared/simple_live_shared.dart';
import 'package:simple_live_tv_app/app/constant.dart';
import 'package:simple_live_tv_app/app/log.dart';
import 'package:simple_live_tv_app/app/sites.dart';

/// 抖音账号服务（TV 端）
///
/// TV 端无法直接网页登录，账号 Cookie 通过局域网/远程同步或 WebDAV 备份恢复
/// 从手机端取得；其余逻辑在 [DouyinAccountBase]。
class DouyinAccountService extends DouyinAccountBase {
  DouyinAccountService()
      : super(siteResolver: () => Sites.allSites[Constant.kDouyin]?.liveSite);

  static DouyinAccountService get instance => Get.find<DouyinAccountService>();

  @override
  void onLoadUserInfoFailed(Object error) {
    Log.logPrint("获取抖音用户信息失败: $error");
  }
}
