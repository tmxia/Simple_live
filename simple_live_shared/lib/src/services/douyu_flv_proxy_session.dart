import 'dart:async';

import 'package:simple_live_core/src/playback/local_flv_proxy.dart';

import 'local_storage_service.dart';

/// 斗鱼 HTTP-FLV 无缝代理的会话生命周期管理（app / tv 共用）。
///
/// 代理只负责本地 HTTP 服务、首包校验与 FLV 关键帧边界交接；取流、斗鱼
/// `-6` 节奏退避、线路选择与过期簿记仍由各端控制器通过
/// [resolveNextTarget] / [onTargetSwitched] 回调提供，避免双端各写一套。
///
/// 主动续期定时器由控制器既有的 `_scheduleUrlRefresh` 统一驱动，因此这里
/// 以 `scheduleRefresh: false` 关闭代理内部定时器，杜绝两套续期循环。
class DouyuFlvProxySession {
  DouyuFlvProxySession({
    required this.resolveNextTarget,
    required this.onTargetSwitched,
    this.retryDelay = const Duration(seconds: 30),
    this.maxHandoverRetries = 3,
  });

  /// 代理内部断流 / EOF 交接时重新取流（复用控制器的 `-6` 退避与选线）。
  final Future<FlvUpstreamTarget?> Function() resolveNextTarget;

  /// 关键帧交接成功后回写控制器的地址池 / 过期时间等状态。
  final void Function(FlvUpstreamTarget target) onTargetSwitched;

  /// 代理连接失败后的退避间隔。斗鱼 `-6` 为 3~30s 节奏，这里取上限 30s，
  /// 不做同秒原地补枪。
  final Duration retryDelay;
  final int maxHandoverRetries;

  LocalFlvProxy? _proxy;
  int _generation = 0;

  bool get isActive => _proxy != null;

  /// 全局开关，默认关闭；真机验证通过前不要默认打开。
  static bool get enabled => LocalStorageService.instance.getValue(
        LocalStorageService.kDouyuFlvProxyEnable,
        false,
      );

  /// 启动代理并返回播放器应连接的本地地址。
  ///
  /// 端口绑定失败、首包前异常等任何失败都返回 null，由调用方降级为现有
  /// 直连重开路径（正常降级，不是超时重试兜底）。
  Future<String?> start({
    required String url,
    Map<String, String>? headers,
    required int expireSeconds,
    List<String> fallbackUrls = const [],
  }) async {
    await close();
    final gen = ++_generation;
    final proxy = LocalFlvProxy(
      initialTarget: FlvUpstreamTarget(
        url: url,
        headers: headers ?? const {},
        expireSeconds: expireSeconds,
        fallbackUrls: fallbackUrls,
      ),
      resolveNextTarget: () async {
        if (gen != _generation) {
          return null;
        }
        return resolveNextTarget();
      },
      onTargetSwitched: (target) {
        if (gen != _generation) {
          return;
        }
        onTargetSwitched(target);
      },
      retryDelay: retryDelay,
      maxHandoverRetries: maxHandoverRetries,
      scheduleRefresh: false,
    );
    try {
      final uri = await proxy.start();
      if (gen != _generation) {
        await proxy.close();
        return null;
      }
      _proxy = proxy;
      return uri.toString();
    } catch (_) {
      await proxy.close();
      return null;
    }
  }

  /// 控制器在地址临近过期、取到新目标后推送交接。
  /// 返回 false 表示代理已失效，调用方应降级直连重开。
  Future<bool> renew(FlvUpstreamTarget target) async {
    final proxy = _proxy;
    if (proxy == null) {
      return false;
    }
    return proxy.renew(target);
  }

  /// 换房 / 退房 / 换线 / 销毁时幂等释放端口、在途连接与定时器。
  Future<void> close() async {
    _generation++;
    final proxy = _proxy;
    _proxy = null;
    if (proxy != null) {
      await proxy.close();
    }
  }
}
