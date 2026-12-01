import 'package:get/get.dart';
import 'package:simple_live_shared/simple_live_shared.dart';
import 'package:simple_live_tv_app/app/constant.dart';
import 'package:simple_live_tv_app/app/sites.dart';

/// 虎牙账号服务（TV 端）
///
/// 与手机关联方式同抖音：Cookie 由同步/WebDAV 恢复写入，其余逻辑在
/// [HuyaAccountBase]。
class HuyaAccountService extends HuyaAccountBase {
  HuyaAccountService() : super(siteResolver: () => Sites.allSites[Constant.kHuya]?.liveSite);

  static HuyaAccountService get instance => Get.find<HuyaAccountService>();
}
