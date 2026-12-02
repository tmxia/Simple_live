part of '../douyu_site.dart';

/// 「票据是否真的生效」的对照探测
///
/// 这是账号页状态的唯一可信来源，对外可见（账号服务会调 [probeAuthContrast]），
/// 所以用公开扩展挂在站点上。
extension DouyuAuthProbeApi on DouyuSite {
  /// 实测 `dy_auth` 是否真的生效（账号页即时反馈用）
  ///
  /// 唯一可信的证据是 getH5Play 响应里的 `rate`（服务端**实际授予**的档位）：
  /// 请求 `rate=0`，回 0 = 原画，被换成别的档 = 票据没生效。
  /// 文件名后缀、地址 `expire` 都不能当证据（expire 只是 token 有效期，恒为 300）。
  ///
  /// 注意这个请求**必须带签名**（`v/did/tt/sign`）。以前由调用方传
  /// `detail.data`，忘传就退化成无签名请求，服务端直接报错 → 永远 null，
  /// 登录态判断等于没做。现在签名在内部自己取。
  Future<DouyuAuthProbe> probeAuth(String roomId, {String args = ""}) async {
    if (!hasLoginCookie) {
      return const DouyuAuthProbe(ok: false, message: "未填写登录 Cookie");
    }
    final signed = await _probeArgs(roomId, args);
    if (signed == null) {
      return const DouyuAuthProbe(ok: null, message: "签名获取失败，稍后重试");
    }
    final one = await _probePlayOnce(roomId, signed, withTicket: true);
    if (one.rate == null) {
      return DouyuAuthProbe(ok: null, message: one.error ?? "接口未返回档位，无法判断");
    }
    if (one.rate == 0) {
      return DouyuAuthProbe(
        ok: true,
        servedRate: 0,
        message: "已生效：原画（${one.name}）",
      );
    }
    return DouyuAuthProbe(
      ok: false,
      servedRate: one.rate,
      message: _servedLowerMessage(one.name),
    );
  }

  /// 拿到比原画低的档位时，给出**不误导**的一句话：
  /// 只填了 dy_auth（缺 acf_uid/acf_auth）就说清是凭证不全；
  /// 整条登录 Cookie 都带了还拿不到，就如实说是这个房间/账号没给原画。
  String _servedLowerMessage(String servedName) {
    if (loginUid.isNotEmpty && _cookieValue("acf_auth").isNotEmpty) {
      return "已登录（UID $loginUid），该房间只给「$servedName」";
    }
    return "只带了 dy_auth，缺 acf_uid/acf_auth，服务端按未登录处理：仅「$servedName」";
  }

  /// 「拿到的档位低于原画」时的主语：登录态齐全就报 UID，否则点名缺哪组凭证
  String get _loginSubject {
    if (loginUid.isNotEmpty && _cookieValue("acf_auth").isNotEmpty) {
      return "已登录（UID $loginUid）";
    }
    return "缺 acf_uid/acf_auth，服务端按未登录处理";
  }

  /// 带对照组地判断票据是否生效：同一房间、同一份签名，分别带票与不带票各取一次
  ///
  /// 为什么要对照：有些房间的「原画」本来就不需要登录（实测 475252 匿名也回
  /// rate=0），只看带票那一次会把假票据误判成「已生效」。同一房间匿名拿不到
  /// 的档位，带票才拿到，才说明票据真的起作用；两次一样就说明这个房间区分不了，
  /// 返回 null 交给调用方换房间。
  Future<DouyuAuthProbe> probeAuthContrast(String roomId) async {
    if (!hasLoginCookie) {
      return const DouyuAuthProbe(ok: false, message: "未填写登录 Cookie");
    }
    final signed = await _probeArgs(roomId, "");
    if (signed == null) {
      return const DouyuAuthProbe(ok: null, message: "签名获取失败，稍后重试");
    }
    final withTicket = await _probePlayOnce(roomId, signed, withTicket: true);
    if (withTicket.rate == null) {
      return DouyuAuthProbe(
        ok: null,
        message: withTicket.error ?? "接口未返回档位，无法判断",
      );
    }
    final anonymous = await _probePlayOnce(roomId, signed, withTicket: false);
    final anonRate = anonymous.rate;
    if (anonRate == null) {
      // 对照失败就退回单次结论，至少给个可读状态
      if (withTicket.rate == 0) {
        return DouyuAuthProbe(
          ok: true,
          servedRate: 0,
          message: "已生效：原画（${withTicket.name}）",
        );
      }
      return DouyuAuthProbe(
        ok: false,
        servedRate: withTicket.rate,
        message: _servedLowerMessage(withTicket.name),
      );
    }
    if (anonRate == withTicket.rate) {
      if (withTicket.rate == 0) {
        return DouyuAuthProbe(
          ok: null,
          servedRate: 0,
          message: "登录态已就绪：该房间匿名也给原画，画质区分不出登录态",
        );
      }
      return DouyuAuthProbe(
        ok: false,
        servedRate: withTicket.rate,
        message: "$_loginSubject，该房间只给「${withTicket.name}」",
      );
    }
    if (withTicket.rate == 0) {
      return DouyuAuthProbe(
        ok: true,
        servedRate: 0,
        message: "已生效：原画（${withTicket.name}），匿名只给「${anonymous.name}」",
      );
    }
    return DouyuAuthProbe(
      ok: false,
      servedRate: withTicket.rate,
      message: "$_loginSubject，带票只给「${withTicket.name}」，匿名「${anonymous.name}」",
    );
  }

  /// 兼容旧调用：只关心三态结论
  Future<bool?> verifyAuth(String roomId, {String args = ""}) async {
    final probe = await probeAuth(roomId, args: args);
    return probe.ok;
  }

  Future<String?> _probeArgs(String roomId, String args) async {
    final passed = args.trim();
    if (passed.isNotEmpty) {
      return passed;
    }
    try {
      // 探测要的是「现在这张票还能不能用」，必须拿新签名，不能吃进房缓存
      return await _getFreshPlayArgs(roomId, fallback: null, force: true);
    } catch (_) {
      return null;
    }
  }

  /// 发一次 `rate=0` 的取流请求，只关心服务端授予的档位
  Future<_DouyuPlayProbe> _probePlayOnce(
    String roomId,
    String signed, {
    required bool withTicket,
  }) async {
    try {
      final result = await HttpClient.instance.postJson(
        "https://www.douyu.com/lapi/live/getH5Play/$roomId",
        data: "$signed&cdn=$DouyuSite.kPreferredCdn&rate=0",
        header: _playHeaders(roomId, withAuth: withTicket),
        formUrlEncoded: true,
      );
      final errorCode = result is Map ? result["error"] : null;
      if (errorCode != null && errorCode.toString() != "0") {
        return _DouyuPlayProbe(
          error: "服务端拒绝：${result is Map ? (result["msg"] ?? errorCode) : errorCode}",
        );
      }
      final data = result is Map ? result["data"] : null;
      if (data is! Map) {
        return const _DouyuPlayProbe(error: "服务端未返回播放信息");
      }
      final served = data["rate"];
      if (served is! num) {
        return const _DouyuPlayProbe(error: "接口未返回档位，无法判断");
      }
      final rate = served.toInt();
      var name = "rate=$rate";
      final rates = data["multirates"];
      if (rates is List) {
        for (var item in rates) {
          if (item is Map &&
              item["rate"] is num &&
              (item["rate"] as num).toInt() == rate) {
            final label = item["name"]?.toString() ?? "";
            if (label.isNotEmpty) {
              name = label;
            }
            break;
          }
        }
      }
      return _DouyuPlayProbe(rate: rate, name: name);
    } catch (e) {
      return _DouyuPlayProbe(error: "校验请求失败：$e");
    }
  }
}
