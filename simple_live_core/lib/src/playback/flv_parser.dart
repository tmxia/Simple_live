import 'dart:typed_data';

/// 32 位无符号毫秒时间戳的有符号差值（返回范围 `[-0x80000000, 0x7FFFFFFF]`）。
///
/// 正确处理 FLV 32 位时间戳约 49.7 天一次的回绕。
int flvTimestampDelta(int a, int b) {
  final diff = (a - b) & 0xFFFFFFFF;
  return diff >= 0x80000000 ? diff - 0x100000000 : diff;
}

/// 32 位无符号毫秒时间戳加法（自动回绕到 32 位空间）。
int flvAddTimestamp(int base, int offset) {
  return (base + offset) & 0xFFFFFFFF;
}

/// 单个完整的 FLV Tag（含 11 字节 Tag Header、Payload 与 4 字节 PreviousTagSize）。
class FlvTag {
  FlvTag({
    required this.type,
    required this.timestamp,
    required this.streamId,
    required this.payload,
    required this.rawBytes,
  });

  final int type;

  /// 32 位无符号毫秒时间戳（低 24 位 + 高 8 位 TimestampExtended）。
  final int timestamp;
  final int streamId;
  final Uint8List payload;
  final Uint8List rawBytes;

  bool get isAudio => type == 8;
  bool get isVideo => type == 9;
  bool get isScript => type == 18;

  bool get isVideoSequenceHeader {
    if (!isVideo || payload.isEmpty) {
      return false;
    }
    final first = payload[0];
    if ((first & 0x80) != 0) {
      // Enhanced-FLV: PacketTypeSequenceStart = 0
      return (first & 0x0F) == 0;
    }
    final codecId = first & 0x0F;
    return (codecId == 7 || codecId == 12) &&
        payload.length >= 2 &&
        payload[1] == 0;
  }

  bool get isVideoEndOfSequence {
    if (!isVideo || payload.isEmpty) {
      return false;
    }
    final first = payload[0];
    if ((first & 0x80) != 0) {
      // Enhanced-FLV: PacketTypeSequenceEnd = 2
      return (first & 0x0F) == 2;
    }
    final codecId = first & 0x0F;
    return (codecId == 7 || codecId == 12) &&
        payload.length >= 2 &&
        payload[1] == 2;
  }

  bool get isVideoKeyframe {
    if (!isVideo ||
        payload.isEmpty ||
        isVideoSequenceHeader ||
        isVideoEndOfSequence) {
      return false;
    }
    final first = payload[0];
    if ((first & 0x80) != 0) {
      // Enhanced-FLV: FrameType = 1 (keyframe), PacketType = 1 (CodedFrames) 或 3 (CodedFramesX)
      final frameType = (first >> 4) & 0x07;
      final packetType = first & 0x0F;
      return frameType == 1 && (packetType == 1 || packetType == 3);
    }
    final frameType = (first >> 4) & 0x0F;
    final codecId = first & 0x0F;
    if (frameType != 1) {
      return false;
    }
    if (codecId == 7 || codecId == 12) {
      return payload.length >= 2 && payload[1] == 1;
    }
    return true;
  }

  bool get isAudioSequenceHeader {
    if (!isAudio || payload.isEmpty) {
      return false;
    }
    final soundFormat = (payload[0] >> 4) & 0x0F;
    if (soundFormat == 9) {
      // Enhanced-FLV Audio: PacketTypeSequenceStart = 0
      return (payload[0] & 0x0F) == 0;
    }
    // 传统 AAC: SoundFormat = 10, AACPacketType = 0
    return soundFormat == 10 && payload.length >= 2 && payload[1] == 0;
  }

  bool get isAudioEndOfSequence {
    if (!isAudio || payload.isEmpty) {
      return false;
    }
    final soundFormat = (payload[0] >> 4) & 0x0F;
    return soundFormat == 9 && (payload[0] & 0x0F) == 2;
  }

  /// 是否为真实音视频媒体帧（排除 Script Tag、Sequence Header 与 Sequence End）。
  bool get isMediaData =>
      (isVideo && !isVideoSequenceHeader && !isVideoEndOfSequence) ||
      (isAudio && !isAudioSequenceHeader && !isAudioEndOfSequence);

  /// 输出重写时间戳后的完整 Tag 字节；时间戳未变时零拷贝返回 [rawBytes]。
  Uint8List encodeWithTimestamp(int newTimestamp) {
    final ts = newTimestamp & 0xFFFFFFFF;
    if (ts == timestamp) {
      return rawBytes;
    }
    final copy = Uint8List.fromList(rawBytes);
    copy[4] = (ts >> 16) & 0xFF;
    copy[5] = (ts >> 8) & 0xFF;
    copy[6] = ts & 0xFF;
    copy[7] = (ts >> 24) & 0xFF;
    return copy;
  }

  bool payloadEquals(Uint8List? other) {
    if (other == null || other.length != payload.length) {
      return false;
    }
    for (var i = 0; i < payload.length; i++) {
      if (payload[i] != other[i]) {
        return false;
      }
    }
    return true;
  }
}

/// 纯 Dart 增量 FLV 字节流解析器。
class FlvStreamParser {
  FlvStreamParser({int initialCapacity = 64 * 1024})
    : _buffer = Uint8List(initialCapacity);

  /// 单个 FLV Tag Payload 上限（FLV 24 位长度字段最大为 16 MB - 1）。
  static const int maxTagDataSize = 8 * 1024 * 1024;
  static const int _maxHeaderOffset = 1024;

  Uint8List _buffer;
  int _readOffset = 0;
  int _writeOffset = 0;
  Uint8List? _headerBytes;

  /// 已解析的 FLV Header（包含 DataOffset 与 4 字节 PreviousTagSize0）。
  Uint8List? get headerBytes => _headerBytes;

  int get _available => _writeOffset - _readOffset;

  /// 喂入任意分片字节并增量解析所有已完整到达的 [FlvTag]。
  List<FlvTag> addChunk(List<int> chunk) {
    if (chunk.isNotEmpty) {
      _append(chunk);
    }

    if (_headerBytes == null) {
      if (_available < 9) {
        return const [];
      }
      if (_buffer[_readOffset] != 0x46 ||
          _buffer[_readOffset + 1] != 0x4C ||
          _buffer[_readOffset + 2] != 0x56) {
        throw const FormatException('Invalid FLV signature');
      }
      final dataOffset =
          (_buffer[_readOffset + 5] << 24) |
          (_buffer[_readOffset + 6] << 16) |
          (_buffer[_readOffset + 7] << 8) |
          _buffer[_readOffset + 8];
      if (dataOffset < 9 || dataOffset > _maxHeaderOffset) {
        throw FormatException('Invalid FLV header dataOffset: $dataOffset');
      }
      final fullHeaderLength = dataOffset + 4;
      if (_available < fullHeaderLength) {
        return const [];
      }
      _headerBytes = Uint8List(fullHeaderLength)
        ..setRange(0, fullHeaderLength, _buffer, _readOffset);
      _readOffset += fullHeaderLength;
    }

    final tags = <FlvTag>[];
    while (_available >= 11) {
      final type = _buffer[_readOffset];
      final dataSize =
          (_buffer[_readOffset + 1] << 16) |
          (_buffer[_readOffset + 2] << 8) |
          _buffer[_readOffset + 3];
      if (dataSize > maxTagDataSize) {
        throw FormatException('FLV tag dataSize exceeds limit: $dataSize');
      }
      final totalLength = 11 + dataSize + 4;
      if (_available < totalLength) {
        break;
      }

      final ts =
          ((_buffer[_readOffset + 7] << 24) |
              (_buffer[_readOffset + 4] << 16) |
              (_buffer[_readOffset + 5] << 8) |
              _buffer[_readOffset + 6]) &
          0xFFFFFFFF;
      final streamId =
          (_buffer[_readOffset + 8] << 16) |
          (_buffer[_readOffset + 9] << 8) |
          _buffer[_readOffset + 10];

      final rawBytes = Uint8List(totalLength)
        ..setRange(0, totalLength, _buffer, _readOffset);
      final payload = Uint8List.sublistView(rawBytes, 11, 11 + dataSize);

      tags.add(
        FlvTag(
          type: type,
          timestamp: ts,
          streamId: streamId,
          payload: payload,
          rawBytes: rawBytes,
        ),
      );
      _readOffset += totalLength;
    }

    if (_readOffset == _writeOffset) {
      _readOffset = 0;
      _writeOffset = 0;
    } else if (_readOffset >= 64 * 1024 && _readOffset * 2 >= _buffer.length) {
      _compact();
    }

    return tags;
  }

  void _append(List<int> chunk) {
    final needed = _writeOffset + chunk.length;
    if (needed > _buffer.length) {
      if (_available + chunk.length <= _buffer.length) {
        _compact();
      } else {
        var newCapacity = _buffer.length * 2;
        final required = _available + chunk.length;
        while (newCapacity < required) {
          newCapacity *= 2;
        }
        final next = Uint8List(newCapacity);
        next.setRange(0, _available, _buffer, _readOffset);
        _writeOffset = _available;
        _readOffset = 0;
        _buffer = next;
      }
    }
    _buffer.setRange(_writeOffset, _writeOffset + chunk.length, chunk);
    _writeOffset += chunk.length;
  }

  void _compact() {
    if (_readOffset == 0) {
      return;
    }
    final remaining = _available;
    if (remaining > 0) {
      _buffer.setRange(0, remaining, _buffer, _readOffset);
    }
    _readOffset = 0;
    _writeOffset = remaining;
  }
}
