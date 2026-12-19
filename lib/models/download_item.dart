import 'detected_media.dart';

enum DownloadStatus {
  queued,
  downloading,
  paused,
  muxing,
  completed,
  failed,
  cancelled,
}

class DownloadItem {
  final String id;
  final String title;
  final String url;
  final String? pageUrl;
  final MediaFormat format;
  final DownloadStatus status;
  final double progress;
  final int receivedBytes;
  final int totalBytes;
  final int completedSegments;
  final int totalSegments;
  final double bytesPerSecond;
  final int? etaSeconds;
  final String? filePath;
  final String? folderId;
  final String? errorMessage;
  final String? errorLog;
  final DateTime createdAt;

  const DownloadItem({
    required this.id,
    required this.title,
    required this.url,
    this.pageUrl,
    required this.format,
    required this.status,
    this.progress = 0.0,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.completedSegments = 0,
    this.totalSegments = 0,
    this.bytesPerSecond = 0.0,
    this.etaSeconds,
    this.filePath,
    this.folderId,
    this.errorMessage,
    this.errorLog,
    required this.createdAt,
  });

  bool get isInProgress =>
      status == DownloadStatus.queued ||
      status == DownloadStatus.downloading ||
      status == DownloadStatus.muxing;

  bool get canPause =>
      status == DownloadStatus.queued || status == DownloadStatus.downloading;

  DownloadItem copyWith({
    String? title,
    String? pageUrl,
    DownloadStatus? status,
    double? progress,
    int? receivedBytes,
    int? totalBytes,
    int? completedSegments,
    int? totalSegments,
    double? bytesPerSecond,
    int? etaSeconds,
    bool clearSpeed = false,
    String? filePath,
    String? folderId,
    bool clearFolder = false,
    String? errorMessage,
    String? errorLog,
  }) {
    return DownloadItem(
      id: id,
      title: title ?? this.title,
      url: url,
      pageUrl: pageUrl ?? this.pageUrl,
      format: format,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      receivedBytes: receivedBytes ?? this.receivedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      completedSegments: completedSegments ?? this.completedSegments,
      totalSegments: totalSegments ?? this.totalSegments,
      bytesPerSecond:
          clearSpeed ? 0.0 : (bytesPerSecond ?? this.bytesPerSecond),
      etaSeconds: clearSpeed ? null : (etaSeconds ?? this.etaSeconds),
      filePath: filePath ?? this.filePath,
      folderId: clearFolder ? null : (folderId ?? this.folderId),
      errorMessage: errorMessage,
      errorLog: errorLog ?? this.errorLog,
      createdAt: createdAt,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'url': url,
        'pageUrl': pageUrl,
        'format': format.name,
        'status': status.name,
        'progress': progress,
        'receivedBytes': receivedBytes,
        'totalBytes': totalBytes,
        'completedSegments': completedSegments,
        'totalSegments': totalSegments,
        'filePath': filePath,
        'folderId': folderId,
        'errorMessage': errorMessage,
        'errorLog': errorLog,
        'createdAt': createdAt.toIso8601String(),
      };

  factory DownloadItem.fromJson(Map<String, dynamic> json) {
    return DownloadItem(
      id: json['id'] as String,
      title: json['title'] as String? ?? 'Video',
      url: json['url'] as String? ?? '',
      pageUrl: json['pageUrl'] as String?,
      format: MediaFormat.values.firstWhere(
        (e) => e.name == json['format'],
        orElse: () => MediaFormat.mp4,
      ),
      status: DownloadStatus.values.firstWhere(
        (e) => e.name == json['status'],
        orElse: () => DownloadStatus.completed,
      ),
      progress: (json['progress'] as num?)?.toDouble() ?? 1.0,
      receivedBytes: (json['receivedBytes'] as num?)?.toInt() ?? 0,
      totalBytes: (json['totalBytes'] as num?)?.toInt() ?? 0,
      completedSegments: (json['completedSegments'] as num?)?.toInt() ?? 0,
      totalSegments: (json['totalSegments'] as num?)?.toInt() ?? 0,
      filePath: json['filePath'] as String?,
      folderId: json['folderId'] as String?,
      errorMessage: json['errorMessage'] as String?,
      errorLog: json['errorLog'] as String?,
      createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ??
          DateTime.now(),
    );
  }
}
