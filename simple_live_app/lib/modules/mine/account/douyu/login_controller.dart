import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:simple_live_app/app/controller/base_controller.dart';
import 'package:simple_live_app/app/log.dart';
import 'package:simple_live_app/services/douyu_account_service.dart';
import 'package:simple_live_shared/simple_live_shared.dart' show DouyuAccountBase;

/// 斗鱼登录
///
/// 斗鱼的关键票据 `dy_auth` 是 **HttpOnly**，网页里 `document.cookie`
/// 读不到，只能通过原生 CookieManager 取；因此这里保留 WebView 登录，
/// 但授权来源是 Cookie 存储而不是 JS。
///
/// 登录页用 `https://www.douyu.com/member/login`（桌面版），登录成功后会
/// 跳回 `www.douyu.com`。`getCookies(url:)` 在 Android 上只返回域名匹配的
/// Cookie（`getAllCookies` 未实现），所以要按多个候选域名分别取再合并。
class DouyuLoginController extends BaseController {
  static const String kLoginUrl = "https://www.douyu.com/member/login";

  /// 桌面 UA：桌面版登录页才能正常走账号密码/扫码
  static const String kUserAgent =
      "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36";

  final CookieManager cookieManager = CookieManager.instance();
  InAppWebViewController? webViewController;
  var checking = false.obs;

  Timer? _pollTimer;
  bool _done = false;

  /// 打开登录页时已经存在的那张票据（即被判失效、想换掉的那张）
  String _baselineAuth = "";

  /// 旧票据还没换掉时的提醒只弹一次，避免轮询每 2 秒弹一次
  bool _staleWarned = false;

  @override
  void onInit() {
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (!_done) {
        checkLogin();
      }
    });
    super.onInit();
  }

  @override
  void onClose() {
    _pollTimer?.cancel();
    super.onClose();
  }

  void onWebViewCreated(InAppWebViewController controller) {
    webViewController = controller;
    _baselineAuth = DouyuAccountService.instance.auth;
    unawaited(_openLoginPage(controller));
  }

  /// 打开登录页前，如果当前票据已被判定失效，先把浏览器里的斗鱼会话清掉
  ///
  /// 不清的话，登录页会因为「已是登录状态」直接跳回首页，用户根本看不到
  /// 登录表单；此时抓到的仍是那张废票据，等于把失效票据又保存一遍。
  /// 只清斗鱼域，不影响其它平台的网页登录态。
  Future<void> _openLoginPage(InAppWebViewController controller) async {
    if (DouyuAccountService.instance.authInvalid.value) {
      await _clearStaleDouyuCookies();
    }
    await controller.loadUrl(
      urlRequest: URLRequest(url: WebUri(kLoginUrl)),
    );
  }

  Future<void> _clearStaleDouyuCookies() async {
    for (final host in const [
      "www.douyu.com",
      "m.douyu.com",
      "passport.douyu.com",
      "douyu.com",
    ]) {
      for (final domain in [host, ".douyu.com"]) {
        try {
          await cookieManager.deleteCookies(
            url: WebUri("https://$host/"),
            domain: domain,
          );
        } catch (e) {
          Log.i("斗鱼 Cookie 清理失败($host / $domain): $e");
        }
      }
    }
  }

  /// 抓到的票据是否还是打开页面时那张被判失效的旧票据
  ///
  /// 失效后重新登录，Cookie 存储里那张票不是空的、结构也完整，只是服务端
  /// 拒绝；不做这个判断就会「一打开就报授权成功」，把废票据原样存回去。
  @visibleForTesting
  static bool isSameRejectedAuth({
    required bool authInvalid,
    required String baseline,
    required String collected,
  }) {
    if (!authInvalid || baseline.isEmpty) {
      return false;
    }
    final parsed = DouyuAccountBase.parseAuth(collected);
    return parsed.isNotEmpty && parsed == baseline;
  }

  bool _blockedByStaleAuth(String value, {bool manual = false}) {
    final stale = isSameRejectedAuth(
      authInvalid: DouyuAccountService.instance.authInvalid.value,
      baseline: _baselineAuth,
      collected: value,
    );
    if (stale && (manual || !_staleWarned)) {
      _staleWarned = true;
      Log.i("斗鱼登录：抓到的仍是打开页面时的旧票据，继续等待新登录");
      SmartDialog.showToast("网页里还是旧的登录状态，请先在页面内退出登录，再重新登录");
    }
    return stale;
  }

  void onLoadStop(InAppWebViewController controller, Uri? uri) {
    tryExtract(uri);
  }

  void onUpdateVisitedHistory(
    InAppWebViewController controller,
    Uri? uri,
    bool? isReload,
  ) {
    tryExtract(uri);
  }

  /// 静默抽取：只在拿到票据时收尾，失败不打扰用户
  Future<void> tryExtract(Uri? uri) async {
    if (_done) {
      return;
    }
    final value = await _collectCookie(uri);
    if (value.isEmpty) {
      return;
    }
    if (_blockedByStaleAuth(value)) {
      return;
    }
    _done = true;
    _pollTimer?.cancel();
    Log.i("斗鱼登录 Cookie 获取成功（长度 ${value.length}，含 acf_uid=${value.contains("acf_uid=")}）");
    DouyuAccountService.instance.setAuth(value);
    SmartDialog.showToast("斗鱼授权成功");
    // 抓到票据就立刻实测一次：账号页直接显示「已生效：原画」或「未生效：被压到…」
    unawaited(DouyuAccountService.instance.verify());
    Get.back();
  }

  /// 手动「已完成登录」
  Future<void> checkLogin({bool manual = false}) async {
    if (_done) {
      return;
    }
    checking.value = true;
    var uri = await webViewController?.getUrl();
    try {
      final value = await _collectCookie(uri);
      if (value.isEmpty) {
        if (manual) {
          SmartDialog.showToast("尚未检测到斗鱼登录，请先在页面内完成登录");
        }
        return;
      }
      if (_blockedByStaleAuth(value, manual: true)) {
        return;
      }
      _done = true;
      _pollTimer?.cancel();
      DouyuAccountService.instance.setAuth(value);
      SmartDialog.showToast("斗鱼授权成功");
      unawaited(DouyuAccountService.instance.verify());
      Get.back();
    } finally {
      checking.value = false;
    }
  }

  /// 按候选域名逐个取 Cookie，合并成**整条**登录 Cookie 串返回
  ///
  /// 关键点：以前这里只挑 `dy_auth` 一个字段，`acf_uid` / `acf_auth` /
  /// `acf_stamp` 全部丢掉。实测只带 `dy_auth` 的取流结果与完全匿名一致
  /// （都被压到「蓝光4M」且不报错），所以必须整组带上，否则"登录成功"
  /// 在服务端看来仍然是未登录。
  Future<String> _collectCookie(Uri? current) async {
    final candidates = <String>[
      if (current != null &&
          current.host.endsWith("douyu.com") &&
          current.toString().isNotEmpty)
        current.toString(),
      "https://www.douyu.com/",
      "https://m.douyu.com/",
      "https://douyu.com/",
      "https://passport.douyu.com/",
    ];
    final merged = <String, String>{};
    for (var url in candidates) {
      try {
        final cookies = await cookieManager.getCookies(url: WebUri(url));
        for (var c in cookies) {
          if (c.name.isEmpty || c.value.isEmpty) {
            continue;
          }
          merged.putIfAbsent(c.name, () => c.value);
        }
      } catch (e) {
        Log.i("斗鱼 Cookie 读取失败($url): $e");
      }
    }
    if (merged.isEmpty) {
      return "";
    }
    // 认不出登录态就认为还没登录成功：只抓到 dy_did 这类设备号时不要误报成功
    if (!merged.containsKey("acf_uid") && !merged.containsKey("dy_auth")) {
      return "";
    }
    return merged.entries.map((e) => "${e.key}=${e.value}").join("; ");
  }

  void reload() {
    webViewController?.loadUrl(urlRequest: URLRequest(url: WebUri(kLoginUrl)));
  }
}
