import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/detected_media.dart';
import '../models/download_item.dart';
import 'hls_parser.dart';

class DownloadService extends ChangeNotifier {
  static const String _storageKey = 'arj_completed_downloads_v1';

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 60),
      followRedirects: true,
      maxRedirects: 5,
    ),
  );

  final List<DownloadItem> _items = [];
  final Map<String, CancelToken> _cancelTokens = {};

  List<DownloadItem> get items => List.unmodifiable(_items);

  List<DownloadItem> get activeDownloads => _items
      .where((e) =>
          e.status == DownloadStatus.queued ||
          e.status == DownloadStatus.downloading ||
          e.status == DownloadStatus.failed ||
          e.status == DownloadStatus.cancelled)
      .toList();

  List<DownloadItem> get completedDownloads =>
      _items.where((e) => e.status == DownloadStatus.completed).toList();

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_storageKey);
    if (raw == null || raw.isEmpty) return;

    try {
      final decoded = jsonDecode(raw) as List<dynamic>;
      final loaded = <DownloadItem>[];
      for (final entry in decoded) {
        final item = DownloadItem.fromJson(entry as Map<String, dynamic>);
        if (item.filePath != null && File(item.filePath!).existsSync()) {
          loaded.add(item);
        }
      }
      _items
        ..clear()
        ..addAll(loaded);
      notifyListeners();
    } catch (_) {
      // Ignore corrupt persisted state
    }
  }

  Future<void> _persistCompleted() async {
    final prefs = await SharedPreferences.getInstance();
    final completed = completedDownloads.map((e) => e.toJson()).toList();
    await prefs.setString(_storageKey, jsonEncode(completed));
  }

  Future<Directory> _getVideosDirectory() async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, 'ARJVideos'));
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  String _sanitizeFilename(String input) {
    final cleaned = input
        .replaceAll(RegExp(r'[^\w\s\-]'), '')
        .replaceAll(RegExp(r'\s+'), '_')
        .trim();
    if (cleaned.isEmpty) {
      return 'video_${DateTime.now().millisecondsSinceEpoch}';
    }
    return cleaned.length > 60 ? cleaned.substring(0, 60) : cleaned;
  }

  Future<HlsParseResult?> inspectHls(
    String url,
    Map<String, String> headers,
  ) async {
    try {
      final response = await _dio.get<String>(
        url,
        options: Options(
          headers: headers,
          responseType: ResponseType.plain,
        ),
      );
      final body = response.data;
      if (body == null || body.isEmpty) return null;
      return HlsParser.parse(body, url);
    } catch (_) {
      return null;
    }
  }

  Future<void> startDownload(
    DetectedMedia media, {
    String? customTitle,
    String? overrideUrl,
  }) async {
    final targetUrl = overrideUrl ?? media.url;
    final id = '${DateTime.now().millisecondsSinceEpoch}_${_items.length}';
    final title = (customTitle?.trim().isNotEmpty ?? false)
        ? customTitle!.trim()
        : media.displayTitle;

    final item = DownloadItem(
      id: id,
      title: title,
      url: targetUrl,
      format: media.format,
      status: DownloadStatus.queued,
      createdAt: DateTime.now(),
    );

    _items.insert(0, item);
    notifyListeners();

    final cancelToken = CancelToken();
    _cancelTokens[id] = cancelToken;

    if (media.format == MediaFormat.hls) {
      unawaited(
        _downloadHls(
          id: id,
          title: title,
          playlistUrl: targetUrl,
          headers: media.headers,
          cancelToken: cancelToken,
        ),
      );
    } else if (media.format == MediaFormat.dash) {
      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.failed,
          errorMessage:
              'Format MPEG-DASH (.mpd) akan didukung di update berikutnya (butuh FFmpeg muxer).',
        ),
      );
      _cancelTokens.remove(id);
    } else {
      unawaited(
        _downloadProgressive(
          id: id,
          title: title,
          url: targetUrl,
          format: media.format,
          headers: media.headers,
          cancelToken: cancelToken,
        ),
      );
    }
  }

  Future<void> _downloadProgressive({
    required String id,
    required String title,
    required String url,
    required MediaFormat format,
    required Map<String, String> headers,
    required CancelToken cancelToken,
  }) async {
    try {
      _updateItem(
        id,
        (old) => old.copyWith(status: DownloadStatus.downloading),
      );

      final dir = await _getVideosDirectory();
      final ext = format == MediaFormat.webm ? 'webm' : 'mp4';
      final fileName =
          '${_sanitizeFilename(title)}_${DateTime.now().millisecondsSinceEpoch}.$ext';
      final savePath = p.join(dir.path, fileName);

      await _dio.download(
        url,
        savePath,
        cancelToken: cancelToken,
        options: Options(headers: headers),
        onReceiveProgress: (received, total) {
          final progress = total > 0 ? (received / total).clamp(0.0, 1.0) : 0.0;
          _updateItem(
            id,
            (old) => old.copyWith(
              status: DownloadStatus.downloading,
              progress: progress,
              receivedBytes: received,
              totalBytes: total > 0 ? total : 0,
            ),
          );
        },
      );

      final fileSize = File(savePath).existsSync()
          ? File(savePath).lengthSync()
          : 0;

      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.completed,
          progress: 1.0,
          receivedBytes: fileSize,
          totalBytes: fileSize,
          filePath: savePath,
        ),
      );
      await _persistCompleted();
    } on DioException catch (e) {
      if (CancelToken.isCancel(e)) {
        _updateItem(
          id,
          (old) => old.copyWith(status: DownloadStatus.cancelled),
        );
      } else {
        _updateItem(
          id,
          (old) => old.copyWith(
            status: DownloadStatus.failed,
            errorMessage: e.message ?? 'Gagal mengunduh video.',
          ),
        );
      }
    } catch (e) {
      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.failed,
          errorMessage: e.toString(),
        ),
      );
    } finally {
      _cancelTokens.remove(id);
    }
  }

  Future<void> _downloadHls({
    required String id,
    required String title,
    required String playlistUrl,
    required Map<String, String> headers,
    required CancelToken cancelToken,
  }) async {
    IOSink? sink;
    File? outFile;
    try {
      _updateItem(
        id,
        (old) => old.copyWith(status: DownloadStatus.downloading),
      );

      final parsed = await inspectHls(playlistUrl, headers);
      if (parsed == null) {
        throw Exception('Gagal membaca playlist HLS (.m3u8).');
      }

      HlsMediaPlaylist? mediaPlaylist = parsed.mediaPlaylist;
      if (parsed.isMaster) {
        if (parsed.variants.isEmpty) {
          throw Exception('Playlist master HLS tidak memiliki stream.');
        }
        final bestVariant = parsed.variants.first;
        final nested = await inspectHls(bestVariant.url, headers);
        mediaPlaylist = nested?.mediaPlaylist;
      }

      if (mediaPlaylist == null || mediaPlaylist.segmentUrls.isEmpty) {
        throw Exception('Tidak ada segmen video di playlist HLS.');
      }

      if (mediaPlaylist.isDrmProtected) {
        throw Exception(
          'Video ini dilindungi DRM (FairPlay/Widevine) dan tidak dapat diunduh.',
        );
      }

      if (mediaPlaylist.isEncrypted) {
        throw Exception(
          'Stream HLS terenkripsi (AES-128) akan didukung di update berikutnya.',
        );
      }

      final allUrls = <String>[
        if (mediaPlaylist.initSegmentUrl != null) mediaPlaylist.initSegmentUrl!,
        ...mediaPlaylist.segmentUrls,
      ];

      final dir = await _getVideosDirectory();
      final isFmp4 = mediaPlaylist.initSegmentUrl != null ||
          allUrls.any((u) => u.toLowerCase().contains('.m4s'));
      final ext = isFmp4 ? 'mp4' : 'ts';
      final fileName =
          '${_sanitizeFilename(title)}_${DateTime.now().millisecondsSinceEpoch}.$ext';
      final savePath = p.join(dir.path, fileName);

      outFile = File(savePath);
      sink = outFile.openWrite();

      var totalReceived = 0;
      for (var i = 0; i < allUrls.length; i++) {
        if (cancelToken.isCancelled) {
          throw DioException.requestCancelled(
            requestOptions: RequestOptions(path: allUrls[i]),
            reason: 'Cancelled by user',
          );
        }

        final segResponse = await _dio.get<List<int>>(
          allUrls[i],
          cancelToken: cancelToken,
          options: Options(
            headers: headers,
            responseType: ResponseType.bytes,
          ),
        );

        final bytes = segResponse.data;
        if (bytes != null && bytes.isNotEmpty) {
          sink.add(bytes);
          totalReceived += bytes.length;
        }

        final progress = (i + 1) / allUrls.length;
        _updateItem(
          id,
          (old) => old.copyWith(
            status: DownloadStatus.downloading,
            progress: progress,
            receivedBytes: totalReceived,
            completedSegments: i + 1,
            totalSegments: allUrls.length,
          ),
        );
      }

      await sink.flush();
      await sink.close();
      sink = null;

      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.completed,
          progress: 1.0,
          receivedBytes: totalReceived,
          totalBytes: totalReceived,
          filePath: savePath,
        ),
      );
      await _persistCompleted();
    } on DioException catch (e) {
      await sink?.close();
      if (outFile != null && outFile.existsSync()) {
        outFile.deleteSync();
      }
      if (CancelToken.isCancel(e)) {
        _updateItem(
          id,
          (old) => old.copyWith(status: DownloadStatus.cancelled),
        );
      } else {
        _updateItem(
          id,
          (old) => old.copyWith(
            status: DownloadStatus.failed,
            errorMessage: e.message ?? 'Gagal mengunduh segmen HLS.',
          ),
        );
      }
    } catch (e) {
      await sink?.close();
      if (outFile != null && outFile.existsSync()) {
        outFile.deleteSync();
      }
      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.failed,
          errorMessage: e.toString().replaceFirst('Exception: ', ''),
        ),
      );
    } finally {
      _cancelTokens.remove(id);
    }
  }

  void cancelDownload(String id) {
    _cancelTokens[id]?.cancel('Cancelled by user');
    _cancelTokens.remove(id);
  }

  Future<void> deleteDownload(String id) async {
    cancelDownload(id);
    final idx = _items.indexWhere((e) => e.id == id);
    if (idx == -1) return;

    final item = _items[idx];
    if (item.filePath != null) {
      final file = File(item.filePath!);
      if (file.existsSync()) {
        await file.delete();
      }
    }

    _items.removeAt(idx);
    notifyListeners();
    await _persistCompleted();
  }

  void _updateItem(String id, DownloadItem Function(DownloadItem) updater) {
    final idx = _items.indexWhere((e) => e.id == id);
    if (idx == -1) return;
    _items[idx] = updater(_items[idx]);
    notifyListeners();
  }
}
