import 'package:simple_live_core/simple_live_core.dart';
import 'dart:async';
import 'package:dio/dio.dart';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;
import 'package:simple_live_core/src/common/http_client.dart';
import 'package:simple_live_core/src/model/live_contribution_rank.dart';
import 'package:html_unescape/html_unescape.dart';
import 'package:simple_live_core/src/scripts/douyu_sign.dart';

part 'douyu/douyu_models.dart';
part 'douyu/douyu_auth.dart';
part 'douyu/douyu_probe.dart';
part 'douyu/douyu_quality.dart';
part 'douyu/douyu_websec.dart';
part 'douyu/douyu_renew.dart';
part 'douyu/douyu_play.dart';
part 'douyu/douyu_room.dart';

/// 首页、分类第 [page] 页之后还有没有。
/// 分类（mixList）的 pgcnt 是总页数（实测 2），可以直接比；
/// 首页（apinc/allpage）的 pgcnt 实测恒为 0，这时这一页有直播间就当作还有，
/// 由 App 读到空页为止（否则首页永远只有第一页，翻不出去）。
bool douyuHasMore(dynamic data, int page) {
  var pages = data is Map ? data['pgcnt'] : null;
  if (pages is num && pages > 0) {
    return page < pages;
  }
  var list = data is Map ? data['rl'] : null;
  return list is List && list.isNotEmpty;
}

/// 斗鱼
///
/// 这个站点的细节比别的站点多（整条 Cookie 鉴权、签名、档位迟到、CDN 排序），
/// 所以按关注点拆进了 `douyu/` 目录：
/// * `douyu_auth.dart`   Cookie 组装、设备号、请求头（鉴权的根基）
/// * `douyu_probe.dart`  「票据到底生效没」的对照探测与文案
/// * `douyu_quality.dart` 档位抓取与「档位会迟到」的合并
/// * `douyu_play.dart`   取流签名与逐 CDN 取地址
/// * `douyu_room.dart`   房间信息与别名/靓号解析
/// * `douyu_models.dart` 站点自有的数据类
class DouyuSite implements LiveSite, LatentQualitySite {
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

  /// 取流请求统一使用的桌面 UA（网页播放器同款）
  static const String kUserAgent =
      "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36";

  /// 登录票据被静默续期后，把新的整条 Cookie 交回给账号层持久化。
  /// 不接也能用（本次进程内已经生效），只是下次启动还得再续一次。
  void Function(String cookie)? onCookieRefreshed;

  /// 取流首选 CDN（实测最稳，且原画授权只在 hw-h5 上稳定生效）
  static const String kPreferredCdn = "hw-h5";

  /// 上一次取流服务端**实际授予**的档位（getH5Play 响应的 rate 字段）。
  /// 这是唯一可信的降档证据：文件名后缀/地址 expire 都会被误判。
  int? lastServedRate;

  /// 已经见过的档位（按 rate 去重，先出现的顺序不变，新档位追加在后面）
  final Map<String, List<LivePlayQuality>> _qualityMemo = {};

  /// 进房时拿到的那份播放签名（`<签名>&tt=<秒>`）。
  ///
  /// 一次进房要依次拿「房间信息 → 档位 → 地址」，旧实现每步都重新请求
  /// `homeH5Enc` 并跑一遍 quickjs，等于同一份签名拉三次。这里缓存同一个房间
  /// 刚签好的结果，供档位/取流直接复用，少两次串行 HTTP + 两次 JS 求值。
  /// 只缓存很短时间：`tt` 是秒级时间戳，过期了服务端会拒。
  String _argsRoom = "";
  String _argsValue = "";
  DateTime _argsAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const Duration _argsTtl = Duration(seconds: 20);

  /// 网页取流通道（`getH5PlayV1`）的密钥材料，见 douyu_websec.dart。
  Map<String, dynamic>? _webKey;
  String _webKeyDid = "";
  DateTime _webKeyAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// V1 通道最近一次被服务端拒绝的原因（仅用于日志/诊断）。
  String lastWebError = "";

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
    return LiveCategoryResult(
      hasMore: douyuHasMore(result['data'], page),
      items: items,
    );
  }

  @override
  Future<List<LivePlayQuality>> getPlayQualites({
    required LiveRoomDetail detail,
  }) async {
    final list = await _fetchQualites(detail.roomId, detail.data);
    return _rememberQualites(detail.roomId, list);
  }

  /// 斗鱼转码档位是开播后逐步开出来的，属于「档位会迟到」的站点。
  @override
  Duration get qualitesPollInterval => const Duration(seconds: 15);

  @override
  int get qualitesPollMaxTries => 4;

  @override
  Future<List<LivePlayQuality>> refreshQualites({
    required LiveRoomDetail detail,
  }) {
    return refreshPlayQualites(detail: detail);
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
  @override
  Future<LivePlayUrl> getPlayUrls({
    required LiveRoomDetail detail,
    required LivePlayQuality quality,
  }) async {
    lastServedRate = null;
    var data = quality.data as DouyuPlayData;
    // 档位请求里服务端顺带给了默认档的直链：一分钟内直接用它播放，
    // 不再多打一次取流接口（房间配额紧张，少一次请求就少一次 -6）。
    if (data.directUrl.isNotEmpty &&
        DateTime.now().difference(data.directAt) <
            const Duration(seconds: 60)) {
      lastServedRate = data.rate;
      return LivePlayUrl(urls: [data.directUrl]);
    }
    var urls = await _fetchUrls(detail.roomId, data, fallback: detail.data);

    // 带了 dy_auth 却一条线路都取不到：先怀疑票据过期，用长期凭据（LTP0 +
    // dy_did）静默换一张新票再取。这一步能把「登录态失效 → 掉清晰度/重新登录」
    // 变成用户无感；电视端没有扫码登录，只能靠它把登录态救回来。
    if (urls.isEmpty &&
        (DouyuCookies.value(cookie, "dy_auth").isNotEmpty ||
            _normalizeAuthValue(dyAuth).isNotEmpty)) {
      final renewed = await DouyuRenewal.renew(cookie);
      if (renewed != null) {
        cookie = renewed;
        dyAuth = DouyuCookies.value(renewed, "dy_auth");
        onCookieRefreshed?.call(renewed);
        urls = await _fetchUrls(detail.roomId, data, fallback: detail.data);
      }
    }

    // 续期也没救回来：临时摘掉票据再试一次，至少让用户还能看，而不是黑屏。
    if (urls.isEmpty && _normalizeAuthValue(dyAuth).isNotEmpty) {
      final saved = dyAuth;
      dyAuth = "";
      try {
        urls = await _fetchUrls(detail.roomId, data, fallback: detail.data);
      } finally {
        dyAuth = saved;
      }
    }

    if (urls.isEmpty) {
      throw CoreError("斗鱼取流失败：未获取到任何可用线路");
    }
    return LivePlayUrl(urls: urls);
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
      }
      return "$rtmpUrl/${HtmlUnescape().convert(rtmpLive)}";
    } catch (_) {
      // 单条 CDN 失败不能拖垮其它线路，交给上层汇总判断
      return "";
    }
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
    return LiveCategoryResult(
      hasMore: douyuHasMore(result['data'], page),
      items: items,
    );
  }

  @override
  Future<LiveRoomDetail> getRoomDetail({required String roomId}) async {
    Map roomInfo = await _getRoomInfo(roomId);

    final rid = roomInfo["room_id"].toString();
    // h5room 只为了展示「开播时长」，与播放签名互不依赖：并发跑，省一个 RTT；
    // 它失败时也不再拖垮整次进房（拿不到时长而已，画面照常出）。
    final started = await Future.wait<Object?>([
      _getShowTime(rid, roomId),
      _getFreshPlayArgs(rid),
    ]);
    final showTime = started[0] as String?;
    final playArgs = started[1] as String;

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
