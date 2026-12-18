import 'package:arj_video_downloader/models/detected_media.dart';
import 'package:arj_video_downloader/models/download_item.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('serializes and restores paused DownloadItem with pageUrl and errorLog', () {
    final item = DownloadItem(
      id: 'dl_1',
      title: 'Test Stream',
      url: 'https://cdn.example.com/index.m3u8',
      pageUrl: 'https://site.example.com/watch/123',
      format: MediaFormat.hls,
      status: DownloadStatus.paused,
      progress: 0.45,
      receivedBytes: 50 * 1024 * 1024,
      totalBytes: 110 * 1024 * 1024,
      completedSegments: 45,
      totalSegments: 100,
      errorLog: 'Sample trace',
      createdAt: DateTime(2026, 12, 18),
    );

    final restored = DownloadItem.fromJson(item.toJson());
    expect(restored.id, 'dl_1');
    expect(restored.status, DownloadStatus.paused);
    expect(restored.pageUrl, 'https://site.example.com/watch/123');
    expect(restored.completedSegments, 45);
    expect(restored.totalSegments, 100);
    expect(restored.errorLog, 'Sample trace');
    expect(restored.isInProgress, isFalse);
    expect(restored.canPause, isFalse);
  });
}
