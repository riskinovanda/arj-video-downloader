import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../models/detected_media.dart';
import '../models/download_item.dart';
import '../models/vault_folder.dart';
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

class _SpeedSample {
  final int timeMs;
  final int bytes;

  const _SpeedSample(this.timeMs, this.bytes);
}

/// Rolling-window (2.5s) smoothed download speed & ETA estimator.
class DownloadSpeedTracker {
  final List<_SpeedSample> _samples = [];
  double _smoothedBps = 0.0;

  double get bytesPerSecond => _smoothedBps;

  void recordBytes(int deltaBytes, {int? nowMs}) {
    if (deltaBytes <= 0) return;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    _samples.add(_SpeedSample(now, deltaBytes));
    const windowMs = 2500;
    final cutoff = now - windowMs;
    while (_samples.length > 1 && _samples.first.timeMs < cutoff) {
      _samples.removeAt(0);
    }
    final oldestMs = _samples.first.timeMs;
    final spanMs = (now - oldestMs).clamp(300, windowMs);
    var sumBytes = 0;
    for (final s in _samples) {
      sumBytes += s.bytes;
    }
    final instantBps = sumBytes * 1000.0 / spanMs;
    if (_smoothedBps <= 0) {
      _smoothedBps = instantBps;
    } else {
      _smoothedBps = (_smoothedBps * 0.45) + (instantBps * 0.55);
    }
  }

  int? estimateEtaSeconds({
    required int receivedBytes,
    int totalBytes = 0,
    int completedSegments = 0,
    int totalSegments = 0,
  }) {
    if (_smoothedBps < 1024) return null;
    if (totalBytes > 0 && receivedBytes < totalBytes) {
      return ((totalBytes - receivedBytes) / _smoothedBps).ceil();
    }
    if (totalSegments > 0 &&
        completedSegments > 0 &&
        completedSegments < totalSegments &&
        receivedBytes > 0) {
      final avgSegBytes = receivedBytes / completedSegments;
      final remainingBytes = (totalSegments - completedSegments) * avgSegBytes;
      return (remainingBytes / _smoothedBps).ceil();
    }
    return null;
  }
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
  static const String _foldersStorageKey = 'arj_vault_folders_v1';
  static const String _privateVaultDirName = 'ARJPrivateVault';
  static const String _workRootDirName = 'ARJWork';
  static const int _maxSegmentRetries = 3;
  static const int _maxForegroundSegmentWorkers = 10;
  static const int _maxWindowedBgSegments = 30;
  static const int _multiConnMinBytes = 5 * 1024 * 1024; // 5 MB

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 60),
      followRedirects: true,
      maxRedirects: 5,
      headers: const {'Connection': 'keep-alive'},
    ),
  );

  DownloadService() {
    final adapter = _dio.httpClientAdapter;
    if (adapter is IOHttpClientAdapter) {
      adapter.createHttpClient = () {
        final client = HttpClient();
        client.maxConnectionsPerHost = 12;
        client.idleTimeout = const Duration(seconds: 30);
        client.connectionTimeout = const Duration(seconds: 20);
        return client;
      };
    }
  }

  final MediaMuxer _muxer = MediaMuxer();
  final List<DownloadItem> _items = [];
  final List<VaultFolder> _folders = [];
  final Map<String, CancelToken> _cancelTokens = {};
  final Map<String, _DownloadRequestSpec> _retrySpecs = {};
  final Set<String> _pausedIds = {};

  // Hybrid Foreground/Background lifecycle & adaptive CDN throttling state
  bool _isAppInBackground = false;
  DateTime? _rateLimitUntil;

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

  List<VaultFolder> get folders => List.unmodifiable(_folders);

  VaultFolder? folderById(String? id) {
    if (id == null) return null;
    for (final folder in _folders) {
      if (folder.id == id) return folder;
    }
    return null;
  }

  List<DownloadItem> completedDownloadsInFolder(String? folderId) {
    final validFolderIds = _folders.map((f) => f.id).toSet();
    if (folderId == null) {
      return completedDownloads
          .where((e) => e.folderId == null || !validFolderIds.contains(e.folderId))
          .toList();
    }
    return completedDownloads.where((e) => e.folderId == folderId).toList();
  }

  int itemCountInFolder(String folderId) =>
      completedDownloads.where((e) => e.folderId == folderId).length;

  int bytesInFolder(String folderId) => completedDownloads
      .where((e) => e.folderId == folderId)
      .fold<int>(0, (sum, item) => sum + (item.totalBytes > 0 ? item.totalBytes : 0));

  int get totalVaultBytes => completedDownloads.fold<int>(
        0,
        (sum, item) => sum + (item.totalBytes > 0 ? item.totalBytes : 0),
      );

  bool canRetry(String id) => _retrySpecs.containsKey(id);

  /// Resolves a stored Private Vault file path against the current container's
  /// [vaultDirPath], surviving iOS sandbox container UUID rotations across
  /// TestFlight and App Store updates.
  @visibleForTesting
  static String? resolveVaultFilePath(String? storedPath, String vaultDirPath) {
    if (storedPath == null || storedPath.trim().isEmpty) return null;
    if (File(storedPath).existsSync()) return storedPath;
    final fileName = p.basename(storedPath);
    if (fileName.isEmpty) return null;
    final relocated = p.join(vaultDirPath, fileName);
    if (File(relocated).existsSync()) return relocated;
    return null;
  }

  static String _titleFromOrphanFilename(String fileName) {
    final withoutExt = p.basenameWithoutExtension(fileName);
    final strippedTs = withoutExt.replaceFirst(RegExp(r'_\d{12,}$'), '');
    final readable = strippedTs.replaceAll('_', ' ').trim();
    return readable.isNotEmpty ? readable : fileName;
  }

  Future<void> init() async {
    await _ensureBackgroundDownloaderReady();

    final prefs = await SharedPreferences.getInstance();
    final loaded = <DownloadItem>[];

    // 0. Restore Private Vault folders
    final rawFolders = prefs.getString(_foldersStorageKey);
    if (rawFolders != null && rawFolders.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawFolders) as List<dynamic>;
        _folders
          ..clear()
          ..addAll(
            decoded
                .whereType<Map<String, dynamic>>()
                .map(VaultFolder.fromJson),
          );
      } catch (_) {
        // Ignore corrupt persisted folders
      }
    }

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

    // 2. Restore completed private vault files (relocating paths if iOS rotated
    // the sandbox container UUID during an app update)
    Directory? vaultDir;
    try {
      vaultDir = await _getVideosDirectory();
    } catch (_) {
      vaultDir = null;
    }

    var completedMetadataChanged = false;
    final trackedVaultFiles = <String>{};
    final rawCompleted = prefs.getString(_storageKey);
    if (rawCompleted != null && rawCompleted.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawCompleted) as List<dynamic>;
        for (final entry in decoded) {
          if (entry is! Map<String, dynamic>) continue;
          final item = DownloadItem.fromJson(entry);
          final resolvedPath = vaultDir != null
              ? resolveVaultFilePath(item.filePath, vaultDir.path)
              : (item.filePath != null && File(item.filePath!).existsSync()
                  ? item.filePath
                  : null);
          if (resolvedPath != null) {
            final updatedItem = resolvedPath != item.filePath
                ? item.copyWith(filePath: resolvedPath)
                : item;
            if (resolvedPath != item.filePath) {
              completedMetadataChanged = true;
            }
            loaded.add(updatedItem);
            trackedVaultFiles.add(p.basename(resolvedPath));
          }
        }
      } catch (_) {
        // Ignore corrupt persisted completed list
      }
    }

    // 3. Auto-recover any orphaned files sitting inside ARJPrivateVault
    // (e.g., files preserved across an earlier iOS update whose old UUID path
    // was previously dropped from SharedPreferences).
    if (vaultDir != null && vaultDir.existsSync()) {
      try {
        final entities = vaultDir.listSync().whereType<File>().toList()
          ..sort((a, b) {
            final tA = a.lastModifiedSync();
            final tB = b.lastModifiedSync();
            return tB.compareTo(tA);
          });
        for (final file in entities) {
          final fileName = p.basename(file.path);
          if (fileName.startsWith('.') || trackedVaultFiles.contains(fileName)) {
            continue;
          }
          final size = file.lengthSync();
          if (size <= 0) continue;

          final detectedFmt = DetectedMedia.detectFormat(fileName);
          final effectiveFmt =
              detectedFmt == MediaFormat.unknown ? MediaFormat.file : detectedFmt;
          final modified = file.lastModifiedSync();
          loaded.add(
            DownloadItem(
              id: 'recovered_${modified.millisecondsSinceEpoch}_${fileName.hashCode.abs()}',
              title: _titleFromOrphanFilename(fileName),
              url: '',
              format: effectiveFmt,
              status: DownloadStatus.completed,
              progress: 1.0,
              receivedBytes: size,
              totalBytes: size,
              filePath: file.path,
              createdAt: modified,
            ),
          );
          trackedVaultFiles.add(fileName);
          completedMetadataChanged = true;
        }
      } catch (_) {
        // Ignore directory listing errors
      }
    }

    if (loaded.isNotEmpty || _folders.isNotEmpty) {
      _items
        ..clear()
        ..addAll(loaded);
      notifyListeners();
      if (completedMetadataChanged) {
        unawaited(_persistCompleted());
      }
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

  /// Marks app as backgrounded so active segment/chunk loops seamlessly hand
  /// off subsequent transfers to native iOS URLSession (`background_downloader`).
  void onAppBackgrounded() {
    _isAppInBackground = true;
  }

  /// Syncs native iOS URLSession completions that occurred while minimized
  /// and re-enables the high-speed foreground Keep-Alive connection pool.
  Future<void> onAppResumed() async {
    _isAppInBackground = false;
    try {
      await _ensureBackgroundDownloaderReady();
      await FileDownloader().resumeFromBackground();
    } catch (_) {}
  }

  Future<void> _respectRateLimit(CancelToken cancelToken) async {
    final until = _rateLimitUntil;
    if (until == null) return;
    final waitMs = until.difference(DateTime.now()).inMilliseconds;
    if (waitMs > 0 && !cancelToken.isCancelled) {
      await Future<void>.delayed(
        Duration(milliseconds: waitMs.clamp(100, 3000)),
      );
    }
  }

  void _triggerAdaptiveBackoff(int attempt) {
    final backoffMs = (1000 * (attempt + 1)).clamp(1000, 3000);
    final candidate = DateTime.now().add(Duration(milliseconds: backoffMs));
    if (_rateLimitUntil == null || candidate.isAfter(_rateLimitUntil!)) {
      _rateLimitUntil = candidate;
    }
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

  Future<void> _persistFolders() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _foldersStorageKey,
      jsonEncode(_folders.map((e) => e.toJson()).toList()),
    );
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
      clearSpeed: true,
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

  /// Probes whether a direct download URL supports HTTP byte-range requests
  /// (`Accept-Ranges: bytes` / `206 Partial Content`) and returns its total size.
  Future<({bool supportsRange, int totalLength})> _probeRangeSupport(
    String url,
    Map<String, String> headers,
    CancelToken cancelToken,
  ) async {
    try {
      final headResp = await _dio.head<void>(
        url,
        cancelToken: cancelToken,
        options: Options(
          headers: headers,
          validateStatus: (code) => code != null && code < 500,
        ),
      );
      if (headResp.statusCode != null &&
          headResp.statusCode! >= 200 &&
          headResp.statusCode! < 300) {
        final acceptRanges =
            (headResp.headers.value('accept-ranges') ?? '').toLowerCase();
        final contentLen =
            int.tryParse(headResp.headers.value('content-length') ?? '') ?? 0;
        if (acceptRanges.contains('bytes') && contentLen > 0) {
          return (supportsRange: true, totalLength: contentLen);
        }
      }
    } catch (_) {
      // Fall through to 1-byte Range GET probe
    }

    if (cancelToken.isCancelled) {
      return (supportsRange: false, totalLength: 0);
    }

    try {
      final rangeHeaders = <String, String>{
        ...headers,
        'Range': 'bytes=0-0',
      };
      final rangeResp = await _dio.get<List<int>>(
        url,
        cancelToken: cancelToken,
        options: Options(
          headers: rangeHeaders,
          responseType: ResponseType.bytes,
          validateStatus: (code) => code != null && code < 500,
        ),
      );
      if (rangeResp.statusCode == 206) {
        final contentRange = rangeResp.headers.value('content-range') ?? '';
        final match = RegExp(r'/(\d+)$').firstMatch(contentRange.trim());
        final total = int.tryParse(match?.group(1) ?? '') ?? 0;
        if (total > 0) {
          return (supportsRange: true, totalLength: total);
        }
      }
    } catch (_) {}

    return (supportsRange: false, totalLength: 0);
  }

  /// IDM-style multi-connection Range chunked downloader (4–6 parallel streams)
  /// with per-chunk resume checkpoints, live speed/ETA reporting, background
  /// URLSession handoff, and background-isolate stitching.
  Future<bool> _downloadProgressiveMultiConnection({
    required String id,
    required String url,
    required Map<String, String> headers,
    required int totalLength,
    required String destinationPath,
    required CancelToken cancelToken,
    required DownloadSpeedTracker speedTracker,
    required StringBuffer trace,
  }) async {
    final workDir = await _getPersistentWorkDir(id);
    final relativeWorkDir = '$_workRootDirName/$id';
    final chunkCount = totalLength >= 30 * 1024 * 1024 ? 6 : 4;
    final baseChunkSize = totalLength ~/ chunkCount;
    trace.writeln(
      'Multi-connection Range mode: chunks=$chunkCount, totalBytes=$totalLength',
    );

    final chunkRanges = <({int index, int start, int end, String path})>[];
    for (var i = 0; i < chunkCount; i++) {
      final start = i * baseChunkSize;
      final end = (i == chunkCount - 1) ? (totalLength - 1) : ((i + 1) * baseChunkSize - 1);
      chunkRanges.add((
        index: i,
        start: start,
        end: end,
        path: p.join(workDir.path, 'chunk_$i.part'),
      ));
    }

    var totalReceived = 0;
    for (final chunk in chunkRanges) {
      final f = File(chunk.path);
      if (f.existsSync()) {
        final len = f.lengthSync();
        final expectedLen = chunk.end - chunk.start + 1;
        if (len > expectedLen) {
          f.deleteSync();
        } else {
          totalReceived += len;
        }
      }
    }

    void emitProgress(int deltaBytes, {bool recordSpeed = true}) {
      if (deltaBytes > 0) {
        totalReceived += deltaBytes;
        if (recordSpeed) {
          speedTracker.recordBytes(deltaBytes);
        }
      }
      final clamped =
          totalLength > 0 ? (totalReceived / totalLength).clamp(0.0, 0.99) : 0.0;
      final eta = speedTracker.estimateEtaSeconds(
        receivedBytes: totalReceived,
        totalBytes: totalLength,
      );
      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.downloading,
          progress: clamped,
          receivedBytes: totalReceived,
          totalBytes: totalLength,
          bytesPerSecond: speedTracker.bytesPerSecond,
          etaSeconds: eta,
        ),
        throttleNotify: true,
      );
    }

    if (totalReceived > 0) {
      emitProgress(0, recordSpeed: false);
    }

    Object? chunkError;

    Future<void> fetchChunk(
      ({int index, int start, int end, String path}) chunk,
    ) async {
      final expectedLen = chunk.end - chunk.start + 1;
      final partFile = File(chunk.path);

      for (var attempt = 0; attempt < _maxSegmentRetries; attempt++) {
        if (cancelToken.isCancelled || chunkError != null) return;
        await _respectRateLimit(cancelToken);

        var existingLen = partFile.existsSync() ? partFile.lengthSync() : 0;
        if (existingLen == expectedLen) return;
        if (existingLen > expectedLen) {
          partFile.deleteSync();
          totalReceived = (totalReceived - existingLen).clamp(0, totalLength);
          existingLen = 0;
        }

        // If app is backgrounded, hand off this chunk cleanly to native URLSession
        if (_isAppInBackground) {
          if (existingLen > 0) {
            partFile.deleteSync();
            totalReceived = (totalReceived - existingLen).clamp(0, totalLength);
            existingLen = 0;
          }
          final bgHeaders = <String, String>{
            ...headers,
            'Range': 'bytes=${chunk.start}-${chunk.end}',
          };
          final bgTask = DownloadTask(
            taskId: 'chunk_${id}_${chunk.index}_a$attempt',
            url: url,
            filename: 'chunk_${chunk.index}.part',
            directory: relativeWorkDir,
            baseDirectory: BaseDirectory.applicationSupport,
            headers: bgHeaders,
            updates: Updates.status,
            retries: 2,
            allowPause: false,
          );
          final outcome = await _runNativeBackgroundTask(
            downloadId: id,
            task: bgTask,
          );
          if (cancelToken.isCancelled || outcome.status == TaskStatus.canceled) {
            return;
          }
          if (outcome.status == TaskStatus.complete &&
              partFile.existsSync() &&
              partFile.lengthSync() == expectedLen) {
            emitProgress(expectedLen);
            return;
          }
          trace.writeln(
            'Chunk[${chunk.index}] bg attempt=${attempt + 1} failed: ${outcome.errorSummary}',
          );
          continue;
        }

        final rangeStart = chunk.start + existingLen;
        final chunkHeaders = <String, String>{
          ...headers,
          'Range': 'bytes=$rangeStart-${chunk.end}',
        };

        IOSink? sink;
        try {
          final response = await _dio.get<ResponseBody>(
            url,
            cancelToken: cancelToken,
            options: Options(
              headers: chunkHeaders,
              responseType: ResponseType.stream,
              validateStatus: (code) => code != null && code < 500,
            ),
          );

          final status = response.statusCode ?? 0;
          if (status == 429 || status == 503) {
            _triggerAdaptiveBackoff(attempt);
            trace.writeln('Chunk[${chunk.index}] HTTP $status -> backoff');
            continue;
          }
          if (status != 206 && !(status == 200 && chunkCount == 1)) {
            trace.writeln('Chunk[${chunk.index}] unexpected HTTP $status');
            chunkError ??= Exception('Server rejected Range chunk (HTTP $status)');
            return;
          }

          final body = response.data;
          if (body == null) continue;

          sink = partFile.openWrite(
            mode: existingLen > 0 ? FileMode.append : FileMode.write,
          );
          var wroteThisAttempt = 0;
          await for (final data in body.stream) {
            if (cancelToken.isCancelled || chunkError != null) {
              break;
            }
            if (data.isNotEmpty) {
              sink.add(data);
              wroteThisAttempt += data.length;
              emitProgress(data.length);
            }
          }
          await sink.flush();
          await sink.close();
          sink = null;

          if (cancelToken.isCancelled || chunkError != null) return;

          final finalLen = partFile.existsSync() ? partFile.lengthSync() : 0;
          if (finalLen == expectedLen) {
            return;
          }
          if (finalLen > expectedLen) {
            partFile.deleteSync();
            totalReceived = (totalReceived - finalLen).clamp(0, totalLength);
          }
          trace.writeln(
            'Chunk[${chunk.index}] incomplete ($finalLen/$expectedLen, +$wroteThisAttempt), retrying...',
          );
        } on DioException catch (e) {
          if (CancelToken.isCancel(e)) return;
          final status = e.response?.statusCode;
          if (status == 429 || status == 503) {
            _triggerAdaptiveBackoff(attempt);
          }
          trace.writeln(
            'Chunk[${chunk.index}] attempt=${attempt + 1} error: ${_formatDioError(e)}',
          );
        } catch (e) {
          trace.writeln('Chunk[${chunk.index}] attempt=${attempt + 1} ex: $e');
        } finally {
          if (sink != null) {
            try {
              await sink.close();
            } catch (_) {}
          }
        }
      }

      if (!cancelToken.isCancelled && chunkError == null) {
        chunkError = Exception('Chunk #${chunk.index} failed after retries.');
      }
    }

    await Future.wait(chunkRanges.map(fetchChunk));

    if (cancelToken.isCancelled || _pausedIds.contains(id)) {
      return true;
    }
    if (chunkError != null) {
      trace.writeln('Multi-connection fallback triggered: $chunkError');
      return false;
    }

    _updateItem(
      id,
      (old) => old.copyWith(
        status: DownloadStatus.muxing,
        progress: 0.96,
        clearSpeed: true,
      ),
    );

    final stitchSpecs = chunkRanges
        .map((c) => _StitchPartSpec(partFilePath: c.path))
        .toList();
    final written = await compute(
      _stitchPartsWorker,
      _StitchJobArgs(
        parts: stitchSpecs,
        outputFilePath: destinationPath,
        stripFakeTsHeaders: false,
      ),
    );
    return written > 0 && File(destinationPath).existsSync();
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
      ..writeln('Type: Direct File / Progressive (${format.name})')
      ..writeln('Title: $title')
      ..writeln('URL: $url')
      ..writeln('Suggested Filename: ${suggestedFilename ?? 'none'}')
      ..writeln('MIME: ${mimeType ?? 'unknown'}')
      ..writeln('Headers: ${_summarizeHeaders(headers)}');

    var completedSuccessfully = false;
    final speedTracker = DownloadSpeedTracker();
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

      final targetDir = needsRemuxToMp4
          ? await _getPersistentWorkDir(id)
          : videosDir;
      final expectedDestPath = p.join(targetDir.path, fileName);

      String? downloadedPath;

      // Try IDM-style multi-connection download when foreground & server supports Range (>= 5 MB)
      if (!_isAppInBackground) {
        final probe = await _probeRangeSupport(url, headers, cancelToken);
        if (cancelToken.isCancelled || _pausedIds.contains(id)) {
          if (!_pausedIds.contains(id)) {
            _updateItem(
              id,
              (old) => old.copyWith(
                status: DownloadStatus.cancelled,
                clearSpeed: true,
              ),
            );
            unawaited(_persistActiveQueue());
          }
          return;
        }
        if (probe.supportsRange && probe.totalLength >= _multiConnMinBytes) {
          final multiOk = await _downloadProgressiveMultiConnection(
            id: id,
            url: url,
            headers: headers,
            totalLength: probe.totalLength,
            destinationPath: expectedDestPath,
            cancelToken: cancelToken,
            speedTracker: speedTracker,
            trace: trace,
          );
          if (_pausedIds.contains(id)) {
            return;
          }
          if (cancelToken.isCancelled) {
            _updateItem(
              id,
              (old) => old.copyWith(
                status: DownloadStatus.cancelled,
                clearSpeed: true,
              ),
            );
            unawaited(_persistActiveQueue());
            return;
          }
          if (multiOk) {
            downloadedPath = expectedDestPath;
          }
        }
      }

      // Single-stream native iOS URLSession path (small files, non-Range servers, or background)
      if (downloadedPath == null) {
        var lastReceived = 0;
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
            final clamped =
                prog.progress >= 0 ? prog.progress.clamp(0.0, 1.0) : 0.0;
            final total = prog.hasExpectedFileSize ? prog.expectedFileSize : 0;
            final received = total > 0 ? (total * clamped).round() : 0;
            if (received > lastReceived) {
              speedTracker.recordBytes(received - lastReceived);
              lastReceived = received;
            }
            final nativeBps =
                prog.hasNetworkSpeed ? prog.networkSpeed * 1024 * 1024 : 0.0;
            final effectiveBps = speedTracker.bytesPerSecond > 0
                ? speedTracker.bytesPerSecond
                : nativeBps;
            final eta = prog.hasTimeRemaining
                ? prog.timeRemaining.inSeconds
                : speedTracker.estimateEtaSeconds(
                    receivedBytes: received,
                    totalBytes: total,
                  );
            _updateItem(
              id,
              (old) => old.copyWith(
                status: DownloadStatus.downloading,
                progress: clamped,
                receivedBytes: received,
                totalBytes: total,
                bytesPerSecond: effectiveBps,
                etaSeconds: eta,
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
            (old) => old.copyWith(
              status: DownloadStatus.cancelled,
              clearSpeed: true,
            ),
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

        downloadedPath = await task.filePath();
      }

      var finalPath = downloadedPath;

      if (needsRemuxToMp4) {
        _updateItem(
          id,
          (old) => old.copyWith(
            status: DownloadStatus.muxing,
            progress: 0.98,
            clearSpeed: true,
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
          clearSpeed: true,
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
            clearSpeed: true,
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

  /// Hybrid high-speed segment fetcher:
  /// - Foreground: persistent Keep-Alive HTTP pool (8–10 parallel streaming
  ///   workers with atomic `.tmp -> .part` writes, adaptive 429/503 backoff,
  ///   and real-time speed updates).
  /// - Background (minimized): automatically hands off segments to native iOS
  ///   `URLSession` (`background_downloader`) so downloads continue smoothly.
  /// Resumes from existing `.part` checkpoints, tolerates rare 404/410 chunks,
  /// and stitches segments in a background isolate via [compute].
  Future<int> _downloadSegmentsBackground({
    required String downloadId,
    required List<_SegmentFetchTask> tasks,
    required Directory workDir,
    required String prefix,
    required String outputFilePath,
    required String playlistUrl,
    required Map<String, String> headers,
    required CancelToken cancelToken,
    required void Function(
      int completedDelta,
      int bytesDelta, {
      bool fromCheckpoint,
      bool recordSpeed,
    }) onSegmentDone,
    void Function(int streamedBytesDelta)? onBytesStreamed,
    int maxForegroundWorkers = _maxForegroundSegmentWorkers,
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
          onSegmentDone(
            1,
            existingLen,
            fromCheckpoint: true,
            recordSpeed: false,
          );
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
      final tmpFilePath = '$partFilePath.tmp';
      final headerFallbacks = _buildSegmentHeaderCandidates(
        headers,
        task.url,
        playlistUrl,
      );

      int? lastHttpCode;
      String? lastErrorSummary;

      for (var attempt = 0; attempt < _maxSegmentRetries; attempt++) {
        if (cancelToken.isCancelled || firstError != null) return;
        await _respectRateLimit(cancelToken);
        if (cancelToken.isCancelled || firstError != null) return;

        final activeHeaders = Map<String, String>.from(
          headerFallbacks[attempt < headerFallbacks.length
              ? attempt
              : headerFallbacks.length - 1],
        );
        if (task.rangeHeader != null && task.rangeHeader!.isNotEmpty) {
          activeHeaders['Range'] = task.rangeHeader!;
        }

        // Foreground Fast Path: persistent Keep-Alive Dio stream -> atomic .part
        if (!_isAppInBackground) {
          IOSink? sink;
          try {
            final response = await _dio.get<ResponseBody>(
              task.url,
              cancelToken: cancelToken,
              options: Options(
                headers: activeHeaders,
                responseType: ResponseType.stream,
                validateStatus: (code) => code != null && code < 500,
              ),
            );
            final status = response.statusCode ?? 0;
            lastHttpCode = status;
            if (status == 429 || status == 503) {
              _triggerAdaptiveBackoff(attempt);
              lastErrorSummary = 'HTTP $status (rate limited)';
              traceLog?.writeln(
                'Segment[$prefix#${task.index}] fg attempt=${attempt + 1} HTTP $status -> backoff',
              );
              continue;
            }
            if (status < 200 || status >= 300) {
              lastErrorSummary = 'HTTP $status';
              traceLog?.writeln(
                'Segment[$prefix#${task.index}] fg attempt=${attempt + 1} ERROR: HTTP $status',
              );
              continue;
            }

            final body = response.data;
            if (body == null) {
              lastErrorSummary = 'Empty response body';
              continue;
            }

            final tmpFile = File(tmpFilePath);
            sink = tmpFile.openWrite();
            var written = 0;
            await for (final chunk in body.stream) {
              if (cancelToken.isCancelled || firstError != null) {
                break;
              }
              if (chunk.isNotEmpty) {
                sink.add(chunk);
                written += chunk.length;
                onBytesStreamed?.call(chunk.length);
              }
            }
            await sink.flush();
            await sink.close();
            sink = null;

            if (cancelToken.isCancelled || firstError != null) {
              if (tmpFile.existsSync()) {
                try {
                  tmpFile.deleteSync();
                } catch (_) {}
              }
              return;
            }

            if (written > 0 && tmpFile.existsSync()) {
              tmpFile.renameSync(partFilePath);
              succeededCount++;
              onSegmentDone(
                1,
                written,
                fromCheckpoint: false,
                recordSpeed: false,
              );
              return;
            }
            lastErrorSummary = 'Empty segment file';
            traceLog?.writeln(
              'Segment[$prefix#${task.index}] fg attempt=${attempt + 1} empty file',
            );
            continue;
          } on DioException catch (e) {
            if (CancelToken.isCancel(e)) return;
            final status = e.response?.statusCode;
            lastHttpCode = status;
            lastErrorSummary = _formatDioError(e);
            if (status == 429 || status == 503) {
              _triggerAdaptiveBackoff(attempt);
            }
            traceLog?.writeln(
              'Segment[$prefix#${task.index}] fg attempt=${attempt + 1} ERROR: $lastErrorSummary',
            );
          } catch (e) {
            lastErrorSummary = e.toString();
            traceLog?.writeln(
              'Segment[$prefix#${task.index}] fg attempt=${attempt + 1} EXCEPTION: $e',
            );
          } finally {
            if (sink != null) {
              try {
                await sink.close();
              } catch (_) {}
            }
            final leftover = File(tmpFilePath);
            if (leftover.existsSync()) {
              try {
                leftover.deleteSync();
              } catch (_) {}
            }
          }

          // If app transitioned to background during foreground error, immediately
          // hand off this attempt to native URLSession below.
          if (!_isAppInBackground) {
            continue;
          }
        }

        // Background Native Path: iOS URLSession (`background_downloader`)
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
        lastHttpCode = update.httpCode;
        lastErrorSummary = update.errorSummary;

        if (cancelToken.isCancelled || update.status == TaskStatus.canceled) {
          return;
        }

        if (update.status == TaskStatus.complete) {
          final f = File(partFilePath);
          final size = f.existsSync() ? f.lengthSync() : 0;
          if (size > 0) {
            succeededCount++;
            onSegmentDone(
              1,
              size,
              fromCheckpoint: false,
              recordSpeed: true,
            );
            return;
          }
          traceLog?.writeln(
            'Segment[$prefix#${task.index}] bg attempt=${attempt + 1} empty file',
          );
          continue;
        }

        if (update.httpCode == 429 || update.httpCode == 503) {
          _triggerAdaptiveBackoff(attempt);
        }

        traceLog?.writeln(
          'Segment[$prefix#${task.index}] bg attempt=${attempt + 1} ERROR: ${update.errorSummary}',
        );
      }

      if (cancelToken.isCancelled || firstError != null) return;

      final isMissing = lastHttpCode == 404 || lastHttpCode == 410;

      if (isMissing && skippedCount < maxAllowedSkips) {
        skippedCount++;
        traceLog?.writeln(
          'Skipped missing segment[$prefix#${task.index}] ($skippedCount/$maxAllowedSkips allowed)',
        );
        onSegmentDone(1, 0, fromCheckpoint: false, recordSpeed: false);
        return;
      }

      firstError ??= Exception(
        lastErrorSummary ?? 'Failed to download segment #${task.index}.',
      );

      // Cancel other remaining native tasks for this download immediately
      final activeIds = _activeBgTaskIds[downloadId]?.toList() ?? const <String>[];
      if (activeIds.isNotEmpty) {
        unawaited(FileDownloader().cancelTasksWithIds(activeIds));
      }
    }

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

      final desiredWorkers = _isAppInBackground
          ? _maxWindowedBgSegments
          : maxForegroundWorkers;
      final workerCount = pendingTasks.length < desiredWorkers
          ? pendingTasks.length
          : desiredWorkers;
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
      final speedTracker = DownloadSpeedTracker();

      void pushSpeedProgress() {
        final progress = totalSegments > 0
            ? (completedSegments / totalSegments * 0.92).clamp(0.0, 0.92)
            : 0.0;
        final eta = speedTracker.estimateEtaSeconds(
          receivedBytes: totalReceivedBytes,
          completedSegments: completedSegments,
          totalSegments: totalSegments,
        );
        _updateItem(
          id,
          (old) => old.copyWith(
            status: DownloadStatus.downloading,
            progress: progress,
            receivedBytes: totalReceivedBytes,
            completedSegments: completedSegments,
            totalSegments: totalSegments,
            bytesPerSecond: speedTracker.bytesPerSecond,
            etaSeconds: eta,
          ),
          throttleNotify: true,
        );
      }

      void reportStreamedBytes(int bytesDelta) {
        speedTracker.recordBytes(bytesDelta);
        pushSpeedProgress();
      }

      void reportProgress(
        int segDelta,
        int bytesDelta, {
        bool fromCheckpoint = false,
        bool recordSpeed = false,
      }) {
        completedSegments += segDelta;
        totalReceivedBytes += bytesDelta;
        if (!fromCheckpoint && recordSpeed && bytesDelta > 0) {
          speedTracker.recordBytes(bytesDelta);
        }
        pushSpeedProgress();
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

      final hasSeparateAudio = audioPlaylist != null && audioTasks.isNotEmpty;
      String? tempAudioPath;
      var audioIsTs = false;
      final trackFutures = <Future<int>>[
        _downloadSegmentsBackground(
          downloadId: id,
          tasks: videoTasks,
          workDir: workDir,
          prefix: 'v',
          outputFilePath: tempVideoPath,
          playlistUrl: effectiveVideoPlaylistUrl,
          headers: effectiveHeaders,
          cancelToken: cancelToken,
          onSegmentDone: reportProgress,
          onBytesStreamed: reportStreamedBytes,
          maxForegroundWorkers: hasSeparateAudio ? 8 : _maxForegroundSegmentWorkers,
          stripFakeTsHeaders: !videoIsFmp4,
          traceLog: trace,
        ),
      ];

      if (hasSeparateAudio) {
        final audioIsFmp4 = _isFmp4Playlist(audioPlaylist);
        audioIsTs = !audioIsFmp4;
        tempAudioPath = p.join(
          workDir.path,
          audioIsFmp4 ? 'audio.m4a' : 'audio.ts',
        );
        trackFutures.add(
          _downloadSegmentsBackground(
            downloadId: id,
            tasks: audioTasks,
            workDir: workDir,
            prefix: 'a',
            outputFilePath: tempAudioPath,
            playlistUrl: effectiveAudioUrl ?? effectiveVideoPlaylistUrl,
            headers: effectiveHeaders,
            cancelToken: cancelToken,
            onSegmentDone: reportProgress,
            onBytesStreamed: reportStreamedBytes,
            maxForegroundWorkers: 3,
            stripFakeTsHeaders: !audioIsFmp4,
            traceLog: trace,
          ),
        );
      }

      // Download video and separate audio tracks concurrently!
      await Future.wait(trackFutures);

      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.muxing,
          progress: 0.95,
          clearSpeed: true,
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
          clearSpeed: true,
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
          (old) => old.copyWith(
            status: DownloadStatus.cancelled,
            clearSpeed: true,
          ),
        );
      } else {
        _updateItem(
          id,
          (old) => old.copyWith(
            status: DownloadStatus.failed,
            clearSpeed: true,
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
            clearSpeed: true,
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
      final speedTracker = DownloadSpeedTracker();

      void pushSpeedProgress() {
        final progress = totalSegments > 0
            ? (completedSegments / totalSegments * 0.92).clamp(0.0, 0.92)
            : 0.0;
        final eta = speedTracker.estimateEtaSeconds(
          receivedBytes: totalReceivedBytes,
          completedSegments: completedSegments,
          totalSegments: totalSegments,
        );
        _updateItem(
          id,
          (old) => old.copyWith(
            status: DownloadStatus.downloading,
            progress: progress,
            receivedBytes: totalReceivedBytes,
            completedSegments: completedSegments,
            totalSegments: totalSegments,
            bytesPerSecond: speedTracker.bytesPerSecond,
            etaSeconds: eta,
          ),
          throttleNotify: true,
        );
      }

      void reportStreamedBytes(int bytesDelta) {
        speedTracker.recordBytes(bytesDelta);
        pushSpeedProgress();
      }

      void reportProgress(
        int segDelta,
        int bytesDelta, {
        bool fromCheckpoint = false,
        bool recordSpeed = false,
      }) {
        completedSegments += segDelta;
        totalReceivedBytes += bytesDelta;
        if (!fromCheckpoint && recordSpeed && bytesDelta > 0) {
          speedTracker.recordBytes(bytesDelta);
        }
        pushSpeedProgress();
        if (completedSegments % 15 == 0 || completedSegments == totalSegments) {
          unawaited(_persistActiveQueue());
        }
      }

      final workDir = await _getPersistentWorkDir(id);
      final videoExt = videoRep.mimeType.contains('webm') ? 'webm' : 'mp4';
      final tempVideoPath = p.join(workDir.path, 'dash_video.$videoExt');

      final hasSeparateAudio = audioRep != null && audioTasks.isNotEmpty;
      String? tempAudioPath;
      final trackFutures = <Future<int>>[
        _downloadSegmentsBackground(
          downloadId: id,
          tasks: videoTasks,
          workDir: workDir,
          prefix: 'dv',
          outputFilePath: tempVideoPath,
          playlistUrl: manifestUrl,
          headers: effectiveHeaders,
          cancelToken: cancelToken,
          onSegmentDone: reportProgress,
          onBytesStreamed: reportStreamedBytes,
          maxForegroundWorkers: hasSeparateAudio ? 8 : _maxForegroundSegmentWorkers,
          traceLog: trace,
        ),
      ];

      if (hasSeparateAudio) {
        final audioExt = audioRep.mimeType.contains('webm') ? 'webm' : 'm4a';
        tempAudioPath = p.join(workDir.path, 'dash_audio.$audioExt');
        trackFutures.add(
          _downloadSegmentsBackground(
            downloadId: id,
            tasks: audioTasks,
            workDir: workDir,
            prefix: 'da',
            outputFilePath: tempAudioPath,
            playlistUrl: manifestUrl,
            headers: effectiveHeaders,
            cancelToken: cancelToken,
            onSegmentDone: reportProgress,
            onBytesStreamed: reportStreamedBytes,
            maxForegroundWorkers: 3,
            traceLog: trace,
          ),
        );
      }

      await Future.wait(trackFutures);

      _updateItem(
        id,
        (old) => old.copyWith(
          status: DownloadStatus.muxing,
          progress: 0.95,
          clearSpeed: true,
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
          clearSpeed: true,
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
          (old) => old.copyWith(
            status: DownloadStatus.cancelled,
            clearSpeed: true,
          ),
        );
      } else {
        _updateItem(
          id,
          (old) => old.copyWith(
            status: DownloadStatus.failed,
            clearSpeed: true,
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
            clearSpeed: true,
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
          ? old.copyWith(status: DownloadStatus.cancelled, clearSpeed: true)
          : old,
    );
    unawaited(_persistActiveQueue());
    unawaited(_cleanupWorkDirById(id));
    unawaited(_syncWakelock());
  }

  Future<VaultFolder?> createFolder(String name) async {
    final cleaned = name.trim();
    if (cleaned.isEmpty) return null;
    final folder = VaultFolder(
      id: 'folder_${DateTime.now().millisecondsSinceEpoch}_${_folders.length}',
      name: cleaned,
      createdAt: DateTime.now(),
    );
    _folders.add(folder);
    _folders.sort(
      (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
    );
    notifyListeners();
    await _persistFolders();
    return folder;
  }

  Future<void> renameFolder(String folderId, String newName) async {
    final cleaned = newName.trim();
    if (cleaned.isEmpty) return;
    final idx = _folders.indexWhere((f) => f.id == folderId);
    if (idx == -1) return;
    _folders[idx] = _folders[idx].copyWith(name: cleaned);
    _folders.sort(
      (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
    );
    notifyListeners();
    await _persistFolders();
  }

  /// Deletes a folder and safely moves any files inside it back to the
  /// Private Vault root so user files are never accidentally lost.
  Future<void> deleteFolder(String folderId) async {
    final removedCount = _folders.length;
    _folders.removeWhere((f) => f.id == folderId);
    if (_folders.length == removedCount) return;

    var movedItems = false;
    for (var i = 0; i < _items.length; i++) {
      if (_items[i].folderId == folderId) {
        _items[i] = _items[i].copyWith(clearFolder: true);
        movedItems = true;
      }
    }
    notifyListeners();
    await _persistFolders();
    if (movedItems) {
      await _persistCompleted();
    }
  }

  Future<void> moveItemToFolder(String itemId, String? folderId) =>
      moveItemsToFolder([itemId], folderId);

  Future<void> moveItemsToFolder(
    Iterable<String> itemIds,
    String? folderId,
  ) async {
    final targetIds = itemIds.toSet();
    if (targetIds.isEmpty) return;
    final validTarget = folderId != null && _folders.any((f) => f.id == folderId)
        ? folderId
        : null;

    var changed = false;
    for (var i = 0; i < _items.length; i++) {
      if (targetIds.contains(_items[i].id) && _items[i].folderId != validTarget) {
        _items[i] = validTarget == null
            ? _items[i].copyWith(clearFolder: true)
            : _items[i].copyWith(folderId: validTarget);
        changed = true;
      }
    }
    if (!changed) return;
    notifyListeners();
    await _persistCompleted();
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
