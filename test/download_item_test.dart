import 'dart:io';

import 'package:arj_video_downloader/models/detected_media.dart';
import 'package:arj_video_downloader/models/download_item.dart';
import 'package:arj_video_downloader/models/vault_folder.dart';
import 'package:arj_video_downloader/services/download_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  test('stitches part files in background isolate without unsendable closure error', () async {
    final tmpDir = await Directory.systemTemp.createTemp('arj_stitch_test_');
    try {
      final tsPayload = List<int>.filled(188 * 3, 0x00);
      tsPayload[0] = 0x47;
      tsPayload[188] = 0x47;
      tsPayload[376] = 0x47;

      final fakePngHeader = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
      final part0 = File('${tmpDir.path}/v_0.part')
        ..writeAsBytesSync([...fakePngHeader, ...tsPayload]);
      final part1 = File('${tmpDir.path}/v_1.part')..writeAsBytesSync(tsPayload);
      final outPath = '${tmpDir.path}/video.ts';

      final written = await DownloadService.stitchPartFilesInIsolate(
        partFilePaths: [part0.path, part1.path],
        outputFilePath: outPath,
        stripFakeTsHeaders: true,
      );

      expect(written, 188 * 6);
      final outBytes = File(outPath).readAsBytesSync();
      expect(outBytes.length, 188 * 6);
      expect(outBytes[0], 0x47);
      expect(outBytes[188 * 3], 0x47);
      // Checkpoint files remain intact until full download completion
      expect(part0.existsSync(), isTrue);
      expect(part1.existsSync(), isTrue);
    } finally {
      await tmpDir.delete(recursive: true);
    }
  });

  test('relocates vault file path after iOS sandbox container UUID rotation', () async {
    final newVaultDir = await Directory.systemTemp.createTemp('arj_vault_new_');
    try {
      final actualFile = File('${newVaultDir.path}/my_video_1797654321000.mp4')
        ..writeAsBytesSync([1, 2, 3, 4]);
      const staleOldContainerPath =
          '/var/mobile/Containers/Data/Application/OLD-UUID-1111/Library/Application Support/ARJPrivateVault/my_video_1797654321000.mp4';

      final resolved = DownloadService.resolveVaultFilePath(
        staleOldContainerPath,
        newVaultDir.path,
      );
      expect(resolved, actualFile.path);
    } finally {
      await newVaultDir.delete(recursive: true);
    }
  });

  test('DownloadSpeedTracker computes rolling speed and byte/segment ETA', () {
    final tracker = DownloadSpeedTracker();
    tracker.recordBytes(1024 * 1024, nowMs: 1000);
    tracker.recordBytes(1024 * 1024, nowMs: 2000);

    // 2 MB over 1000ms span => ~2 MB/s smoothed
    expect(tracker.bytesPerSecond, greaterThan(1024 * 1024));

    final byteEta = tracker.estimateEtaSeconds(
      receivedBytes: 2 * 1024 * 1024,
      totalBytes: 12 * 1024 * 1024,
    );
    expect(byteEta, isNotNull);
    expect(byteEta!, greaterThan(0));

    final segEta = tracker.estimateEtaSeconds(
      receivedBytes: 2 * 1024 * 1024,
      completedSegments: 20,
      totalSegments: 100,
    );
    expect(segEta, isNotNull);
    expect(segEta!, greaterThan(0));
  });

  test('VaultFolder serializes and DownloadService persists folder CRUD', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    final service = DownloadService();

    final created = await service.createFolder('Favorites');
    expect(created, isNotNull);
    expect(service.folders.length, 1);
    expect(service.folders.first.name, 'Favorites');

    final roundTripped = VaultFolder.fromJson(created!.toJson());
    expect(roundTripped.id, created.id);
    expect(roundTripped.name, 'Favorites');

    await service.renameFolder(created.id, 'Movies');
    expect(service.folderById(created.id)?.name, 'Movies');

    await service.deleteFolder(created.id);
    expect(service.folders, isEmpty);
  });
}
