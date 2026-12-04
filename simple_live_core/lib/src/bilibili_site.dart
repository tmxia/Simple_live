import 'package:simple_live_core/src/model/live_replay_model.dart';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:simple_live_core/src/common/convert_helper.dart';
import 'package:simple_live_core/src/common/core_error.dart';
import 'package:simple_live_core/src/common/core_log.dart';
import 'package:simple_live_core/src/common/cookie_util.dart';
import 'package:simple_live_core/src/common/http_client.dart';
import 'package:simple_live_core/src/danmaku/bilibili_danmaku.dart';
import 'package:simple_live_core/src/interface/live_danmaku.dart';
import 'package:simple_live_core/src/interface/live_site.dart';
import 'package:simple_live_core/src/model/live_anchor_item.dart';
import 'package:simple_live_core/src/model/live_category.dart';
import 'package:simple_live_core/src/model/live_message.dart';
import 'package:simple_live_core/src/model/live_play_url.dart';
import 'package:simple_live_core/src/model/live_room_item.dart';
import 'package:simple_live_core/src/model/live_search_result.dart';
import 'package:simple_live_core/src/model/live_room_detail.dart';
import 'package:simple_live_core/src/model/live_play_quality.dart';
import 'package:simple_live_core/src/model/live_category_result.dart';

class BiliBiliSite implements LiveSite {
  @override
  String id = "bilibili";

  @override
  String name = "哔哩哔哩直播";

  String cookie = "";
  int userId = 0;

  @override
  LiveDanmaku getDanmaku() => BiliBiliDanmaku();

  static const String kDefaultUserAgent =
      "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36 Edg/126.0.0.0";
  static const String kDefaultReferer = "https://live.bilibili.com/";

  String buvid3 = "";
  String buvid4 = "";
  String accessId = "";

  /// B站直播首页收集的附加cookie（b_nut等），用于通过风控
  static String _liveCookie = "";
  static Future<String>? _liveCookieRequest;

  Future<String> _fetchLiveCookie() async {
    var base = cookie.isNotEmpty
        ? (cookie.contains("buvid3")
            ? cookie
            : "$cookie;buvid3=$buvid3;buvid4=$buvid4;")
        : 'buvid3=$buvid3;buvid4=$buvid4;';
    try {
      var resp = await HttpClient.instance.get(
        'https://live.bilibili.com/',
        queryParameters: {},
        header: {
          "user-agent": kDefaultUserAgent,
          "referer": kDefaultReferer,
          "cookie": base,
        },
      );
      var extra = <String>[];
      resp.headers["set-cookie"]?.forEach((element) {
        var pair = element.split(";").first.trim();
        var name = pair.split("=").first;
        if (["b_nut", "_uuid", "home_feed_version", "CURRENT_FNVAL", "buvid3", "buvid4", "b_lsid", "enable_web_push"].contains(name) &&
            !base.contains("$name=")) {
          extra.add(pair);
        }
      });
      _liveCookie = base + extra.join(";") + (extra.isNotEmpty ? ";" : "");
      CoreLog.d("B站直播首页cookie收集: ${extra.length}项");
    } catch (e) {
      CoreLog.error(e);
      _liveCookie = base;
    }
    return _liveCookie;
  }

  Future<String> _getLiveCookie() {
    if (_liveCookie.isNotEmpty) {
      return Future.value(_liveCookie);
    }
    return _liveCookieRequest ??= _fetchLiveCookie();
  }

  Future<Map<String, String>> getHeader() async {
    if (buvid3.isEmpty) {
      var buvidInfo = await getBuvid();
      buvid3 = buvidInfo["b_3"] ?? "";
      buvid4 = buvidInfo["b_4"] ?? "";
    }
    var fullCookie = await _getLiveCookie();
    // 所有拼装点都必须先规范化：浏览器复制出来的 cookie 常见「值尾部带空格」
    // （`buvid3=xxx ; buvid4=yyy ;`），服务端对 `key=value ` 直接返回 412 风控，
    // 表现为「登录成功但一进直播间就 412」，因为 WBI 签名要先请求 nav。
    var normalizedFull = normalizeCookie(fullCookie);
    // 用户已登录：以用户 cookie（含 SESSDATA）为主，补齐缺失的附加风控字段
    var finalCookie = normalizedFull;
    if (cookie.isNotEmpty) {
      var userCookie = normalizeCookie(cookie);
      var merged = StringBuffer(userCookie);
      for (var pair in normalizedFull.split(";")) {
        var p = pair.trim();
        if (p.isEmpty) continue;
        var name = p.split("=").first.trim();
        // 用 hasCookieValue 而不是 contains，避免 `buvid3=` 空值被当成「已有」
        if (hasCookieValue(userCookie, name)) continue;
        merged.write(p.endsWith(";") ? p : "$p;");
      }
      finalCookie = normalizeCookie(merged.toString());
    }
    return {
      "user-agent": kDefaultUserAgent,
      "referer": kDefaultReferer,
      "cookie": finalCookie,
    };
  }

  @override
  Future<List<LiveCategory>> getCategores() async {
    List<LiveCategory> categories = [];
    var result = await HttpClient.instance.getJson(
      "https://api.live.bilibili.com/room/v1/Area/getList",
      queryParameters: {
        "need_entrance": 1,
        "parent_id": 0,
      },
      header: await getHeader(),
    );
    for (var item in result["data"]) {
      List<LiveSubCategory> subs = [];
      for (var subItem in item["list"]) {
        var subCategory = LiveSubCategory(
          id: subItem["id"].toString(),
          name: asT<String?>(subItem["name"]) ?? "",
          parentId: asT<String?>(subItem["parent_id"]) ?? "",
          pic: "${asT<String?>(subItem["pic"]) ?? ""}@100w.png",
        );
        subs.add(subCategory);
      }
      var category = LiveCategory(
        children: subs,
        id: item["id"].toString(),
        name: asT<String?>(item["name"]) ?? "",
      );
      categories.add(category);
    }
    return categories;
  }

  /// 分区/推荐列表每页条数，同时用于请求参数和 hasMore 判定。
  static const int kRoomListPageSize = 30;

  /// 两个列表接口（`room/v3/area/getRoomList` 与旧的
  /// `xlive/web-interface/v1/second/getList`、`.../getListByArea`）返回的房间
  /// 字段同名，共用这段解析。
  ///
  /// 抽成静态纯函数有两个原因：一是字段缺失时不再 `NoSuchMethodError`，
  /// 二是可以脱离网络在单测里核对解析结果。
  static List<LiveRoomItem> parseRooms(dynamic list) {
    var items = <LiveRoomItem>[];
    if (list is! List) {
      return items;
    }
    for (var item in list) {
      if (item is! Map) {
        continue;
      }
      var cover = item["cover"]?.toString() ?? "";
      items.add(
        LiveRoomItem(
          roomId: item["roomid"]?.toString() ?? "",
          title: item["title"]?.toString() ?? "",
          // 封面缺失时不要拼成「@400w.jpg」这种无意义地址
          cover: cover.isEmpty ? "" : "$cover@400w.jpg",
          userName: item["uname"]?.toString() ?? "",
          online: int.tryParse("${item["online"] ?? 0}") ?? 0,
        ),
      );
    }
    return items;
  }

  /// 根据 `count` 与页码算是否还有下一页；items 为空一律视为到底。
  static bool hasMorePage(List<LiveRoomItem> items, Map data, int page) {
    if (items.isEmpty) {
      return false;
    }
    var total = int.tryParse("${data["count"] ?? ""}") ?? 0;
    // count 缺失时退回「本页是满的就算还有」的保守判定
    if (total <= 0) {
      return items.length >= kRoomListPageSize;
    }
    return page * kRoomListPageSize < total;
  }

  @override
  Future<LiveCategoryResult> getCategoryRooms(LiveSubCategory category,
      {int page = 1}) async {
    // 主路径改为 room/v3/area/getRoomList：同一套 header 下，旧的
    // `xlive/web-interface/v1/second/getList` 在部分网络环境会被 B 站风控
    // 稳定拦截（code=-352、data=null），分区页表现为永远「获取失败」，
    // 而新接口按 page 正常翻页（实测 50 页、150 条无跨页重复），
    // 且返回 count 可直接判定 hasMore。
    var data = await _getAreaRoomList(
      parentAreaId: category.parentId,
      areaId: category.id,
      page: page,
    );
    if (data != null) {
      var items = parseRooms(data["list"]);
      return LiveCategoryResult(
        hasMore: hasMorePage(items, data, page),
        items: items,
      );
    }
    // 新接口异常时回落到旧接口：旧接口在未被风控的网络环境仍可用，
    // 保留它作为兜底，避免单点故障。
    return await _getCategoryRoomsLegacy(category, page: page);
  }

  /// 调 `room/v3/area/getRoomList`，失败返回 null 交给调用方决定兜底。
  ///
  /// `parentAreaId`/`areaId` 同时传 "0" 即为全站列表（用于首页推荐）。
  Future<Map?> _getAreaRoomList({
    required String parentAreaId,
    required String areaId,
    required int page,
  }) async {
    try {
      var result = await HttpClient.instance.getJson(
        "https://api.live.bilibili.com/room/v3/area/getRoomList",
        queryParameters: {
          "platform": "web",
          "parent_area_id": parentAreaId,
          "area_id": areaId,
          // 实测为空字符串时接口直接返回空列表，必须显式传 online
          "sort_type": "online",
          "page": "$page",
          "page_size": "$kRoomListPageSize",
        },
        header: await getHeader(),
      );
      if (result["data"] is Map) {
        return result["data"] as Map;
      }
      // 分区不存在时该接口返回 code=404 + data=[]，视为「没有房间」，
      // 不要再回落到旧接口（旧接口在这种环境下只会给出误导性的 -352）。
      if (result["data"] is List) {
        return {"list": result["data"], "count": 0};
      }
      CoreLog.d(
          "B站分区列表接口返回异常: code=${result["code"]} message=${result["message"]}");
      return null;
    } catch (e) {
      CoreLog.error(e);
      return null;
    }
  }

  Future<LiveCategoryResult> _getCategoryRoomsLegacy(
    LiveSubCategory category, {
    required int page,
  }) async {
    const baseUrl =
        "https://api.live.bilibili.com/xlive/web-interface/v1/second/getList";

    var url =
        "$baseUrl?platform=web&parent_area_id=${category.parentId}&area_id=${category.id}&sort_type=&page=$page&w_webid=${await getAccessId()}";

    var queryParams = await getWbiSign(url);

    var result = await HttpClient.instance.getJson(
      baseUrl,
      queryParameters: queryParams,
      header: await getHeader(),
    );

    // B站风控(-352)常为瞬时触发，自动重试一次
    if (result["data"] == null || result["data"]["list"] == null) {
      await Future.delayed(const Duration(seconds: 2));
      result = await HttpClient.instance.getJson(
        baseUrl,
        queryParameters: queryParams,
        header: await getHeader(),
      );
    }

    // 防御：B站风控(-352等)会返回data=null，给出友好错误而不是NoSuchMethodError
    if (result["data"] == null || result["data"]["list"] == null) {
      var code = result["code"];
      throw Exception("B站分区数据获取失败(code:$code)，可能被限流，请稍后刷新重试");
    }

    var hasMore = result["data"]["has_more"] == 1;
    return LiveCategoryResult(
      hasMore: hasMore,
      items: parseRooms(result["data"]["list"]),
    );
  }

  @override
  Future<List<LivePlayQuality>> getPlayQualites(
      {required LiveRoomDetail detail}) async {
    List<LivePlayQuality> qualities = [];
    var result = await HttpClient.instance.getJson(
      "https://api.live.bilibili.com/xlive/web-room/v2/index/getRoomPlayInfo",
      queryParameters: {
        "room_id": detail.roomId,
        "protocol": "0,1",
        "format": "0,1,2",
        "codec": "0,1",
        "platform": "web",
      },
      header: await getHeader(),
    );
    var qualitiesMap = <int, String>{};
    for (var item in result["data"]["playurl_info"]["playurl"]["g_qn_desc"]) {
      qualitiesMap[int.tryParse(item["qn"].toString()) ?? 0] =
          item["desc"].toString();
    }

    for (var item in result["data"]["playurl_info"]["playurl"]["stream"][0]
        ["format"][0]["codec"][0]["accept_qn"]) {
      var qualityItem = LivePlayQuality(
        quality: qualitiesMap[item] ?? "未知清晰度",
        data: item,
      );
      qualities.add(qualityItem);
    }
    return qualities;
  }

  @override
  Future<LivePlayUrl> getPlayUrls(
      {required LiveRoomDetail detail,
      required LivePlayQuality quality}) async {
    List<String> urls = [];
    var result = await HttpClient.instance.getJson(
      "https://api.live.bilibili.com/xlive/web-room/v2/index/getRoomPlayInfo",
      queryParameters: {
        "room_id": detail.roomId,
        "protocol": "0,1",
        "format": "0,2",
        "codec": "0",
        "platform": "web",
        "qn": quality.data,
      },
      header: await getHeader(),
    );
    // 房间未开播或该清晰度无权限时 playurl_info 为空，原来的链式下标会抛
    // 「type 'Null' is not a subtype of type 'Map'」，用户只看到一个莫名弹窗。
    var playUrlInfo = result["data"]?["playurl_info"];
    if (playUrlInfo is! Map) {
      throw CoreError("哔哩哔哩取流失败：该清晰度无法播放${_biliErrHint(result)}");
    }
    var streamList = playUrlInfo["playurl"]?["stream"];
    if (streamList is! List) {
      throw CoreError("哔哩哔哩取流失败：接口未返回播放流${_biliErrHint(result)}");
    }
    for (var streamItem in streamList) {
      var formatList = streamItem["format"];
      for (var formatItem in formatList) {
        var codecList = formatItem["codec"];
        for (var codecItem in codecList) {
          var urlList = codecItem["url_info"];
          var baseUrl = codecItem["base_url"].toString();
          for (var urlItem in urlList) {
            urls.add(
              "${urlItem["host"]}$baseUrl${urlItem["extra"]}",
            );
          }
        }
      }
    }
    // 对链接进行排序，包含mcdn的在后
    // 原比较函数前后不一致（a、b 都不含 mcdn 时也返回 -1），排序结果要看具体
    // 排序算法的实现细节，属于继承自上游的缺陷。改为显式分组：保持接口给的
    // 顺序，只把 mcdn（PCDN）节点沉到最后。
    //
    // 说明：这里**不**采用「FLV 优先」。主播重新推流时 FLV 会带新的编码参数，
    // ffmpeg 能接着正常解码；HLS（fMP4）换了初始化分段时 ffmpeg 会跳过，
    // 之后一直按旧参数解码（表现为持续花屏、直到重新打开）。这一条只在对
    // B 站默认线路有明确取舍需求时再评估——单纯换个顺序并不能消除该问题，
    // 真正的解法是分段中转/重开（见后续 HLS 中转方案）。
    final nonMcdn = urls.where((e) => !e.contains("mcdn")).toList();
    final mcdnUrls = urls.where((e) => e.contains("mcdn")).toList();
    urls = [...nonMcdn, ...mcdnUrls];
    // 拉流必须带上与账号绑定的 cookie（SESSDATA / buvid3 / buvid4）：
    // 只给 referer 与 UA 时，大会员清晰度、与账号绑定鉴权的流会被 CDN 拒绝。
    return LivePlayUrl(
      urls: urls,
      headers: await getHeader(),
    );
  }

  /// 取流失败时把接口给出的 code / message 拼进提示，方便区分
  /// 「未开播」「无权限」「风控」这几种看起来一样的失败。
  String _biliErrHint(Map result) {
    var code = result["code"]?.toString() ?? "";
    var msg = result["message"]?.toString().trim() ?? "";
    if (code.isEmpty && msg.isEmpty) {
      return "";
    }
    if (msg.isEmpty) {
      return "（code=$code）";
    }
    return "（code=$code $msg）";
  }

  @override
  Future<LiveCategoryResult> getRecommendRooms({int page = 1}) async {
    // 与分区列表同源问题：旧的 `second/getListByArea` 在风控环境下稳定 -352，
    // 首页推荐整页不可用。parent/area 都传 0 即「全站按人气排序」，
    // 语义与旧接口一致。
    var data = await _getAreaRoomList(
      parentAreaId: "0",
      areaId: "0",
      page: page,
    );
    if (data != null) {
      var items = parseRooms(data["list"]);
      return LiveCategoryResult(
        hasMore: hasMorePage(items, data, page),
        items: items,
      );
    }
    return await _getRecommendRoomsLegacy(page: page);
  }

  Future<LiveCategoryResult> _getRecommendRoomsLegacy({required int page}) async {
    const baseUrl =
        "https://api.live.bilibili.com/xlive/web-interface/v1/second/getListByArea";
    var url = "$baseUrl?platform=web&sort=online&page_size=30&page=$page";

    var queryParams = await getWbiSign(url);

    var result = await HttpClient.instance.getJson(
      baseUrl,
      queryParameters: queryParams,
      header: await getHeader(),
    );

    // 旧接口被风控时 data 为 null，原实现直接下标会抛 NoSuchMethodError
    if (result["data"] == null || result["data"]["list"] == null) {
      var code = result["code"];
      throw Exception("B站推荐数据获取失败(code:$code)，可能被限流，请稍后刷新重试");
    }

    var items = parseRooms(result["data"]["list"]);
    var hasMore = items.isNotEmpty && result["data"]["has_more"] != 0;
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<LiveRoomDetail> getRoomDetail({required String roomId}) async {
    var roomInfo = await getRoomInfo(roomId: roomId);
    var realRoomId = roomInfo["room_info"]["room_id"].toString();

    const danmuInfoBaseUrl =
        "https://api.live.bilibili.com/xlive/web-room/v1/index/getDanmuInfo";
    var danmuInfoUrl = "$danmuInfoBaseUrl?id=$realRoomId";
    var queryParams = await getWbiSign(danmuInfoUrl);
    var roomDanmakuResult = await HttpClient.instance.getJson(
      danmuInfoBaseUrl,
      queryParameters: queryParams,
      header: await getHeader(),
    );
    List<String> serverHosts = (roomDanmakuResult["data"]["host_list"] as List)
        .map<String>((e) => e["host"].toString())
        .toList();

    //var buvid = await getBuvid();
    // 从 roomInfo 中提取 live_start_time
    String? liveStartTime =
        roomInfo["room_info"]?["live_start_time"]?.toString();

    // 计算开播时长并打印到控制台 (参考斗鱼的实现)
    if (liveStartTime != null &&
        liveStartTime.isNotEmpty &&
        liveStartTime != "0") {
      // 检查是否为0，0可能表示未开播或无此信息
      try {
        int startTimeStamp = int.parse(liveStartTime);
        int currentTimeStamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        int durationInSeconds = currentTimeStamp - startTimeStamp;

        int hours = durationInSeconds ~/ 3600;
        int minutes = (durationInSeconds % 3600) ~/ 60;
        int seconds = durationInSeconds % 60;

        String formattedDuration =
            '${hours.toString().padLeft(2, '0')}:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
        print('Bilibili直播间 $roomId 开播时长: $formattedDuration');
      } catch (e) {
        print('计算 Bilibili 开播时长出错: $e');
      }
    }

    return LiveRoomDetail(
      roomId: realRoomId,
      title: roomInfo["room_info"]["title"].toString(),
      cover: roomInfo["room_info"]["cover"].toString(),
      userName: roomInfo["anchor_info"]["base_info"]["uname"].toString(),
      userAvatar: "${roomInfo["anchor_info"]["base_info"]["face"]}@100w.jpg",
      online: asT<int?>(roomInfo["room_info"]["online"]) ?? 0,
      status: (asT<int?>(roomInfo["room_info"]["live_status"]) ?? 0) == 1,
      url: "https://live.bilibili.com/$roomId",
      introduction: roomInfo["room_info"]["description"].toString(),
      notice: "",
      danmakuData: BiliBiliDanmakuArgs(
        roomId: int.tryParse(realRoomId) ?? 0,
        uid: userId,
        token: roomDanmakuResult["data"]["token"].toString(),
        serverHost: serverHosts.isNotEmpty
            ? serverHosts.first
            : "broadcastlv.chat.bilibili.com",
        buvid: buvid3,
        cookie: cookie,
      ),
      showTime: liveStartTime, // 将 liveStartTime 赋值给 showTime 字段
    );
  }

  Future<Map<String, dynamic>> getRoomInfo({required String roomId}) async {
    var url =
        "https://api.live.bilibili.com/xlive/web-room/v1/index/getInfoByRoom?room_id=$roomId";
    var queryParams = await getWbiSign(url);
    var result = await HttpClient.instance.getJson(
      "https://api.live.bilibili.com/xlive/web-room/v1/index/getInfoByRoom",
      queryParameters: queryParams,
      header: await getHeader(),
    );
    print("【B站接口返回】roomId=$roomId, result=$result");
    return result["data"];
  }

  @override
  Future<LiveSearchRoomResult> searchRooms(String keyword,
      {int page = 1}) async {
    var result = await HttpClient.instance.getJson(
      "https://api.bilibili.com/x/web-interface/search/type?context=&search_type=live&cover_type=user_cover",
      queryParameters: {
        "order": "",
        "keyword": keyword,
        "category_id": "",
        "__refresh__": "",
        "_extra": "",
        "highlight": 0,
        "single_column": 0,
        "page": page
      },
      header: await getHeader(),
    );

    var items = <LiveRoomItem>[];
    for (var item in result["data"]["result"]["live_room"] ?? []) {
      var title = item["title"].toString();
      //移除title中的<em></em>标签
      title = title.replaceAll(RegExp(r"<.*?em.*?>"), "");
      var roomItem = LiveRoomItem(
        roomId: item["roomid"].toString(),
        title: title,
        cover: "https:${item["cover"]}@400w.jpg",
        userName: item["uname"].toString(),
        online: int.tryParse(item["online"].toString()) ?? 0,
      );
      items.add(roomItem);
    }
    return LiveSearchRoomResult(hasMore: items.length >= 40, items: items);
  }

  @override
  Future<LiveSearchAnchorResult> searchAnchors(String keyword,
      {int page = 1}) async {
    var result = await HttpClient.instance.getJson(
      "https://api.bilibili.com/x/web-interface/search/type?context=&search_type=live_user&cover_type=user_cover",
      queryParameters: {
        "order": "",
        "keyword": keyword,
        "category_id": "",
        "__refresh__": "",
        "_extra": "",
        "highlight": 0,
        "single_column": 0,
        "page": page
      },
      header: await getHeader(),
    );

    var items = <LiveAnchorItem>[];
    for (var item in result["data"]["result"] ?? []) {
      var uname = item["uname"].toString();
      //移除title中的<em></em>标签
      uname = uname.replaceAll(RegExp(r"<.*?em.*?>"), "");
      var anchorItem = LiveAnchorItem(
        roomId: item["roomid"].toString(),
        avatar: "https:${item["uface"]}@400w.jpg",
        userName: uname,
        liveStatus: item["is_live"],
      );
      items.add(anchorItem);
    }
    return LiveSearchAnchorResult(hasMore: items.length >= 40, items: items);
  }

  @override
  Future<bool> getLiveStatus({required String roomId}) async {
    var result = await HttpClient.instance.getJson(
      "https://api.live.bilibili.com/room/v1/Room/get_info",
      queryParameters: {
        "room_id": roomId,
      },
      header: await getHeader(),
    );
    return (asT<int?>(result["data"]["live_status"]) ?? 0) == 1;
  }

  @override
  Future<List<LiveSuperChatMessage>> getSuperChatMessage(
      {required String roomId}) async {
    var result = await HttpClient.instance.getJson(
      "https://api.live.bilibili.com/av/v1/SuperChat/getMessageList",
      queryParameters: {
        "room_id": roomId,
      },
      header: await getHeader(),
    );
    List<LiveSuperChatMessage> ls = [];
    for (var item in result["data"]?["list"] ?? []) {
      var message = LiveSuperChatMessage(
        backgroundBottomColor: item["background_bottom_color"].toString(),
        backgroundColor: item["background_color"].toString(),
        endTime: DateTime.fromMillisecondsSinceEpoch(
          item["end_time"] * 1000,
        ),
        face: "${item["user_info"]["face"]}@200w.jpg",
        message: item["message"].toString(),
        price: item["price"],
        startTime: DateTime.fromMillisecondsSinceEpoch(
          item["start_time"] * 1000,
        ),
        userName: item["user_info"]["uname"].toString(),
      );
      ls.add(message);
    }
    return ls;
  }

  /// 获取 buvid3 和 buvid4
  /// 返回buvid3和buvid4
  /// ``` json
  /// {
  ///   "b_3": "buvid3",
  ///   "b_4": "buvid4",
  /// }
  /// ```
  Future<Map> getBuvid() async {
    try {
      if (cookie.contains("buvid3")) {
        return {
          "b_3": RegExp(r"buvid3=(.*?);").firstMatch(cookie)?.group(1) ?? "",
          "b_4": RegExp(r"buvid4=(.*?);").firstMatch(cookie)?.group(1) ?? "",
        };
      }

      var result = await HttpClient.instance.getJson(
        "https://api.bilibili.com/x/frontend/finger/spi",
        queryParameters: {},
        header: {
          "user-agent": kDefaultUserAgent,
          "referer": kDefaultReferer,
          "cookie": cookie,
        },
      );
      var buvid = result["data"];
      // 新buvid必须访问一次主站激活，否则部分接口会返回-352风控拦截
      try {
        await HttpClient.instance.get(
          "https://www.bilibili.com/",
          queryParameters: {},
          header: {
            "user-agent": kDefaultUserAgent,
            "referer": kDefaultReferer,
            "cookie": "buvid3=${buvid["b_3"]};buvid4=${buvid["b_4"]};",
          },
        );
      } catch (_) {
        // 激活失败不阻塞流程
      }
      return buvid;
    } catch (e) {
      return {
        "b_3": "",
        "b_4": "",
      };
    }
  }

  static String kImgKey = '';
  static String kSubKey = '';
  static const List<int> mixinKeyEncTab = [
    46,
    47,
    18,
    2,
    53,
    8,
    23,
    32,
    15,
    50,
    10,
    31,
    58,
    3,
    45,
    35,
    27,
    43,
    5,
    49,
    33,
    9,
    42,
    19,
    29,
    28,
    14,
    39,
    12,
    38,
    41,
    13,
    37,
    48,
    7,
    16,
    24,
    55,
    40,
    61,
    26,
    17,
    0,
    1,
    60,
    51,
    30,
    4,
    22,
    25,
    54,
    21,
    56,
    59,
    6,
    63,
    57,
    62,
    11,
    36,
    20,
    34,
    44,
    52
  ];
  Future<(String, String)> getWbiKeys() async {
    if (kImgKey.isNotEmpty && kSubKey.isNotEmpty) {
      return (kImgKey, kSubKey);
    }
    // 获取最新的 img_key 和 sub_key
    var resp = await HttpClient.instance.getJson(
      'https://api.bilibili.com/x/web-interface/nav',
      header: await getHeader(),
    );

    var imgUrl = resp["data"]["wbi_img"]["img_url"].toString();
    var subUrl = resp["data"]["wbi_img"]["sub_url"].toString();
    var imgKey = imgUrl.substring(imgUrl.lastIndexOf('/') + 1).split('.').first;
    var subKey = subUrl.substring(subUrl.lastIndexOf('/') + 1).split('.').first;

    kImgKey = imgKey;
    kSubKey = subKey;

    return (imgKey, subKey);
  }

  String getMixinKey(String origin) {
    // 对 imgKey 和 subKey 进行字符顺序打乱编码
    return mixinKeyEncTab.fold("", (s, i) => s + origin[i]).substring(0, 32);
  }

  Future<Map<String, String>> getWbiSign(String url) async {
    var (imgKey, subKey) = await getWbiKeys();

    // 为请求参数进行 wbi 签名
    var mixinKey = getMixinKey(imgKey + subKey);
    var currentTime = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    var queryParams = Map<String, String>.from(Uri.parse(url).queryParameters);

    queryParams["wts"] = currentTime.toString(); // 添加 wts 字段

    //按照 key 重排参数
    Map<String, String> map = {};
    var sortedKeys = queryParams.keys.toList()..sort();
    for (var key in sortedKeys) {
      var value = queryParams[key]!;
      // 过滤 value 中的 "!'()*" 字符
      map[key] = value
          .toString()
          .split('')
          .where((c) => "!'()*".contains(c) == false)
          .join('');
    }

    var query = map.keys
        .map((key) => "$key=${Uri.encodeQueryComponent(map[key]!)}")
        .join("&");
    var wbiSign = md5.convert(utf8.encode("$query$mixinKey")).toString();
    queryParams["w_rid"] = wbiSign;
    return queryParams;
  }

  Future<String> getAccessId() async {
    if (accessId.isNotEmpty) {
      return accessId;
    }

    // 获取 access_id
    var resp = await HttpClient.instance.getText(
      "https://live.bilibili.com/lol",
      queryParameters: {},
      header: await getHeader(),
    );
    var id = RegExp(r'"access_id":"(.*?)"')
        .firstMatch(resp)
        ?.group(1)
        ?.replaceAll("\\", "");
    accessId = id ?? "";
    return accessId;
  
  
  }

  
  
  @override
    Future<LiveReplayResult> getReplays({required String roomId, int page = 1}) async {
    try {
      CoreLog.d("[回放] B站请求列表 | roomId: $roomId, page: $page");
      var roomInit = await HttpClient.instance.getJson(
        "https://api.live.bilibili.com/room/v1/Room/room_init",
        queryParameters: {"id": roomId},
      );
      if (roomInit["code"] != 0) return LiveReplayResult(items: [], hasMore: false);
      var realRoomId = roomInit["data"]["room_id"].toString();

      var userInfo = await HttpClient.instance.getJson(
        "https://api.live.bilibili.com/live_user/v1/UserInfo/get_anchor_in_room",
        queryParameters: {"roomid": realRoomId},
        header: {"referer": "https://live.bilibili.com/"},
      );
      if (userInfo["code"] != 0) return LiveReplayResult(items: [], hasMore: false);
      var mid = userInfo["data"]["info"]["uid"].toString();

      var collectionsRes = await HttpClient.instance.getJson(
        "https://api.bilibili.com/x/polymer/web-space/seasons_series_list",
        queryParameters: {"mid": mid, "page_num": page, "page_size": 20},
        header: {"referer": "https://space.bilibili.com/$mid/"},
      );
      
      var lists = collectionsRes["data"]?["items_lists"];
      if (lists != null) {
        // 放宽匹配：包含“赛事”、“回放”、“集锦”均可
        var replayRegex = RegExp(r'直播|赛事|比赛|回放|录像|录播|集锦|archive|replay|vod|S\d+', caseSensitive: false);
        var targetCollection = null;
        var isSeason = false;

        for (var item in (lists["seasons_list"] ?? [])) {
          var meta = item["meta"];
          if (meta != null && replayRegex.hasMatch(meta["name"].toString())) {
            targetCollection = meta; isSeason = true; break;
          }
        }
        if (targetCollection == null) {
          for (var item in (lists["series_list"] ?? [])) {
            var meta = item["meta"];
            if (meta != null && replayRegex.hasMatch(meta["name"].toString())) {
              targetCollection = meta; isSeason = false; break;
            }
          }
        }

        if (targetCollection != null) {
          var collectionId = isSeason ? targetCollection["season_id"] : targetCollection["series_id"];
          var archivesUrl = isSeason ? "https://api.bilibili.com/x/polymer/web-space/seasons_archives_list" : "https://api.bilibili.com/x/series/archives";
          var archivesQuery = isSeason ? {"mid": mid, "season_id": collectionId, "sort_reverse": false, "page_num": page, "page_size": 20} : {"mid": mid, "series_id": collectionId, "only_normal": true, "sort": "desc", "pn": page, "ps": 20};

          var archivesRes = await HttpClient.instance.getJson(archivesUrl, queryParameters: archivesQuery, header: {"referer": "https://space.bilibili.com/$mid/"});
          if (archivesRes["code"] == 0) {
            var archives = archivesRes["data"]["archives"] ?? [];
            List<LiveReplayItem> items = [];
            for (var v in archives) {
              items.add(LiveReplayItem(id: v["bvid"].toString(), title: v["title"].toString(), cover: v["pic"].toString().replaceAll("http:", "https:"), author: targetCollection["name"].toString(), duration: _formatDuration(v["duration"] ?? 0), date: DateTime.fromMillisecondsSinceEpoch((v["pubdate"] ?? 0) * 1000).toString().split(" ").first));
            }
            if (items.isNotEmpty) {
               CoreLog.d("[回放] B站合集解析成功 | 共 ${items.length} 条");
               return LiveReplayResult(items: items, hasMore: items.length >= 20);
            }
          }
        }
      }

      // 兜底：直接用官方录制列表
      return await _getOfficialRecord(roomId);
    } catch (e) {
      CoreLog.e("[回放] B站解析异常 | $e", StackTrace.current);
      return LiveReplayResult(items: [], hasMore: false);
    }
  }

  Future<LiveReplayResult> _getOfficialRecord(String roomId) async {
    try {
      var res = await HttpClient.instance.getJson("https://api.live.bilibili.com/xlive/web-room/v1/record/getRecordList", queryParameters: {"room_id": roomId}, header: {"referer": "https://live.bilibili.com/"});
      var recordList = res["data"]?["record_list"];
      if (recordList is! List) return LiveReplayResult(items: [], hasMore: false);
      List<LiveReplayItem> items = [];
      for (var v in recordList) {
        items.add(LiveReplayItem(id: v["record_id"].toString(), title: v["title"].toString(), cover: v["cover"].toString().replaceAll("http:", "https:"), author: "B站录播", duration: _formatDuration(v["length"] ?? 0), date: ""));
      }
      CoreLog.d("[回放] B站官方录播解析成功 | 共 ${items.length} 条");
      return LiveReplayResult(items: items, hasMore: false);
    } catch (e) {
      return LiveReplayResult(items: [], hasMore: false);
    }
  }
  

    String _formatDuration(int seconds) {
    int m = seconds ~/ 60;
    int s = seconds % 60;
    return "${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}";
  }

  /// 回放（普通投稿）走 www.bilibili.com 的 player 接口，必须带账号 cookie。
  ///
  /// 只给 referer + UA 时 playurl 是匿名态：1080P 只出现在 accept_quality 里，
  /// 实际下发的最高档是 720P（qn=64），于是只能退回「DASH 视频轨 + 外挂音轨」，
  /// 看着是 1080P、实际是 720P 拼出来的。登录态下带上 cookie 才会真下发 1080P。
  Future<Map<String, dynamic>> _getVodHeader() async {
    var liveHeader = await getHeader();
    return {
      "user-agent": kDefaultUserAgent,
      "referer": "https://www.bilibili.com/",
      "cookie": _canonicalCookie(liveHeader["cookie"]?.toString() ?? ""),
    };
  }

  /// www 侧接口对 cookie 串格式很挑：实测 `;` 后不带空格、或结尾多一个 `;`
  /// 都会直接被判 412 风控（直播域名则两种写法都收）。这里统一成
  /// `k=v; k=v`（分隔符后一个空格、结尾不带分号）再发。
  static String _canonicalCookie(String raw) {
    return raw
        .split(";")
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty && e.contains("="))
        .join("; ");
  }

  /// 接口真实下发的 qn → 显示名。
  ///
  /// 档位名必须按返回的 qn 走：未登录时 playurl 只给 64，写死「1080P」
  /// 就会把 720P 冒充成 1080P（这正是之前那句「合并到 1080P 视频中」的来源）。
  static String replayQualityName(int qn) {
    switch (qn) {
      case 127:
        return "8K 超高清";
      case 126:
        return "杜比视界";
      case 125:
        return "HDR 真彩";
      case 120:
        return "4K 超清";
      case 116:
        return "1080P 60帧";
      case 112:
        return "1080P+";
      case 80:
        return "1080P 高清";
      case 74:
        return "720P 60帧";
      case 64:
        return "720P 高清";
      case 32:
        return "480P 标清";
      case 16:
        return "360P 流畅";
      default:
        return "画质 ($qn)";
    }
  }

  /// 回放选集的单集取流（不属于 LiveSite 接口，由两端回放逻辑直接调用）。
  ///
  /// 返回 `{url, audioUrl, qn, headers}`：与 getReplayQualities 同一套规则，
  /// 优先拿 DASH 的最高档（1080P 只有 DASH 有），音轨单独给，由播放侧用
  /// audio-add 挂上；DASH 不可用时退回 MP4 单文件（音视频一体，最高 720P）。
  /// 以前这里只返回一个 url 且固定 fnval=1，切集就会从 1080P 掉回 720P。
  Future<Map<String, dynamic>?> getReplayStreamByCid(
    String videoId,
    String cid, {
    int qn = 120,
  }) async {
    var header = await _getVodHeader();
    try {
      var dashRes = await HttpClient.instance.getJson(
        "https://api.bilibili.com/x/player/playurl",
        queryParameters: {
          "bvid": videoId,
          "cid": cid,
          "fnval": 4048,
          "qn": qn,
        },
        header: header,
      );
      var dash = dashRes["data"]?["dash"];
      if (dash != null) {
        var videoStreams = dash["video"] as List;
        if (videoStreams.isNotEmpty) {
          videoStreams.sort((a, b) => (b["bandwidth"] ?? 0).compareTo(a["bandwidth"] ?? 0));
          var bestVideo = videoStreams.first;
          var audioStreams = (dash["audio"] ?? []) as List;
          String audioUrl = "";
          if (audioStreams.isNotEmpty) {
            audioStreams.sort((a, b) => (b["bandwidth"] ?? 0).compareTo(a["bandwidth"] ?? 0));
            audioUrl = audioStreams.first["baseUrl"].toString();
          }
          return {
            "url": bestVideo["baseUrl"].toString(),
            "audioUrl": audioUrl,
            "qn": int.tryParse(bestVideo["id"]?.toString() ?? "") ?? 0,
            "bitRate": bestVideo["bandwidth"],
            "headers": header,
            "native": false,
          };
        }
      }
    } catch (e) {
      CoreLog.error("[B站回放] 选集 DASH 异常: $e");
    }

    try {
      var mp4 = await HttpClient.instance.getJson(
        "https://api.bilibili.com/x/player/playurl",
        queryParameters: {
          "bvid": videoId,
          "cid": cid,
          "fnval": 1,
          "qn": 80,
        },
        header: header,
      );
      var durls = mp4["data"]?["durl"] as List?;
      if (durls != null && durls.isNotEmpty) {
        return {
          "url": durls[0]["url"].toString(),
          "audioUrl": "",
          "qn": int.tryParse(mp4["data"]["quality"]?.toString() ?? "") ?? 0,
          "bitRate": 0,
          "headers": header,
          "native": true,
        };
      }
    } catch (e) {
      CoreLog.error("[B站回放] 选集 MP4 异常: $e");
    }
    return null;
  }

  /// 兼容旧调用：只要地址
  Future<String> getReplayUrlByCid(String videoId, String cid) async {
    var stream = await getReplayStreamByCid(videoId, cid);
    return stream?["url"]?.toString() ?? "";
  }

  @override
  Future<List<LivePlayQuality>> getReplayQualities({required String videoId}) async {
    try {
      var header = await _getVodHeader();
      var pagelist = await HttpClient.instance.getJson(
        "https://api.bilibili.com/x/player/pagelist",
        queryParameters: {"bvid": videoId},
        header: header,
      );
      if (pagelist["code"] != 0 || (pagelist["data"] as List).isEmpty) {
        CoreLog.error("[B站回放] 获取 cid 失败");
        return [];
      }

      List<dynamic> allPages = pagelist["data"] as List;
      List<Map<String, dynamic>> vodPages = [];
      for (var p in allPages) {
        vodPages.add({"cid": p["cid"].toString(), "title": (p["part"] ?? "第 ${vodPages.length + 1} 集").toString()});
      }

      var cid = pagelist["data"][0]["cid"];

      List<LivePlayQuality> qualities = [];
      int nativeQn = 0;

      // 1. 原生 MP4：fnval=1 的 durl 是音视频一体的单文件。
      //    以账号 cookie 请求时 qn=80 会真给 1080P，播放侧不需要再拼外挂音轨。
      try {
        var mp4 = await HttpClient.instance.getJson(
          "https://api.bilibili.com/x/player/playurl",
          queryParameters: {"bvid": videoId, "cid": cid, "fnval": 1, "qn": 80},
          header: header,
        );
        if (mp4["code"] == 0) {
          var durls = mp4["data"]?["durl"] as List?;
          if (durls != null && durls.isNotEmpty) {
            nativeQn = int.tryParse(mp4["data"]["quality"]?.toString() ?? "") ?? 0;
            qualities.add(LivePlayQuality(
              // 档位名只给画质本身："(MP4)/(DASH)" 是容器/取流方式，
              // 用户选的是清晰度，不该让两个技术名词出现在清晰度列表里
              quality: replayQualityName(nativeQn),
              data: {
                "url": durls[0]["url"].toString(),
                "bitRate": 0,
                "pages": vodPages,
                "bvid": videoId,
                "qn": nativeQn,
                "native": true,
                "headers": header,
              },
            ));
          }
        } else {
          CoreLog.d("[B站回放] 原生 MP4 未下发 | code=${mp4["code"]}");
        }
      } catch (e) {
        CoreLog.error("[B站回放] 原生 MP4 请求异常: $e");
      }

      // 2. DASH：1080P+ / 4K / HDR 只有 DASH 有，音视频天生分轨，
      //    播放侧用外挂音轨拼。只有确实高于原生 MP4 档位时才追加，
      //    否则会出现两个同名档位。
      try {
        var dashRes = await HttpClient.instance.getJson(
          "https://api.bilibili.com/x/player/playurl",
          queryParameters: {"bvid": videoId, "cid": cid, "fnval": 4048, "qn": 120},
          header: header,
        );
        var dash = dashRes["data"]?["dash"];
        if (dash != null) {
          var videoStreams = dash["video"] as List;
          var audioStreams = (dash["audio"] ?? []) as List;
          if (videoStreams.isNotEmpty) {
            videoStreams.sort((a, b) => (b["bandwidth"] ?? 0).compareTo(a["bandwidth"] ?? 0));
            var bestVideo = videoStreams.first;
            var dashQn = int.tryParse(bestVideo["id"]?.toString() ?? "") ?? 0;
            if (dashQn > nativeQn) {
              String audioUrl = "";
              if (audioStreams.isNotEmpty) {
                audioStreams.sort((a, b) => (b["bandwidth"] ?? 0).compareTo(a["bandwidth"] ?? 0));
                audioUrl = audioStreams.first["baseUrl"].toString();
              }
              qualities.add(LivePlayQuality(
                quality: replayQualityName(dashQn),
                data: {
                  "url": bestVideo["baseUrl"].toString(),
                  "audioUrl": audioUrl,
                  "bitRate": bestVideo["bandwidth"],
                  "pages": vodPages,
                  "bvid": videoId,
                  "qn": dashQn,
                  // DASH 是音视频两条独立链接，播放侧要靠这两个头才能拉到 m4s
                  "headers": header,
                },
              ));
            }
          }
        }
      } catch (e) {
        CoreLog.error("[B站回放] DASH 请求异常: $e");
      }

      CoreLog.d("[B站回放] 解析到 ${qualities.length} 个播放地址 | 原生档 qn=$nativeQn");
      return qualities;
    } catch (e) {
      CoreLog.error("[B站回放] 获取播放流异常: $e");
      return [];
    }
  }

}
