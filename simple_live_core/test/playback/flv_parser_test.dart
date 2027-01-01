import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:simple_live_core/src/playback/flv_parser.dart';

Uint8List buildFlvHeader() {
  return Uint8List.fromList([
    0x46, 0x4C, 0x56, // FLV
    0x01, // version 1
    0x05, // audio + video
    0x00, 0x00, 0x00, 0x09, // dataOffset = 9
    0x00, 0x00, 0x00, 0x00, // PreviousTagSize0
  ]);
}

Uint8List buildFlvTag({
  required int type,
  required int timestamp,
  required List<int> payload,
  int streamId = 0,
}) {
  final dataSize = payload.length;
  final total = 11 + dataSize + 4;
  final bytes = Uint8List(total);
  bytes[0] = type & 0xFF;
  bytes[1] = (dataSize >> 16) & 0xFF;
  bytes[2] = (dataSize >> 8) & 0xFF;
  bytes[3] = dataSize & 0xFF;
  bytes[4] = (timestamp >> 16) & 0xFF;
  bytes[5] = (timestamp >> 8) & 0xFF;
  bytes[6] = timestamp & 0xFF;
  bytes[7] = (timestamp >> 24) & 0xFF;
  bytes[8] = (streamId >> 16) & 0xFF;
  bytes[9] = (streamId >> 8) & 0xFF;
  bytes[10] = streamId & 0xFF;
  bytes.setRange(11, 11 + dataSize, payload);
  final prevSize = 11 + dataSize;
  bytes[11 + dataSize] = (prevSize >> 24) & 0xFF;
  bytes[12 + dataSize] = (prevSize >> 16) & 0xFF;
  bytes[13 + dataSize] = (prevSize >> 8) & 0xFF;
  bytes[14 + dataSize] = prevSize & 0xFF;
  return bytes;
}

void main() {
  test('timestamp delta and add handle 32-bit wrap-around', () {
    expect(flvTimestampDelta(100, 40), 60);
    expect(flvTimestampDelta(40, 100), -60);
    expect(flvTimestampDelta(5, 0xFFFFFFFB), 10);
    expect(flvTimestampDelta(0xFFFFFFFB, 5), -10);
    expect(flvAddTimestamp(0xFFFFFFF0, 33), 17);
    expect(flvAddTimestamp(17, -33), 0xFFFFFFF0);
  });

  test('parses FLV header and tags across arbitrary byte splits', () {
    const extendedTs = 1003018353; // 高 8 位非零，来自斗鱼线上抓包特征
    final streamBytes = BytesBuilder()
      ..add(buildFlvHeader())
      ..add(buildFlvTag(type: 18, timestamp: 0, payload: [0x02, 0x00, 0x01]))
      ..add(
        buildFlvTag(
          type: 8,
          timestamp: 996622488,
          payload: [0xAF, 0x00, 0x11, 0x90],
        ),
      )
      ..add(
        buildFlvTag(
          type: 9,
          timestamp: 802366743,
          payload: [0x17, 0x00, 0x00, 0x00, 0x00, 0x01, 0x64],
        ),
      )
      ..add(
        buildFlvTag(
          type: 9,
          timestamp: extendedTs,
          payload: [0x17, 0x01, 0x00, 0x00, 0x42, 0xAA, 0xBB],
        ),
      )
      ..add(
        buildFlvTag(
          type: 9,
          timestamp: extendedTs + 33,
          payload: [0x27, 0x01, 0x00, 0x00, 0x42, 0xCC],
        ),
      );
    final allBytes = streamBytes.toBytes();

    final parser = FlvStreamParser(initialCapacity: 8);
    final tags = <FlvTag>[];
    for (var i = 0; i < allBytes.length; i += 3) {
      final end = (i + 3).clamp(0, allBytes.length);
      tags.addAll(parser.addChunk(allBytes.sublist(i, end)));
    }

    expect(parser.headerBytes, equals(buildFlvHeader()));
    expect(tags.length, 5);
    expect(tags[0].isScript, isTrue);
    expect(tags[0].isMediaData, isFalse);

    expect(tags[1].isAudioSequenceHeader, isTrue);
    expect(tags[1].isMediaData, isFalse);
    expect(tags[1].timestamp, 996622488);

    expect(tags[2].isVideoSequenceHeader, isTrue);
    expect(tags[2].isVideoKeyframe, isFalse);
    expect(tags[2].isMediaData, isFalse);
    expect(tags[2].timestamp, 802366743);

    expect(tags[3].isVideoKeyframe, isTrue);
    expect(tags[3].isMediaData, isTrue);
    expect(tags[3].timestamp, extendedTs);

    expect(tags[4].isVideo, isTrue);
    expect(tags[4].isVideoKeyframe, isFalse);
    expect(tags[4].isMediaData, isTrue);
    expect(tags[4].timestamp, extendedTs + 33);
  });

  test('detects HEVC and Enhanced-FLV headers and keyframes', () {
    final parser = FlvStreamParser();
    final bytes = BytesBuilder()
      ..add(buildFlvHeader())
      // Legacy HEVC sequence header (codecId=12, packetType=0)
      ..add(buildFlvTag(type: 9, timestamp: 100, payload: [0x1C, 0x00, 0x00]))
      // Legacy HEVC keyframe (codecId=12, packetType=1)
      ..add(buildFlvTag(type: 9, timestamp: 200, payload: [0x1C, 0x01, 0x00]))
      // Legacy HEVC end of sequence (codecId=12, packetType=2)
      ..add(buildFlvTag(type: 9, timestamp: 250, payload: [0x1C, 0x02, 0x00]))
      // Enhanced-FLV SequenceStart (0x80 | frameType=1<<4 | pkt=0 = 0x90)
      ..add(
        buildFlvTag(
          type: 9,
          timestamp: 300,
          payload: [0x90, 0x68, 0x76, 0x63, 0x31],
        ),
      )
      // Enhanced-FLV Keyframe CodedFramesX (0x80 | 1<<4 | 3 = 0x93)
      ..add(
        buildFlvTag(
          type: 9,
          timestamp: 400,
          payload: [0x93, 0x68, 0x76, 0x63, 0x31, 0x01],
        ),
      )
      // Enhanced-FLV Interframe CodedFrames (0x80 | 2<<4 | 1 = 0xA1)
      ..add(
        buildFlvTag(
          type: 9,
          timestamp: 433,
          payload: [0xA1, 0x68, 0x76, 0x63, 0x31, 0x02],
        ),
      )
      // Enhanced-FLV Audio SequenceStart (soundFormat=9, pkt=0 -> 0x90)
      ..add(buildFlvTag(type: 8, timestamp: 450, payload: [0x90, 0x4F]))
      // Enhanced-FLV Audio CodedFrames (soundFormat=9, pkt=1 -> 0x91)
      ..add(buildFlvTag(type: 8, timestamp: 470, payload: [0x91, 0x4F, 0xAA]));

    final tags = parser.addChunk(bytes.toBytes());
    expect(tags[0].isVideoSequenceHeader, isTrue);
    expect(tags[1].isVideoKeyframe, isTrue);
    expect(tags[2].isVideoEndOfSequence, isTrue);
    expect(tags[2].isMediaData, isFalse);
    expect(tags[3].isVideoSequenceHeader, isTrue);
    expect(tags[4].isVideoKeyframe, isTrue);
    expect(tags[5].isVideoKeyframe, isFalse);
    expect(tags[5].isMediaData, isTrue);
    expect(tags[6].isAudioSequenceHeader, isTrue);
    expect(tags[6].isMediaData, isFalse);
    expect(tags[7].isAudioSequenceHeader, isFalse);
    expect(tags[7].isMediaData, isTrue);
  });

  test(
    'encodeWithTimestamp is zero-copy when unchanged and rewrites ext byte',
    () {
      final parser = FlvStreamParser();
      final bytes = BytesBuilder()
        ..add(buildFlvHeader())
        ..add(
          buildFlvTag(type: 9, timestamp: 123456, payload: [0x17, 0x01, 0x99]),
        );
      final tag = parser.addChunk(bytes.toBytes()).single;

      expect(identical(tag.encodeWithTimestamp(123456), tag.rawBytes), isTrue);

      final rewritten = tag.encodeWithTimestamp(0xAB123456);
      expect(identical(rewritten, tag.rawBytes), isFalse);
      expect(rewritten[4], 0x12);
      expect(rewritten[5], 0x34);
      expect(rewritten[6], 0x56);
      expect(rewritten[7], 0xAB);

      final reParsed = FlvStreamParser().addChunk([
        ...buildFlvHeader(),
        ...rewritten,
      ]);
      expect(reParsed.single.timestamp, 0xAB123456);
      expect(reParsed.single.payloadEquals(tag.payload), isTrue);
    },
  );

  test('throws FormatException on invalid signature or oversized tag', () {
    expect(
      () => FlvStreamParser().addChunk(List<int>.filled(13, 0x00)),
      throwsFormatException,
    );

    final badTag = Uint8List(15);
    badTag[0] = 9;
    badTag[1] = 0xFF; // 0xFF0000 ≈ 15.9MB > 8MB limit
    expect(
      () => FlvStreamParser().addChunk([...buildFlvHeader(), ...badTag]),
      throwsFormatException,
    );
  });
}
