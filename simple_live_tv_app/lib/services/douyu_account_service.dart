import 'package:get/get.dart';
import 'package:simple_live_shared/simple_live_shared.dart';
import 'package:simple_live_tv_app/app/constant.dart';
import 'package:simple_live_tv_app/app/sites.dart';

/// 斗鱼账号服务（TV 端）
///
/// 逻辑全在 [DouyuAccountBase]（shared）。TV 没有网页登录：Cookie 来自局域网
/// 同步或设置页手动粘贴，所以「未登录」「失效」两句文案提示了恢复方式。
class DouyuAccountService extends DouyuAccountBase {
  DouyuAccountService()
      : super(siteResolver: () => Sites.allSites[Constant.kDouyu]?.liveSite);

  static DouyuAccountService get instance => Get.find<DouyuAccountService>();

  @override
  String get emptyStatusText => "未登录，点按粘贴整条 Cookie（匿名只给降档画质）";

  @override
  String get invalidStatusText => "登录态无效，建议重新填写或从手机同步";
}
