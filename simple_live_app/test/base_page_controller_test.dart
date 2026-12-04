import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:simple_live_app/app/controller/base_controller.dart';
import 'package:simple_live_core/simple_live_core.dart';

/// 可控的假控制器：请求挂起，由测试决定何时返回、返回什么。
class _FakePageController extends BasePageController<LiveRoomItem> {
  final List<int> requestedPages = [];
  final Map<int, Completer<List<LiveRoomItem>>> _pending = {};

  @override
  Future<List<LiveRoomItem>> getData(int page, int pageSize) {
    requestedPages.add(page);
    final completer = Completer<List<LiveRoomItem>>();
    _pending[page] = completer;
    return completer.future;
  }

  void complete(int page, List<LiveRoomItem> items) {
    final completer = _pending.remove(page);
    if (completer == null) {
      throw StateError("第 $page 页没有在途请求");
    }
    completer.complete(items);
  }

  List<String> get ids => list.map((e) => e.roomId).toList();
}

List<LiveRoomItem> rooms(List<String> ids) {
  return ids
      .map((id) => LiveRoomItem(
            roomId: id,
            title: "t$id",
            cover: "",
            userName: "u$id",
          ))
      .toList();
}

void main() {
  group('下拉刷新不再清空列表（闪白回归）', () {
    test('刷新在途时旧列表仍在，完成后整体替换', () async {
      final controller = _FakePageController();

      final first = controller.loadData();
      controller.complete(1, rooms(["a", "b"]));
      await first;
      expect(controller.ids, ["a", "b"]);

      final refresh = controller.refreshData();
      // 关键断言：请求还没回来，列表不能被清空
      expect(controller.ids, ["a", "b"]);
      // 列表非空时也不该盖整页 loading
      expect(controller.pageLoadding.value, isFalse);

      controller.complete(1, rooms(["c"]));
      await refresh;
      expect(controller.ids, ["c"]);
    });

    test('刷新返回空页时保留旧列表，不把页面刷成空白', () async {
      final controller = _FakePageController();
      final first = controller.loadData();
      controller.complete(1, rooms(["a", "b"]));
      await first;

      final refresh = controller.refreshData();
      controller.complete(1, const []);
      await refresh;

      expect(controller.ids, ["a", "b"]);
      expect(controller.pageEmpty.value, isFalse);
      expect(controller.canLoadMore.value, isFalse);
    });

    test('空列表首次加载才显示空状态', () async {
      final controller = _FakePageController();
      final first = controller.loadData();
      controller.complete(1, const []);
      await first;

      expect(controller.list, isEmpty);
      expect(controller.pageEmpty.value, isTrue);
    });
  });

  group('刷新与加载更多的并发', () {
    test('在途的加载更多结果在刷新后作废，不会追加到新列表', () async {
      final controller = _FakePageController();
      final first = controller.loadData();
      controller.complete(1, rooms(["a", "b"]));
      await first;

      // 第 2 页在途
      final more = controller.loadData();
      expect(controller.requestedPages, [1, 2]);

      // 用户此时下拉刷新
      final refresh = controller.refreshData();
      expect(controller.requestedPages, [1, 2, 1]);

      // 旧的第 2 页结果晚到，应被丢弃
      controller.complete(2, rooms(["stale"]));
      await more;
      expect(controller.ids, ["a", "b"]);

      controller.complete(1, rooms(["fresh"]));
      await refresh;
      expect(controller.ids, ["fresh"]);
    });

    test('刷新在途时重复下拉只发一次请求', () async {
      final controller = _FakePageController();
      final first = controller.loadData();
      controller.complete(1, rooms(["a"]));
      await first;

      final r1 = controller.refreshData();
      final r2 = controller.refreshData();
      expect(controller.requestedPages, [1, 1]);
      controller.complete(1, rooms(["b"]));
      await Future.wait([r1, r2]);
      expect(controller.ids, ["b"]);
    });

    test('刷新在途时触发加载更多会被 loadding 拦住', () async {
      final controller = _FakePageController();
      final first = controller.loadData();
      controller.complete(1, rooms(["a"]));
      await first;

      final refresh = controller.refreshData();
      final more = controller.loadData();
      expect(controller.requestedPages, [1, 1]);
      controller.complete(1, rooms(["b"]));
      await Future.wait([refresh, more]);
      expect(controller.ids, ["b"]);
    });
  });

  group('分页与去重', () {
    test('加载更多按页追加，到底后 pageEmpty 不覆盖已有列表', () async {
      final controller = _FakePageController();
      final first = controller.loadData();
      controller.complete(1, rooms(["a", "b"]));
      await first;
      expect(controller.canLoadMore.value, isTrue);

      final second = controller.loadData();
      expect(controller.requestedPages.last, 2);
      controller.complete(2, rooms(["c"]));
      await second;
      expect(controller.ids, ["a", "b", "c"]);

      final third = controller.loadData();
      controller.complete(3, const []);
      await third;
      expect(controller.ids, ["a", "b", "c"]);
      expect(controller.canLoadMore.value, isFalse);
      expect(controller.pageEmpty.value, isFalse);
    });

    test('站点无视 page 参数时不会重复追加同一批数据', () async {
      final controller = _FakePageController();
      final first = controller.loadData();
      controller.complete(1, rooms(["a", "b"]));
      await first;

      final second = controller.loadData();
      controller.complete(2, rooms(["a", "b"]));
      await second;

      expect(controller.ids, ["a", "b"]);
      expect(controller.canLoadMore.value, isFalse);
    });
  });
}
