/// 判定「这一轮播放到底有没有真起来」：只看播放位置是否单调递进。
///
/// 为什么不能用 `playing` 事件：media_kit 打开媒体后就会先发 playing=true，
/// 首帧还没解出来也照发；部分源还会把 position 长时间报成 0。若把 playing
/// 当成恢复成功，重试预算和卡死计数会被立刻清零，于是「失败 → 换线 → 假播放
/// → 预算清零 → 再失败」可以无限循环，表现就是线路号一直跳、画面始终不活。
///
/// 判定口径：
/// - 位置递增 0～[maxStep] 视为真实进度；
/// - 位置回退（重开、换源）或跨度超过 [maxStep]（seek、时间轴重置）只更新基准；
/// - position 回零视为这一轮作废，等下次递进重新确认。
class PlaybackProgressWatch {
  PlaybackProgressWatch();

  /// 单次上报允许的最大跨度，超过这个量级不可能是自然播放
  static const Duration maxStep = Duration(seconds: 3);

  Duration _last = Duration.zero;
  bool _confirmed = false;
  bool _everAdvanced = false;

  /// 本轮播放是否已经被证实真的在走
  bool get confirmed => _confirmed;

  /// 本轮是否见过任何位置变化（哪怕只是跳变）。
  ///
  /// 用来区分两种「位置不动」：源压根不报 position（这里一直是 false），
  /// 和源在报但卡住了（这里为 true）。前者要退回旧的宽松判定，
  /// 后者正是假播放/真卡死，不能放过。
  bool get everAdvanced => _everAdvanced;

  /// 当前记录到的位置基准，仅用于测试与日志
  Duration get lastPosition => _last;

  /// 换地址 / 重开时调用：上一条流的位置不能代表新流的进度
  void reset() {
    _last = Duration.zero;
    _confirmed = false;
    _everAdvanced = false;
  }

  /// 喂一次位置上报。
  ///
  /// 返回 true 表示「本轮刚刚由未确认变为已确认」，调用方据此启动稳定计时。
  bool feed(Duration position) {
    final advanced = position - _last;
    _last = position;
    if (advanced != Duration.zero) {
      _everAdvanced = true;
    }
    if (advanced <= Duration.zero || advanced > maxStep) {
      if (position == Duration.zero) {
        _confirmed = false;
      }
      return false;
    }
    if (_confirmed) {
      return false;
    }
    _confirmed = true;
    return true;
  }
}