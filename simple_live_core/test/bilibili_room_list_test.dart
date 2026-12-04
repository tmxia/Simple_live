import 'package:simple_live_core/simple_live_core.dart';
import 'package:simple_live_core/src/bilibili_site.dart';
import 'package:test/test.dart';

/// B 站分区/推荐列表改用 `room/v3/area/getRoomList` 后的解析与分页回归。
///
/// 背景：旧的 `xlive/web-interface/v1/second/getList` / `getListByArea` 在部分
/// 网络环境被风控稳定拦截（code=-352、data=null），分区页和首页推荐整块拿不到
/// 数据；新接口返回 count + list，需要按 count 正确判定 hasMore，否则要么翻页
/// 提前中断，要么一直请求空页。
void main() {
  List<LiveRoomItem> roomPage(int count, {int start = 0}) {
    return List.generate(
      count,
      (i) => LiveRoomItem(
        roomId: "${start + i}",
        title: "room ${start + i}",
        cover: "",
        userName: "u",
      ),
    );
  }

  group('B 站房间列表解析', () {
    test('字段齐全时按接口字段映射，封面补 400w 后缀', () {
      var items = BiliBiliSite.parseRooms([
        {
          "roomid": 1861374457,
          "title": "我爱上班",
          "cover": "https://i0.hdslb.com/bfs/live/new_room_cover/a.jpg",
          "uname": "翊猫大王",
          "online": "478701",
        }
      ]);
      expect(items.length, 1);
      expect(items.first.roomId, "1861374457");
      expect(items.first.title, "我爱上班");
      expect(items.first.userName, "翊猫大王");
      expect(items.first.online, 478701);
      expect(items.first.cover,
          "https://i0.hdslb.com/bfs/live/new_room_cover/a.jpg@400w.jpg");
    });

    test('字段缺失 / 类型异常不抛异常，给空值兜底', () {
      var items = BiliBiliSite.parseRooms([
        {"roomid": null, "cover": null},
        {},
        "not a map",
        42,
      ]);
      // 非 Map 项直接跳过，不会让整页解析失败
      expect(items.length, 2);
      expect(items[0].roomId, "");
      expect(items[0].title, "");
      // 空封面不能拼成「@400w.jpg」
      expect(items[0].cover, "");
      expect(items[0].online, 0);
      expect(items[1].roomId, "");
    });

    test('list 不是数组时返回空列表', () {
      expect(BiliBiliSite.parseRooms(null), isEmpty);
      expect(BiliBiliSite.parseRooms({"a": 1}), isEmpty);
    });
  });

  group('B 站房间列表 hasMore', () {
    test('按 count 判定：还有下一页 / 正好最后一页', () {
      final page1 = roomPage(BiliBiliSite.kRoomListPageSize);
      // count=6921，第 1 页 30 条 → 还有
      expect(BiliBiliSite.hasMorePage(page1, {"count": 6921}, 1), isTrue);
      // count=30，第 1 页 30 条 → 已到底
      expect(BiliBiliSite.hasMorePage(page1, {"count": 30}, 1), isFalse);
      // count=45，第 2 页只有 15 条也到底
      expect(
          BiliBiliSite.hasMorePage(roomPage(15, start: 30), {"count": 45}, 2),
          isFalse);
      // count=22169，深页仍应继续
      expect(BiliBiliSite.hasMorePage(page1, {"count": 22169}, 50), isTrue);
    });

    test('空列表一律视为到底，避免触底反复请求空页', () {
      expect(BiliBiliSite.hasMorePage([], {"count": 6921}, 3), isFalse);
    });

    test('count 缺失时退回「本页是否满页」的保守判定', () {
      expect(
          BiliBiliSite.hasMorePage(
              roomPage(BiliBiliSite.kRoomListPageSize), {}, 1),
          isTrue);
      expect(BiliBiliSite.hasMorePage(roomPage(5), {}, 1), isFalse);
    });
  });
}
