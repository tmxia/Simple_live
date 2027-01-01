import 'dart:typed_data';

import 'package:simple_live_core/src/playback/flv_parser.dart';

/// [FlvStreamStitcher] 单次事件的输出与控制指令。
class FlvStitchResult {
  const FlvStitchResult({
    this.chunksToEmit = const [],
    this.closePrimary = false,
    this.promotedSecondary = false,
    this.abortSecondary = false,
  });

  static const FlvStitchResult empty = FlvStitchResult();

  final List<Uint8List> chunksToEmit;
  final bool closePrimary;
  final bool promotedSecondary;
  final bool abortSecondary;
}

/// 纯 Dart 双流 FLV 无缝拼接状态机（双头关键帧会合）。
///
/// 针对斗鱼等源站时间戳一致的多条连接，在关键帧边界完成 0 丢帧、
/// 0 重复帧与音频去重切换；若新旧流处于不同时间轴，则自动重算偏移量
/// 并补发 Sequence Header，保持输出时间轴单调连续。
class FlvStreamStitcher {
  static const int sameClockMaxDeltaMs = 30000;
  static const int maxSecondaryBufferTags = 400;
  static const int maxSecondaryBufferBytes = 16 * 1024 * 1024;
  static const int crossClockFrameGapMs = 33;
  static const int _audioBackstepGuardMs = 500;

  Uint8List? _headerBytes;
  bool _headerEmitted = false;
  Uint8List? _emittedVideoSeqHeader;
  Uint8List? _emittedAudioSeqHeader;

  int _activeOffset = 0;
  bool _hasVideoTs = false;
  int _lastRawVideoTs = 0;
  int _lastEmittedVideoTs = 0;
  bool _hasAudioTs = false;
  int _lastRawAudioTs = 0;
  int _lastEmittedAudioTs = 0;
  bool _hasMediaTs = false;
  int _lastEmittedMediaTs = 0;

  // 切换后短暂丢弃时间戳倒退或重叠的音频帧
  int? _sameClockMinAudioTs;
  int? _crossClockMinAudioTs;
  bool _guardAudioBackstep = false;

  // 预热流 B 状态
  bool _staging = false;
  bool _awaitingSecondaryKeyframe = false;
  int? _rendezvousTargetTs;
  bool? _secondarySameClock;
  bool _secondarySawMedia = false;
  FlvTag? _secondaryVideoSeqHeader;
  FlvTag? _secondaryAudioSeqHeader;
  int? _secondaryPendingKeyframeTs;
  final List<FlvTag> _secondaryBuffer = [];
  int _secondaryBufferBytes = 0;

  bool get isStaging => _staging;
  bool get isAwaitingSecondaryKeyframe => _awaitingSecondaryKeyframe;
  int get activeTimestampOffset => _activeOffset;
  int get lastEmittedMediaTimestamp => _lastEmittedMediaTs;

  /// 开始新流 B 的预热与会合流程。
  void beginHandover() {
    _resetSecondaryState();
    _staging = true;
  }

  /// 在主流 A 尚未被关闭时取消预热，回到纯 A 透传。
  void cancelHandover() {
    if (_awaitingSecondaryKeyframe) {
      return;
    }
    _resetSecondaryState();
  }

  /// 接收主流 A 的 FLV Header；整个生命周期仅发射一次。
  FlvStitchResult onPrimaryHeader(Uint8List header) {
    _headerBytes ??= Uint8List.fromList(header);
    if (_headerEmitted) {
      return FlvStitchResult.empty;
    }
    _headerEmitted = true;
    return FlvStitchResult(chunksToEmit: [_headerBytes!]);
  }

  /// 接收主流 A 的单个 [FlvTag]。
  FlvStitchResult onPrimaryTag(FlvTag tag) {
    if (_awaitingSecondaryKeyframe) {
      return FlvStitchResult.empty;
    }

    // B 已先一步缓冲了新关键帧，检查 A 是否到达同一会合点
    final pendingKfTs = _secondaryPendingKeyframeTs;
    if (_staging &&
        pendingKfTs != null &&
        tag.isVideo &&
        !tag.isVideoSequenceHeader &&
        !tag.isVideoEndOfSequence &&
        flvTimestampDelta(tag.timestamp, pendingKfTs) >= 0) {
      return _promoteFromSecondaryBuffer();
    }

    // A 先到达新关键帧且 B 同源正在追赶：停在上一 GOP 末尾等 B 追上
    if (_staging &&
        _secondarySameClock == true &&
        _secondarySawMedia &&
        pendingKfTs == null &&
        tag.isVideoKeyframe &&
        _hasVideoTs &&
        flvTimestampDelta(tag.timestamp, _lastRawVideoTs) > 0) {
      _awaitingSecondaryKeyframe = true;
      _rendezvousTargetTs = tag.timestamp;
      return const FlvStitchResult(closePrimary: true);
    }

    final emitted = _emitPrimaryTag(tag);
    if (emitted == null) {
      return FlvStitchResult.empty;
    }
    return FlvStitchResult(chunksToEmit: [emitted]);
  }

  /// 主流 A 到达 EOF 时触发；若正在切换则尝试由 B 无缝接管。
  FlvStitchResult onPrimaryEof() {
    if (_staging && _secondaryPendingKeyframeTs != null) {
      return _promoteFromSecondaryBuffer();
    }
    if (_staging) {
      _awaitingSecondaryKeyframe = true;
      _rendezvousTargetTs = null;
    }
    return FlvStitchResult.empty;
  }

  /// 接收预热流 B 的单个 [FlvTag]。
  FlvStitchResult onSecondaryTag(FlvTag tag) {
    if (!_staging && !_awaitingSecondaryKeyframe) {
      return FlvStitchResult.empty;
    }
    if (tag.isScript) {
      return FlvStitchResult.empty;
    }
    if (tag.isVideoSequenceHeader) {
      _secondaryVideoSeqHeader = tag;
      return FlvStitchResult.empty;
    }
    if (tag.isAudioSequenceHeader) {
      _secondaryAudioSeqHeader = tag;
      return FlvStitchResult.empty;
    }
    if (!tag.isMediaData) {
      return FlvStitchResult.empty;
    }

    _secondarySawMedia = true;
    _secondarySameClock ??= _classifyClock(tag);

    if (_awaitingSecondaryKeyframe) {
      return _handleAwaitingSecondaryTag(tag);
    }
    return _handleStagingSecondaryTag(tag);
  }

  bool _classifyClock(FlvTag tag) {
    if (tag.isVideo && _hasVideoTs) {
      return flvTimestampDelta(tag.timestamp, _lastRawVideoTs).abs() <=
          sameClockMaxDeltaMs;
    }
    if (tag.isAudio && _hasAudioTs) {
      return flvTimestampDelta(tag.timestamp, _lastRawAudioTs).abs() <=
          sameClockMaxDeltaMs;
    }
    if (!_hasVideoTs && !_hasAudioTs) {
      return true;
    }
    // 仅有另一轨道历史时钟时，跨轨比较仍以 30 秒阈值判断
    final referenceTs = _hasVideoTs ? _lastRawVideoTs : _lastRawAudioTs;
    return flvTimestampDelta(tag.timestamp, referenceTs).abs() <=
        sameClockMaxDeltaMs;
  }

  FlvStitchResult _handleAwaitingSecondaryTag(FlvTag tag) {
    if (!tag.isVideoKeyframe) {
      return FlvStitchResult.empty;
    }

    if (_secondarySameClock == true) {
      final targetTs = _rendezvousTargetTs;
      final matched = targetTs != null
          ? flvTimestampDelta(tag.timestamp, targetTs) >= 0
          : (!_hasVideoTs ||
                flvTimestampDelta(tag.timestamp, _lastRawVideoTs) > 0);
      if (!matched) {
        return FlvStitchResult.empty;
      }
      final chunks = _emitSameClockSequenceHeadersIfChanged(tag.timestamp);
      final emitted = _emitMediaTagWithCurrentOffset(tag);
      chunks.add(emitted);
      if (_hasAudioTs) {
        _sameClockMinAudioTs = _lastRawAudioTs;
      }
      _crossClockMinAudioTs = null;
      _guardAudioBackstep = false;
      _resetSecondaryState();
      return FlvStitchResult(chunksToEmit: chunks, promotedSecondary: true);
    }

    return _promoteCrossClockAtKeyframe(tag);
  }

  FlvStitchResult _handleStagingSecondaryTag(FlvTag tag) {
    if (_secondarySameClock == false) {
      if (!tag.isVideoKeyframe) {
        return FlvStitchResult.empty;
      }
      return _promoteCrossClockAtKeyframe(tag);
    }

    // 同源时钟域：等待新关键帧并缓冲等待 A 会合
    if (_secondaryPendingKeyframeTs == null) {
      if (tag.isVideoKeyframe &&
          (!_hasVideoTs ||
              flvTimestampDelta(tag.timestamp, _lastRawVideoTs) > 0)) {
        _secondaryPendingKeyframeTs = tag.timestamp;
        _secondaryBuffer.add(tag);
        _secondaryBufferBytes += tag.rawBytes.length;
      }
      return FlvStitchResult.empty;
    }

    _secondaryBuffer.add(tag);
    _secondaryBufferBytes += tag.rawBytes.length;
    if (_secondaryBuffer.length > maxSecondaryBufferTags ||
        _secondaryBufferBytes > maxSecondaryBufferBytes) {
      return _promoteFromSecondaryBuffer();
    }
    return FlvStitchResult.empty;
  }

  FlvStitchResult _promoteFromSecondaryBuffer() {
    final kfTs = _secondaryPendingKeyframeTs!;
    final previousAudioTs = _hasAudioTs ? _lastRawAudioTs : null;
    final chunks = _emitSameClockSequenceHeadersIfChanged(kfTs);

    for (final buffered in _secondaryBuffer) {
      if (buffered.isAudio &&
          buffered.isMediaData &&
          previousAudioTs != null &&
          flvTimestampDelta(buffered.timestamp, previousAudioTs) <= 0) {
        continue;
      }
      chunks.add(_emitMediaTagWithCurrentOffset(buffered));
    }

    _sameClockMinAudioTs = previousAudioTs;
    _crossClockMinAudioTs = null;
    _guardAudioBackstep = false;
    _resetSecondaryState();
    return FlvStitchResult(
      chunksToEmit: chunks,
      closePrimary: true,
      promotedSecondary: true,
    );
  }

  FlvStitchResult _promoteCrossClockAtKeyframe(FlvTag keyframe) {
    final targetStartTs = _hasMediaTs
        ? flvAddTimestamp(_lastEmittedMediaTs, crossClockFrameGapMs)
        : keyframe.timestamp;
    _activeOffset = flvAddTimestamp(targetStartTs, -keyframe.timestamp);

    final chunks = <Uint8List>[];
    final videoSeq = _secondaryVideoSeqHeader;
    if (videoSeq != null) {
      chunks.add(videoSeq.encodeWithTimestamp(targetStartTs));
      _emittedVideoSeqHeader = videoSeq.payload;
    }
    final audioSeq = _secondaryAudioSeqHeader;
    if (audioSeq != null) {
      chunks.add(audioSeq.encodeWithTimestamp(targetStartTs));
      _emittedAudioSeqHeader = audioSeq.payload;
    }

    chunks.add(keyframe.encodeWithTimestamp(targetStartTs));
    _hasVideoTs = true;
    _lastRawVideoTs = keyframe.timestamp;
    _lastEmittedVideoTs = targetStartTs;
    _hasMediaTs = true;
    _lastEmittedMediaTs = targetStartTs;

    _hasAudioTs = false;
    _sameClockMinAudioTs = null;
    _crossClockMinAudioTs = keyframe.timestamp;
    _guardAudioBackstep = true;
    _resetSecondaryState();

    return FlvStitchResult(
      chunksToEmit: chunks,
      closePrimary: true,
      promotedSecondary: true,
    );
  }

  List<Uint8List> _emitSameClockSequenceHeadersIfChanged(int rawTimestamp) {
    final chunks = <Uint8List>[];
    final shiftedTs = flvAddTimestamp(rawTimestamp, _activeOffset);

    final videoSeq = _secondaryVideoSeqHeader;
    if (videoSeq != null && !videoSeq.payloadEquals(_emittedVideoSeqHeader)) {
      chunks.add(videoSeq.encodeWithTimestamp(shiftedTs));
      _emittedVideoSeqHeader = videoSeq.payload;
    }

    final audioSeq = _secondaryAudioSeqHeader;
    if (audioSeq != null && !audioSeq.payloadEquals(_emittedAudioSeqHeader)) {
      chunks.add(audioSeq.encodeWithTimestamp(shiftedTs));
      _emittedAudioSeqHeader = audioSeq.payload;
    }

    return chunks;
  }

  Uint8List? _emitPrimaryTag(FlvTag tag) {
    if (tag.isVideoSequenceHeader) {
      _emittedVideoSeqHeader = tag.payload;
      return tag.rawBytes;
    }
    if (tag.isAudioSequenceHeader) {
      _emittedAudioSeqHeader = tag.payload;
      return tag.rawBytes;
    }
    if (tag.isScript) {
      return tag.rawBytes;
    }
    if (!tag.isMediaData) {
      return tag.rawBytes;
    }

    if (tag.isAudio) {
      final minSameAudioTs = _sameClockMinAudioTs;
      if (minSameAudioTs != null) {
        if (flvTimestampDelta(tag.timestamp, minSameAudioTs) <= 0) {
          return null;
        }
        _sameClockMinAudioTs = null;
      }

      final minCrossAudioTs = _crossClockMinAudioTs;
      if (minCrossAudioTs != null) {
        if (flvTimestampDelta(tag.timestamp, minCrossAudioTs) < 0) {
          return null;
        }
        _crossClockMinAudioTs = null;
      }

      if (_guardAudioBackstep && _hasMediaTs) {
        final candidateTs = flvAddTimestamp(tag.timestamp, _activeOffset);
        if (flvTimestampDelta(candidateTs, _lastEmittedMediaTs) <
            -_audioBackstepGuardMs) {
          return null;
        }
        _guardAudioBackstep = false;
      }
    }

    return _emitMediaTagWithCurrentOffset(tag);
  }

  Uint8List _emitMediaTagWithCurrentOffset(FlvTag tag) {
    final outputTs = flvAddTimestamp(tag.timestamp, _activeOffset);
    final bytes = tag.encodeWithTimestamp(outputTs);

    if (tag.isVideo) {
      _hasVideoTs = true;
      _lastRawVideoTs = tag.timestamp;
      _lastEmittedVideoTs = outputTs;
    } else if (tag.isAudio) {
      _hasAudioTs = true;
      _lastRawAudioTs = tag.timestamp;
      _lastEmittedAudioTs = outputTs;
    }
    _hasMediaTs = true;
    _lastEmittedMediaTs = outputTs;
    return bytes;
  }

  int get lastEmittedVideoTimestamp => _lastEmittedVideoTs;
  int get lastEmittedAudioTimestamp => _lastEmittedAudioTs;

  void _resetSecondaryState() {
    _staging = false;
    _awaitingSecondaryKeyframe = false;
    _rendezvousTargetTs = null;
    _secondarySameClock = null;
    _secondarySawMedia = false;
    _secondaryVideoSeqHeader = null;
    _secondaryAudioSeqHeader = null;
    _secondaryPendingKeyframeTs = null;
    _secondaryBuffer.clear();
    _secondaryBufferBytes = 0;
  }
}
