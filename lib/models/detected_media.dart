enum MediaFormat {
  mp4,
  webm,
  hls,
  dash,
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
    required this.detectedAt,
    this.headers = const {},
  });

  static MediaFormat detectFormat(String url, {String? mimeType}) {
    final lowerUrl = url.toLowerCase();
    final lowerMime = (mimeType ?? '').toLowerCase();

    if (lowerUrl.contains('.m3u8') ||
        lowerMime.contains('mpegurl') ||
        lowerMime.contains('vnd.apple.mpegurl')) {
      return MediaFormat.hls;
    }
    if (lowerUrl.contains('.mpd') || lowerMime.contains('dash+xml')) {
      return MediaFormat.dash;
    }
    if (lowerUrl.contains('.mp4') ||
        lowerUrl.contains('.m4v') ||
        lowerMime.contains('video/mp4')) {
      return MediaFormat.mp4;
    }
    if (lowerUrl.contains('.webm') || lowerMime.contains('video/webm')) {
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
      case MediaFormat.unknown:
        return 'VIDEO';
    }
  }

  String get displayTitle {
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

  DetectedMedia copyWith({
    Map<String, String>? headers,
    int? contentLength,
    String? mimeType,
  }) {
    return DetectedMedia(
      url: url,
      format: format,
      source: source,
      pageTitle: pageTitle,
      pageUrl: pageUrl,
      mimeType: mimeType ?? this.mimeType,
      contentLength: contentLength ?? this.contentLength,
      detectedAt: detectedAt,
      headers: headers ?? this.headers,
    );
  }
}
