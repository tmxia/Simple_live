import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:simple_live_core/src/playback/flv_parser.dart';
import 'package:simple_live_core/src/playback/flv_stream_stitcher.dart';

import 'flv_parser_test.dart' show buildFlvHeader, buildFlvTag;

FlvTag _parseSingle(Uint8List rawTag) {
  return FlvStreamParser().addChunk([...buildFlvHeader(), ...rawTag]).single;
}

FlvTag _scriptTag({int id = 1}) =>
    _parseSingle(buildFlvTag(type: 18, timestamp: 0, payload: [0x02, id]));

FlvTag _videoSeqHeader({int ts = 0, int version = 1}) => _parseSingle(
  buildFlvTag(
    type: 9,
    timestamp: ts,
    payload: [0x17, 0x00, 0x00, 0x00, 0x00, version],
  ),
);

FlvTag _audioSeqHeader({int ts = 0, int version = 1}) => _parseSingle(
  buildFlvTag(type: 8, timestamp: ts, payload: [0xAF, 0x00, version]),
);

FlvTag _videoKey(int ts, int frameId) => _parseSingle(
  buildFlvTag(
    type: 9,
    timestamp: ts,
    payload: [0x17, 0x01, 0x00, 0x00, 0x00, frameId],
  ),
);

FlvTag _videoInter(int ts, int frameId) => _parseSingle(
  buildFlvTag(
    type: 9,
    timestamp: ts,
    payload: [0x27, 0x01, 0x00, 0x00, 0x00, frameId],
  ),
);

FlvTag _audio(int ts, int frameId) => _parseSingle(
  buildFlvTag(type: 8, timestamp: ts, payload: [0xAF, 0x01, frameId]),
);

List<FlvTag> _parseEmitted(List<Uint8List> chunks) {
  final builder = BytesBuilder();
  for (final c in chunks) {
    builder.add(c);
  }
  return FlvStreamParser().addChunk(builder.toBytes());
}

void main() {
  test('same-clock: B buffers keyframe first, 0 drop / 0 dup / audio dedup', () {
    final stitcher = FlvStreamStitcher();
    final out = <Uint8List>[];

    out.addAll(stitcher.onPrimaryHeader(buildFlvHeader()).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_scriptTag()).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_audioSeqHeader(ts: 500)).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_videoSeqHeader(ts: 400)).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_videoKey(1000, 1)).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_audio(1020, 10)).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_videoInter(1033, 2)).chunksToEmit);

    stitcher.beginHandover();
    // B replays identical seq headers and stale GOP frames before meeting A at 1100
    expect(stitcher.onSecondaryTag(_scriptTag(id: 2)).chunksToEmit, isEmpty);
    expect(
      stitcher.onSecondaryTag(_audioSeqHeader(ts: 500)).chunksToEmit,
      isEmpty,
    );
    expect(
      stitcher.onSecondaryTag(_videoSeqHeader(ts: 400)).chunksToEmit,
      isEmpty,
    );
    expect(stitcher.onSecondaryTag(_videoKey(1000, 1)).chunksToEmit, isEmpty);
    expect(stitcher.onSecondaryTag(_videoInter(1033, 2)).chunksToEmit, isEmpty);

    // B reaches next keyframe 1100 before A, buffers it plus trailing audio
    expect(
      stitcher.onSecondaryTag(_videoKey(1100, 3)).promotedSecondary,
      isFalse,
    );
    expect(
      stitcher.onSecondaryTag(_audio(1040, 11)).promotedSecondary,
      isFalse,
    );
    expect(
      stitcher.onSecondaryTag(_audio(1060, 12)).promotedSecondary,
      isFalse,
    );

    // A sends audio 1040 and video 1066, then reaches 1100 -> switch!
    out.addAll(stitcher.onPrimaryTag(_audio(1040, 11)).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_videoInter(1066, 30)).chunksToEmit);

    final switchResult = stitcher.onPrimaryTag(_videoKey(1100, 999));
    expect(switchResult.closePrimary, isTrue);
    expect(switchResult.promotedSecondary, isTrue);
    out.addAll(switchResult.chunksToEmit);

    // B continues after promotion
    out.addAll(stitcher.onPrimaryTag(_videoInter(1133, 4)).chunksToEmit);

    final tags = _parseEmitted(out);
    final videoFrames = tags
        .where((t) => t.isVideo && t.isMediaData)
        .map((t) => '${t.timestamp}:${t.payload[5]}')
        .toList();
    expect(videoFrames, ['1000:1', '1033:2', '1066:30', '1100:3', '1133:4']);

    final audioFrames = tags
        .where((t) => t.isAudio && t.isMediaData)
        .map((t) => '${t.timestamp}:${t.payload[2]}')
        .toList();
    expect(audioFrames, ['1020:10', '1040:11', '1060:12']);

    // Identical seq headers must not be re-emitted
    expect(tags.where((t) => t.isVideoSequenceHeader).length, 1);
    expect(tags.where((t) => t.isAudioSequenceHeader).length, 1);
  });

  test('same-clock: A reaches keyframe first and waits for B rendezvous', () {
    final stitcher = FlvStreamStitcher();
    final out = <Uint8List>[];

    out.addAll(stitcher.onPrimaryHeader(buildFlvHeader()).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_audioSeqHeader(ts: 10)).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_videoSeqHeader(ts: 10)).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_videoKey(2000, 1)).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_audio(2010, 1)).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_videoInter(2033, 2)).chunksToEmit);

    stitcher.beginHandover();
    // B has connected and seen older media in the same clock domain
    expect(stitcher.onSecondaryTag(_videoKey(2000, 1)).chunksToEmit, isEmpty);

    // A hits new keyframe 2100 first -> pauses and awaits B
    final pauseA = stitcher.onPrimaryTag(_videoKey(2100, 3));
    expect(pauseA.closePrimary, isTrue);
    expect(pauseA.promotedSecondary, isFalse);
    expect(pauseA.chunksToEmit, isEmpty);
    expect(stitcher.isAwaitingSecondaryKeyframe, isTrue);

    // B sends intermediate frame and then catches up to keyframe 2100
    expect(
      stitcher.onSecondaryTag(_videoInter(2066, 99)).promotedSecondary,
      isFalse,
    );
    final promote = stitcher.onSecondaryTag(_videoKey(2100, 3));
    expect(promote.promotedSecondary, isTrue);
    out.addAll(promote.chunksToEmit);

    // Post-switch overlapping audio <= 2010 is filtered
    expect(stitcher.onPrimaryTag(_audio(2005, 88)).chunksToEmit, isEmpty);
    out.addAll(stitcher.onPrimaryTag(_audio(2030, 2)).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_videoInter(2133, 4)).chunksToEmit);

    final tags = _parseEmitted(out);
    expect(
      tags
          .where((t) => t.isVideo && t.isMediaData)
          .map((t) => t.timestamp)
          .toList(),
      [2000, 2033, 2100, 2133],
    );
    expect(
      tags
          .where((t) => t.isAudio && t.isMediaData)
          .map((t) => t.timestamp)
          .toList(),
      [2010, 2030],
    );
  });

  test('same-clock: re-emits changed sequence headers on switch', () {
    final stitcher = FlvStreamStitcher();
    final out = <Uint8List>[];

    out.addAll(stitcher.onPrimaryHeader(buildFlvHeader()).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_videoSeqHeader(version: 1)).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_audioSeqHeader(version: 1)).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_videoKey(5000, 1)).chunksToEmit);

    stitcher.beginHandover();
    stitcher.onSecondaryTag(_videoSeqHeader(version: 2));
    stitcher.onSecondaryTag(_audioSeqHeader(version: 2));
    stitcher.onSecondaryTag(_videoKey(5100, 2));

    final sw = stitcher.onPrimaryTag(_videoKey(5100, 2));
    expect(sw.promotedSecondary, isTrue);
    out.addAll(sw.chunksToEmit);

    final tags = _parseEmitted(out);
    final vSeqs = tags.where((t) => t.isVideoSequenceHeader).toList();
    final aSeqs = tags.where((t) => t.isAudioSequenceHeader).toList();
    expect(vSeqs.length, 2);
    expect(vSeqs[1].payload[5], 2);
    expect(aSeqs.length, 2);
    expect(aSeqs[1].payload[2], 2);
  });

  test(
    'cross-clock: rebases timestamps monotonically and filters pre-kf audio',
    () {
      final stitcher = FlvStreamStitcher();
      final out = <Uint8List>[];

      out.addAll(stitcher.onPrimaryHeader(buildFlvHeader()).chunksToEmit);
      // Use tiny sequence header ts to confirm media clock ignores seq headers
      out.addAll(
        stitcher.onPrimaryTag(_videoSeqHeader(ts: 1, version: 1)).chunksToEmit,
      );
      out.addAll(
        stitcher.onPrimaryTag(_audioSeqHeader(ts: 2, version: 1)).chunksToEmit,
      );
      out.addAll(stitcher.onPrimaryTag(_videoKey(1000000, 1)).chunksToEmit);
      out.addAll(stitcher.onPrimaryTag(_videoInter(1000033, 2)).chunksToEmit);

      stitcher.beginHandover();
      stitcher.onSecondaryTag(_videoSeqHeader(ts: 0, version: 2));
      stitcher.onSecondaryTag(_audioSeqHeader(ts: 0, version: 2));
      // Non-keyframe in new clock domain is ignored
      expect(
        stitcher.onSecondaryTag(_videoInter(67, 10)).promotedSecondary,
        isFalse,
      );

      // First keyframe at ts=100 rebases to 1000033 + 33 = 1000066
      final sw = stitcher.onSecondaryTag(_videoKey(100, 11));
      expect(sw.closePrimary, isTrue);
      expect(sw.promotedSecondary, isTrue);
      out.addAll(sw.chunksToEmit);

      // Audio earlier than keyframe raw ts=100 must be dropped
      expect(stitcher.onPrimaryTag(_audio(80, 1)).chunksToEmit, isEmpty);
      out.addAll(stitcher.onPrimaryTag(_audio(110, 2)).chunksToEmit);
      out.addAll(stitcher.onPrimaryTag(_videoInter(133, 12)).chunksToEmit);

      final tags = _parseEmitted(out);
      expect(
        tags
            .where((t) => t.isVideo && t.isMediaData)
            .map((t) => t.timestamp)
            .toList(),
        [1000000, 1000033, 1000066, 1000099],
      );
      expect(
        tags
            .where((t) => t.isAudio && t.isMediaData)
            .map((t) => t.timestamp)
            .toList(),
        [1000076],
      );
      expect(tags.where((t) => t.isVideoSequenceHeader).length, 2);
      expect(tags.where((t) => t.isAudioSequenceHeader).length, 2);
    },
  );

  test('32-bit wrap-around stays continuous across switch', () {
    final stitcher = FlvStreamStitcher();
    final out = <Uint8List>[];

    out.addAll(stitcher.onPrimaryHeader(buildFlvHeader()).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_videoKey(0xFFFFFFD0, 1)).chunksToEmit);

    stitcher.beginHandover();
    stitcher.onSecondaryTag(_videoKey(0x00000020, 2)); // +80ms across wrap

    final sw = stitcher.onPrimaryTag(_videoKey(0x00000020, 2));
    expect(sw.promotedSecondary, isTrue);
    out.addAll(sw.chunksToEmit);

    final tags = _parseEmitted(out);
    final timestamps = tags.map((t) => t.timestamp).toList();
    expect(timestamps, [0xFFFFFFD0, 0x00000020]);
    expect(flvTimestampDelta(timestamps[1], timestamps[0]), 80);
  });

  test('primary EOF promotes buffered secondary keyframe immediately', () {
    final stitcher = FlvStreamStitcher();
    final out = <Uint8List>[];

    out.addAll(stitcher.onPrimaryHeader(buildFlvHeader()).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_videoKey(1000, 1)).chunksToEmit);

    stitcher.beginHandover();
    stitcher.onSecondaryTag(_videoKey(1100, 2));
    stitcher.onSecondaryTag(_videoInter(1133, 3));

    final eof = stitcher.onPrimaryEof();
    expect(eof.promotedSecondary, isTrue);
    out.addAll(eof.chunksToEmit);

    final tags = _parseEmitted(out);
    expect(tags.map((t) => t.timestamp).toList(), [1000, 1100, 1133]);
  });

  test('primary EOF without buffer awaits next valid secondary keyframe', () {
    final stitcher = FlvStreamStitcher();
    final out = <Uint8List>[];

    out.addAll(stitcher.onPrimaryHeader(buildFlvHeader()).chunksToEmit);
    out.addAll(stitcher.onPrimaryTag(_videoKey(1000, 1)).chunksToEmit);

    stitcher.beginHandover();
    final eof = stitcher.onPrimaryEof();
    expect(eof.promotedSecondary, isFalse);
    expect(stitcher.isAwaitingSecondaryKeyframe, isTrue);

    expect(
      stitcher.onSecondaryTag(_videoInter(1033, 2)).promotedSecondary,
      isFalse,
    );
    final rescue = stitcher.onSecondaryTag(_videoKey(1100, 3));
    expect(rescue.promotedSecondary, isTrue);
    out.addAll(rescue.chunksToEmit);

    final tags = _parseEmitted(out);
    expect(tags.map((t) => t.timestamp).toList(), [1000, 1100]);
  });
}
