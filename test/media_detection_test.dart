import 'dart:convert';

import 'package:arj_video_downloader/models/detected_media.dart';
import 'package:arj_video_downloader/services/download_service.dart';
import 'package:arj_video_downloader/services/media_probe_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('filters ad hosts and raw streaming segments', () {
    expect(
      DetectedMedia.isAdOrNoiseUrl('https://googleads.g.doubleclick.net/video.mp4'),
      isTrue,
    );
    expect(
      DetectedMedia.isAdOrNoiseUrl('https://cdn.example.com/seg_001.ts?token=abc'),
      isTrue,
    );
    expect(
      DetectedMedia.isAdOrNoiseUrl('blob:https://example.com/1234-5678'),
      isTrue,
    );
    expect(
      DetectedMedia.isAdOrNoiseUrl('https://cdn.example.com/stream/master.m3u8'),
      isFalse,
    );
  });

  test('detects container and manifest formats from magic bytes', () {
    // MP4 ftyp header
    final mp4Bytes = [0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73];
    expect(MediaProbeService.detectFormatFromBytes(mp4Bytes), MediaFormat.mp4);

    // WebM EBML header
    final webmBytes = [0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x86, 0x81];
    expect(MediaProbeService.detectFormatFromBytes(webmBytes), MediaFormat.webm);

    // Extensionless HLS manifest text
    final hlsBytes = utf8.encode('#EXTM3U\n#EXT-X-VERSION:3\n');
    expect(MediaProbeService.detectFormatFromBytes(hlsBytes), MediaFormat.hls);

    // Extensionless DASH manifest text
    final dashBytes = utf8.encode('<?xml version="1.0"?><MPD></MPD>');
    expect(MediaProbeService.detectFormatFromBytes(dashBytes), MediaFormat.dash);
  });

  test('merges duplicate DetectedMedia preserving richer metadata', () {
    final first = DetectedMedia(
      url: 'https://cdn.example.com/play?id=1',
      format: MediaFormat.mp4,
      source: 'fetch',
      pageTitle: '',
      pageUrl: 'https://example.com/watch',
      detectedAt: DateTime(2026, 1, 1),
      headers: const {'Referer': 'https://example.com/watch'},
    );

    final second = DetectedMedia(
      url: 'https://cdn.example.com/play?id=1',
      format: MediaFormat.mp4,
      source: 'fetch',
      pageTitle: 'Sample Video',
      pageUrl: 'https://example.com/watch',
      mimeType: 'video/mp4',
      contentLength: 10 * 1024 * 1024,
      detectedAt: DateTime(2026, 1, 1),
      headers: const {'Authorization': 'Bearer tok'},
    );

    final merged = first.merge(second);
    expect(merged.pageTitle, 'Sample Video');
    expect(merged.contentLength, 10 * 1024 * 1024);
    expect(merged.headers['Referer'], 'https://example.com/watch');
    expect(merged.headers['Authorization'], 'Bearer tok');
    expect(merged.formattedSize, '10.0 MB');
  });

  test('preserves iframe Referer/Origin and manifestBody over native parent event', () {
    final iframeEvent = DetectedMedia(
      url: 'https://cdn.embed2free.example/hls/master.m3u8',
      format: MediaFormat.hls,
      source: 'fetch-manifest',
      pageTitle: 'Embed2free',
      pageUrl: 'https://embed2free.example/e/abc',
      manifestBody: '#EXTM3U\n#EXTINF:4.0,\nseg1.ts\n',
      detectedAt: DateTime(2026, 1, 1),
      headers: const {
        'Referer': 'https://embed2free.example/e/abc',
        'Origin': 'https://embed2free.example',
      },
    );

    final nativeParentEvent = DetectedMedia(
      url: 'https://cdn.embed2free.example/hls/master.m3u8',
      format: MediaFormat.hls,
      source: 'native-xmlhttprequest',
      pageTitle: 'Parent Site',
      pageUrl: 'https://parent-site.example/watch',
      detectedAt: DateTime(2026, 1, 1),
      headers: const {
        'Referer': 'https://parent-site.example/watch',
        'Origin': 'https://parent-site.example',
      },
    );

    final merged = iframeEvent.merge(nativeParentEvent);
    expect(merged.headers['Referer'], 'https://embed2free.example/e/abc');
    expect(merged.headers['Origin'], 'https://embed2free.example');
    expect(merged.manifestBody, contains('#EXTM3U'));
  });

  test('strips fake PNG header prepended before MPEG-TS sync packets', () {
    // 8-byte fake PNG header followed by 3 valid 188-byte MPEG-TS packets
    final fakePng = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    final tsPackets = List<int>.filled(188 * 3, 0x00);
    tsPackets[0] = 0x47;
    tsPackets[188] = 0x47;
    tsPackets[376] = 0x47;

    final combined = [...fakePng, ...tsPackets];
    final stripped = DownloadService.stripFakeSegmentHeader(combined);
    expect(stripped.length, tsPackets.length);
    expect(stripped[0], 0x47);
    expect(stripped[188], 0x47);
  });
}
