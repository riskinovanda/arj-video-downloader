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

  String _summarizeHeaders(Map<String, String> headers) {
    final safe = <String, String>{};
    headers.forEach((k, v) {
      final lower = k.toLowerCase();
      if (lower == 'cookie' || lower == 'authorization') {
        safe[k] = '<present: ${v.length} chars>';
      } else {
        safe[k] = v;
      }
    });
    return safe.toString();
  }

  String _snippet(String text, {int maxLen = 300}) {
    final cleaned = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.length <= maxLen) return cleaned;
    return '${cleaned.substring(0, maxLen)}...';
  }

  String _formatDioError(DioException e) {
    final status = e.response?.statusCode;
    final statusMsg = e.response?.statusMessage ?? '';
    final url = e.requestOptions.uri.toString();
    return 'DioException(type=${e.type.name}, status=$status $statusMsg, url=$url, msg=${e.message})';
  }

  Future<({String body, Map<String, String> headers})> _fetchTextWithFallback(
    String url,
    Map<String, String> baseHeaders, {
    CancelToken? cancelToken,
    StringBuffer? traceLog,
  }) async {
    final candidates = _buildHeaderCandidates(baseHeaders, url);
    Object? lastError;

    for (var i = 0; i < candidates.length; i++) {
      final candidateHeaders = candidates[i];
      if (cancelToken?.isCancelled ?? false) {
        throw DioException.requestCancelled(
          requestOptions: RequestOptions(path: url),
          reason: 'Cancelled by user',
        );
      }
      traceLog?.writeln(
        'Fetch[$i] GET $url | headers=${_summarizeHeaders(candidateHeaders)}',
      );
      try {
        final response = await _dio.get<List<int>>(
          url,
          cancelToken: cancelToken,
          options: Options(
            headers: candidateHeaders,
            responseType: ResponseType.bytes,
          ),
        );
        final rawBytes = response.data;
        final ct = response.headers.value('content-type') ?? '';
        traceLog?.writeln(
          'Fetch[$i] -> HTTP ${response.statusCode} | content-type=$ct | bytes=${rawBytes?.length ?? 0}',
        );
        if (rawBytes != null && rawBytes.isNotEmpty) {
          final text = utf8.decode(rawBytes, allowMalformed: true);
          if (text.trim().isNotEmpty) {
            traceLog?.writeln('Fetch[$i] body preview: ${_snippet(text)}');
            return (body: text, headers: candidateHeaders);
          }
        }
        lastError = Exception('Server returned an empty playlist response.');
      } on DioException catch (e) {
        if (CancelToken.isCancel(e)) rethrow;
        final status = e.response?.statusCode;
        traceLog?.writeln('Fetch[$i] ERROR: ${_formatDioError(e)}');
        if (status != null) {
          lastError = Exception(
            'HTTP $status (${e.response?.statusMessage ?? 'Request rejected'})',
          );
          if (status == 400 || status == 401 || status == 403 || status == 404) {
            continue;
          }
          break;
        }
        lastError = Exception(e.message ?? 'Network error while fetching playlist.');
        break;
      } catch (e) {
        traceLog?.writeln('Fetch[$i] EXCEPTION: $e');
        lastError = e;
        break;
      }
    }

    throw lastError ?? Exception('Failed to fetch playlist.');
  }

  List<Map<String, String>> _buildHeaderCandidates(
    Map<String, String> baseHeaders,
    String targetUrl,
  ) {
    final primary = <String, String>{
      'Accept': '*/*',
      ...baseHeaders,
    };

    final candidates = <Map<String, String>>[primary];

    // Variant 2: Origin-only Referer + drop Origin header (many embed CDNs reject Origin)
    final referer = primary['Referer'] ?? primary['referer'];
    final refUri = referer != null ? Uri.tryParse(referer) : null;
    if (refUri != null &&
        (refUri.scheme == 'http' || refUri.scheme == 'https') &&
        refUri.hasAuthority) {
      final originReferer = Map<String, String>.from(primary)
        ..remove('Origin')
        ..remove('origin')
        ..remove('referer')
        ..['Referer'] = '${refUri.origin}/';
      candidates.add(originReferer);
    }

    // Variant 3: Drop both Referer and Origin (keep User-Agent & Cookie)
    final noRef = Map<String, String>.from(primary)
      ..remove('Referer')
      ..remove('referer')
      ..remove('Origin')
      ..remove('origin');
    candidates.add(noRef);

    // Variant 4: Use target CDN's own origin as Referer
    final targetUri = Uri.tryParse(targetUrl);
    if (targetUri != null &&
        (targetUri.scheme == 'http' || targetUri.scheme == 'https') &&
        targetUri.hasAuthority) {
      final selfRef = Map<String, String>.from(noRef)
        ..['Referer'] = '${targetUri.origin}/';
      candidates.add(selfRef);
    }

    return candidates;
  }

  static bool _isSameHost(String? urlA, String? urlB) {
    if (urlA == null || urlB == null) return false;
    final hostA = Uri.tryParse(urlA)?.host.toLowerCase();
    final hostB = Uri.tryParse(urlB)?.host.toLowerCase();
    if (hostA == null || hostB == null || hostA.isEmpty || hostB.isEmpty) {
      return false;
    }
    return hostA == hostB;
  }

  List<Map<String, String>> _buildSegmentHeaderCandidates(
    Map<String, String> baseHeaders,
    String segmentUrl,
    String playlistUrl,
  ) {
    final sameHost = _isSameHost(segmentUrl, playlistUrl);
    final ua = baseHeaders['User-Agent'] ?? baseHeaders['user-agent'];

    // Clean headers without leaking cookies/origin from the embed site to third-party CDNs
    final cleanNoCookie = <String, String>{
      'Accept': '*/*',
      if (ua != null && ua.isNotEmpty) 'User-Agent': ua,
    };

    if (!sameHost) {
      final candidates = <Map<String, String>>[cleanNoCookie];
      final referer = baseHeaders['Referer'] ?? baseHeaders['referer'];
      final refUri = referer != null ? Uri.tryParse(referer) : null;
      if (refUri != null &&
          (refUri.scheme == 'http' || refUri.scheme == 'https') &&
          refUri.hasAuthority) {
        candidates.add(<String, String>{
          ...cleanNoCookie,
          'Referer': '${refUri.origin}/',
        });
      }
      candidates.add(<String, String>{
        'Accept': '*/*',
        ...baseHeaders,
      });
      return candidates;
    }

    return [
      ..._buildHeaderCandidates(baseHeaders, segmentUrl),
      cleanNoCookie,
    ];
  }

  /// Strips disguised image/junk headers (e.g. PNG/GIF/JPEG/WebP bytes) that
  /// obfuscated embed players prepend before valid 188-byte MPEG-TS packets.
  static List<int> stripFakeSegmentHeader(List<int> bytes) {
    if (bytes.length < 377) return bytes;
    // Fast path: already starts with MPEG-TS sync byte 0x47
    if (bytes[0] == 0x47) return bytes;
    // Fast path: ISO BMFF / fMP4 box (ftyp / styp / moof / sidx / mdat)
    if (bytes.length >= 8) {
      final box = String.fromCharCodes(bytes.sublist(4, 8));
      if (box == 'ftyp' ||
          box == 'styp' ||
          box == 'moof' ||
          box == 'sidx' ||
          box == 'mdat' ||
          box == 'free') {
        return bytes;
      }
    }

    final hasThreePackets = bytes.length >= 565;
    final limitOffset = hasThreePackets ? bytes.length - 377 : bytes.length - 189;
    final maxScan = limitOffset < 32768 ? limitOffset : 32768;
    for (var i = 1; i <= maxScan; i++) {
      if (bytes[i] == 0x47 &&
          bytes[i + 188] == 0x47 &&
          (!hasThreePackets || bytes[i + 376] == 0x47)) {
        return bytes.sublist(i);
      }
    }
    return bytes;
  }

  Future<HlsParseResult?> inspectHls(
    String url,
    Map<String, String> headers, {
    String? cachedBody,
  }) async {
    if (cachedBody != null && cachedBody.trim().isNotEmpty) {
      try {
        return HlsParser.parse(cachedBody, url);
      } catch (_) {
        // Fall through to network fetch if cached body was incomplete
      }
    }
    try {
      final fetched = await _fetchTextWithFallback(url, headers);
      return HlsParser.parse(fetched.body, url);
    } catch (_) {
      return null;
    }
  }

  Future<DashParseResult?> inspectDash(
    String url,
    Map<String, String> headers, {
    String? cachedBody,
  }) async {
    if (cachedBody != null && cachedBody.trim().isNotEmpty) {
      try {
        return DashParser.parse(cachedBody, url);
      } catch (_) {
        // Fall through to network fetch
      }
    }
    try {
      final fetched = await _fetchTextWithFallback(url, headers);
      return DashParser.parse(fetched.body, url);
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
      final cachedManifest =
          (spec.overrideUrl == null || spec.overrideUrl == media.url)
              ? media.manifestBody
              : null;
      unawaited(
        _downloadHls(
          id: id,
          title: title,
          playlistUrl: targetUrl,
          separateAudioUrl: spec.separateAudioUrl,
          cachedManifestBody: cachedManifest,
          headers: media.headers,
          cancelToken: cancelToken,
        ),
      );
    } else if (media.format == MediaFormat.dash) {
      final cachedManifest =
          (spec.overrideUrl == null || spec.overrideUrl == media.url)
              ? media.manifestBody
              : null;
      unawaited(
        _downloadDash(
          id: id,
          title: title,
          manifestUrl: targetUrl,
          cachedManifestBody: cachedManifest,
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
    final trace = StringBuffer()
      ..writeln('=== ARJ Video Downloader Error Log ===')
      ..writeln('Time: ${DateTime.now().toIso8601String()}')
      ..writeln('Type: Progressive (${format.name})')
      ..writeln('Title: $title')
      ..writeln('URL: $url')
      ..writeln('Headers: ${_summarizeHeaders(headers)}');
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
      trace.writeln('FINAL ERROR: ${_formatDioError(e)}');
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
            errorLog: trace.toString(),
          ),
        );
      }
    } catch (e) {
      trace.writeln('FINAL EXCEPTION: $e');
      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.failed,
          errorMessage: e
              .toString()
              .replaceFirst('Exception: ', '')
              .replaceFirst('FormatException: ', ''),
          errorLog: trace.toString(),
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
    required String playlistUrl,
    required Map<String, String> headers,
    required CancelToken cancelToken,
    required void Function(int completedDelta, int bytesDelta) onSegmentDone,
    bool stripFakeTsHeaders = false,
    StringBuffer? traceLog,
  }) async {
    final keyCache = <String, Uint8List>{};
    var nextTaskCursor = 0;
    var succeededCount = 0;
    var skippedCount = 0;
    // Allow skipping occasional dead/404/bait segments on large playlists (up to 5%, max 25)
    final maxAllowedSkips = tasks.length >= 10
        ? (tasks.length * 0.05).ceil().clamp(1, 25).toInt()
        : 0;
    Object? firstError;

    bool isMissingSegmentError(Object err) {
      if (err is DioException) {
        final code = err.response?.statusCode;
        return code == 404 || code == 410;
      }
      return false;
    }

    Future<List<int>> fetchWithRetry(_SegmentFetchTask task) async {
      Object? lastErr;
      final headerFallbacks = _buildSegmentHeaderCandidates(
        headers,
        task.url,
        playlistUrl,
      );
      for (var attempt = 1; attempt <= _maxSegmentRetries; attempt++) {
        if (cancelToken.isCancelled) {
          throw DioException.requestCancelled(
            requestOptions: RequestOptions(path: task.url),
            reason: 'Cancelled by user',
          );
        }
        try {
          final activeHeaders = headerFallbacks[
              (attempt - 1) < headerFallbacks.length
                  ? (attempt - 1)
                  : headerFallbacks.length - 1];
          final reqHeaders = <String, String>{...activeHeaders};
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
          List<int> processed = data;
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
            processed = _decryptAes128Segment(
              encryptedBytes: data,
              keyBytes: keyBytes,
              ivBytes: ivBytes,
            );
          }
          if (stripFakeTsHeaders) {
            processed = stripFakeSegmentHeader(processed);
          }
          return processed;
        } on DioException catch (e) {
          if (CancelToken.isCancel(e)) rethrow;
          traceLog?.writeln(
            'Segment[$prefix#${task.index}] attempt=$attempt ERROR: ${_formatDioError(e)}',
          );
          lastErr = e;
        } catch (e) {
          traceLog?.writeln(
            'Segment[$prefix#${task.index}] attempt=$attempt EXCEPTION: $e',
          );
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
          succeededCount++;
          onSegmentDone(1, bytes.length);
        } catch (e) {
          if (e is DioException && CancelToken.isCancel(e)) {
            firstError ??= e;
            return;
          }
          if (isMissingSegmentError(e) && skippedCount < maxAllowedSkips) {
            skippedCount++;
            traceLog?.writeln(
              'Skipped missing segment[$prefix#${task.index}] ($skippedCount/$maxAllowedSkips allowed)',
            );
            onSegmentDone(1, 0);
            continue;
          }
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
    if (succeededCount == 0) {
      throw Exception('All video segments failed to download.');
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
    String? cachedManifestBody,
    required Map<String, String> headers,
    required CancelToken cancelToken,
  }) async {
    Directory? workDir;
    final trace = StringBuffer()
      ..writeln('=== ARJ Video Downloader Error Log ===')
      ..writeln('Time: ${DateTime.now().toIso8601String()}')
      ..writeln('Type: HLS')
      ..writeln('Title: $title')
      ..writeln('Playlist URL: $playlistUrl')
      ..writeln('Separate Audio URL: ${separateAudioUrl ?? 'none'}')
      ..writeln('Cached Manifest Body: ${cachedManifestBody != null ? '${cachedManifestBody.length} chars' : 'none'}')
      ..writeln('Initial Headers: ${_summarizeHeaders(headers)}');
    try {
      _updateItem(
        id,
        (old) => old.copyWith(status: DownloadStatus.downloading),
      );

      var effectiveHeaders = Map<String, String>.from(headers);
      HlsParseResult parsed;
      if (cachedManifestBody != null && cachedManifestBody.trim().isNotEmpty) {
        try {
          parsed = HlsParser.parse(cachedManifestBody, playlistUrl);
          trace.writeln('Parsed cached manifest body successfully (isMaster=${parsed.isMaster})');
        } catch (e) {
          trace.writeln('Cached manifest parse failed ($e), falling back to network fetch');
          final fetched = await _fetchTextWithFallback(
            playlistUrl,
            effectiveHeaders,
            cancelToken: cancelToken,
            traceLog: trace,
          );
          effectiveHeaders = fetched.headers;
          parsed = HlsParser.parse(fetched.body, playlistUrl);
        }
      } else {
        final fetched = await _fetchTextWithFallback(
          playlistUrl,
          effectiveHeaders,
          cancelToken: cancelToken,
          traceLog: trace,
        );
        effectiveHeaders = fetched.headers;
        parsed = HlsParser.parse(fetched.body, playlistUrl);
      }

      HlsMediaPlaylist? videoPlaylist = parsed.mediaPlaylist;
      var effectiveAudioUrl = separateAudioUrl;

      if (parsed.isMaster) {
        trace.writeln('Master playlist variants=${parsed.variants.length}, audioTracks=${parsed.audioTracks.length}');
        if (parsed.variants.isEmpty) {
          throw Exception('Master HLS playlist has no video streams.');
        }
        final bestVariant = parsed.variants.first;
        effectiveAudioUrl ??= bestVariant.audioUrl;
        trace.writeln('Selected variant: ${bestVariant.label} -> ${bestVariant.url}');
        final nestedFetched = await _fetchTextWithFallback(
          bestVariant.url,
          effectiveHeaders,
          cancelToken: cancelToken,
          traceLog: trace,
        );
        effectiveHeaders = nestedFetched.headers;
        videoPlaylist =
            HlsParser.parse(nestedFetched.body, bestVariant.url).mediaPlaylist;
      }

      if (videoPlaylist == null || videoPlaylist.segments.isEmpty) {
        throw Exception('No video segments found in HLS playlist.');
      }
      trace.writeln(
        'Media playlist: segments=${videoPlaylist.segments.length}, init=${videoPlaylist.initSegmentUrl != null}, encrypted=${videoPlaylist.isEncrypted}, drm=${videoPlaylist.isDrmProtected}',
      );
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
        try {
          final audioFetched = await _fetchTextWithFallback(
            effectiveAudioUrl,
            effectiveHeaders,
            cancelToken: cancelToken,
            traceLog: trace,
          );
          final candidate =
              HlsParser.parse(audioFetched.body, effectiveAudioUrl)
                  .mediaPlaylist;
          if (candidate != null &&
              candidate.segments.isNotEmpty &&
              !candidate.isDrmProtected &&
              !candidate.hasUnsupportedEncryption) {
            audioPlaylist = candidate;
            trace.writeln('Audio playlist segments=${candidate.segments.length}');
          }
        } catch (e) {
          trace.writeln('Optional audio playlist fetch failed: $e');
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
        playlistUrl: playlistUrl,
        headers: effectiveHeaders,
        cancelToken: cancelToken,
        onSegmentDone: reportProgress,
        stripFakeTsHeaders: !videoIsFmp4,
        traceLog: trace,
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
          playlistUrl: effectiveAudioUrl ?? playlistUrl,
          headers: effectiveHeaders,
          cancelToken: cancelToken,
          onSegmentDone: reportProgress,
          stripFakeTsHeaders: !audioIsFmp4,
          traceLog: trace,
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
        trace.writeln('Muxer fallback used: ${_muxer.lastErrorLog ?? 'unknown'}');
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
      trace.writeln('FINAL ERROR: ${_formatDioError(e)}');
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
            errorLog: trace.toString(),
          ),
        );
      }
    } catch (e) {
      trace.writeln('FINAL EXCEPTION: $e');
      if (_muxer.lastErrorLog != null) {
        trace.writeln('MUXER: ${_muxer.lastErrorLog}');
      }
      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.failed,
          errorMessage: e
              .toString()
              .replaceFirst('Exception: ', '')
              .replaceFirst('FormatException: ', ''),
          errorLog: trace.toString(),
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
    String? cachedManifestBody,
    required Map<String, String> headers,
    DashRepresentation? selectedVideo,
    DashRepresentation? selectedAudio,
    required CancelToken cancelToken,
  }) async {
    Directory? workDir;
    final trace = StringBuffer()
      ..writeln('=== ARJ Video Downloader Error Log ===')
      ..writeln('Time: ${DateTime.now().toIso8601String()}')
      ..writeln('Type: MPEG-DASH')
      ..writeln('Title: $title')
      ..writeln('Manifest URL: $manifestUrl')
      ..writeln('Cached Manifest Body: ${cachedManifestBody != null ? '${cachedManifestBody.length} chars' : 'none'}')
      ..writeln('Initial Headers: ${_summarizeHeaders(headers)}');
    try {
      _updateItem(
        id,
        (old) => old.copyWith(status: DownloadStatus.downloading),
      );

      var effectiveHeaders = Map<String, String>.from(headers);
      var videoRep = selectedVideo;
      var audioRep = selectedAudio;

      if (videoRep == null) {
        DashParseResult parsed;
        if (cachedManifestBody != null &&
            cachedManifestBody.trim().isNotEmpty) {
          try {
            parsed = DashParser.parse(cachedManifestBody, manifestUrl);
            trace.writeln('Parsed cached DASH manifest');
          } catch (e) {
            trace.writeln('Cached DASH parse failed ($e), fetching via network');
            final fetched = await _fetchTextWithFallback(
              manifestUrl,
              effectiveHeaders,
              cancelToken: cancelToken,
              traceLog: trace,
            );
            effectiveHeaders = fetched.headers;
            parsed = DashParser.parse(fetched.body, manifestUrl);
          }
        } else {
          final fetched = await _fetchTextWithFallback(
            manifestUrl,
            effectiveHeaders,
            cancelToken: cancelToken,
            traceLog: trace,
          );
          effectiveHeaders = fetched.headers;
          parsed = DashParser.parse(fetched.body, manifestUrl);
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

      trace.writeln(
        'Selected DASH video=${videoRep.label} (${videoRep.segmentUrls.length} segs), audio=${audioRep?.label ?? 'none'}',
      );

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
        playlistUrl: manifestUrl,
        headers: effectiveHeaders,
        cancelToken: cancelToken,
        onSegmentDone: reportProgress,
        traceLog: trace,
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
          playlistUrl: manifestUrl,
          headers: effectiveHeaders,
          cancelToken: cancelToken,
          onSegmentDone: reportProgress,
          traceLog: trace,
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
      trace.writeln('FINAL ERROR: ${_formatDioError(e)}');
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
            errorLog: trace.toString(),
          ),
        );
      }
    } catch (e) {
      trace.writeln('FINAL EXCEPTION: $e');
      if (_muxer.lastErrorLog != null) {
        trace.writeln('MUXER: ${_muxer.lastErrorLog}');
      }
      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.failed,
          errorMessage: e
              .toString()
              .replaceFirst('Exception: ', '')
              .replaceFirst('FormatException: ', ''),
          errorLog: trace.toString(),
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
