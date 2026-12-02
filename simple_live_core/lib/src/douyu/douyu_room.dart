part of '../douyu_site.dart';

/// 房间信息与别名/靓号解析
extension DouyuRoomApi on DouyuSite {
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

  /// 开播时长（只用于详情页展示）。失败不影响进房。
  Future<String?> _getShowTime(String rid, String roomId) async {
    try {
      final h5RoomInfo = await HttpClient.instance.getJson(
        "https://www.douyu.com/swf_api/h5room/$rid",
        queryParameters: {},
        header: {..._requestHeaders, 'referer': 'https://www.douyu.com/$roomId'},
      );
      if (h5RoomInfo is Map) {
        final data = h5RoomInfo["data"];
        if (data is Map) {
          return data["show_time"]?.toString();
        }
      }
    } catch (_) {
      // 展示字段，拿不到就算了
    }
    return null;
  }

  Future<String> _resolveRealRoomId(String roomId) async {    try {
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
}
