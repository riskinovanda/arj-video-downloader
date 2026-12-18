import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../models/detected_media.dart';
import '../models/download_item.dart';
import 'dash_parser.dart';
import 'hls_parser.dart';
import 'media_muxer.dart';

class _DownloadRequestSpec {
  final DetectedMedia media;
  final String? customTitle;
  final String? overrideUrl;
  final String? separateAudioUrl;
  final DashRepresentation? dashVideo;
  final DashRepresentation? dashAudio;

  const _DownloadRequestSpec({
    required this.media,
    this.customTitle,
    this.overrideUrl,
    this.separateAudioUrl,
    this.dashVideo,
    this.dashAudio,
  });
}

class _SegmentFetchTask {
  final int index;
  final String url;
  final String? rangeHeader;
  final HlsKeyInfo? key;
  final int sequenceNumber;

  const _SegmentFetchTask({
    required this.index,
    required this.url,
    this.rangeHeader,
    this.key,
    this.sequenceNumber = 0,
  });
}

class DownloadService extends ChangeNotifier {
  static const String _storageKey = 'arj_completed_downloads_v1';
  static const int _maxConcurrentSegments = 6;
  static const int _maxSegmentRetries = 3;

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 60),
      followRedirects: true,
      maxRedirects: 5,
    ),
  );

  final MediaMuxer _muxer = MediaMuxer();
  final List<DownloadItem> _items = [];
  final Map<String, CancelToken> _cancelTokens = {};
  final Map<String, _DownloadRequestSpec> _retrySpecs = {};

  List<DownloadItem> get items => List.unmodifiable(_items);

  List<DownloadItem> get activeDownloads => _items
      .where((e) =>
          e.status == DownloadStatus.queued ||
          e.status == DownloadStatus.downloading ||
          e.status == DownloadStatus.muxing ||
          e.status == DownloadStatus.failed ||
          e.status == DownloadStatus.cancelled)
      .toList();

  List<DownloadItem> get completedDownloads =>
      _items.where((e) => e.status == DownloadStatus.completed).toList();

  int get totalVaultBytes => completedDownloads.fold<int>(
        0,
        (sum, item) => sum + (item.totalBytes > 0 ? item.totalBytes : 0),
      );

  bool canRetry(String id) => _retrySpecs.containsKey(id);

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

  Future<void> _syncWakelock() async {
    final hasRunning = _items.any((e) => e.isInProgress);
    try {
      if (hasRunning) {
        await WakelockPlus.enable();
      } else {
        await WakelockPlus.disable();
      }
    } catch (_) {
      // Ignore wakelock errors in headless/test environments
    }
  }

  Future<void> _persistCompleted() async {
    final prefs = await SharedPreferences.getInstance();
    final completed = completedDownloads.map((e) => e.toJson()).toList();
    await prefs.setString(_storageKey, jsonEncode(completed));
  }

  /// Private in-app vault directory under Application Support.
  /// On iOS this directory is strictly private to the app and never appears
  /// in Apple Files or Apple Photos.
  Future<Directory> _getVideosDirectory() async {
    final supportDir = await getApplicationSupportDirectory();
    final dir = Directory(p.join(supportDir.path, 'ARJPrivateVault'));
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<Directory> _createTempWorkDir(String id) async {
    final tmp = await getTemporaryDirectory();
    final dir = Directory(p.join(tmp.path, 'arj_dl_$id'));
    if (dir.existsSync()) {
      await dir.delete(recursive: true);
    }
    await dir.create(recursive: true);
    return dir;
  }

  Future<void> _cleanupDir(Directory? dir) async {
    if (dir == null) return;
    try {
      if (dir.existsSync()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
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

  Future<DashParseResult?> inspectDash(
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
      return DashParser.parse(body, url);
    } catch (_) {
      return null;
    }
  }

  Future<void> startDownload(
    DetectedMedia media, {
    String? customTitle,
    String? overrideUrl,
    String? separateAudioUrl,
    DashRepresentation? dashVideo,
    DashRepresentation? dashAudio,
  }) async {
    final targetUrl = overrideUrl ?? media.url;
    final id = '${DateTime.now().millisecondsSinceEpoch}_${_items.length}';
    final title = (customTitle?.trim().isNotEmpty ?? false)
        ? customTitle!.trim()
        : media.displayTitle;

    final spec = _DownloadRequestSpec(
      media: media,
      customTitle: customTitle,
      overrideUrl: overrideUrl,
      separateAudioUrl: separateAudioUrl,
      dashVideo: dashVideo,
      dashAudio: dashAudio,
    );
    _retrySpecs[id] = spec;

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
    unawaited(_syncWakelock());

    _dispatchDownload(id, title, spec);
  }

  Future<void> retryDownload(String id) async {
    final spec = _retrySpecs[id];
    final idx = _items.indexWhere((e) => e.id == id);
    if (spec == null || idx == -1) return;

    final title = _items[idx].title;
    _items[idx] = _items[idx].copyWith(
      status: DownloadStatus.queued,
      progress: 0.0,
      receivedBytes: 0,
      totalBytes: 0,
      completedSegments: 0,
      totalSegments: 0,
      errorMessage: null,
    );
    notifyListeners();
    unawaited(_syncWakelock());

    _dispatchDownload(id, title, spec);
  }

  void _dispatchDownload(
    String id,
    String title,
    _DownloadRequestSpec spec,
  ) {
    final cancelToken = CancelToken();
    _cancelTokens[id] = cancelToken;

    final media = spec.media;
    final targetUrl = spec.overrideUrl ?? media.url;

    if (media.format == MediaFormat.hls) {
      unawaited(
        _downloadHls(
          id: id,
          title: title,
          playlistUrl: targetUrl,
          separateAudioUrl: spec.separateAudioUrl,
          headers: media.headers,
          cancelToken: cancelToken,
        ),
      );
    } else if (media.format == MediaFormat.dash) {
      unawaited(
        _downloadDash(
          id: id,
          title: title,
          manifestUrl: targetUrl,
          headers: media.headers,
          selectedVideo: spec.dashVideo,
          selectedAudio: spec.dashAudio,
          cancelToken: cancelToken,
        ),
      );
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
    Directory? workDir;
    try {
      _updateItem(
        id,
        (old) => old.copyWith(status: DownloadStatus.downloading),
      );

      final videosDir = await _getVideosDirectory();
      final ts = DateTime.now().millisecondsSinceEpoch;
      final baseName = '${_sanitizeFilename(title)}_$ts';
      final isWebm = format == MediaFormat.webm;

      String downloadPath;
      if (isWebm) {
        workDir = await _createTempWorkDir(id);
        downloadPath = p.join(workDir.path, '$baseName.webm');
      } else {
        downloadPath = p.join(videosDir.path, '$baseName.mp4');
      }

      await _dio.download(
        url,
        downloadPath,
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

      var finalPath = downloadPath;
      if (isWebm) {
        _updateItem(
          id,
          (old) => old.copyWith(
            status: DownloadStatus.muxing,
            progress: 0.98,
          ),
        );
        final mp4Path = p.join(videosDir.path, '$baseName.mp4');
        final remuxed = await _muxer.remuxToMp4(
          inputPath: downloadPath,
          outputPath: mp4Path,
        );
        if (remuxed) {
          finalPath = mp4Path;
        } else {
          final fallbackWebm = p.join(videosDir.path, '$baseName.webm');
          await File(downloadPath).copy(fallbackWebm);
          finalPath = fallbackWebm;
        }
      }

      final fileSize = File(finalPath).existsSync()
          ? File(finalPath).lengthSync()
          : 0;

      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.completed,
          progress: 1.0,
          receivedBytes: fileSize,
          totalBytes: fileSize,
          filePath: finalPath,
        ),
      );
      _retrySpecs.remove(id);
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
            errorMessage: e.message ?? 'Failed to download video.',
          ),
        );
      }
    } catch (e) {
      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.failed,
          errorMessage: e.toString().replaceFirst('Exception: ', ''),
        ),
      );
    } finally {
      await _cleanupDir(workDir);
      _cancelTokens.remove(id);
      unawaited(_syncWakelock());
    }
  }

  /// Fetches and caches 16-byte AES-128 keys by URI.
  Future<Uint8List> _fetchAesKey(
    String keyUri,
    Map<String, String> headers,
    Map<String, Uint8List> keyCache,
    CancelToken cancelToken,
  ) async {
    final cached = keyCache[keyUri];
    if (cached != null) return cached;

    final response = await _dio.get<List<int>>(
      keyUri,
      cancelToken: cancelToken,
      options: Options(
        headers: headers,
        responseType: ResponseType.bytes,
      ),
    );
    final bytes = response.data;
    if (bytes == null || bytes.length != 16) {
      throw Exception('Invalid AES-128 encryption key (${bytes?.length ?? 0} bytes).');
    }
    final keyBytes = Uint8List.fromList(bytes);
    keyCache[keyUri] = keyBytes;
    return keyBytes;
  }

  /// Decrypts an AES-128-CBC HLS segment using PKCS7 padding (with unpadded fallback).
  List<int> _decryptAes128Segment({
    required List<int> encryptedBytes,
    required Uint8List keyBytes,
    required List<int> ivBytes,
  }) {
    final key = enc.Key(keyBytes);
    final iv = enc.IV(Uint8List.fromList(ivBytes));
    final input = enc.Encrypted(Uint8List.fromList(encryptedBytes));
    try {
      final decrypter = enc.Encrypter(
        enc.AES(key, mode: enc.AESMode.cbc, padding: 'PKCS7'),
      );
      return decrypter.decryptBytes(input, iv: iv);
    } catch (_) {
      final rawDecrypter = enc.Encrypter(
        enc.AES(key, mode: enc.AESMode.cbc, padding: null),
      );
      return rawDecrypter.decryptBytes(input, iv: iv);
    }
  }

  /// Downloads a list of segments concurrently (up to [_maxConcurrentSegments])
  /// with automatic retries, optional AES-128 decryption, and ordered file assembly.
  Future<int> _downloadSegmentsParallel({
    required List<_SegmentFetchTask> tasks,
    required Directory workDir,
    required String prefix,
    required String outputFilePath,
    required Map<String, String> headers,
    required CancelToken cancelToken,
    required void Function(int completedDelta, int bytesDelta) onSegmentDone,
  }) async {
    final keyCache = <String, Uint8List>{};
    var nextTaskCursor = 0;
    Object? firstError;

    Future<List<int>> fetchWithRetry(_SegmentFetchTask task) async {
      Object? lastErr;
      for (var attempt = 1; attempt <= _maxSegmentRetries; attempt++) {
        if (cancelToken.isCancelled) {
          throw DioException.requestCancelled(
            requestOptions: RequestOptions(path: task.url),
            reason: 'Cancelled by user',
          );
        }
        try {
          final reqHeaders = <String, String>{...headers};
          if (task.rangeHeader != null && task.rangeHeader!.isNotEmpty) {
            reqHeaders['Range'] = task.rangeHeader!;
          }
          final response = await _dio.get<List<int>>(
            task.url,
            cancelToken: cancelToken,
            options: Options(
              headers: reqHeaders,
              responseType: ResponseType.bytes,
            ),
          );
          final data = response.data;
          if (data == null || data.isEmpty) {
            throw Exception('Empty segment: ${task.url}');
          }
          if (task.key != null && task.key!.isAes128) {
            final keyBytes = await _fetchAesKey(
              task.key!.uri!,
              headers,
              keyCache,
              cancelToken,
            );
            final ivBytes = HlsParser.buildAes128Iv(
              task.key!.ivHex,
              task.sequenceNumber,
            );
            return _decryptAes128Segment(
              encryptedBytes: data,
              keyBytes: keyBytes,
              ivBytes: ivBytes,
            );
          }
          return data;
        } on DioException catch (e) {
          if (CancelToken.isCancel(e)) rethrow;
          lastErr = e;
        } catch (e) {
          lastErr = e;
        }

        if (attempt < _maxSegmentRetries) {
          await Future<void>.delayed(Duration(milliseconds: 400 * attempt));
        }
      }
      throw lastErr ?? Exception('Failed to download segment.');
    }

    Future<void> worker() async {
      while (true) {
        if (firstError != null || cancelToken.isCancelled) return;
        final cursor = nextTaskCursor++;
        if (cursor >= tasks.length) return;

        final task = tasks[cursor];
        try {
          final bytes = await fetchWithRetry(task);
          final partFile = File(p.join(workDir.path, '${prefix}_${task.index}.part'));
          await partFile.writeAsBytes(bytes, flush: false);
          onSegmentDone(1, bytes.length);
        } catch (e) {
          firstError ??= e;
          return;
        }
      }
    }

    final workerCount = tasks.length < _maxConcurrentSegments
        ? tasks.length
        : _maxConcurrentSegments;
    await Future.wait(List.generate(workerCount, (_) => worker()));

    if (firstError != null) {
      throw firstError!;
    }
    if (cancelToken.isCancelled) {
      throw DioException.requestCancelled(
        requestOptions: RequestOptions(path: outputFilePath),
        reason: 'Cancelled by user',
      );
    }

    // Assemble parts in strict order into a single file
    final outFile = File(outputFilePath);
    final sink = outFile.openWrite();
    var totalBytes = 0;
    try {
      for (var i = 0; i < tasks.length; i++) {
        final partFile = File(p.join(workDir.path, '${prefix}_$i.part'));
        if (partFile.existsSync()) {
          final partBytes = await partFile.readAsBytes();
          sink.add(partBytes);
          totalBytes += partBytes.length;
          await partFile.delete();
        }
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
    return totalBytes;
  }

  List<_SegmentFetchTask> _buildHlsTasks(HlsMediaPlaylist playlist) {
    final tasks = <_SegmentFetchTask>[];
    var idx = 0;
    if (playlist.initSegmentUrl != null) {
      tasks.add(
        _SegmentFetchTask(
          index: idx++,
          url: playlist.initSegmentUrl!,
          rangeHeader: playlist.initByteRange?.rangeHeader,
        ),
      );
    }
    for (final seg in playlist.segments) {
      tasks.add(
        _SegmentFetchTask(
          index: idx++,
          url: seg.url,
          rangeHeader: seg.byteRange?.rangeHeader,
          key: seg.key,
          sequenceNumber: seg.sequenceNumber,
        ),
      );
    }
    return tasks;
  }

  bool _isFmp4Playlist(HlsMediaPlaylist playlist) {
    return playlist.initSegmentUrl != null ||
        playlist.segments.any(
          (s) =>
              s.url.toLowerCase().contains('.m4s') ||
              s.url.toLowerCase().contains('.mp4'),
        );
  }

  Future<void> _downloadHls({
    required String id,
    required String title,
    required String playlistUrl,
    String? separateAudioUrl,
    required Map<String, String> headers,
    required CancelToken cancelToken,
  }) async {
    Directory? workDir;
    try {
      _updateItem(
        id,
        (old) => old.copyWith(status: DownloadStatus.downloading),
      );

      final parsed = await inspectHls(playlistUrl, headers);
      if (parsed == null) {
        throw Exception('Failed to parse HLS playlist (.m3u8).');
      }

      HlsMediaPlaylist? videoPlaylist = parsed.mediaPlaylist;
      var effectiveAudioUrl = separateAudioUrl;

      if (parsed.isMaster) {
        if (parsed.variants.isEmpty) {
          throw Exception('Master HLS playlist has no video streams.');
        }
        final bestVariant = parsed.variants.first;
        effectiveAudioUrl ??= bestVariant.audioUrl;
        final nested = await inspectHls(bestVariant.url, headers);
        videoPlaylist = nested?.mediaPlaylist;
      }

      if (videoPlaylist == null || videoPlaylist.segments.isEmpty) {
        throw Exception('No video segments found in HLS playlist.');
      }
      if (videoPlaylist.isDrmProtected) {
        throw Exception(
          'This video is DRM-protected (FairPlay/Widevine) and cannot be downloaded.',
        );
      }
      if (videoPlaylist.hasUnsupportedEncryption) {
        throw Exception(
          'This HLS encryption format is not supported yet.',
        );
      }

      // Inspect optional separate audio playlist
      HlsMediaPlaylist? audioPlaylist;
      if (effectiveAudioUrl != null && effectiveAudioUrl.isNotEmpty) {
        final audioParsed = await inspectHls(effectiveAudioUrl, headers);
        final candidate = audioParsed?.mediaPlaylist;
        if (candidate != null &&
            candidate.segments.isNotEmpty &&
            !candidate.isDrmProtected &&
            !candidate.hasUnsupportedEncryption) {
          audioPlaylist = candidate;
        }
      }

      final videoTasks = _buildHlsTasks(videoPlaylist);
      final audioTasks =
          audioPlaylist != null ? _buildHlsTasks(audioPlaylist) : <_SegmentFetchTask>[];
      final totalSegments = videoTasks.length + audioTasks.length;

      var completedSegments = 0;
      var totalReceivedBytes = 0;

      void reportProgress(int segDelta, int bytesDelta) {
        completedSegments += segDelta;
        totalReceivedBytes += bytesDelta;
        final progress = totalSegments > 0
            ? (completedSegments / totalSegments * 0.92).clamp(0.0, 0.92)
            : 0.0;
        _updateItem(
          id,
          (old) => old.copyWith(
            status: DownloadStatus.downloading,
            progress: progress,
            receivedBytes: totalReceivedBytes,
            completedSegments: completedSegments,
            totalSegments: totalSegments,
          ),
        );
      }

      workDir = await _createTempWorkDir(id);
      final videoIsFmp4 = _isFmp4Playlist(videoPlaylist);
      final tempVideoPath = p.join(
        workDir.path,
        videoIsFmp4 ? 'video.mp4' : 'video.ts',
      );

      await _downloadSegmentsParallel(
        tasks: videoTasks,
        workDir: workDir,
        prefix: 'v',
        outputFilePath: tempVideoPath,
        headers: headers,
        cancelToken: cancelToken,
        onSegmentDone: reportProgress,
      );

      String? tempAudioPath;
      var audioIsTs = false;
      if (audioPlaylist != null && audioTasks.isNotEmpty) {
        final audioIsFmp4 = _isFmp4Playlist(audioPlaylist);
        audioIsTs = !audioIsFmp4;
        tempAudioPath = p.join(
          workDir.path,
          audioIsFmp4 ? 'audio.m4a' : 'audio.ts',
        );
        await _downloadSegmentsParallel(
          tasks: audioTasks,
          workDir: workDir,
          prefix: 'a',
          outputFilePath: tempAudioPath,
          headers: headers,
          cancelToken: cancelToken,
          onSegmentDone: reportProgress,
        );
      }

      // Mux / Remux to iOS-native MP4 using FFmpeg
      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.muxing,
          progress: 0.95,
        ),
      );

      final videosDir = await _getVideosDirectory();
      final ts = DateTime.now().millisecondsSinceEpoch;
      final baseName = '${_sanitizeFilename(title)}_$ts';
      final finalMp4Path = p.join(videosDir.path, '$baseName.mp4');

      bool muxOk;
      if (tempAudioPath != null) {
        muxOk = await _muxer.muxVideoAndAudio(
          videoPath: tempVideoPath,
          audioPath: tempAudioPath,
          outputPath: finalMp4Path,
          isAudioMpegTs: audioIsTs,
        );
      } else {
        muxOk = await _muxer.remuxToMp4(
          inputPath: tempVideoPath,
          outputPath: finalMp4Path,
          isMpegTs: !videoIsFmp4,
        );
      }

      String finalPath;
      if (muxOk) {
        finalPath = finalMp4Path;
      } else {
        // Fallback: preserve raw assembled file rather than losing the download
        final fallbackExt = videoIsFmp4 ? 'mp4' : 'ts';
        finalPath = p.join(videosDir.path, '$baseName.$fallbackExt');
        await File(tempVideoPath).copy(finalPath);
      }

      final finalSize =
          File(finalPath).existsSync() ? File(finalPath).lengthSync() : totalReceivedBytes;

      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.completed,
          progress: 1.0,
          receivedBytes: finalSize,
          totalBytes: finalSize,
          completedSegments: totalSegments,
          totalSegments: totalSegments,
          filePath: finalPath,
        ),
      );
      _retrySpecs.remove(id);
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
            errorMessage: e.message ?? 'Failed to download HLS segments.',
          ),
        );
      }
    } catch (e) {
      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.failed,
          errorMessage: e.toString().replaceFirst('Exception: ', ''),
        ),
      );
    } finally {
      await _cleanupDir(workDir);
      _cancelTokens.remove(id);
      unawaited(_syncWakelock());
    }
  }

  List<_SegmentFetchTask> _buildDashTasks(DashRepresentation rep) {
    final tasks = <_SegmentFetchTask>[];
    var idx = 0;
    if (rep.initSegmentUrl != null && rep.initSegmentUrl!.isNotEmpty) {
      tasks.add(_SegmentFetchTask(index: idx++, url: rep.initSegmentUrl!));
    }
    for (final url in rep.segmentUrls) {
      tasks.add(_SegmentFetchTask(index: idx++, url: url));
    }
    return tasks;
  }

  Future<void> _downloadDash({
    required String id,
    required String title,
    required String manifestUrl,
    required Map<String, String> headers,
    DashRepresentation? selectedVideo,
    DashRepresentation? selectedAudio,
    required CancelToken cancelToken,
  }) async {
    Directory? workDir;
    try {
      _updateItem(
        id,
        (old) => old.copyWith(status: DownloadStatus.downloading),
      );

      var videoRep = selectedVideo;
      var audioRep = selectedAudio;

      if (videoRep == null) {
        final parsed = await inspectDash(manifestUrl, headers);
        if (parsed == null) {
          throw Exception('Failed to parse MPEG-DASH manifest (.mpd).');
        }
        if (parsed.isDrmProtected) {
          throw Exception(
            'This DASH video is DRM-protected (Widevine/PlayReady/FairPlay) and cannot be downloaded.',
          );
        }
        if (parsed.videoRepresentations.isEmpty) {
          throw Exception('No video streams found in MPEG-DASH manifest.');
        }
        videoRep = parsed.videoRepresentations.first;
        audioRep ??= parsed.bestAudio;
      }

      final videoTasks = _buildDashTasks(videoRep);
      final audioTasks =
          audioRep != null ? _buildDashTasks(audioRep) : <_SegmentFetchTask>[];
      final totalSegments = videoTasks.length + audioTasks.length;

      var completedSegments = 0;
      var totalReceivedBytes = 0;

      void reportProgress(int segDelta, int bytesDelta) {
        completedSegments += segDelta;
        totalReceivedBytes += bytesDelta;
        final progress = totalSegments > 0
            ? (completedSegments / totalSegments * 0.92).clamp(0.0, 0.92)
            : 0.0;
        _updateItem(
          id,
          (old) => old.copyWith(
            status: DownloadStatus.downloading,
            progress: progress,
            receivedBytes: totalReceivedBytes,
            completedSegments: completedSegments,
            totalSegments: totalSegments,
          ),
        );
      }

      workDir = await _createTempWorkDir(id);
      final videoExt = videoRep.mimeType.contains('webm') ? 'webm' : 'mp4';
      final tempVideoPath = p.join(workDir.path, 'dash_video.$videoExt');

      await _downloadSegmentsParallel(
        tasks: videoTasks,
        workDir: workDir,
        prefix: 'dv',
        outputFilePath: tempVideoPath,
        headers: headers,
        cancelToken: cancelToken,
        onSegmentDone: reportProgress,
      );

      String? tempAudioPath;
      if (audioRep != null && audioTasks.isNotEmpty) {
        final audioExt = audioRep.mimeType.contains('webm') ? 'webm' : 'm4a';
        tempAudioPath = p.join(workDir.path, 'dash_audio.$audioExt');
        await _downloadSegmentsParallel(
          tasks: audioTasks,
          workDir: workDir,
          prefix: 'da',
          outputFilePath: tempAudioPath,
          headers: headers,
          cancelToken: cancelToken,
          onSegmentDone: reportProgress,
        );
      }

      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.muxing,
          progress: 0.95,
        ),
      );

      final videosDir = await _getVideosDirectory();
      final ts = DateTime.now().millisecondsSinceEpoch;
      final baseName = '${_sanitizeFilename(title)}_$ts';
      final finalMp4Path = p.join(videosDir.path, '$baseName.mp4');

      bool muxOk;
      if (tempAudioPath != null) {
        muxOk = await _muxer.muxVideoAndAudio(
          videoPath: tempVideoPath,
          audioPath: tempAudioPath,
          outputPath: finalMp4Path,
        );
      } else {
        muxOk = await _muxer.remuxToMp4(
          inputPath: tempVideoPath,
          outputPath: finalMp4Path,
        );
      }

      String finalPath;
      if (muxOk) {
        finalPath = finalMp4Path;
      } else {
        finalPath = p.join(videosDir.path, '$baseName.$videoExt');
        await File(tempVideoPath).copy(finalPath);
      }

      final finalSize = File(finalPath).existsSync()
          ? File(finalPath).lengthSync()
          : totalReceivedBytes;

      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.completed,
          progress: 1.0,
          receivedBytes: finalSize,
          totalBytes: finalSize,
          completedSegments: totalSegments,
          totalSegments: totalSegments,
          filePath: finalPath,
        ),
      );
      _retrySpecs.remove(id);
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
            errorMessage: e.message ?? 'Failed to download MPEG-DASH segments.',
          ),
        );
      }
    } catch (e) {
      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.failed,
          errorMessage: e.toString().replaceFirst('Exception: ', ''),
        ),
      );
    } finally {
      await _cleanupDir(workDir);
      _cancelTokens.remove(id);
      unawaited(_syncWakelock());
    }
  }

  void cancelDownload(String id) {
    _cancelTokens[id]?.cancel('Cancelled by user');
    _cancelTokens.remove(id);
    unawaited(_syncWakelock());
  }

  Future<void> renameDownload(String id, String newTitle) async {
    final cleaned = newTitle.trim();
    if (cleaned.isEmpty) return;
    _updateItem(id, (old) => old.copyWith(title: cleaned));
    await _persistCompleted();
  }

  Future<void> deleteDownload(String id) async {
    cancelDownload(id);
    _retrySpecs.remove(id);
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
    unawaited(_syncWakelock());
  }

  void _updateItem(String id, DownloadItem Function(DownloadItem) updater) {
    final idx = _items.indexWhere((e) => e.id == id);
    if (idx == -1) return;
    _items[idx] = updater(_items[idx]);
    notifyListeners();
  }
}
