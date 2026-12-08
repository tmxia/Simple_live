import 'package:flutter/material.dart';
import 'package:simple_live_app/app/controller/base_controller.dart';
import 'package:simple_live_app/widgets/auto_load_more.dart';
import 'package:simple_live_app/widgets/status/app_empty_widget.dart';
import 'package:simple_live_app/widgets/status/app_error_widget.dart';
import 'package:simple_live_app/widgets/status/app_loadding_widget.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:flutter_easyrefresh/easy_refresh.dart';
import 'package:get/get.dart';

class PageGridView extends StatefulWidget {
  final BasePageController pageController;
  final IndexedWidgetBuilder itemBuilder;
  final EdgeInsets? padding;
  final bool firstRefresh;
  final Function()? onLoginSuccess;
  final bool showPageLoadding;
  final double crossAxisSpacing, mainAxisSpacing;
  final int crossAxisCount;
  final bool showPCRefreshButton;

  /// 列表撑不满一屏时自动读下一页（见 [AutoLoadMore]）
  final bool autoFill;

  const PageGridView({
    required this.itemBuilder,
    required this.pageController,
    this.padding,
    this.firstRefresh = false,
    this.showPageLoadding = false,
    this.onLoginSuccess,
    this.crossAxisSpacing = 0.0,
    this.mainAxisSpacing = 0.0,
    this.showPCRefreshButton = true,
    this.autoFill = true,
    required this.crossAxisCount,
    Key? key,
  }) : super(key: key);

  @override
  State<PageGridView> createState() => _PageGridViewState();
}

class _PageGridViewState extends State<PageGridView> {
  @override
  void initState() {
    super.initState();
    if (widget.firstRefresh) {
      // 不用 EasyRefresh 的 firstRefresh：它在首轮刷新结束时无条件 jumpTo(0)，
      // 用户在这期间已经滑动列表的话会被硬拽回顶部。这里改成首帧后主动触发
      // 一次刷新，行为一致但没有那次回顶。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        widget.pageController.easyRefreshController.callRefresh();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final pageController = widget.pageController;
    return Obx(
      () => Stack(
        children: [
          AutoLoadMore(
            controller: pageController,
            fill: widget.autoFill,
            child: EasyRefresh(
              header: MaterialHeader(
                completeDuration: const Duration(milliseconds: 400),
              ),
              footer: null,
              onLoad: null,
              scrollController: pageController.scrollController,
              controller: pageController.easyRefreshController,
              firstRefresh: false,
              onRefresh: pageController.refreshData,
              child: MasonryGridView.count(
                padding: widget.padding,
                itemCount: pageController.list.length,
                itemBuilder: widget.itemBuilder,
                crossAxisCount: widget.crossAxisCount,
                crossAxisSpacing: widget.crossAxisSpacing,
                mainAxisSpacing: widget.mainAxisSpacing,
              ),
            ),
          ),
          Offstage(
            offstage: !pageController.pageEmpty.value,
            child: AppEmptyWidget(
              onRefresh: () => pageController.refreshData(),
            ),
          ),
          Offstage(
            offstage: !(widget.showPageLoadding &&
                pageController.pageLoadding.value),
            child: const AppLoaddingWidget(),
          ),
          Offstage(
            offstage: !pageController.pageError.value,
            child: AppErrorWidget(
              errorMsg: pageController.errorMsg.value,
              onRefresh: () => pageController.refreshData(),
            ),
          ),
        ],
      ),
    );
  }
}
