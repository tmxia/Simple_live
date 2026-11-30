import 'package:simple_live_core/simple_live_core.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:simple_live_core/src/common/http_client.dart';
import 'package:simple_live_core/src/model/live_contribution_rank.dart';
import 'package:html_unescape/html_unescape.dart';
import 'package:simple_live_core/src/scripts/douyu_sign.dart';

class DouyuSite implements LiveSite {
  /// Optional logged-in Cookie. Anonymous playback remains supported, but
  /// Douyu may cap anonymous high-quality streams after a short period.
  String cookie = "";

  /// 本设备持久化的匿名设备号（32 位 hex），由 App 层生成并注入。
  /// 作用：匿名请求不再共用写死的假 did（千万用户共享一个"设备"是风控
  /// 掐流的典型特征），签名与 dy_did/acf_did Cookie 保持一致。
  String deviceId = "";

  /// 斗鱼登录票据 `dy_auth`（HttpOnly，只能从 WebView 的 Cookie 存储
  /// 或手动粘贴获得）。空字符串表示匿名。
  String dyAuth = "";

  /// 取流首选 CDN（实测最稳，且原画授权只在 hw-h5 上稳定生效）
  static const String kPreferredCdn = "hw-h5";

  /// 上一次 getPlayUrls 是否因为票据被服务端拒绝而回退匿名取流
  bool lastAuthRejected = false;

  /// 上一次取流是否被服务端静默降档（请求原画却只给低档 / 地址短时过期）
  bool lastQualityDowgraded = false;

  /// 降档后服务端实际授予的档位名（如「高清」），未知时为空
  String lastDowngradeLabel = "";

  /// 上一次取流服务端**实际授予**的档位（getH5Play 响应的 rate 字段）。
  /// 这是唯一可信的降档证据：文件名后缀/地址 expire 都会被误判。
  int? lastServedRate;

  /// rate → 档位名，来自同一次响应的 multirates
  final Map<int, String> _rateNames = {};

  /// 进程内兜底设备号：App 层未注入时也保证同一进程内身份稳定。
  static final String _processFallbackDid = _generateHexDid(32);

  static String _generateHexDid(int length) {
    var random = Random.secure();
    return List.generate(
      length,
      (i) => random.nextInt(16).toRadixString(16),
    ).join();
  }

  /// 从 cookie 字符串中解析指定键的值
  String _cookieValue(String key) {
    for (var part in cookie.split(';')) {
      var kv = part.trim().split('=');
      if (kv.length >= 2 && kv[0] == key) {
        return kv.sublist(1).join('=');
      }
    }
    return "";
  }

  /// 参与签名的设备号：优先登录 cookie 的 dy_did（网页播放器签名用的就是它），
  /// 其次 acf_did / acf_devid，再其次 App 注入的持久化 deviceId，最后进程内随机值。
  /// 三个来源必须与请求 Cookie 里的同一个键一致，否则签名身份和票据身份对不上，
  /// 服务端只当未登录处理（原画拿不到，但不会报错）。
  String get _deviceDid {
    for (var key in const ["dy_did", "acf_did", "acf_devid"]) {
      final value = _cookieValue(key);
      if (value.isNotEmpty) {
        return value;
      }
    }
    if (deviceId.trim().isNotEmpty) {
      return deviceId.trim();
    }
    return _processFallbackDid;
  }

  /// 真正的登录态与否：斗鱼网页登录的核心凭证是 `acf_uid` + `acf_auth`，
  /// 单给一个 `dy_auth` 时服务端按未登录处理（实测：只带 dy_auth 与完全不带
  /// Cookie 的取流结果一模一样，都是被压到「蓝光4M」，且没有任何报错）。
  bool get hasLoginCookie {
    if (_cookieValue("acf_uid").isNotEmpty &&
        _cookieValue("acf_auth").isNotEmpty) {
      return true;
    }
    return _cookieValue("dy_auth").isNotEmpty;
  }

  /// 登录 UID（展示用，取不到返回空串）
  String get loginUid {
    final uid = _cookieValue("acf_uid");
    if (uid.isNotEmpty) {
      return uid;
    }
    return _cookieValue("uid");
  }

  /// 登录态专属的 Cookie 键：做「带票/不带票」对照时必须整组摘掉，
  /// 只摘 dy_auth 会留下 acf_uid/acf_auth，等于对照实验里两边都是登录态。
  static const List<String> _loginCookieKeys = [
    "dy_auth",
    "acf_uid",
    "acf_auth",
    "acf_stamp",
    "uid",
    "uid_tt",
    "uid_tt_ss",
    "sid",
    "ssid",
    "token",
    "dysectoken",
  ];

  /// 组装请求 Cookie：登录 cookie 原样保留；缺失 dy_did/acf_did/acf_devid 时补上
  /// 与签名一致的设备号，保证匿名请求也带稳定设备身份。
  ///
  /// [withAuth] 为 false 时故意不带 `dy_auth`：票据校验要做「带票/不带票」
  /// 对照实验，靠参数控制而不是临时改 [dyAuth] 字段，避免影响并发的取流请求。
  String _cookieHeaderFor({required bool withAuth}) {
    final did = _deviceDid;
    // 按 cookie 串拆成有序键值对：整条登录 Cookie（acf_uid/acf_auth/acf_stamp/
    // dy_auth/登录 token…）原样保留，只做去重与设备号补齐。
    final ordered = <String, String>{};
    for (var part in cookie.split(";")) {
      final kv = part.trim();
      final index = kv.indexOf("=");
      if (index <= 0) {
        continue;
      }
      final key = kv.substring(0, index).trim();
      final value = kv.substring(index + 1).trim();
      if (key.isEmpty || value.isEmpty) {
        continue;
      }
      ordered.putIfAbsent(key, () => value);
    }
    if (!withAuth) {
      // 匿名对照组：整组登录凭证摘掉，否则对照两边都是登录态，实验无效。
      for (var key in _loginCookieKeys) {
        ordered.remove(key);
      }
    } else {
      final auth = _normalizeAuthValue(dyAuth);
      if (auth.isNotEmpty) {
        // 单独填了 dy_auth 时补进 Cookie（已有同名键以 Cookie 里的为准）
        ordered.putIfAbsent("dy_auth", () => auth);
      }
    }
    // 设备号与签名保持同一来源，避免"签名用 A、Cookie 给 B"
    ordered.putIfAbsent("dy_did", () => did);
    if (!ordered.containsKey("acf_did") && !ordered.containsKey("acf_devid")) {
      ordered["acf_did"] = did;
    }
    return ordered.entries.map((e) => "${e.key}=${e.value}").join("; ");
  }

  /// 清洗粘贴来的 dy_auth 值：去空白、去包裹引号、去结尾分号。
  /// 值本身是 base64 风格（可能含 `+` `/` `=` `.`），不做其它改写，
  /// 否则会破坏票据导致「填了却没效果」。
  static String _normalizeAuthValue(String value) {
    var v = value.trim();
    if (v.length >= 2) {
      final first = v[0];
      final last = v[v.length - 1];
      if ((first == '"' && last == '"') || (first == "'" && last == "'")) {
        v = v.substring(1, v.length - 1).trim();
      }
    }
    while (v.endsWith(";")) {
      v = v.substring(0, v.length - 1).trim();
    }
    return v;
  }

  Map<String, String> get _requestHeaders => _requestHeadersFor(withAuth: true);

  Map<String, String> _requestHeadersFor({required bool withAuth}) => {
    'referer': 'https://www.douyu.com/',
    'user-agent':
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
    if (_cookieHeaderFor(withAuth: withAuth).isNotEmpty)
      'Cookie': _cookieHeaderFor(withAuth: withAuth),
  };

  Map<String, String> _playHeaders(String roomId, {bool withAuth = true}) => {
    ..._requestHeadersFor(withAuth: withAuth),
    'referer': 'https://www.douyu.com/$roomId',
  };

  @override
  String id = "douyu";

  @override
  String name = "斗鱼直播";

  @override
  LiveDanmaku getDanmaku() => DouyuDanmaku();

  @override
  Future<List<LiveCategory>> getCategores() async {
    List<LiveCategory> categories = [];
    var result = await HttpClient.instance.getJson(
      "https://m.douyu.com/api/cate/list",
    );
    var subCateList = result["data"]["cate2Info"] as List;
    for (var item in result["data"]["cate1Info"]) {
      var cate1Id = item["cate1Id"];
      var cate1Name = item["cate1Name"];
      List<LiveSubCategory> subCategories = [];
      subCateList.where((x) => x["cate1Id"] == cate1Id).forEach((element) {
        subCategories.add(
          LiveSubCategory(
            pic: element["icon"],
            id: element["cate2Id"].toString(),
            parentId: cate1Id.toString(),
            name: element["cate2Name"].toString(),
          ),
        );
      });
      categories.add(
        LiveCategory(
          id: cate1Id.toString(),
          name: cate1Name.toString(),
          children: subCategories,
        ),
      );
    }
    // 根据ID排序
    categories.sort((a, b) => int.parse(a.id).compareTo(int.parse(b.id)));

    return categories;
  }

  @override
  Future<LiveCategoryResult> getCategoryRooms(
    LiveSubCategory category, {
    int page = 1,
  }) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/gapi/rkc/directory/mixList/2_${category.id}/$page",
      queryParameters: {},
    );

    var items = <LiveRoomItem>[];
    for (var item in result['data']['rl']) {
      if (item["type"] != 1) {
        continue;
      }
      var roomItem = LiveRoomItem(
        cover: item['rs16'].toString(),
        online: item['ol'],
        roomId: item['rid'].toString(),
        title: item['rn'].toString(),
        userName: item['nn'].toString(),
      );
      items.add(roomItem);
    }
    var hasMore = page < result['data']['pgcnt'];
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<List<LivePlayQuality>> getPlayQualites({
    required LiveRoomDetail detail,
  }) async {
    final list = await _fetchQualites(detail.roomId, detail.data);
    return _rememberQualites(detail.roomId, list);
  }

  /// 重新拉一次档位，并与本进程内见过的档位合并后返回
  ///
  /// 斗鱼的转码档位是**逐步开**的：刚开播/人少时接口只回「原画」，过一段时间
  /// 才出现蓝光/超清/高清（实测同一房间 40 分钟内从 2 档变 4 档）。所以不能
  /// 把进房那一刻的列表当成固定集合，需要能再拉一次并把新档位补进来。
  Future<List<LivePlayQuality>> refreshPlayQualites({
    required LiveRoomDetail detail,
  }) async {
    final list = await _fetchQualites(detail.roomId, detail.data);
    return _rememberQualites(detail.roomId, list);
  }

  /// 已经见过的档位（按 rate 去重，先出现的顺序不变，新档位追加在后面）
  final Map<String, List<LivePlayQuality>> _qualityMemo = {};

  List<LivePlayQuality> _rememberQualites(
    String roomId,
    List<LivePlayQuality> incoming,
  ) {
    final memo = _qualityMemo.putIfAbsent(roomId, () => <LivePlayQuality>[]);
    for (final item in incoming) {
      final rate = item.data is DouyuPlayData ? (item.data as DouyuPlayData).rate : null;
      final exists = memo.any(
        (e) => e.data is DouyuPlayData && (e.data as DouyuPlayData).rate == rate,
      );
      if (!exists) {
        memo.add(item);
      }
    }
    if (_qualityMemo.length > 60) {
      _qualityMemo.clear();
      _qualityMemo[roomId] = List<LivePlayQuality>.from(incoming);
    }
    return List<LivePlayQuality>.from(_qualityMemo[roomId]!);
  }

  Future<List<LivePlayQuality>> _fetchQualites(
    String roomId,
    Object? fallback,
  ) async {
    var data = await _getFreshPlayArgs(roomId, fallback: fallback);
    // 注意：这里**不能**带 `ive=1`。实测 `ive=1` 会让服务端把画质压到
    // 960×540/1029kbps（比任何一档都低），既不是原画也不是「不过期线路」，
    // 属于用画质换稳定，已彻底移除；地址到期由上层重签续播处理。
    data += "&cdn=&rate=-1&ver=Douyu_223061205&iar=1&hevc=0&fa=0";
    List<LivePlayQuality> qualities = [];
    var result = await HttpClient.instance.postJson(
      "https://www.douyu.com/lapi/live/getH5Play/$roomId",
      data: data,
      header: _playHeaders(roomId),
      formUrlEncoded: true,
    );
    final errorCode = result is Map ? result["error"] : null;
    final payload = result is Map ? result["data"] : null;
    if (errorCode != null && errorCode.toString() != "0") {
      throw CoreError("斗鱼播放质量请求失败：${result["msg"] ?? errorCode}");
    }
    if (payload is! Map ||
        payload["cdnsWithName"] is! List ||
        payload["multirates"] is! List) {
      throw CoreError("斗鱼返回了无效的播放质量");
    }

    var cdns = <String>[];
    for (var item in payload["cdnsWithName"]) {
      final cdnName = item["cdn"].toString();
      // scdn 为点对点/边缘缓存节点，无有效SSL证书且极易超时，剔除避免播放器切到死线路
      if (!cdnName.startsWith("scdn")) {
        cdns.add(cdnName);
      }
    }
    // 兜底：若剔除后无其他CDN，再保留原始CDN
    if (cdns.isEmpty) {
      for (var item in payload["cdnsWithName"]) {
        cdns.add(item["cdn"].toString());
      }
    }

    // hw-h5 排第一：原画授权在该线路最稳定，scdn* 已在上面剔除
    final hwIndex = cdns.indexWhere((e) => e.startsWith(kPreferredCdn));
    if (hwIndex > 0) {
      cdns.insert(0, cdns.removeAt(hwIndex));
    }

    for (var item in payload["multirates"]) {
      qualities.add(
        LivePlayQuality(
          quality: item["name"].toString(),
          data: DouyuPlayData(item["rate"], cdns),
        ),
      );
    }
    return qualities;
  }

  @override
  Future<LivePlayUrl> getPlayUrls({
    required LiveRoomDetail detail,
    required LivePlayQuality quality,
  }) async {
    lastAuthRejected = false;
    lastQualityDowgraded = false;
    lastDowngradeLabel = "";
    lastServedRate = null;
    _rateNames.clear();
    var data = quality.data as DouyuPlayData;
    var urls = await _fetchUrls(detail.roomId, data, fallback: detail.data);

    // 带了 dy_auth 却一条线路都取不到：先怀疑票据失效，临时摘掉票据再试一次，
    // 至少让用户还能看，而不是直接黑屏。
    if (urls.isEmpty && _normalizeAuthValue(dyAuth).isNotEmpty) {
      lastAuthRejected = true;
      final saved = dyAuth;
      dyAuth = "";
      try {
        urls = await _fetchUrls(detail.roomId, data, fallback: detail.data);
      } finally {
        dyAuth = saved;
      }
      // 回退也没取到，说明是签名过期或房间状态问题，不是票据的锅，撤销标记。
      if (urls.isEmpty) {
        lastAuthRejected = false;
      }
    }

    if (urls.isEmpty) {
      throw CoreError("斗鱼取流失败：未获取到任何可用线路");
    }
    return LivePlayUrl(urls: urls);
  }

  /// 按清晰度逐 CDN 取流并去重；第一条成功的地址就足以判定是否被降档
  Future<List<String>> _fetchUrls(
    String roomId,
    DouyuPlayData data, {
    Object? fallback,
  }) async {
    final args = await _getFreshPlayArgs(roomId, fallback: fallback);
    final urls = <String>[];
    for (var cdn in data.cdns) {
      final url = await getPlayUrl(roomId, args, data.rate, cdn);
      if (url.isEmpty) {
        continue;
      }
      if (!urls.contains(url)) {
        urls.add(url);
      }
      if (urls.length == 1) {
        _checkDowgraded(url, data.rate, lastServedRate);
      }
    }
    return urls;
  }

  /// 判断服务端是否把我们静默降档
  ///
  /// 判据以「响应里的 rate 字段」为准：它是服务端**实际授予**的档位。
  /// 请求 0（原画）却回别的档，才算被压档；回 0 就是原画，没有问题。
  ///
  /// 旧判据（流名 `_4000/_2000/_900` 后缀、地址 `expire > 0`）实测不可用：
  /// 1. 新接口的流名根本不再带这些后缀（形如 `475252r3X97Y5OTI.flv`）；
  /// 2. `expire` 只是播放 token 的有效期，实测授权与匿名请求都是 300 秒，
  ///    拿它当降档证据会把「已经拿到原画」误判成降档，进而误报「授权未生效」。
  void _checkDowgraded(String url, int requestedRate, int? servedRate) {
    if (servedRate != null) {
      if (servedRate == requestedRate) {
        return;
      }
      lastQualityDowgraded = true;
      lastDowngradeLabel = _rateNames[servedRate] ?? "";
      return;
    }
    // 响应没有 rate 字段（极老接口）才退回文件名后缀判据；
    // expire 不再参与判断，见上面的说明。
    final fileName = Uri.decodeComponent(url.split('?').first.split('/').last);
    final suffix = RegExp(r'_(\d+)\.(?:flv|m3u8)$').firstMatch(fileName);
    if (suffix != null) {
      lastQualityDowgraded = true;
      lastDowngradeLabel = _rateSuffixLabel(suffix.group(1)!);
    }
  }

  static String _rateSuffixLabel(String value) {
    switch (value) {
      case "4000":
        return "蓝光4M";
      case "2000":
        return "超清";
      case "900":
        return "高清";
      default:
        return "${value}kbps";
    }
  }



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
      return await _getFreshPlayArgs(roomId, fallback: null);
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
        data: "$signed&cdn=$kPreferredCdn&rate=0",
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

  Future<String> getPlayUrl(
    String roomId,
    String args,
    int rate,
    String cdn,
  ) async {
    try {
      var result = await HttpClient.instance.postJson(
        "https://www.douyu.com/lapi/live/getH5Play/$roomId",
        data: "$args&cdn=$cdn&rate=$rate",
        header: _playHeaders(roomId),
        formUrlEncoded: true,
      );

      final errorCode = result is Map ? result["error"] : null;
      final data = result is Map ? result["data"] : null;
      if (errorCode != null && errorCode.toString() != "0") {
        return "";
      }
      if (data is! Map ||
          data["rtmp_url"] == null ||
          data["rtmp_live"] == null) {
        return "";
      }
      final rtmpUrl = data["rtmp_url"].toString();
      final rtmpLive = data["rtmp_live"].toString();
      if (rtmpUrl.isEmpty || rtmpLive.isEmpty) {
        return "";
      }
      // 记录服务端实际授予的档位：降档判定只认这个字段
      final served = data["rate"];
      if (served is num && lastServedRate == null) {
        lastServedRate = served.toInt();
        final rates = data["multirates"];
        if (rates is List) {
          for (var item in rates) {
            if (item is Map && item["rate"] is num && item["name"] != null) {
              _rateNames[(item["rate"] as num).toInt()] = item["name"].toString();
            }
          }
        }
      }
      return "$rtmpUrl/${HtmlUnescape().convert(rtmpLive)}";
    } catch (_) {
      // 单条 CDN 失败不能拖垮其它线路，交给上层汇总判断
      return "";
    }
  }

  Future<String> _getFreshPlayArgs(String roomId, {Object? fallback}) async {
    try {
      final jsEncResult = await HttpClient.instance.getText(
        "https://www.douyu.com/swf_api/homeH5Enc?rids=$roomId",
        queryParameters: {},
        header: {
          ..._requestHeaders,
          'referer': 'https://www.douyu.com/$roomId',
        },
      );
      final decoded = json.decode(jsEncResult);
      final payload = decoded is Map ? decoded["data"] : null;
      final script = payload is Map ? payload["room$roomId"] : null;
      if (script is String && script.isNotEmpty) {
        final signed = DouyuSign.getSign(script, roomId, _deviceDid);
        if (signed.isNotEmpty) {
          return signed;
        }
      }
    } catch (_) {
      // Keep the original arguments as a compatibility fallback for transient
      // failures; the subsequent playback response is validated below.
    }
    final value = fallback?.toString() ?? "";
    if (value.isEmpty) {
      throw CoreError("斗鱼播放签名刷新失败");
    }
    return value;
  }

  @override
  Future<LiveCategoryResult> getRecommendRooms({int page = 1}) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/weblist/apinc/allpage/6/$page",
      queryParameters: {},
    );

    var items = <LiveRoomItem>[];
    for (var item in result['data']['rl']) {
      if (item["type"] != 1) {
        continue;
      }
      var roomItem = LiveRoomItem(
        cover: item['rs16'].toString(),
        online: item['ol'],
        roomId: item['rid'].toString(),
        title: item['rn'].toString(),
        userName: item['nn'].toString(),
      );
      items.add(roomItem);
    }
    var hasMore = page < result['data']['pgcnt'];
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<LiveRoomDetail> getRoomDetail({required String roomId}) async {
    Map roomInfo = await _getRoomInfo(roomId);

    Map h5RoomInfo = await HttpClient.instance.getJson(
      "https://www.douyu.com/swf_api/h5room/$roomId",
      queryParameters: {},
      header: {..._requestHeaders, 'referer': 'https://www.douyu.com/$roomId'},
    );
    String? showTime = h5RoomInfo["data"]?["show_time"]?.toString();

    final playArgs = await _getFreshPlayArgs(roomInfo["room_id"].toString());

    return LiveRoomDetail(
      cover: roomInfo["room_pic"].toString(),
      online: int.tryParse(roomInfo["room_biz_all"]["hot"].toString()) ?? 0,
      roomId: roomInfo["room_id"].toString(),
      title: roomInfo["room_name"].toString(),
      userName: roomInfo["owner_name"].toString(),
      userAvatar: roomInfo["owner_avatar"].toString(),
      introduction: roomInfo["show_details"].toString(),
      notice: "",
      status: roomInfo["show_status"] == 1 && roomInfo["videoLoop"] != 1,
      danmakuData: roomInfo["room_id"].toString(),
      data: playArgs,
      url: "https://www.douyu.com/$roomId",
      isRecord: roomInfo["videoLoop"] == 1,
      showTime: showTime,
      categoryId:
          roomInfo["cate2Id"]?.toString() ??
          roomInfo["cate_id"]?.toString() ??
          roomInfo["cid1"]?.toString(),
      categoryName:
          roomInfo["cate2Name"]?.toString() ??
          roomInfo["game_name"]?.toString() ??
          roomInfo["cate_name"]?.toString(),
      categoryParentId:
          roomInfo["cate1Id"]?.toString() ?? roomInfo["cid2"]?.toString(),
      categoryParentName:
          roomInfo["cate1Name"]?.toString() ??
          roomInfo["parent_cate_name"]?.toString(),
      categoryPic:
          roomInfo["game_icon"]?.toString() ??
          roomInfo["game_icon_url"]?.toString(),
    );
  }

  @override
  Future<LiveSearchRoomResult> searchRooms(
    String keyword, {
    int page = 1,
  }) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/search/api/searchShow",
      queryParameters: {"kw": keyword, "page": page, "pageSize": 20},
      header: {
        ..._requestHeaders,
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.51',
        'referer': 'https://www.douyu.com/search/',
      },
    );
    if (result['error'] != 0) {
      throw Exception(result['msg']);
    }
    var items = <LiveRoomItem>[];
    for (var item in result["data"]["relateShow"]) {
      var roomItem = LiveRoomItem(
        roomId: item["rid"].toString(),
        title: item["roomName"].toString(),
        cover: item["roomSrc"].toString(),
        userName: item["nickName"].toString(),
        online: parseHotNum(item["hot"].toString()),
      );
      items.add(roomItem);
    }
    var hasMore = result["data"]["relateShow"].isNotEmpty;
    return LiveSearchRoomResult(hasMore: hasMore, items: items);
  }

  Future<Map> _getRoomInfo(String roomId) async {
    dynamic result;
    try {
      result = await HttpClient.instance.getJson(
        "https://www.douyu.com/betard/$roomId",
        queryParameters: {},
        header: {
          'referer': 'https://www.douyu.com/$roomId',
          'user-agent':
              'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.43',
        },
      );
    } catch (_) {}

    Map? roomInfo;
    if (result is String) {
      try {
        roomInfo = json.decode(result)["room"];
      } catch (_) {}
    } else if (result is Map) {
      roomInfo = result["room"];
    }

    // 靓号/别名支持：若 betard 返回错误页或无 room 信息，从房间网页源码中解析真实 roomID 并重试
    if (roomInfo == null) {
      final realRoomId = await _resolveRealRoomId(roomId);
      if (realRoomId.isNotEmpty && realRoomId != roomId) {
        return _getRoomInfo(realRoomId);
      }
      throw CoreError("读取斗鱼房间信息失败");
    }
    return roomInfo;
  }

  Future<String> _resolveRealRoomId(String roomId) async {
    try {
      final html = await HttpClient.instance.getText(
        "https://www.douyu.com/$roomId",
        header: {
          'user-agent':
              'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36',
        },
      );
      final match = RegExp(r'roomID\s*:\s*(\d+)').firstMatch(html) ??
          RegExp(r'"room_id":\s*(\d+)').firstMatch(html) ??
          RegExp(r'"rid":\s*(\d+)').firstMatch(html);
      return match?.group(1) ?? "";
    } catch (_) {
      return "";
    }
  }

  //生成指定长度的16进制随机字符串
  String generateRandomString(int length) {
    var random = Random.secure();
    var values = List<int>.generate(length, (i) => random.nextInt(16));
    StringBuffer stringBuffer = StringBuffer();
    for (var item in values) {
      stringBuffer.write(item.toRadixString(16));
    }
    return stringBuffer.toString();
  }

  @override
  Future<LiveSearchAnchorResult> searchAnchors(
    String keyword, {
    int page = 1,
  }) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/search/api/searchUser",
      queryParameters: {
        "kw": keyword,
        "page": page,
        "pageSize": 20,
        "filterType": 1,
      },
      header: {
        ..._requestHeaders,
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.51',
        'referer': 'https://www.douyu.com/search/',
      },
    );

    var items = <LiveAnchorItem>[];
    for (var item in result["data"]["relateUser"]) {
      var liveStatus =
          (int.tryParse(item["anchorInfo"]["isLive"].toString()) ?? 0) == 1;
      var roomType =
          (int.tryParse(item["anchorInfo"]["roomType"].toString()) ?? 0);
      var roomItem = LiveAnchorItem(
        roomId: item["anchorInfo"]["rid"].toString(),
        avatar: item["anchorInfo"]["avatar"].toString(),
        userName: item["anchorInfo"]["nickName"].toString(),
        liveStatus: liveStatus && roomType == 0,
      );
      items.add(roomItem);
    }
    var hasMore = result["data"]["relateUser"].isNotEmpty;
    return LiveSearchAnchorResult(hasMore: hasMore, items: items);
  }

  @override
  Future<bool> getLiveStatus({required String roomId}) async {
    var roomInfo = await _getRoomInfo(roomId);
    return roomInfo["show_status"] == 1 && roomInfo["videoLoop"] != 1;
  }

  int parseHotNum(String hn) {
    try {
      var num = double.parse(hn.replaceAll("万", ""));
      if (hn.contains("万")) {
        num *= 10000;
      }
      return num.round();
    } catch (_) {
      return -999;
    }
  }

  @override
  Future<List<LiveSuperChatMessage>> getSuperChatMessage({
    required String roomId,
    LiveRoomDetail? detail,
  }) {
    //尚不支持
    return Future.value([]);
  }

  /// 贡献榜：接口已移除该方法，暂时保留实现供后续使用
  Future<List<LiveContributionRankItem>> getContributionRank({
    required String roomId,
    LiveRoomDetail? detail,
  }) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/interact/comm/fanshome/rank/top10",
      queryParameters: {"rid": roomId},
      header: {
        'referer': 'https://www.douyu.com/$roomId',
        'user-agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36',
      },
    );
    final items = (result["data"]?["intimacyRank"] as List?) ?? const [];
    return items.map((item) {
      return LiveContributionRankItem(
        rank: int.tryParse(item["rank"].toString()) ?? 0,
        userName: item["nickname"]?.toString() ?? "",
        avatar: item["avatar"]?.toString() ?? "",
        scoreText: item["value"]?.toString() ?? "0",
        scoreDetail: "亲密度",
      );
    }).toList();
  }

  

  @override
  Future<LiveReplayResult> getReplays({required String roomId, int page = 1}) async {
    return LiveReplayResult(items: [], hasMore: false);
  }

  @override
  Future<List<LivePlayQuality>> getReplayQualities({required String videoId}) async {
    return [];
  }
}

class DouyuPlayData {
  final int rate;
  final List<String> cdns;
  DouyuPlayData(this.rate, this.cdns);
}

/// 一次斗鱼票据校验的可观测结论
///
/// [ok] 三态：true 明确生效 / false 明确未生效 / null 无法判断。
/// [message] 是给界面直接显示的一句话，带上实测到的档位，避免「已填写授权」
/// 这种没有信息量的状态。
/// 单次取流探测的原始结果（内部用）
class _DouyuPlayProbe {
  const _DouyuPlayProbe({this.rate, this.name = "", this.error});
  final int? rate;
  final String name;
  final String? error;
}

class DouyuAuthProbe {
  const DouyuAuthProbe({this.ok, required this.message, this.servedRate});

  final bool? ok;
  final String message;
  final int? servedRate;
}
