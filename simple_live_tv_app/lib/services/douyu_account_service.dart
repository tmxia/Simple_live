import 'package:get/get.dart';
import 'package:simple_live_core/simple_live_core.dart';
import 'package:simple_live_tv_app/app/constant.dart';
import 'package:simple_live_tv_app/app/sites.dart';
import 'package:simple_live_shared/simple_live_shared.dart';

/// 斗鱼账号服务（TV 端）
///
/// TV 没有网页登录能力，票据来源有两条：
/// 1. 局域网同步 `/sync/account/douyu`（手机端网页登录后一键同步）；
/// 2. 设置页手动粘贴 `dy_auth` 的值或整行 Cookie。
class DouyuAccountService extends GetxService {
  static DouyuAccountService get instance => Get.find<DouyuAccountService>();

  /// 纯票据值（不含 `dy_auth=` 前缀）
  var auth = "";
  var hasAuth = false.obs;
  var authInvalid = false.obs;

  /// 最近一次主动校验的结论：true 生效 / false 未生效 / null 未校验或无法判断
  var authOk = Rxn<bool>();

  /// 校验结论的一句话说明（带实测档位）
  var authCheckText = "".obs;

  @override
  void onInit() {
    auth = LocalStorageService.instance
        .getValue(LocalStorageService.kDouyuAuth, "");
    hasAuth.value = auth.isNotEmpty;
    applyToSite();
    super.onInit();
  }

  /// 从用户/同步输入里抽出 dy_auth：纯值、`dy_auth=xxx`、整行 Cookie 都支持
  static String parseAuth(String input) {
    var value = input.trim();
    if (value.isEmpty) {
      return "";
    }
    final match = RegExp(r'(?:^|[;\s])dy_auth=([^;\s]+)').firstMatch(value);
    if (match != null) {
      value = match.group(1)!;
    }
    if (value.length >= 2) {
      final first = value[0];
      final last = value[value.length - 1];
      if ((first == '"' && last == '"') || (first == "'" && last == "'")) {
        value = value.substring(1, value.length - 1).trim();
      }
    }
    while (value.endsWith(";")) {
      value = value.substring(0, value.length - 1).trim();
    }
    return value;
  }

  void applyToSite() {
    final site = Sites.allSites[Constant.kDouyu]?.liveSite;
    if (site is DouyuSite) {
      site.dyAuth = auth;
    }
  }

  void setAuth(String input) {
    final value = parseAuth(input);
    auth = value;
    LocalStorageService.instance
        .setValue(LocalStorageService.kDouyuAuth, value);
    hasAuth.value = value.isNotEmpty;
    authInvalid.value = false;
    authOk.value = null;
    authCheckText.value = "";
    applyToSite();
  }

  void clearAuth() {
    auth = "";
    LocalStorageService.instance.setValue(LocalStorageService.kDouyuAuth, "");
    hasAuth.value = false;
    authInvalid.value = false;
    authOk.value = null;
    authCheckText.value = "";
    applyToSite();
  }

  void markInvalid() {
    if (hasAuth.value) {
      authInvalid.value = true;
    }
  }

  /// 取流确认票据生效时调用：清掉「已失效」，不重启也能恢复
  void clearInvalid() {
    authInvalid.value = false;
  }

  /// 设置页直接显示的一句话状态（把「填了」和「真生效」分开）
  String get statusText {
    if (!hasAuth.value) {
      return "未登录，点按粘贴 dy_auth（匿名只给降档画质）";
    }
    final detail = authCheckText.value;
    if (detail.isNotEmpty) {
      return detail;
    }
    if (authInvalid.value) {
      return "授权已失效，建议重新填写或从手机同步";
    }
    return "已填写授权，可观看原画";
  }

  /// 用推荐列表里第一个在播房间实测票据：true 生效 / false 未生效 / null 无法判断
  ///
  /// TV 端过去完全没有这一步，填完只能显示「已填写授权」，是不是真生效没人知道。
  Future<bool?> verify({String? roomId}) async {
    final site = Sites.allSites[Constant.kDouyu]?.liveSite;
    if (site is! DouyuSite || auth.isEmpty) {
      authOk.value = null;
      authCheckText.value = "";
      return false;
    }
    DouyuAuthProbe? probe;
    if (roomId != null && roomId.isNotEmpty) {
      probe = await site.probeAuthContrast(roomId);
    } else {
      try {
        final rooms = await site.getRecommendRooms();
        var tried = 0;
        for (final item in rooms.items) {
          if (item.roomId.isEmpty || tried >= 3) {
            continue;
          }
          tried++;
          final p = await site.probeAuthContrast(item.roomId);
          probe = p;
          // 有明确结论就停；房间本身区分不了（如匿名也给原画）就换下一个
          if (p.ok != null) {
            break;
          }
        }
      } catch (_) {
        // 推荐列表拿不到就放弃校验，不影响已保存的票据
      }
    }
    if (probe == null) {
      return null;
    }
    authOk.value = probe.ok;
    authCheckText.value = probe.message;
    if (probe.ok == false) {
      authInvalid.value = true;
    } else if (probe.ok == true) {
      authInvalid.value = false;
    }
    return probe.ok;
  }
}
