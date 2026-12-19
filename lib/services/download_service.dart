import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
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

  Map<String, dynamic> toJson() => {
        'url': media.url,
        'format': media.format.name,
        'source': media.source,
        'pageTitle': media.pageTitle,
        'pageUrl': media.pageUrl,
        'mimeType': media.mimeType,
        'suggestedFilename': media.suggestedFilename,
        'headers': media.headers,
        'customTitle': customTitle,
        'overrideUrl': overrideUrl,
        'separateAudioUrl': separateAudioUrl,
      };

  factory _DownloadRequestSpec.fromJson(Map<String, dynamic> json) {
    final rawHeaders = json['headers'];
    final headers = <String, String>{};
    if (rawHeaders is Map) {
      rawHeaders.forEach((k, v) {
        if (k != null && v != null) {
          headers[k.toString()] = v.toString();
        }
      });
    }

    final media = DetectedMedia(
      url: json['url'] as String? ?? '',
      format: MediaFormat.values.firstWhere(
        (e) => e.name == json['format'],
        orElse: () => MediaFormat.mp4,
      ),
      source: json['source'] as String? ?? 'restored',
      pageTitle: json['pageTitle'] as String? ?? '',
      pageUrl: json['pageUrl'] as String? ?? '',
      mimeType: json['mimeType'] as String?,
      suggestedFilename: json['suggestedFilename'] as String?,
      manifestBody: json['manifestBody'] as String?,
      detectedAt: DateTime.now(),
      headers: headers,
    );

    return _DownloadRequestSpec(
      media: media,
      customTitle: json['customTitle'] as String?,
      overrideUrl: json['overrideUrl'] as String?,
      separateAudioUrl: json['separateAudioUrl'] as String?,
    );
  }
}

class _BgTaskOutcome {
  final TaskStatus status;
  final int? httpCode;
  final String? errorSummary;

  const _BgTaskOutcome({
    required this.status,
    this.httpCode,
    this.errorSummary,
  });
}

class _StitchPartSpec {
  final String partFilePath;
  final Uint8List? keyBytes;
  final List<int>? ivBytes;

  const _StitchPartSpec({
    required this.partFilePath,
    this.keyBytes,
    this.ivBytes,
  });
}

class _StitchJobArgs {
  final List<_StitchPartSpec> parts;
  final String outputFilePath;
  final bool stripFakeTsHeaders;

  const _StitchJobArgs({
    required this.parts,
    required this.outputFilePath,
    required this.stripFakeTsHeaders,
  });
}

/// Top-level helper to strip disguised image/junk headers (PNG/GIF/JPEG/WebP)
/// that obfuscated embed players prepend before valid 188-byte MPEG-TS packets.
List<int> _stripFakeSegmentHeaderBytes(List<int> bytes) {
  if (bytes.length < 377) return bytes;
  if (bytes[0] == 0x47) return bytes;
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

/// Top-level isolate worker invoked via [compute]: decrypts AES-128 segments,
/// strips fake image headers, and stitches parts sequentially to disk with
/// constant low RAM — keeping the main Flutter UI thread at 60 FPS.
int _stitchPartsWorker(_StitchJobArgs args) {
  final outFile = File(args.outputFilePath);
  final raf = outFile.openSync(mode: FileMode.write);
  var totalBytes = 0;
  try {
    for (final part in args.parts) {
      final f = File(part.partFilePath);
      if (!f.existsSync()) continue;
      List<int> bytes = f.readAsBytesSync();
      if (bytes.isEmpty) continue;
      if (part.keyBytes != null && part.ivBytes != null) {
        final key = enc.Key(part.keyBytes!);
        final iv = enc.IV(Uint8List.fromList(part.ivBytes!));
        final input = enc.Encrypted(Uint8List.fromList(bytes));
        try {
          final decrypter = enc.Encrypter(
            enc.AES(key, mode: enc.AESMode.cbc, padding: 'PKCS7'),
          );
          bytes = decrypter.decryptBytes(input, iv: iv);
        } catch (_) {
          final rawDecrypter = enc.Encrypter(
            enc.AES(key, mode: enc.AESMode.cbc, padding: null),
          );
          bytes = rawDecrypter.decryptBytes(input, iv: iv);
        }
      }
      if (args.stripFakeTsHeaders) {
        bytes = _stripFakeSegmentHeaderBytes(bytes);
      }
      raf.writeFromSync(bytes);
      totalBytes += bytes.length;
    }
    raf.flushSync();
  } finally {
    raf.closeSync();
  }
  return totalBytes;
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
  static const String _activeStorageKey = 'arj_active_downloads_v1';
  static const String _privateVaultDirName = 'ARJPrivateVault';
  static const String _workRootDirName = 'ARJWork';
  static const int _maxSegmentRetries = 3;
  static const int _maxWindowedBgSegments = 30;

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
  final Set<String> _pausedIds = {};

  // Throttle high-frequency progress notifications to ~4 FPS to keep UI silky smooth
  Timer? _notifyThrottleTimer;
  bool _hasPendingNotify = false;

  // Native background_downloader (iOS URLSession / Android WorkManager) state
  bool _bgInitialized = false;
  StreamSubscription<TaskUpdate>? _bgUpdatesSub;
  final Map<String, Completer<_BgTaskOutcome>> _bgTaskCompleters = {};
  final Map<String, void Function(TaskProgressUpdate)> _bgProgressCallbacks = {};
  final Map<String, Set<String>> _activeBgTaskIds = {};

  List<DownloadItem> get items => List.unmodifiable(_items);

  List<DownloadItem> get activeDownloads => _items
      .where((e) =>
          e.status == DownloadStatus.queued ||
          e.status == DownloadStatus.downloading ||
          e.status == DownloadStatus.paused ||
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
    await _ensureBackgroundDownloaderReady();

    final prefs = await SharedPreferences.getInstance();
    final loaded = <DownloadItem>[];

    // 1. Restore persisted active/paused/failed queue (survives app kill)
    final rawActive = prefs.getString(_activeStorageKey);
    if (rawActive != null && rawActive.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawActive) as Map<String, dynamic>;
        final activeList = decoded['items'] as List<dynamic>? ?? const [];
        final specsMap =
            decoded['specs'] as Map<String, dynamic>? ?? const {};

        for (final entry in specsMap.entries) {
          if (entry.value is Map<String, dynamic>) {
            _retrySpecs[entry.key] = _DownloadRequestSpec.fromJson(
              entry.value as Map<String, dynamic>,
            );
          }
        }

        for (final entry in activeList) {
          if (entry is! Map<String, dynamic>) continue;
          var item = DownloadItem.fromJson(entry);
          // Any download that was in-progress when app was killed becomes Paused
          if (item.isInProgress) {
            item = item.copyWith(status: DownloadStatus.paused);
          }
          if (item.status != DownloadStatus.completed) {
            loaded.add(item);
          }
        }
      } catch (_) {
        // Ignore corrupt persisted active queue
      }
    }

    // 2. Restore completed private vault videos
    final rawCompleted = prefs.getString(_storageKey);
    if (rawCompleted != null && rawCompleted.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawCompleted) as List<dynamic>;
        for (final entry in decoded) {
          if (entry is! Map<String, dynamic>) continue;
          final item = DownloadItem.fromJson(entry);
          if (item.filePath != null && File(item.filePath!).existsSync()) {
            loaded.add(item);
          }
        }
      } catch (_) {
        // Ignore corrupt persisted completed list
      }
    }

    if (loaded.isNotEmpty) {
      _items
        ..clear()
        ..addAll(loaded);
      notifyListeners();
    }
  }

  Future<void> _ensureBackgroundDownloaderReady() async {
    if (_bgInitialized) return;
    _bgInitialized = true;
    try {
      _bgUpdatesSub = FileDownloader().updates.listen(_handleBgUpdate);
      await FileDownloader().start();
    } catch (_) {
      // Ignore in headless unit-test environments without native channels
    }
  }

  /// Syncs native iOS URLSession completions that occurred while minimized.
  Future<void> onAppResumed() async {
    try {
      await _ensureBackgroundDownloaderReady();
      await FileDownloader().resumeFromBackground();
    } catch (_) {}
  }

  void _handleBgUpdate(TaskUpdate update) {
    final taskId = update.task.taskId;
    if (update is TaskProgressUpdate) {
      _bgProgressCallbacks[taskId]?.call(update);
      return;
    }

    if (update is TaskStatusUpdate) {
      final isTerminal = update.status == TaskStatus.complete ||
          update.status == TaskStatus.failed ||
          update.status == TaskStatus.notFound ||
          update.status == TaskStatus.canceled;
      if (isTerminal) {
        _bgProgressCallbacks.remove(taskId);
        final completer = _bgTaskCompleters.remove(taskId);
        if (completer != null && !completer.isCompleted) {
          completer.complete(
            _BgTaskOutcome(
              status: update.status,
              httpCode: _extractBgStatusCode(update),
              errorSummary: _formatBgError(update),
            ),
          );
        }
      }
    }
  }

  @override
  void dispose() {
    _notifyThrottleTimer?.cancel();
    unawaited(_bgUpdatesSub?.cancel());
    super.dispose();
  }

  void _notifyListenersThrottled() {
    if (_notifyThrottleTimer != null && _notifyThrottleTimer!.isActive) {
      _hasPendingNotify = true;
      return;
    }
    notifyListeners();
    _notifyThrottleTimer = Timer(const Duration(milliseconds: 250), () {
      if (_hasPendingNotify) {
        _hasPendingNotify = false;
        notifyListeners();
      }
    });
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

  Future<void> _persistActiveQueue() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final active = activeDownloads.map((e) {
        final json = e.toJson();
        final log = json['errorLog'] as String?;
        if (log != null && log.length > 6000) {
          final head = log.substring(0, 2500);
          final tail = log.substring(log.length - 3500);
          json['errorLog'] = '$head\n...[middle truncated]...\n$tail';
        }
        return json;
      }).toList();
      final specs = <String, dynamic>{};
      for (final item in activeDownloads) {
        final spec = _retrySpecs[item.id];
        if (spec != null) {
          specs[item.id] = spec.toJson();
        }
      }
      await prefs.setString(
        _activeStorageKey,
        jsonEncode({'items': active, 'specs': specs}),
      );
    } catch (_) {}
  }

  Future<void> _saveCachedManifestFile(String id, String? body) async {
    if (body == null || body.trim().isEmpty || body.length > 524288) return;
    try {
      final workDir = await _getPersistentWorkDir(id);
      await File(p.join(workDir.path, 'manifest.txt')).writeAsString(body);
    } catch (_) {}
  }

  Future<String?> _loadCachedManifestFile(String id) async {
    try {
      final supportDir = await getApplicationSupportDirectory();
      final f = File(p.join(supportDir.path, _workRootDirName, id, 'manifest.txt'));
      if (f.existsSync()) {
        return await f.readAsString();
      }
    } catch (_) {}
    return null;
  }

  Future<void> _persistAll() async {
    await _persistCompleted();
    await _persistActiveQueue();
  }

  /// Private in-app vault directory under Application Support.
  /// On iOS this directory is strictly private to the app and never appears
  /// in Apple Files or Apple Photos.
  Future<Directory> _getVideosDirectory() async {
    final supportDir = await getApplicationSupportDirectory();
    final dir = Directory(p.join(supportDir.path, _privateVaultDirName));
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Persistent checkpoint directory for in-flight HLS/DASH segment `.part`
  /// files so minimized downloads and retries resume from completed chunks.
  Future<Directory> _getPersistentWorkDir(String id) async {
    final supportDir = await getApplicationSupportDirectory();
    final dir = Directory(p.join(supportDir.path, _workRootDirName, id));
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<void> _cleanupWorkDirById(String id) async {
    try {
      final supportDir = await getApplicationSupportDirectory();
      final dir = Directory(p.join(supportDir.path, _workRootDirName, id));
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

  int? _extractBgStatusCode(TaskStatusUpdate update) {
    if (update.status == TaskStatus.notFound) return 404;
    if (update.responseStatusCode != null) return update.responseStatusCode;
    final ex = update.exception;
    if (ex is TaskHttpException) return ex.httpResponseCode;
    return null;
  }

  String _formatBgError(TaskStatusUpdate update) {
    final code = _extractBgStatusCode(update);
    final ex = update.exception;
    return 'BgDownload(status=${update.status.name}, http=$code, type=${ex?.exceptionType}, desc=${ex?.description})';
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

    final noRef = Map<String, String>.from(primary)
      ..remove('Referer')
      ..remove('referer')
      ..remove('Origin')
      ..remove('origin');
    candidates.add(noRef);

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
  static List<int> stripFakeSegmentHeader(List<int> bytes) =>
      _stripFakeSegmentHeaderBytes(bytes);

  /// Runs segment stitching in a background isolate via [compute] so no
  /// instance state (`this`, `Dio`, `StreamSubscription`) is ever captured.
  @visibleForTesting
  static Future<int> stitchPartFilesInIsolate({
    required List<String> partFilePaths,
    required String outputFilePath,
    bool stripFakeTsHeaders = false,
  }) {
    final specs = partFilePaths
        .map((path) => _StitchPartSpec(partFilePath: path))
        .toList();
    return compute(
      _stitchPartsWorker,
      _StitchJobArgs(
        parts: specs,
        outputFilePath: outputFilePath,
        stripFakeTsHeaders: stripFakeTsHeaders,
      ),
    );
  }

  Future<HlsParseResult?> inspectHls(
    String url,
    Map<String, String> headers, {
    String? cachedBody,
  }) async {
    if (cachedBody != null && cachedBody.trim().isNotEmpty) {
      try {
        return HlsParser.parse(cachedBody, url);
      } catch (_) {}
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
      } catch (_) {}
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
    await _ensureBackgroundDownloaderReady();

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
      pageUrl: media.pageUrl.trim().isNotEmpty ? media.pageUrl.trim() : null,
      format: media.format,
      status: DownloadStatus.queued,
      createdAt: DateTime.now(),
    );

    _items.insert(0, item);
    notifyListeners();
    if (media.manifestBody != null && media.manifestBody!.isNotEmpty) {
      unawaited(_saveCachedManifestFile(id, media.manifestBody));
    }
    unawaited(_persistActiveQueue());
    unawaited(_syncWakelock());

    _dispatchDownload(id, title, spec);
  }

  Future<void> pauseDownload(String id) async {
    final idx = _items.indexWhere((e) => e.id == id);
    if (idx == -1) return;
    if (!_items[idx].canPause) return;

    _pausedIds.add(id);
    _cancelTokens[id]?.cancel('Paused by user');
    _cancelTokens.remove(id);

    final bgIds = _activeBgTaskIds.remove(id)?.toList() ?? const <String>[];
    if (bgIds.isNotEmpty) {
      unawaited(FileDownloader().cancelTasksWithIds(bgIds));
      for (final tid in bgIds) {
        _bgProgressCallbacks.remove(tid);
        final completer = _bgTaskCompleters.remove(tid);
        if (completer != null && !completer.isCompleted) {
          completer.complete(
            const _BgTaskOutcome(status: TaskStatus.canceled),
          );
        }
      }
    }

    _items[idx] = _items[idx].copyWith(
      status: DownloadStatus.paused,
      errorMessage: null,
    );
    notifyListeners();
    await _persistActiveQueue();
    unawaited(_syncWakelock());
  }

  Future<void> resumeDownload(String id) => retryDownload(id);

  Future<void> retryDownload(String id) async {
    await _ensureBackgroundDownloaderReady();

    final spec = _retrySpecs[id];
    final idx = _items.indexWhere((e) => e.id == id);
    if (spec == null || idx == -1) return;

    _pausedIds.remove(id);
    final title = _items[idx].title;
    _items[idx] = _items[idx].copyWith(
      status: DownloadStatus.queued,
      errorMessage: null,
    );
    notifyListeners();
    unawaited(_persistActiveQueue());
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
    _activeBgTaskIds[id] = <String>{};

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
          mimeType: media.mimeType,
          suggestedFilename: media.suggestedFilename,
          headers: media.headers,
          cancelToken: cancelToken,
        ),
      );
    }
  }

  /// Enqueues a single native iOS URLSession / Android WorkManager DownloadTask
  /// and awaits its terminal status update.
  Future<_BgTaskOutcome> _runNativeBackgroundTask({
    required String downloadId,
    required DownloadTask task,
    void Function(TaskProgressUpdate)? onProgress,
  }) async {
    final completer = Completer<_BgTaskOutcome>();
    _bgTaskCompleters[task.taskId] = completer;
    if (onProgress != null) {
      _bgProgressCallbacks[task.taskId] = onProgress;
    }
    _activeBgTaskIds[downloadId]?.add(task.taskId);

    final enqueued = await FileDownloader().enqueue(task);
    if (!enqueued) {
      _bgTaskCompleters.remove(task.taskId);
      _bgProgressCallbacks.remove(task.taskId);
      _activeBgTaskIds[downloadId]?.remove(task.taskId);
      return const _BgTaskOutcome(
        status: TaskStatus.failed,
        errorSummary: 'Failed to enqueue native background task',
      );
    }

    final result = await completer.future;
    _activeBgTaskIds[downloadId]?.remove(task.taskId);
    return result;
  }

  String _resolveProgressiveExtension({
    required MediaFormat format,
    required String url,
    String? mimeType,
    String? suggestedFilename,
  }) {
    String? extractExt(String? raw) {
      if (raw == null || raw.trim().isEmpty) return null;
      final base = raw.trim().split('?').first.split('#').first;
      final dotIdx = base.lastIndexOf('.');
      if (dotIdx == -1 || dotIdx == base.length - 1) return null;
      final ext = base.substring(dotIdx + 1).toLowerCase();
      if (RegExp(r'^[a-z0-9]{2,6}$').hasMatch(ext)) {
        return ext;
      }
      return null;
    }

    if (format == MediaFormat.mp4) return 'mp4';
    if (format == MediaFormat.webm) return 'webm';

    final fromSuggested = extractExt(suggestedFilename);
    if (fromSuggested != null) return fromSuggested;

    final uri = Uri.tryParse(url);
    if (uri != null && uri.pathSegments.isNotEmpty) {
      final fromPath = extractExt(uri.pathSegments.last);
      if (fromPath != null) return fromPath;
    }

    final lowerMime = (mimeType ?? '').toLowerCase();
    if (lowerMime.contains('video/mp4')) return 'mp4';
    if (lowerMime.contains('video/webm')) return 'webm';
    if (lowerMime.contains('video/x-matroska')) return 'mkv';
    if (lowerMime.contains('video/quicktime')) return 'mov';
    if (lowerMime.contains('audio/mpeg')) return 'mp3';
    if (lowerMime.contains('audio/mp4')) return 'm4a';
    if (lowerMime.contains('application/pdf')) return 'pdf';
    if (lowerMime.contains('application/zip')) return 'zip';
    if (lowerMime.contains('application/x-rar')) return 'rar';
    if (lowerMime.contains('image/jpeg')) return 'jpg';
    if (lowerMime.contains('image/png')) return 'png';
    if (lowerMime.startsWith('video/')) return 'mp4';
    return 'bin';
  }

  Future<void> _downloadProgressive({
    required String id,
    required String title,
    required String url,
    required MediaFormat format,
    String? mimeType,
    String? suggestedFilename,
    required Map<String, String> headers,
    required CancelToken cancelToken,
  }) async {
    final trace = StringBuffer()
      ..writeln('=== ARJ Video Downloader Error Log ===')
      ..writeln('Time: ${DateTime.now().toIso8601String()}')
      ..writeln('Type: Direct File / Progressive URLSession (${format.name})')
      ..writeln('Title: $title')
      ..writeln('URL: $url')
      ..writeln('Suggested Filename: ${suggestedFilename ?? 'none'}')
      ..writeln('MIME: ${mimeType ?? 'unknown'}')
      ..writeln('Headers: ${_summarizeHeaders(headers)}');

    var completedSuccessfully = false;
    try {
      _updateItem(
        id,
        (old) => old.copyWith(status: DownloadStatus.downloading),
      );

      final videosDir = await _getVideosDirectory();
      final ts = DateTime.now().millisecondsSinceEpoch;
      final baseName = '${_sanitizeFilename(title)}_$ts';
      final ext = _resolveProgressiveExtension(
        format: format,
        url: url,
        mimeType: mimeType,
        suggestedFilename: suggestedFilename,
      );
      final needsRemuxToMp4 = ext == 'webm' || ext == 'mkv';
      final fileName = '$baseName.$ext';
      final relativeDir =
          needsRemuxToMp4 ? '$_workRootDirName/$id' : _privateVaultDirName;

      if (needsRemuxToMp4) {
        await _getPersistentWorkDir(id);
      }

      final task = DownloadTask(
        taskId: 'prog_${id}_$ts',
        url: url,
        filename: fileName,
        directory: relativeDir,
        baseDirectory: BaseDirectory.applicationSupport,
        headers: headers,
        updates: Updates.statusAndProgress,
        retries: 3,
        allowPause: true,
      );

      final statusUpdate = await _runNativeBackgroundTask(
        downloadId: id,
        task: task,
        onProgress: (prog) {
          final clamped = prog.progress >= 0 ? prog.progress.clamp(0.0, 1.0) : 0.0;
          final total = prog.hasExpectedFileSize ? prog.expectedFileSize : 0;
          final received = total > 0 ? (total * clamped).round() : 0;
          _updateItem(
            id,
            (old) => old.copyWith(
              status: DownloadStatus.downloading,
              progress: clamped,
              receivedBytes: received,
              totalBytes: total,
            ),
            throttleNotify: true,
          );
        },
      );

      if (_pausedIds.contains(id)) {
        return;
      }

      if (cancelToken.isCancelled || statusUpdate.status == TaskStatus.canceled) {
        _updateItem(
          id,
          (old) => old.copyWith(status: DownloadStatus.cancelled),
        );
        unawaited(_persistActiveQueue());
        return;
      }

      if (statusUpdate.status != TaskStatus.complete) {
        trace.writeln('FINAL BG ERROR: ${statusUpdate.errorSummary}');
        throw Exception(
          statusUpdate.errorSummary ??
              'HTTP ${statusUpdate.httpCode ?? 'error'} while downloading file.',
        );
      }

      final downloadedPath = await task.filePath();
      var finalPath = downloadedPath;

      if (needsRemuxToMp4) {
        _updateItem(
          id,
          (old) => old.copyWith(
            status: DownloadStatus.muxing,
            progress: 0.98,
          ),
        );
        final mp4Path = p.join(videosDir.path, '$baseName.mp4');
        final remuxed = await _muxer.remuxToMp4(
          inputPath: downloadedPath,
          outputPath: mp4Path,
        );
        if (remuxed) {
          finalPath = mp4Path;
        } else {
          final fallbackFile = p.join(videosDir.path, '$baseName.$ext');
          await File(downloadedPath).copy(fallbackFile);
          finalPath = fallbackFile;
        }
      }

      final fileSize =
          File(finalPath).existsSync() ? File(finalPath).lengthSync() : 0;

      completedSuccessfully = true;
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
      await _persistAll();
    } catch (e) {
      trace.writeln('FINAL EXCEPTION: $e');
      if (!_pausedIds.contains(id) && !cancelToken.isCancelled) {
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
        unawaited(_persistActiveQueue());
      }
    } finally {
      if (completedSuccessfully ||
          (cancelToken.isCancelled && !_pausedIds.contains(id))) {
        await _cleanupWorkDirById(id);
      }
      _cancelTokens.remove(id);
      _activeBgTaskIds.remove(id);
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
      throw Exception(
        'Invalid AES-128 encryption key (${bytes?.length ?? 0} bytes).',
      );
    }
    final keyBytes = Uint8List.fromList(bytes);
    keyCache[keyUri] = keyBytes;
    return keyBytes;
  }

  /// Enqueues pending segments in a sliding window into native iOS URLSession
  /// (so transfers continue while minimized), skips already-checkpointed
  /// `.part` files on resume, tolerates rare 404/410 chunks, and stitches
  /// segments in strict order with optional AES-128 decryption & fake TS strip.
  Future<int> _downloadSegmentsBackground({
    required String downloadId,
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
    final relativeWorkDir = '$_workRootDirName/$downloadId';
    var succeededCount = 0;
    var skippedCount = 0;
    final maxAllowedSkips = tasks.length >= 10
        ? (tasks.length * 0.05).ceil().clamp(1, 25).toInt()
        : 0;
    Object? firstError;

    final pendingTasks = <_SegmentFetchTask>[];
    for (final task in tasks) {
      final partFile = File(p.join(workDir.path, '${prefix}_${task.index}.part'));
      if (partFile.existsSync()) {
        final existingLen = partFile.lengthSync();
        if (existingLen > 0) {
          succeededCount++;
          onSegmentDone(1, existingLen);
          continue;
        }
      }
      pendingTasks.add(task);
    }

    if (succeededCount > 0) {
      traceLog?.writeln(
        'Resumed from checkpoint [$prefix]: $succeededCount/${tasks.length} segments already on disk',
      );
    }

    Future<void> runSingleSegment(_SegmentFetchTask task) async {
      final partFileName = '${prefix}_${task.index}.part';
      final partFilePath = p.join(workDir.path, partFileName);
      final headerFallbacks = _buildSegmentHeaderCandidates(
        headers,
        task.url,
        playlistUrl,
      );

      _BgTaskOutcome? lastUpdate;
      for (var attempt = 0; attempt < _maxSegmentRetries; attempt++) {
        if (cancelToken.isCancelled || firstError != null) return;

        final activeHeaders = Map<String, String>.from(
          headerFallbacks[attempt < headerFallbacks.length
              ? attempt
              : headerFallbacks.length - 1],
        );
        if (task.rangeHeader != null && task.rangeHeader!.isNotEmpty) {
          activeHeaders['Range'] = task.rangeHeader!;
        }

        final bgTask = DownloadTask(
          taskId: 'seg_${downloadId}_${prefix}_${task.index}_a$attempt',
          url: task.url,
          filename: partFileName,
          directory: relativeWorkDir,
          baseDirectory: BaseDirectory.applicationSupport,
          headers: activeHeaders,
          updates: Updates.status,
          retries: attempt == 0 ? 2 : 1,
          allowPause: false,
        );

        final update = await _runNativeBackgroundTask(
          downloadId: downloadId,
          task: bgTask,
        );
        lastUpdate = update;

        if (cancelToken.isCancelled || update.status == TaskStatus.canceled) {
          return;
        }

        if (update.status == TaskStatus.complete) {
          final f = File(partFilePath);
          final size = f.existsSync() ? f.lengthSync() : 0;
          if (size > 0) {
            succeededCount++;
            onSegmentDone(1, size);
            return;
          }
          traceLog?.writeln(
            'Segment[$prefix#${task.index}] attempt=${attempt + 1} empty file',
          );
          continue;
        }

        traceLog?.writeln(
          'Segment[$prefix#${task.index}] attempt=${attempt + 1} ERROR: ${update.errorSummary}',
        );
      }

      if (cancelToken.isCancelled || firstError != null) return;

      final code = lastUpdate?.httpCode;
      final isMissing = (lastUpdate?.status == TaskStatus.notFound) ||
          code == 404 ||
          code == 410;

      if (isMissing && skippedCount < maxAllowedSkips) {
        skippedCount++;
        traceLog?.writeln(
          'Skipped missing segment[$prefix#${task.index}] ($skippedCount/$maxAllowedSkips allowed)',
        );
        onSegmentDone(1, 0);
        return;
      }

      firstError ??= Exception(
        lastUpdate?.errorSummary ??
            'Failed to download segment #${task.index}.',
      );

      // Cancel other remaining native tasks for this download immediately
      final activeIds = _activeBgTaskIds[downloadId]?.toList() ?? const <String>[];
      if (activeIds.isNotEmpty) {
        unawaited(FileDownloader().cancelTasksWithIds(activeIds));
      }
    }

    // Sliding window of up to [_maxWindowedBgSegments] concurrent native
    // URLSession tasks: avoids IPC/SQLite flood on 700+ segment playlists
    // while keeping plenty of work queued in iOS background transfers.
    if (pendingTasks.isNotEmpty) {
      var cursor = 0;
      Future<void> windowWorker() async {
        while (true) {
          if (cancelToken.isCancelled || firstError != null) return;
          final idx = cursor++;
          if (idx >= pendingTasks.length) return;
          await runSingleSegment(pendingTasks[idx]);
        }
      }

      final workerCount = pendingTasks.length < _maxWindowedBgSegments
          ? pendingTasks.length
          : _maxWindowedBgSegments;
      await Future.wait(List.generate(workerCount, (_) => windowWorker()));
    }

    if (cancelToken.isCancelled) {
      throw DioException.requestCancelled(
        requestOptions: RequestOptions(path: outputFilePath),
        reason: 'Cancelled by user',
      );
    }
    if (firstError != null) {
      throw firstError!;
    }
    if (succeededCount == 0) {
      throw Exception('All video segments failed to download.');
    }

    // Pre-fetch any unique AES-128 keys before handing CPU/IO stitching to background Isolate
    final keyCache = <String, Uint8List>{};
    final stitchSpecs = <_StitchPartSpec>[];
    for (final task in tasks) {
      final partPath = p.join(workDir.path, '${prefix}_${task.index}.part');
      Uint8List? keyBytes;
      List<int>? ivBytes;
      if (task.key != null && task.key!.isAes128) {
        keyBytes = await _fetchAesKey(
          task.key!.uri!,
          headers,
          keyCache,
          cancelToken,
        );
        ivBytes = HlsParser.buildAes128Iv(
          task.key!.ivHex,
          task.sequenceNumber,
        );
      }
      stitchSpecs.add(
        _StitchPartSpec(
          partFilePath: partPath,
          keyBytes: keyBytes,
          ivBytes: ivBytes,
        ),
      );
    }

    return compute(
      _stitchPartsWorker,
      _StitchJobArgs(
        parts: stitchSpecs,
        outputFilePath: outputFilePath,
        stripFakeTsHeaders: stripFakeTsHeaders,
      ),
    );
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
    final trace = StringBuffer()
      ..writeln('=== ARJ Video Downloader Error Log ===')
      ..writeln('Time: ${DateTime.now().toIso8601String()}')
      ..writeln('Type: HLS (Native Background URLSession)')
      ..writeln('Title: $title')
      ..writeln('Playlist URL: $playlistUrl')
      ..writeln('Separate Audio URL: ${separateAudioUrl ?? 'none'}')
      ..writeln(
        'Cached Manifest Body: ${cachedManifestBody != null ? '${cachedManifestBody.length} chars' : 'none'}',
      )
      ..writeln('Initial Headers: ${_summarizeHeaders(headers)}');

    var completedSuccessfully = false;
    try {
      _updateItem(
        id,
        (old) => old.copyWith(status: DownloadStatus.downloading),
      );

      var effectiveHeaders = Map<String, String>.from(headers);
      final effectiveCachedBody =
          (cachedManifestBody != null && cachedManifestBody.trim().isNotEmpty)
              ? cachedManifestBody
              : await _loadCachedManifestFile(id);
      HlsParseResult parsed;
      if (effectiveCachedBody != null &&
          effectiveCachedBody.trim().isNotEmpty) {
        try {
          parsed = HlsParser.parse(effectiveCachedBody, playlistUrl);
          trace.writeln(
            'Parsed cached manifest body successfully (isMaster=${parsed.isMaster})',
          );
        } catch (e) {
          trace.writeln(
            'Cached manifest parse failed ($e), falling back to network fetch',
          );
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
      var effectiveVideoPlaylistUrl = playlistUrl;

      if (parsed.isMaster) {
        trace.writeln(
          'Master playlist variants=${parsed.variants.length}, audioTracks=${parsed.audioTracks.length}',
        );
        if (parsed.variants.isEmpty) {
          throw Exception('Master HLS playlist has no video streams.');
        }
        final bestVariant = parsed.variants.first;
        effectiveAudioUrl ??= bestVariant.audioUrl;
        effectiveVideoPlaylistUrl = bestVariant.url;
        trace.writeln(
          'Selected variant: ${bestVariant.label} -> ${bestVariant.url}',
        );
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
        throw Exception('This HLS encryption format is not supported yet.');
      }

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
      final audioTasks = audioPlaylist != null
          ? _buildHlsTasks(audioPlaylist)
          : <_SegmentFetchTask>[];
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
          throttleNotify: true,
        );
        if (completedSegments % 15 == 0 || completedSegments == totalSegments) {
          unawaited(_persistActiveQueue());
        }
      }

      final workDir = await _getPersistentWorkDir(id);
      final videoIsFmp4 = _isFmp4Playlist(videoPlaylist);
      final tempVideoPath = p.join(
        workDir.path,
        videoIsFmp4 ? 'video.mp4' : 'video.ts',
      );

      await _downloadSegmentsBackground(
        downloadId: id,
        tasks: videoTasks,
        workDir: workDir,
        prefix: 'v',
        outputFilePath: tempVideoPath,
        playlistUrl: effectiveVideoPlaylistUrl,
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
        await _downloadSegmentsBackground(
          downloadId: id,
          tasks: audioTasks,
          workDir: workDir,
          prefix: 'a',
          outputFilePath: tempAudioPath,
          playlistUrl: effectiveAudioUrl ?? effectiveVideoPlaylistUrl,
          headers: effectiveHeaders,
          cancelToken: cancelToken,
          onSegmentDone: reportProgress,
          stripFakeTsHeaders: !audioIsFmp4,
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
        trace.writeln(
          'Muxer fallback used: ${_muxer.lastErrorLog ?? 'unknown'}',
        );
        final fallbackExt = videoIsFmp4 ? 'mp4' : 'ts';
        finalPath = p.join(videosDir.path, '$baseName.$fallbackExt');
        await File(tempVideoPath).copy(finalPath);
      }

      final finalSize = File(finalPath).existsSync()
          ? File(finalPath).lengthSync()
          : totalReceivedBytes;

      completedSuccessfully = true;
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
      await _persistAll();
    } on DioException catch (e) {
      trace.writeln('FINAL ERROR: ${_formatDioError(e)}');
      if (_pausedIds.contains(id)) {
        return;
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
            errorMessage: e.message ?? 'Failed to download HLS segments.',
            errorLog: trace.toString(),
          ),
        );
      }
      unawaited(_persistActiveQueue());
    } catch (e) {
      trace.writeln('FINAL EXCEPTION: $e');
      if (_muxer.lastErrorLog != null) {
        trace.writeln('MUXER: ${_muxer.lastErrorLog}');
      }
      if (!_pausedIds.contains(id) && !cancelToken.isCancelled) {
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
        unawaited(_persistActiveQueue());
      }
    } finally {
      // Keep checkpoint `.part` files on pause or failure so Resume continues from checkpoint!
      if (completedSuccessfully ||
          (cancelToken.isCancelled && !_pausedIds.contains(id))) {
        await _cleanupWorkDirById(id);
      }
      _cancelTokens.remove(id);
      _activeBgTaskIds.remove(id);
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
    final trace = StringBuffer()
      ..writeln('=== ARJ Video Downloader Error Log ===')
      ..writeln('Time: ${DateTime.now().toIso8601String()}')
      ..writeln('Type: MPEG-DASH (Native Background URLSession)')
      ..writeln('Title: $title')
      ..writeln('Manifest URL: $manifestUrl')
      ..writeln(
        'Cached Manifest Body: ${cachedManifestBody != null ? '${cachedManifestBody.length} chars' : 'none'}',
      )
      ..writeln('Initial Headers: ${_summarizeHeaders(headers)}');

    var completedSuccessfully = false;
    try {
      _updateItem(
        id,
        (old) => old.copyWith(status: DownloadStatus.downloading),
      );

      var effectiveHeaders = Map<String, String>.from(headers);
      var videoRep = selectedVideo;
      var audioRep = selectedAudio;

      if (videoRep == null) {
        final effectiveCachedBody =
            (cachedManifestBody != null && cachedManifestBody.trim().isNotEmpty)
                ? cachedManifestBody
                : await _loadCachedManifestFile(id);
        DashParseResult parsed;
        if (effectiveCachedBody != null &&
            effectiveCachedBody.trim().isNotEmpty) {
          try {
            parsed = DashParser.parse(effectiveCachedBody, manifestUrl);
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
          throttleNotify: true,
        );
        if (completedSegments % 15 == 0 || completedSegments == totalSegments) {
          unawaited(_persistActiveQueue());
        }
      }

      final workDir = await _getPersistentWorkDir(id);
      final videoExt = videoRep.mimeType.contains('webm') ? 'webm' : 'mp4';
      final tempVideoPath = p.join(workDir.path, 'dash_video.$videoExt');

      await _downloadSegmentsBackground(
        downloadId: id,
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
        await _downloadSegmentsBackground(
          downloadId: id,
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

      completedSuccessfully = true;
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
      await _persistAll();
    } on DioException catch (e) {
      trace.writeln('FINAL ERROR: ${_formatDioError(e)}');
      if (_pausedIds.contains(id)) {
        return;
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
            errorMessage: e.message ?? 'Failed to download MPEG-DASH segments.',
            errorLog: trace.toString(),
          ),
        );
      }
      unawaited(_persistActiveQueue());
    } catch (e) {
      trace.writeln('FINAL EXCEPTION: $e');
      if (_muxer.lastErrorLog != null) {
        trace.writeln('MUXER: ${_muxer.lastErrorLog}');
      }
      if (!_pausedIds.contains(id) && !cancelToken.isCancelled) {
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
        unawaited(_persistActiveQueue());
      }
    } finally {
      if (completedSuccessfully ||
          (cancelToken.isCancelled && !_pausedIds.contains(id))) {
        await _cleanupWorkDirById(id);
      }
      _cancelTokens.remove(id);
      _activeBgTaskIds.remove(id);
      unawaited(_syncWakelock());
    }
  }

  void cancelDownload(String id) {
    _pausedIds.remove(id);
    _cancelTokens[id]?.cancel('Cancelled by user');
    _cancelTokens.remove(id);

    final bgIds = _activeBgTaskIds.remove(id)?.toList() ?? const <String>[];
    if (bgIds.isNotEmpty) {
      unawaited(FileDownloader().cancelTasksWithIds(bgIds));
      for (final tid in bgIds) {
        _bgProgressCallbacks.remove(tid);
        final completer = _bgTaskCompleters.remove(tid);
        if (completer != null && !completer.isCompleted) {
          completer.complete(
            const _BgTaskOutcome(status: TaskStatus.canceled),
          );
        }
      }
    }

    _updateItem(
      id,
      (old) => old.isInProgress
          ? old.copyWith(status: DownloadStatus.cancelled)
          : old,
    );
    unawaited(_persistActiveQueue());
    unawaited(_cleanupWorkDirById(id));
    unawaited(_syncWakelock());
  }

  Future<void> renameDownload(String id, String newTitle) async {
    final cleaned = newTitle.trim();
    if (cleaned.isEmpty) return;
    _updateItem(id, (old) => old.copyWith(title: cleaned));
    await _persistAll();
  }

  Future<void> deleteDownload(String id) async {
    _pausedIds.remove(id);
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
    await _persistAll();
    await _cleanupWorkDirById(id);
    unawaited(_syncWakelock());
  }

  void _updateItem(
    String id,
    DownloadItem Function(DownloadItem) updater, {
    bool throttleNotify = false,
  }) {
    final idx = _items.indexWhere((e) => e.id == id);
    if (idx == -1) return;
    _items[idx] = updater(_items[idx]);
    if (throttleNotify) {
      _notifyListenersThrottled();
    } else {
      _hasPendingNotify = false;
      notifyListeners();
    }
  }
}
