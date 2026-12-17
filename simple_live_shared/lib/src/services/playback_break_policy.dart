/// 断流恢复策略（App / TV 共用）
///
/// 「播放中断」在不同站点成因不同，第一步动作也不该一样：
///
/// - 虎牙：直链签名在签发那一刻就固化了（`wsSecret` 里 `seqid` 是
///   uid+毫秒时间戳，`wsTime` 只给 300 秒），而 CDN 又会主动掐长连接
///   （实测单连接 120 秒、240 秒都可能被关）。连接被掐时手上这条地址
///   往往已经作废，重放旧签名只会立刻 403。旧逻辑「先重开旧地址 →
///   失败 → 把这条记成坏线路 → 换下一条」正是「虎牙老是自动切线路、
///   可用线路越换越少」的来源，所以虎牙断流要先重新取流。
/// - 斗鱼这类长有效期直链：签名能用几小时，断流多半是网络抖动，重开
///   旧地址又快、又不花一次取流请求（斗鱼 V1 有房间级频次限制，连打
///   会一路 -6），不能跟着虎牙一起重取。
class PlaybackBreakPolicy {
  PlaybackBreakPolicy._();

  /// 断流后是否应当「先用新签名重新取流」，而不是先重开旧地址。
  ///
  /// 站点 id 在这里写成字面量 `huya`：它与 `HuyaSite.id` / App 侧
  /// `Constant.kHuya` 同值，而 shared 层不能反向依赖 App 的常量表。
  static bool preferFreshUrlOnBreak(String siteId) => siteId == _kHuya;

  static const String _kHuya = 'huya';

  /// 两次「断流即重取」之间至少间隔多久。
  ///
  /// 重取成功并不等于流就好了（例如解码器啃不动这一档），没有这个闸门
  /// 就会变成「重取 → 报错 → 再重取」的空转。正常断流间隔都在分钟级，
  /// 90 秒足以覆盖，空转时也只每 90 秒重取一次，其余仍走原有恢复链路。
  static const Duration breakRefreshCooldown = Duration(seconds: 90);
}
