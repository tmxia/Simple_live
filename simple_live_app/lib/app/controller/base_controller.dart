import 'dart:async';

import 'package:flutter/widgets.dart';

import 'package:simple_live_app/app/log.dart';

import 'package:flutter_easyrefresh/easy_refresh.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:simple_live_core/simple_live_core.dart';

class BaseController extends GetxController {
  /// 加载中，更新页面
  var pageLoadding = false.obs;

  /// 加载中,不会更新页面
  var loadding = false;

  /// 空白页面
  var pageEmpty = false.obs;

  /// 页面错误
  var pageError = false.obs;

  /// 未登录
  var notLogin = false.obs;

  /// 错误信息
  var errorMsg = "".obs;

  /// 显示错误
  /// * [msg] 错误信息
  /// * [showPageError] 显示页面错误
  /// * 只在第一页加载错误时showPageError=true，后续页加载错误时使用Toast弹出通知
  void handleError(Object exception, {bool showPageError = false}) {
    Log.e(exception.toString(), StackTrace.current);
    var msg = exceptionToString(exception);

    if (showPageError) {
      pageError.value = true;
      errorMsg.value = msg;
    } else {
      SmartDialog.showToast(exceptionToString(msg));
    }
  }

  String exceptionToString(Object exception) {
    return exception.toString().replaceAll("Exception:", "");
  }

  void onLogin() {}
  void onLogout() {}
}

class BasePageController<T> extends BaseController {
  final ScrollController scrollController = ScrollController();
  final EasyRefreshController easyRefreshController = EasyRefreshController();
  int currentPage = 1;
  int count = 0;
  int maxPage = 0;
  int pageSize = 24;
  var canLoadMore = false.obs;
  var list = <T>[].obs;

  /// 站点说这是最后一页时在 [getData] 里设成 false（每次读取前会恢复成 true）：
  /// 这一页有内容也不再「加载更多」。只列一页的页面（关注、观看记录）可以一直设成 false，
  /// 客户端就不会再白请求一次空页。
  bool lastPageHasMore = true;

  /// 已出现过的条目，用于翻页去重。
  /// 有些站点忽略 page 参数（每次返回同一批），没有这层保护会在触底时反复请求同一页。
  final Set<String> _seenKeys = <String>{};

  BasePageController() {
    // 网格页的 EasyRefresh footer 被设为 null（为了去掉底部悬浮球），
    // 所以这里用滚动位置兜底触发上拉加载，列表和网格都能生效。
    scrollController.addListener(_onScroll);
  }

  void _onScroll() {
    if (!canLoadMore.value || loadding) return;
    if (!scrollController.hasClients) return;
    final position = scrollController.position;
    if (position.maxScrollExtent <= 0) return;
    if (position.pixels >= position.maxScrollExtent - 320) {
      loadData();
    }
  }

  /// 返回去重键；返回 null 表示该类型不适合去重（直接放行）。
  /// 注意不要回退到 toString()：LiveCategory / LiveSubCategory 的 toString
  /// 内部会 json.encode(children)，而子项没有 toJson，会直接抛编码异常。
  String? _keyOf(T item) {
    if (item is LiveRoomItem) return "room:${item.roomId}";
    if (item is LiveAnchorItem) return "anchor:${item.roomId}";
    if (item is LiveSubCategory) return "sub:${item.parentId}/${item.id}";
    if (item is LiveCategory) return "cat:${item.id}";
    return null;
  }

  /// 请求代次：每次发起请求 +1。请求返回时代次已变化，说明结果被更新的
  /// 请求取代（典型场景：加载更多还没回来用户就下拉刷新），直接丢弃，
  /// 避免旧结果把新列表追加/覆盖成脏数据。
  int _requestRevision = 0;

  /// 刷新中标记，防止下拉动画和页面初始化重复触发两次请求
  bool _refreshing = false;

  Future refreshData() async {
    if (_refreshing) return;
    _refreshing = true;
    try {
      currentPage = 1;
      _seenKeys.clear();
      // 这里不再先 list.value = []：下拉刷新时保留旧内容，等新数据回来再
      // 整体替换，否则列表会瞬间全白再填回来（闪白）。
      await _load(replace: true);
    } finally {
      _refreshing = false;
    }
  }

  Future loadData() async {
    if (loadding) return;
    // 已经读到最后一页：底部的自动加载、触底回调和桌面端的按钮都可能再叫一次
    if (currentPage > 1 && !canLoadMore.value) return;
    await _load(replace: false);
  }

  Future _load({required bool replace}) async {
    final revision = ++_requestRevision;
    final page = currentPage;
    loadding = true;
    pageError.value = false;
    pageEmpty.value = false;
    notLogin.value = false;
    // 刷新时若列表还有内容就不盖整页 loading，避免遮住旧列表
    pageLoadding.value = replace ? list.isEmpty : page == 1;

    try {
      // 每次读取前恢复成「还有下一页」，由 getData 按站点的说法改成 false
      lastPageHasMore = true;
      var result = await getData(page, pageSize);

      // 结果已过期（被更新的请求取代），不写任何状态
      if (revision != _requestRevision) return;

      // 去重：只接受没出现过的条目，避免站点不支持翻页时把同一批数据反复追加
      var freshItems = <T>[];
      for (var item in result) {
        final key = _keyOf(item);
        if (key == null || _seenKeys.add(key)) freshItems.add(item);
      }

      if (replace) {
        if (freshItems.isEmpty && list.isNotEmpty) {
          // 刷新拿到空结果：多半是站点临时失败，保留旧内容比清空更好
          canLoadMore.value = false;
          return;
        }
        list.assignAll(freshItems);
      } else {
        list.addAll(freshItems);
      }

      if (freshItems.isNotEmpty) {
        currentPage = page + 1;
        canLoadMore.value = lastPageHasMore;
        pageEmpty.value = false;
      } else {
        canLoadMore.value = false;
        pageEmpty.value = list.isEmpty;
      }
    } catch (e) {
      if (revision != _requestRevision) return;
      handleError(e, showPageError: page == 1);
    } finally {
      // 只有最新一次请求才有资格清掉 loading 状态
      if (revision == _requestRevision) {
        loadding = false;
        pageLoadding.value = false;
      }
    }
  }

  Future<List<T>> getData(int page, int pageSize) async {
    return [];
  }

  void scrollToTopOrRefresh() {
    if (scrollController.offset > 0) {
      scrollController.animateTo(
        0,
        duration: const Duration(milliseconds: 200),
        curve: Curves.linear,
      );
    } else {
      easyRefreshController.callRefresh();
    }
  }
}
