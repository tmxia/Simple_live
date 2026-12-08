import 'package:simple_live_app/app/controller/base_controller.dart';
import 'package:simple_live_app/app/sites.dart';
import 'package:simple_live_core/simple_live_core.dart';

class HomeListController extends BasePageController<LiveRoomItem> {
  final Site site;
  HomeListController(this.site);

  @override
  Future<List<LiveRoomItem>> getData(int page, int pageSize) async {
    var result = await site.liveSite.getRecommendRooms(page: page);
    // 站点说没有下一页就不再翻（斗鱼首页、抖音 feed 都是靠这个判定停下来）
    lastPageHasMore = result.hasMore;
    return result.items;
  }
}
