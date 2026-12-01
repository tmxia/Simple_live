import 'package:get/get.dart';
import 'package:simple_live_app/app/constant.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_shared/simple_live_shared.dart';

/// 斗鱼账号服务（手机端）
///
/// 逻辑全在 [DouyuAccountBase]（shared），这里只负责把 App 的 `Sites` 注册表
/// 接进去；文案沿用手机端口径。
class DouyuAccountService extends DouyuAccountBase {
  DouyuAccountService()
      : super(siteResolver: () => Sites.allSites[Constant.kDouyu]?.liveSite);

  static DouyuAccountService get instance => Get.find<DouyuAccountService>();
}
