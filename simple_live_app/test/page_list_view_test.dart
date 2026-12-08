import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:simple_live_app/app/controller/base_controller.dart';
import 'package:simple_live_app/widgets/page_list_view.dart';
import 'package:simple_live_core/simple_live_core.dart';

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
    _pending.remove(page)?.complete(items);
  }
}

Widget _wrap(Widget child) {
  return GetMaterialApp(
    home: Scaffold(body: child),
  );
}

/// 首次刷新回归：从 EasyRefresh 的 `firstRefresh: true` 改为「首帧后主动
/// callRefresh」，必须确认首刷仍然真的发生（否则页面会一直空白）。
void main() {
  testWidgets('firstRefresh=true 时首帧后仍会自动拉一次第一页', (tester) async {
    final controller = _FakePageController();
    await tester.pumpWidget(_wrap(
      PageListView(
        pageController: controller,
        firstRefresh: true,
        itemBuilder: (context, index) => const SizedBox(height: 40),
      ),
    ));
    // 首帧的 post-frame 回调触发 callRefresh，再走完下拉动画
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));

    expect(controller.requestedPages, [1], reason: '首次进入必须自动请求第 1 页');

    controller.complete(1, [
      LiveRoomItem(roomId: "1", title: "a", cover: "", userName: "u"),
      LiveRoomItem(roomId: "2", title: "b", cover: "", userName: "u"),
    ]);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 600));

    expect(controller.list.length, 2);
    // 完成动画期间不应再重复发起首刷；两条撑不满一屏，允许自动补第 2 页
    expect(controller.requestedPages.where((p) => p == 1).length, 1);
    expect(controller.requestedPages, [1, 2]);

    // 卸载页面并推进时钟，让 EasyRefresh 的完成动画定时器收尾
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('站点声明没有下一页时，撑不满一屏也不再补页', (tester) async {
    final controller = _FakePageController();
    await tester.pumpWidget(_wrap(
      PageListView(
        pageController: controller,
        firstRefresh: true,
        itemBuilder: (context, index) => const SizedBox(height: 40),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));

    // 单页列表（观看记录、关注用户）自己把 lastPageHasMore 设成 false
    controller.lastPageHasMore = false;
    controller.complete(1, [
      LiveRoomItem(roomId: "1", title: "a", cover: "", userName: "u"),
    ]);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 600));

    expect(controller.list.length, 1);
    expect(controller.requestedPages, [1], reason: '没有下一页时不该白请求第 2 页');

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('firstRefresh=false 时不自动请求，交给调用方', (tester) async {
    final controller = _FakePageController();
    await tester.pumpWidget(_wrap(
      PageListView(
        pageController: controller,
        itemBuilder: (context, index) => const SizedBox(height: 40),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));

    expect(controller.requestedPages, isEmpty);
  });
}
