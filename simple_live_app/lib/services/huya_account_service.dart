import 'package:get/get.dart';
import 'package:simple_live_app/app/constant.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_shared/simple_live_shared.dart';

/// 虎牙账号服务（手机端）
class HuyaAccountService extends HuyaAccountBase {
  HuyaAccountService()
      : super(siteResolver: () => Sites.allSites[Constant.kHuya]?.liveSite);

  static HuyaAccountService get instance => Get.find<HuyaAccountService>();
}
