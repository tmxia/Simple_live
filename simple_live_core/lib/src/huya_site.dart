import 'dart:convert';
import 'dart:math';

import 'package:simple_live_core/simple_live_core.dart';
import 'package:simple_live_core/src/common/http_client.dart';
import 'package:crypto/crypto.dart';
import 'package:simple_live_core/src/model/tars/get_cdn_token_ex_req.dart';
import 'package:simple_live_core/src/model/tars/get_cdn_token_ex_resp.dart';
import 'package:simple_live_core/src/model/tars/huya_user_id.dart';
import 'package:tars_dart/tars/net/base_tars_http.dart';

class HuyaSite implements LiveSite {
  static const baseUrl = "https://m.huya.com/";
  final String kUserAgent =
      "Mozilla/5.0 (Linux; Android 11; Pixel 5) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/90.0.4430.91 Mobile Safari/537.36 Edg/117.0.0.0";

  static const String HYSDK_UA =
      "HYSDK(Windows, 30000002)_APP(pc_exe&7060000&official)_SDK(trans&2.32.3.5646)";

  static Map<String, String> requestHeaders = {
    'Origin': baseUrl,
    'Referer': baseUrl,
    'User-Agent': HYSDK_UA,
  };

  /// 登录后的 Cookie（网页/扫码登录同步而来，为空时以游客身份请求）
  String _cookie = "";
  String get cookie => _cookie;
  set cookie(String value) {
    _cookie = value;
    requestHeaders.remove("Cookie");
    if (value.isNotEmpty) {
      requestHeaders["Cookie"] = value;
      // BaseTarsHttp 构造时把 headers 复制进了 dio.options，
      // 只改 requestHeaders 不会生效——这正是“登录了但权限没生效”的原因。
      tupClient.dio.options.headers["Cookie"] = value;
    } else {
      tupClient.dio.options.headers.remove("Cookie");
    }
  }

  final BaseTarsHttp tupClient =
      BaseTarsHttp("https://wup.huya.com", "liveui", headers: requestHeaders);

  String? playUserAgent;
  @override
  String id = "huya";

  @override
  String name = "虎牙直播";

  @override
  LiveDanmaku getDanmaku() => HuyaDanmaku();

  @override
  Future<List<LiveCategory>> getCategores() async {
    List<LiveCategory> categories = [
      LiveCategory(id: "1", name: "网游", children: []),
      LiveCategory(id: "2", name: "单机", children: []),
      LiveCategory(id: "8", name: "娱乐", children: []),
      LiveCategory(id: "3", name: "手游", children: []),
    ];

    for (var item in categories) {
      var items = await getSubCategores(item.id);
      item.children.addAll(items);
    }
    return categories;
  }

  Future<List<LiveSubCategory>> getSubCategores(String id) async {
    var result = await HttpClient.instance.getJson(
      "https://live.cdn.huya.com/liveconfig/game/bussLive",
      queryParameters: {
        "bussType": id,
      },
    );

    List<LiveSubCategory> subs = [];
    for (var item in result["data"]) {
      var gid = "";

      if (item["gid"] is Map) {
        gid = item["gid"]["value"].toString().split(",").first;
      } else if (item["gid"] is double) {
        gid = item["gid"].toInt().toString();
      } else if (item["gid"] is int) {
        gid = item["gid"].toString();
      } else {
        gid = item["gid"].toString();
      }

      var subCategory = LiveSubCategory(
        id: gid,
        name: item["gameFullName"].toString(),
        parentId: id,
        pic: "https://huyaimg.msstatic.com/cdnimage/game/$gid-MS.jpg",
      );
      subs.add(subCategory);
    }

    return subs;
  }

  @override
  Future<LiveCategoryResult> getCategoryRooms(LiveSubCategory category,
      {int page = 1}) async {
    var resultText = await HttpClient.instance.getJson(
      "https://www.huya.com/cache.php",
      queryParameters: {
        "m": "LiveList",
        "do": "getLiveListByPage",
        "tagAll": 0,
        "gameId": category.id,
        "page": page
      },
    );
    var result = json.decode(resultText);
    var items = <LiveRoomItem>[];
    for (var item in result["data"]["datas"]) {
      var cover = item["screenshot"].toString();
      if (!cover.contains("?")) {
        cover += "?x-oss-process=style/w338_h190&";
      }
      var title = item["introduction"]?.toString() ?? "";
      if (title.isEmpty) {
        title = item["roomName"]?.toString() ?? "";
      }

      var roomItem = LiveRoomItem(
        roomId: item["profileRoom"].toString(),
        title: title,
        cover: cover,
        userName: item["nick"].toString(),
        online: int.tryParse(item["totalCount"].toString()) ?? 0,
      );
      items.add(roomItem);
    }
    var hasMore = result["data"]["page"] < result["data"]["totalPage"];
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<List<LivePlayQuality>> getPlayQualites(
      {required LiveRoomDetail detail}) {
    List<LivePlayQuality> qualities = <LivePlayQuality>[];
    var urlData = detail.data as HuyaUrlDataModel;
    if (urlData.bitRates.isEmpty) {
      // 接口没给码率表时（多见于刚开播/已离线），只有「原画」是虎牙必然支持的
      // 拉流语义（bitRate=0 不加 ratio 参数），不再硬造「高清 2000」这种未必存在的档
      urlData.bitRates = [
        HuyaBitRateModel(name: "原画", bitRate: 0),
      ];
    }

    // H.265 档直接不出现：这类档是「老式 FLV 里塞裸 HEVC NAL」
    // （codecId=12 且 exHeader=0，没有 hvcC 配置记录），ffmpeg 的 flv
    // 解析器只认 Enhanced FLV，实测拉 5.3MB 仍判 codec_name=unknown、
    // width/height 全是 0——换解码器、换线路都出不了画面。留在档位表里
    // 只会让人点进去转圈。整张表都是 H.265（极少见）时不能不剔，否则一档不剩。
    var available =
        urlData.bitRates.where((item) => item.codecType != 1).toList();
    if (available.isEmpty) {
      available = urlData.bitRates;
    }
    for (var item in available) {
      qualities.add(LivePlayQuality(
        data: {
          "urls": urlData.lines,
          "bitRate": item.bitRate,
          "codecType": item.codecType,
        },
        quality: item.name,
      ));
    }

    return Future.value(qualities);
  }

  Future<String> getHuYaUA() async {
    if (playUserAgent != null) {
      return playUserAgent!;
    }
    try {
      var result = await HttpClient.instance.getJson(
        "https://github.iill.moe/xiaoyaocz/dart_simple_live/master/assets/play_config.json",
        queryParameters: {
          "ts": DateTime.now().millisecondsSinceEpoch,
        },
      );
      playUserAgent = json.decode(result)['huya']['user_agent'];
    } catch (e) {
      CoreLog.error(e);
    }
    return playUserAgent ?? HYSDK_UA;
  }

  @override
  Future<LivePlayUrl> getPlayUrls(
      {required LiveRoomDetail detail,
      required LivePlayQuality quality}) async {
    var ls = <String>[];
    final codecType =
        int.tryParse(quality.data["codecType"]?.toString() ?? "") ?? 0;
    for (var element in quality.data["urls"]) {
      var line = element as HuyaLineModel;
      var url = '';
      try {
        url = await getPlayUrl(line, quality.data["bitRate"],
            codecType: codecType);
      } catch (e) {
        CoreLog.error(e);
      }
      if (url.isNotEmpty && !ls.contains(url)) {
        ls.add(url);
      }
    }
    if (ls.isEmpty) {
      throw Exception("虎牙所有线路的播放地址获取失败，请稍后重试");
    }
    return LivePlayUrl(
      urls: ls,
      headers: {
        "user-agent": HYSDK_UA,
        if (_cookie.isNotEmpty) "Cookie": _cookie,
      },
    );
  }

  Future<String> getPlayUrl(HuyaLineModel line, int bitRate,
      {int codecType = 0}) async {
    var antiCode = await getCndTokenInfoEx(line.streamName);
    antiCode = buildAntiCode(line.streamName, line.presenterUid, antiCode);
    // H.265 档位必须传 codec=265，否则服务端按 H.264 找流，直接拉不动
    final codec = codecType == 1 ? "265" : "264";
    var url = '${line.line}/${line.streamName}.flv?${antiCode}&codec=$codec';
    if (bitRate > 0) {
      url += "&ratio=$bitRate";
    }
    return url;
  }

  String buildAntiCode(String stream, int presenterUid, String antiCode) {
    var mapAnti = Uri(query: antiCode).queryParametersAll;
    if (!mapAnti.containsKey("fm")) {
      return antiCode;
    }

    var ctype = mapAnti["ctype"]?.first ?? "huya_pc_exe";
    var platformId = int.tryParse(mapAnti["t"]?.first ?? "0");

    bool isWap = platformId == 103;
    // seqid 里的毫秒时间和 wsTime 是同一次签发里的一对，服务端会比对。
    // 设备时钟漂了，两者就对不上（表现为取流 403 / 播放中忽然被掐断），
    // 所以按虎牙那边的钟算。
    var clacStartTime =
        ServerClock.now("www.huya.com").millisecondsSinceEpoch;

    var seqId = presenterUid + clacStartTime;
    final secretHash =
        md5.convert(utf8.encode('$seqId|$ctype|$platformId')).toString();

    final convertUid = rotl64(presenterUid);
    final calcUid = isWap ? presenterUid : convertUid;
    final fm = Uri.decodeComponent(mapAnti['fm']!.first);
    final secretPrefix = utf8.decode(base64.decode(fm)).split('_').first;
    var wsTime = mapAnti['wsTime']!.first;
    final secretStr =
        '${secretPrefix}_${calcUid}_${stream}_${secretHash}_$wsTime';

    final wsSecret = md5.convert(utf8.encode(secretStr)).toString();

    final rnd = Random();
    final ct =
        ((int.parse(wsTime, radix: 16) + rnd.nextDouble()) * 1000).toInt();
    final uuid = (((ct % 1e10) + rnd.nextDouble()) * 1e3 % 0xffffffff)
        .toInt()
        .toString();
    final Map<String, dynamic> antiCodeRes = {
      'wsSecret': wsSecret,
      'wsTime': wsTime,
      'seqid': seqId,
      'ctype': ctype,
      'ver': '1',
      'fs': mapAnti['fs']!.first,
      'fm': Uri.encodeComponent(mapAnti['fm']!.first),
      't': platformId,
    };
    if (isWap) {
      antiCodeRes.addAll({
        'uid': presenterUid,
        'uuid': uuid,
      });
    } else {
      antiCodeRes['u'] = convertUid;
    }

    return antiCodeRes.entries.map((e) => '${e.key}=${e.value}').join('&');
  }

  static String _requestHuyaUA() {
    const platforms = [
      (name: 'adr', version: '13.1.0', hasApiLevel: true),
      (name: 'ios', version: '13.1.0', hasApiLevel: false),
      (name: 'huya_nftv', version: '2.6.10', hasApiLevel: true),
      (name: 'pc_exe', version: '7000000', hasApiLevel: false),
    ];
    var platform = platforms[Random().nextInt(platforms.length)];
    var version = platform.version;
    if (platform.name == 'adr' || platform.name == 'huya_nftv') {
      version = '$version.${Random().nextInt(2000) + 3000}';
    }
    var ua = '${platform.name}&$version&official';
    if (platform.hasApiLevel) {
      ua = '$ua&${Random().nextInt(9) + 28}';
    }
    return ua;
  }

  Future<String> getCndTokenInfoEx(String stream) async {
    var func = "getCdnTokenInfoEx";
    var tid = HuyaUserId();
    tid.sHuYaUA = _requestHuyaUA();
    var tReq = GetCdnTokenExReq();
    tReq.tId = tid;
    tReq.sStreamName = stream;
    var resp = await tupClient.tupRequest(func, tReq, GetCdnTokenExResp());
    return resp.sFlvToken;
  }

  @override
  Future<LiveCategoryResult> getRecommendRooms({int page = 1}) async {
    var resultText = await HttpClient.instance.getJson(
      "https://www.huya.com/cache.php",
      queryParameters: {
        "m": "LiveList",
        "do": "getLiveListByPage",
        "tagAll": 0,
        "page": page
      },
    );
    var result = json.decode(resultText);
    var items = <LiveRoomItem>[];
    for (var item in result["data"]["datas"]) {
      var cover = item["screenshot"].toString();
      if (!cover.contains("?")) {
        cover += "?x-oss-process=style/w338_h190&";
      }
      var title = item["introduction"]?.toString() ?? "";
      if (title.isEmpty) {
        title = item["roomName"]?.toString() ?? "";
      }

      var roomItem = LiveRoomItem(
        roomId: item["profileRoom"].toString(),
        title: title,
        cover: cover,
        userName: item["nick"].toString(),
        online: int.tryParse(item["totalCount"].toString()) ?? 0,
      );
      items.add(roomItem);
    }
    var hasMore = result["data"]["page"] < result["data"]["totalPage"];
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<LiveRoomDetail> getRoomDetail({required String roomId}) async {
    var roomInfo = await _getRoomInfo(roomId);
    var tLiveInfo = roomInfo["roomInfo"]["tLiveInfo"];
    var tProfileInfo = roomInfo["roomInfo"]["tProfileInfo"];

    var title = tLiveInfo["sIntroduction"]?.toString() ?? "";
    if (title.isEmpty) {
      title = tLiveInfo["sRoomName"]?.toString() ?? "";
    }
    var huyaLines = <HuyaLineModel>[];
    var huyaBiterates = <HuyaBitRateModel>[];
    var lines = tLiveInfo["tLiveStreamInfo"]["vStreamInfo"]["value"];
    for (var item in lines) {
      if ((item["sFlvUrl"]?.toString() ?? "").isNotEmpty) {
        huyaLines.add(HuyaLineModel(
          line: item["sFlvUrl"].toString(),
          lineType: HuyaLineType.flv,
          flvAntiCode: item["sFlvAntiCode"].toString(),
          hlsAntiCode: item["sHlsAntiCode"].toString(),
          streamName: item["sStreamName"].toString(),
          cdnType: item["sCdnType"].toString(),
          presenterUid: roomInfo["topSid"] ?? 0,
        ));
      }
    }

    var biterates = tLiveInfo["tLiveStreamInfo"]["vBitRateInfo"]["value"];
    for (var item in biterates) {
      var rawName = item["sDisplayName"]?.toString() ?? "";
      // HDR 档要走 hevc/hdr 通道，普通 flv 拉流拿不到，保持剔除；
      // 4K 是虎牙 VIP 专属档，非 VIP 账号去拉会被边缘节点 403 / 限速，
      // 解析阶段就剔掉，否则用户选中它只会看到一直转圈。
      var upperName = rawName.toUpperCase();
      if (upperName.contains("HDR") || upperName.contains("4K")) {
        continue;
      }
      var bitRate =
          item["iBitRate"] is num ? (item["iBitRate"] as num).toInt() : 0;
      // 虎牙把「原画」这一档的 sDisplayName 也写成了码率名（蓝光8M/蓝光6M…），
      // 只有 iBitRate=0 才是原画语义（取流时不带 ratio 参数）；照抄名字会出现
      // 两个同名档位（例如 6000 与 0 都叫「蓝光6M」），观感上就是重复档。
      var name = bitRate == 0 ? "原画" : rawName;
      if (name.isEmpty) {
        continue;
      }
      if (huyaBiterates.any((e) => e.name == name)) {
        continue;
      }
      huyaBiterates.add(HuyaBitRateModel(
        bitRate: bitRate,
        name: name,
        codecType: int.tryParse(item["iCodecType"]?.toString() ?? "") ?? 0,
      ));
    }
    // 剔完之后一档不剩（房间只开了 4K/HDR），退回不过滤，至少留下一个能选的档
    if (huyaBiterates.isEmpty) {
      for (var item in biterates) {
        var rawName = item["sDisplayName"]?.toString() ?? "";
        var bitRate =
            item["iBitRate"] is num ? (item["iBitRate"] as num).toInt() : 0;
        var name = bitRate == 0 ? "原画" : rawName;
        if (name.isEmpty || huyaBiterates.any((e) => e.name == name)) {
          continue;
        }
        huyaBiterates.add(HuyaBitRateModel(
          bitRate: bitRate,
          name: name,
          codecType: int.tryParse(item["iCodecType"]?.toString() ?? "") ?? 0,
        ));
      }
    }

    var topSid = roomInfo["topSid"];
    var subSid = roomInfo["subSid"];

    return LiveRoomDetail(
      cover: tLiveInfo["sScreenshot"].toString(),
      online: tLiveInfo["lTotalCount"],
      roomId: tLiveInfo["lProfileRoom"].toString(),
      title: title,
      userName: tProfileInfo["sNick"].toString(),
      userAvatar: tProfileInfo["sAvatar180"].toString(),
      introduction: tLiveInfo["sIntroduction"].toString(),
      notice: roomInfo["welcomeText"].toString(),
      status: roomInfo["roomInfo"]["eLiveStatus"] == 2,
      data: HuyaUrlDataModel(
        url: "https:${utf8.decode(base64.decode(roomInfo["roomProfile"]["liveLineUrl"].toString()))}",
        lines: huyaLines,
        bitRates: huyaBiterates,
        uid: getUid(t: 13, e: 10),
      ),
      danmakuData: HuyaDanmakuArgs(
        ayyuid: tLiveInfo["lYyid"] ?? 0,
        topSid: topSid ?? 0,
        subSid: subSid ?? 0,
      ),
      showTime: tLiveInfo["iStartTime"]?.toString(),
      url: "https://www.huya.com/$roomId",
    );
  }

  Future<Map> _getRoomInfo(String roomId) async {
    var resultText = await HttpClient.instance.getText(
      "https://m.huya.com/$roomId",
      queryParameters: {},
      header: {
        "user-agent": kUserAgent,
      },
    );
    var text = RegExp(r"window\.HNF_GLOBAL_INIT.=.\{[\s\S]*?\}[\s\S]*?</script>", multiLine: false)
        .firstMatch(resultText)
        ?.group(0);
    var jsonText = text!
        .replaceAll(RegExp(r"window\.HNF_GLOBAL_INIT.=."), '')
        .replaceAll("</script>", "")
        .replaceAllMapped(RegExp(r'function.*?\(.*?\).\{[\s\S]*?\}'), (match) {
      return '""';
    });

    var jsonObj = json.decode(jsonText);
    var topSid = int.tryParse(
        RegExp(r'lChannelId":([0-9]+)').firstMatch(resultText)?.group(1) ?? "0");
    var subSid = int.tryParse(
        RegExp(r'lSubChannelId":([0-9]+)').firstMatch(resultText)?.group(1) ?? "0");
    jsonObj["topSid"] = topSid;
    jsonObj["subSid"] = subSid;
    return jsonObj;
  }

  @override
  Future<LiveSearchRoomResult> searchRooms(String keyword, {int page = 1}) async {
    var resultText = await HttpClient.instance.getJson(
      "https://search.cdn.huya.com/",
      queryParameters: {
        "m": "Search",
        "do": "getSearchContent",
        "q": keyword,
        "uid": 0,
        "v": 4,
        "typ": -5,
        "livestate": 0,
        "rows": 20,
        "start": (page - 1) * 20,
      },
      header: {
        "User-Agent": HYSDK_UA,
        if (_cookie.isNotEmpty) "Cookie": _cookie,
      },
    );
    var result = json.decode(resultText);
    var items = <LiveRoomItem>[];
    for (var item in result["response"]["3"]["docs"]) {
      var cover = item["game_screenshot"].toString();
      if (!cover.contains("?")) {
        cover += "?x-oss-process=style/w338_h190&";
      }
      var title = item["game_introduction"]?.toString() ?? "";
      if (title.isEmpty) {
        title = item["game_roomName"]?.toString() ?? "";
      }

      var roomItem = LiveRoomItem(
        roomId: item["room_id"].toString(),
        title: title,
        cover: cover,
        userName: item["game_nick"].toString(),
        online: int.tryParse(item["game_total_count"].toString()) ?? 0,
      );
      items.add(roomItem);
    }
    var hasMore = result["response"]["3"]["numFound"] > (page * 20);
    return LiveSearchRoomResult(hasMore: hasMore, items: items);
  }

  @override
  Future<LiveSearchAnchorResult> searchAnchors(String keyword, {int page = 1}) async {
    var resultText = await HttpClient.instance.getJson(
      "https://search.cdn.huya.com/",
      queryParameters: {
        "m": "Search",
        "do": "getSearchContent",
        "q": keyword,
        "uid": 0,
        "v": 1,
        "typ": -5,
        "livestate": 0,
        "rows": 20,
        "start": (page - 1) * 20,
      },
    );
    var result = json.decode(resultText);
    var items = <LiveAnchorItem>[];
    for (var item in result["response"]["1"]["docs"]) {
      var anchorItem = LiveAnchorItem(
        roomId: item["room_id"].toString(),
        avatar: item["game_avatarUrl180"].toString(),
        userName: item["game_nick"].toString(),
        liveStatus: item["gameLiveOn"],
      );
      items.add(anchorItem);
    }
    var hasMore = result["response"]["1"]["numFound"] > (page * 20);
    return LiveSearchAnchorResult(hasMore: hasMore, items: items);
  }

  @override
  Future<bool> getLiveStatus({required String roomId}) async {
    var roomInfo = await _getRoomInfo(roomId);
    return roomInfo["roomInfo"]["eLiveStatus"] == 2;
  }

  Future<String> getAnonymousUid() async {
    var result = await HttpClient.instance.postJson(
      "https://udblgn.huya.com/web/anonymousLogin",
      data: {
        "appId": 5002,
        "byPass": 3,
        "context": "",
        "version": "2.4",
        "data": {}
      },
      header: {
        "user-agent": kUserAgent,
      },
    );
    return result["data"]["uid"].toString();
  }

  int rotl64(int t) {
    final low = t & 0xFFFFFFFF;
    final rotatedLow = ((low << 8) | (low >> 24)) & 0xFFFFFFFF;
    final high = t & ~0xFFFFFFFF;
    return high | rotatedLow;
  }

  String getUUid() {
    var currentTime = DateTime.now().millisecondsSinceEpoch;
    var randomValue = Random().nextInt(4294967295);
    var result = (currentTime % 10000000000 * 1000 + randomValue) % 4294967295;
    return result.toString();
  }

  String getUid({int? t, int? e}) {
    var n = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".split("");
    var o = List.filled(36, '');
    if (t != null) {
      for (var i = 0; i < t; i++) {
        o[i] = n[Random().nextInt(e ?? n.length)];
      }
    } else {
      o[8] = o[13] = o[18] = o[23] = "-";
      o[14] = "4";
      for (var i = 0; i < 36; i++) {
        if (o[i].isEmpty) {
          var r = Random().nextInt(16);
          o[i] = n[19 == i ? 3 & r | 8 : r];
        }
      }
    }
    return o.join("");
  }

  String processAnticode(String anticode, String uid, String streamname) {
    var query = Uri.splitQueryString(anticode);

    query["t"] = "103";
    query["ctype"] = "tars_mobile";

    final wsTime = (DateTime.now().millisecondsSinceEpoch ~/ 1000 + 21600).toRadixString(16);
    final seqId = (DateTime.now().millisecondsSinceEpoch + int.parse(uid)).toString();

    final fm = utf8.decode(base64.decode(Uri.decodeComponent(query['fm']!)));
    final wsSecretPrefix = fm.split('_').first;
    final wsSecretHash = md5.convert(utf8.encode('$seqId|${query["ctype"]}|${query["t"]}')).toString();
    final wsSecret = md5.convert(utf8.encode('${wsSecretPrefix}_${uid}_${streamname}_${wsSecretHash}_$wsTime')).toString();

    return Uri(queryParameters: {
      "wsSecret": wsSecret,
      "wsTime": wsTime,
      "seqid": seqId,
      "ctype": query["ctype"]!,
      "ver": "1",
      "fs": query["fs"]!,
      "dMod": "mseh-0",
      "sdkPcdn": "1_1",
      "uid": uid,
      "uuid": getUUid(),
      "t": query["t"]!,
      "sv": "202411221719",
      "sdk_sid": "1732862566708",
      "a_block": "0"
    }).query;
  }

  @override
  Future<List<LiveSuperChatMessage>> getSuperChatMessage({required String roomId}) {
    return Future.value([]);
  }

  // 虎牙回放相关接口
  @override
  Future<LiveReplayResult> getReplays({required String roomId, int page = 1}) async {
    try {
      var profileText = await HttpClient.instance.getText(
        "https://mp.huya.com/cache.php",
        queryParameters: {"m": "Live", "do": "profileRoom", "roomid": roomId, "showSecret": "1"},
        header: {"user-agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36", "referer": "https://www.huya.com/"},
      );
      var profileInfo = json.decode(profileText);
      var uid = profileInfo["data"]?["profileInfo"]?["uid"]?.toString();
      if (uid == null || uid.isEmpty) return LiveReplayResult(items: [], hasMore: false);

      var response = await HttpClient.instance.getText(
        "https://www.huya.com/video/u/$uid",
        queryParameters: {"tabName": "live", "pageIndex": page.toString()},
        header: {"referer": "https://www.huya.com/", "user-agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36"},
      );

      var assignment = RegExp(r'window\.HNF_GLOBAL_INIT\s*=').firstMatch(response);
      if (assignment == null) return LiveReplayResult(items: [], hasMore: false);
      
      var key = RegExp(r'"userPageLiveRecordVideoRsp"\s*:\s*').firstMatch(response.substring(assignment.end));
      if (key == null) return LiveReplayResult(items: [], hasMore: false);

      var startBrace = response.indexOf("{", assignment.end + key.end);
      if (startBrace == -1) return LiveReplayResult(items: [], hasMore: false);

      var depth = 0;
      var quote = '';
      var escape = false;
      var endBrace = -1;

      for (var i = startBrace; i < response.length; i++) {
        var c = response[i];
        if (quote.isNotEmpty) {
          if (escape) escape = false;
          else if (c == r'\') escape = true;
          else if (c == quote) quote = '';
        } else if (c == '"' || c == "'") quote = c;
        else if (c == '{') depth++;
        else if (c == '}') {
          depth--;
          if (depth == 0) { endBrace = i; break; }
        }
      }

      if (endBrace == -1) return LiveReplayResult(items: [], hasMore: false);

      var jsonStr = response.substring(startBrace, endBrace + 1);
      jsonStr = jsonStr.replaceAllMapped(
        RegExp(r'"_(?:proto|write|read)"\s*:\s*function\s*\([^)]{0,128}\)\s*\{[^{}]{0,1024}\}'), 
        (m) => '"_proto":null'
      );

      var data = json.decode(jsonStr);
      var rows = data["videoDataList"]?["value"];
      if (rows is! List) return LiveReplayResult(items: [], hasMore: false);

      List<LiveReplayItem> items = [];
      for (var row in rows) {
        if (row is! Map || row["videoData"] is! Map) continue;
        var videoData = row["videoData"];
        var covers = videoData["covers"];
        items.add(LiveReplayItem(
          id: videoData["vid"].toString(),
          title: videoData["videoTitle"].toString(),
          cover: covers != null ? (covers["cover320"] ?? covers["cover"] ?? "").toString() : "",
          author: videoData["userInfo"]?["userNick"] ?? "虎牙主播",
          duration: videoData["duration"].toString(),
          date: row["date"] ?? "",
        ));
      }
      return LiveReplayResult(items: items, hasMore: items.isNotEmpty);
    } catch (e) {
      CoreLog.error(e);
      return LiveReplayResult(items: [], hasMore: false);
    }
  }

  @override
    Future<List<LivePlayQuality>> getReplayQualities({required String videoId}) async {
    try {
      CoreLog.d("[回放] 虎牙请求播放流 | videoId: $videoId");
      var response = await HttpClient.instance.getText(
        "https://liveapi.huya.com/moment/getMomentContent",
        queryParameters: {"videoId": videoId},
        header: {"user-agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36", "referer": "https://www.huya.com/"},
      );

      var res = json.decode(response);
      if (res["status"] != 200 && res["status"] != 0 && res["status"] != null) {
         CoreLog.e("[回放] 虎牙接口拒绝返回 | status: ${res["status"]}", StackTrace.current);
      }

      var data = res["data"];
      if (data == null) return [];

      // 首选 definitions：虎牙回放的真实档位表在这里，每档自带独立地址与码率，
      // 例如 1080P(definition=4000) / 720P(1300) / 360P(350)，字段是
      // defName / definition / width / height / url / m3u8（没有 sDisplayName、iBitRate）。
      // 旧解析按 sDisplayName/iBitRate 取名，三条全回落成「原画/0」，TV 上等于只有一档。
      var videoInfo = data["moment"] is Map ? (data["moment"] as Map)["videoInfo"] : null;
      if (videoInfo is Map && videoInfo["definitions"] is List) {
        var items = videoInfo["definitions"] as List;
        List<LivePlayQuality> defQualities = [];
        for (var item in items) {
          if (item is! Map) continue;
          var m3u8 = item["m3u8"]?.toString() ?? "";
          var url = m3u8.isNotEmpty ? m3u8 : (item["url"]?.toString() ?? "");
          if (url.isEmpty) continue;
          var definition = int.tryParse(item["definition"]?.toString() ?? "") ?? 0;
          var height = int.tryParse(item["height"]?.toString() ?? "") ?? 0;
          var name = item["defName"]?.toString() ?? "";
          if (name.isEmpty) {
            name = height > 0 ? "${height}P" : (definition > 0 ? "${definition}K" : "原画");
          }
          defQualities.add(LivePlayQuality(
            quality: name,
            sort: definition,
            data: {
              "url": url,
              "bitRate": definition,
              "height": height,
              "width": int.tryParse(item["width"]?.toString() ?? "") ?? 0,
            },
          ));
        }
        if (defQualities.isNotEmpty) {
          // 高→低，播放器默认取第一档，其余档位供播放页切换（TV 上按设备能力降档）
          defQualities.sort((a, b) => b.sort.compareTo(a.sort));
          CoreLog.d("[回放] 虎牙 definitions 档位=${defQualities.map((e) => "${e.quality}/${e.sort}").toList()}");
          return defQualities;
        }
      }

      // 兜底：老版本接口把流放在别的节点里，递归找一遍
      List? findStreamList(dynamic obj) {
        if (obj is Map) {
          for (var key in obj.keys) {
            if (key == "vMultiStreamInfo" || key == "streams" || key == "list" || key == "definitions" || key == "videoInfo") {
              var val = obj[key];
              if (val is List && val.isNotEmpty && val[0] is Map && 
                 (val[0].containsKey("sUrl") || val[0].containsKey("sStreamName") || val[0].containsKey("url") || val[0].containsKey("sFlvUrl"))) {
                return val;
              }
            }
            var result = findStreamList(obj[key]);
            if (result != null) return result;
          }
        } else if (obj is List) {
          for (var item in obj) {
            var result = findStreamList(item);
            if (result != null) return result;
          }
        }
        return null;
      }

      var vMultiStreamInfo = findStreamList(data);

      if (vMultiStreamInfo == null) {
         CoreLog.e("[回放] 虎牙找不到任何流节点", StackTrace.current);
         return [];
      }

      List<LivePlayQuality> qualities = [];
      for (var item in vMultiStreamInfo) {
        String? url = item["sUrl"]?.toString() ?? item["url"]?.toString();
        
        if (url == null || url.isEmpty) {
          String sFlvUrl = item["sFlvUrl"]?.toString() ?? "";
          String sStreamName = item["sStreamName"]?.toString() ?? "";
          String sFlvUrlSuffix = item["sFlvUrlSuffix"]?.toString() ?? "";
          
          if (sFlvUrl.isNotEmpty && sStreamName.isNotEmpty) {
            String stream = sStreamName.endsWith(".flv") ? sStreamName : "$sStreamName.flv";
            url = "$sFlvUrl$stream$sFlvUrlSuffix";
          } else if (sStreamName.isNotEmpty) {
            url = sStreamName.startsWith("http") ? sStreamName : "https://al.flv.huya.com/src/$sStreamName.flv";
          }
        }

        if (url != null && url.isNotEmpty) {
          if (!url.startsWith("http")) {
            url = "https://al.flv.huya.com/$url";
          }
          var name = item["sDisplayName"]?.toString() ??
              item["defName"]?.toString() ??
              item["name"]?.toString() ??
              "原画";
          // 同名档位不重复塞进列表，避免 TV 上出现多条一模一样的清晰度
          if (qualities.any((e) => e.quality == name)) continue;
          var bitRate = item["iBitRate"] ?? item["definition"] ?? item["bitRate"] ?? 0;
          qualities.add(LivePlayQuality(
            quality: name,
            sort: bitRate is num ? bitRate.toInt() : 0,
            data: {"url": url, "bitRate": bitRate},
          ));
        }
      }
      
      qualities.sort((a, b) => b.sort.compareTo(a.sort));
      CoreLog.d("[回放] 虎牙解析成功 | 共 ${qualities.length} 个清晰度");
      return qualities;
    } catch (e, stack) {
      CoreLog.e("[回放] 虎牙解析异常 | $e", stack);
      return [];
    }
  }
}

class HuyaUrlDataModel {
  final String url;
  final String uid;
  List<HuyaLineModel> lines;
  List<HuyaBitRateModel> bitRates;

  HuyaUrlDataModel({
    required this.bitRates,
    required this.lines,
    required this.url,
    required this.uid,
  });

  @override
  String toString() {
    return json.encode({
      "url": url,
      "uid": uid,
      "lines": lines.map((e) => e.toString()).toList(),
      "bitRates": bitRates.map((e) => e.toString()).toList(),
    });
  }
}

enum HuyaLineType { flv, hls }

class HuyaLineModel {
  final String line;
  final String cdnType;
  final String flvAntiCode;
  final String hlsAntiCode;
  final String streamName;
  final HuyaLineType lineType;
  int bitRate;
  final int presenterUid;

  HuyaLineModel({
    required this.line,
    required this.lineType,
    required this.flvAntiCode,
    required this.hlsAntiCode,
    required this.streamName,
    required this.cdnType,
    this.bitRate = 0,
    required this.presenterUid,
  });

  @override
  String toString() {
    return json.encode({
      "line": line,
      "cdnType": cdnType,
      "flvAntiCode": flvAntiCode,
      "hlsAntiCode": hlsAntiCode,
      "streamName": streamName,
      "lineType": lineType.toString(),
      "presenterUid": presenterUid,
    });
  }
}

class HuyaBitRateModel {
  final String name;
  final int bitRate;

  /// 服务端下发的编码类型：1 表示该档位是 H.265，取流时 codec 必须传 265。
  /// 写死 264 去拉 H.265 档会拿不到流（403 或直接拉不动）。
  final int codecType;

  HuyaBitRateModel({
    required this.bitRate,
    required this.name,
    this.codecType = 0,
  });

  @override
  String toString() {
    return json.encode({
      "name": name,
      "bitRate": bitRate,
      "codecType": codecType,
    });
  }
}
