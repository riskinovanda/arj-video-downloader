enum MediaFormat {
  mp4,
  webm,
  hls,
  dash,
  file,
  unknown,
}

class DetectedMedia {
  final String url;
  final MediaFormat format;
  final String source;
  final String pageTitle;
  final String pageUrl;
  final String? mimeType;
  final int? contentLength;
  final String? manifestBody;
  final String? suggestedFilename;
  final DateTime detectedAt;
  final Map<String, String> headers;

  const DetectedMedia({
    required this.url,
    required this.format,
    required this.source,
    required this.pageTitle,
    required this.pageUrl,
    this.mimeType,
    this.contentLength,
    this.manifestBody,
    this.suggestedFilename,
    required this.detectedAt,
    this.headers = const {},
  });

  static final RegExp _adHostRegex = RegExp(
    r'(doubleclick\.net|googlesyndication\.com|googleadservices\.com|adservice\.google\.|adnxs\.com|popads\.net|exoclick\.com|juicyads\.com|trafficjunky\.|imasdk\.googleapis\.com|pagead2\.googlesyndication\.com|ads\.pubmatic\.com|taboola\.com|outbrain\.com|criteo\.com|scorecardresearch\.com|googletagmanager\.com|google-analytics\.com)',
    caseSensitive: false,
  );

  static final RegExp _rawSegmentRegex = RegExp(
    r'\.(ts|m4s|m4a|cmfv|cmfa|aac|vtt|srt|jpg|jpeg|png|gif|webp|svg|ico|css|js|woff|woff2|ttf|otf|json)(\?|#|$)',
    caseSensitive: false,
  );

  static final RegExp _manifestHintRegex = RegExp(
    r'(\.m3u8|\.mpd|playlist|manifest|/hls/|/dash/|master\.txt|index\.m3u)',
    caseSensitive: false,
  );

  static final RegExp _videoHintRegex = RegExp(
    r'(\.mp4|\.m4v|\.webm|\.mov|videoplayback|/video/|/stream/|/media/|mime=video)',
    caseSensitive: false,
  );

  static bool isAdOrNoiseUrl(String url) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return true;
    if (trimmed.startsWith('blob:') ||
        trimmed.startsWith('data:') ||
        trimmed.startsWith('about:') ||
        trimmed.startsWith('javascript:')) {
      return true;
    }
    if (_adHostRegex.hasMatch(trimmed)) return true;
    if (_rawSegmentRegex.hasMatch(trimmed)) return true;
    return false;
  }

  static bool isLikelyCandidateForProbe(String url) {
    if (isAdOrNoiseUrl(url)) return false;
    return _manifestHintRegex.hasMatch(url) || _videoHintRegex.hasMatch(url);
  }

  static MediaFormat detectFormat(String url, {String? mimeType}) {
    final lowerUrl = url.toLowerCase();
    final lowerMime = (mimeType ?? '').toLowerCase();

    if (lowerUrl.contains('.m3u8') ||
        lowerMime.contains('mpegurl') ||
        lowerMime.contains('vnd.apple.mpegurl') ||
        lowerMime == 'application/x-hls') {
      return MediaFormat.hls;
    }
    if (lowerUrl.contains('.mpd') || lowerMime.contains('dash+xml')) {
      return MediaFormat.dash;
    }
    if (lowerUrl.contains('.mp4') ||
        lowerUrl.contains('.m4v') ||
        lowerUrl.contains('.mov') ||
        lowerMime.contains('video/mp4') ||
        lowerMime.contains('video/quicktime')) {
      return MediaFormat.mp4;
    }
    if (lowerUrl.contains('.webm') ||
        lowerMime.contains('video/webm') ||
        lowerMime.contains('video/x-matroska')) {
      return MediaFormat.webm;
    }
    if (lowerMime.startsWith('video/')) {
      return MediaFormat.mp4;
    }
    return MediaFormat.unknown;
  }

  String get formatLabel {
    switch (format) {
      case MediaFormat.mp4:
        return 'MP4';
      case MediaFormat.webm:
        return 'WEBM';
      case MediaFormat.hls:
        return 'HLS';
      case MediaFormat.dash:
        return 'DASH';
      case MediaFormat.file:
        return 'FILE';
      case MediaFormat.unknown:
        return 'VIDEO';
    }
  }

  String get displayTitle {
    final suggested = suggestedFilename?.trim() ?? '';
    if (suggested.isNotEmpty) {
      return suggested;
    }
    final cleanedTitle = pageTitle.trim();
    if (cleanedTitle.isNotEmpty) {
      return cleanedTitle;
    }
    final uri = Uri.tryParse(url);
    if (uri != null && uri.pathSegments.isNotEmpty) {
      return uri.pathSegments.last;
    }
    return 'Video';
  }

  String? get formattedSize {
    final bytes = contentLength;
    if (bytes == null || bytes <= 0) return null;
    const units = ['B', 'KB', 'MB', 'GB'];
    var value = bytes.toDouble();
    var unitIdx = 0;
    while (value >= 1024 && unitIdx < units.length - 1) {
      value /= 1024;
      unitIdx++;
    }
    return '${value.toStringAsFixed(1)} ${units[unitIdx]}';
  }

  bool get _hasAuthoritativeFrameContext =>
      source.startsWith('fetch') ||
      source.startsWith('xhr') ||
      source.startsWith('dom');

  DetectedMedia merge(DetectedMedia other) {
    // Never let a top-level native/performance event overwrite the exact
    // iframe Referer/Origin/pageUrl captured by in-frame fetch/XHR hooks.
    final preferOtherContext =
        !_hasAuthoritativeFrameContext && other._hasAuthoritativeFrameContext;

    final mergedHeaders = preferOtherContext
        ? <String, String>{...headers, ...other.headers}
        : <String, String>{...other.headers, ...headers};

    final effectivePageUrl = preferOtherContext
        ? (other.pageUrl.trim().isNotEmpty ? other.pageUrl : pageUrl)
        : (pageUrl.trim().isNotEmpty ? pageUrl : other.pageUrl);

    final effectivePageTitle = preferOtherContext
        ? (other.pageTitle.trim().isNotEmpty ? other.pageTitle : pageTitle)
        : (pageTitle.trim().isNotEmpty ? pageTitle : other.pageTitle);

    final effectiveManifestBody =
        (manifestBody != null && manifestBody!.isNotEmpty)
            ? manifestBody
            : other.manifestBody;

    return DetectedMedia(
      url: url,
      format: format != MediaFormat.unknown ? format : other.format,
      source: preferOtherContext ? other.source : source,
      pageTitle: effectivePageTitle,
      pageUrl: effectivePageUrl,
      mimeType: (mimeType != null && mimeType!.isNotEmpty)
          ? mimeType
          : other.mimeType,
      contentLength: (contentLength != null && contentLength! > 0)
          ? contentLength
          : other.contentLength,
      manifestBody: effectiveManifestBody,
      suggestedFilename: suggestedFilename ?? other.suggestedFilename,
      detectedAt: detectedAt,
      headers: mergedHeaders,
    );
  }

  DetectedMedia copyWith({
    MediaFormat? format,
    Map<String, String>? headers,
    int? contentLength,
    String? mimeType,
    String? pageTitle,
    String? manifestBody,
    String? suggestedFilename,
  }) {
    return DetectedMedia(
      url: url,
      format: format ?? this.format,
      source: source,
      pageTitle: pageTitle ?? this.pageTitle,
      pageUrl: pageUrl,
      mimeType: mimeType ?? this.mimeType,
      contentLength: contentLength ?? this.contentLength,
      manifestBody: manifestBody ?? this.manifestBody,
      suggestedFilename: suggestedFilename ?? this.suggestedFilename,
      detectedAt: detectedAt,
      headers: headers ?? this.headers,
    );
  }
}
