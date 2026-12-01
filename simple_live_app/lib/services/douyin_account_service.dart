import 'package:get/get.dart';
import 'package:simple_live_app/app/constant.dart';
import 'package:simple_live_app/app/log.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_shared/simple_live_shared.dart';

/// 抖音账号服务（手机端）
class DouyinAccountService extends DouyinAccountBase {
  DouyinAccountService()
      : super(siteResolver: () => Sites.allSites[Constant.kDouyin]?.liveSite);

  static DouyinAccountService get instance => Get.find<DouyinAccountService>();

  @override
  void onLoadUserInfoFailed(Object error) {
    Log.i("获取抖音用户信息失败: $error");
  }
}
