import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:simple_live_app/app/controller/base_controller.dart';
import 'package:simple_live_app/widgets/page_grid_view.dart';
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

/// 网格页同 PageListView：首刷改为「首帧后主动 callRefresh」，确认首刷仍会发生。
void main() {
  testWidgets('网格 firstRefresh=true 时首帧后仍会自动拉一次第一页', (tester) async {
    final controller = _FakePageController();
    await tester.pumpWidget(GetMaterialApp(
      home: Scaffold(
        body: PageGridView(
          pageController: controller,
          firstRefresh: true,
          crossAxisCount: 2,
          itemBuilder: (context, index) => const SizedBox(height: 40),
        ),
      ),
    ));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(controller.requestedPages, [1]);

    controller.complete(1, [
      LiveRoomItem(roomId: "1", title: "a", cover: "", userName: "u"),
    ]);
    await tester.pump(const Duration(milliseconds: 100));
    expect(controller.list.length, 1);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
}
