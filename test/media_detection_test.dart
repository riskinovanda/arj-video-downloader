import 'dart:convert';

import 'package:arj_video_downloader/models/detected_media.dart';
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
}
