part of '../douyu_site.dart';

class DouyuPlayData {
  final int rate;
  final List<String> cdns;

  /// 档位请求里**顺带**带回来的可播地址（服务端对默认档会直接给
  /// `rtmp_url` + `rtmp_live`）。有它就不用再发一次取流请求——斗鱼的
  /// 房间级配额很紧，少一次请求就等于少一次 -6 的机会。
  final String directUrl;

  /// [directUrl] 的取得时间，用于判断还能不能直接复用。
  final DateTime directAt;

  DouyuPlayData(
    this.rate,
    this.cdns, {
    this.directUrl = "",
    DateTime? directAt,
  }) : directAt = directAt ?? DateTime.fromMillisecondsSinceEpoch(0);
}

/// 一次斗鱼票据校验的可观测结论
///
/// [ok] 三态：true 明确生效 / false 明确未生效 / null 无法判断。
/// [message] 是给界面直接显示的一句话，带上实测到的档位，避免「已填写授权」
/// 这种没有信息量的状态。
/// 单次取流探测的原始结果（内部用）
class _DouyuPlayProbe {
  const _DouyuPlayProbe({this.rate, this.name = "", this.error});
  final int? rate;
  final String name;
  final String? error;
}

class DouyuAuthProbe {
  const DouyuAuthProbe({this.ok, required this.message, this.servedRate});

  final bool? ok;
  final String message;
  final int? servedRate;
}
