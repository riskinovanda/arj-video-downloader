import 'dart:convert';

import 'package:dio/dio.dart';

import '../models/detected_media.dart';

class MediaProbeResult {
  final MediaFormat format;
  final String? mimeType;
  final int? contentLength;

  const MediaProbeResult({
    required this.format,
    this.mimeType,
    this.contentLength,
  });
}

/// Probes extensionless or ambiguous candidate URLs via lightweight HEAD
/// and 1KB Range GET requests to confirm real Content-Type, file size,
/// or manifest/container magic bytes (#EXTM3U, <MPD, MP4 ftyp, WebM EBML).
class MediaProbeService {
  static const int minProgressiveBytes = 150 * 1024; // 150 KB filters out ad stubs

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 8),
      followRedirects: true,
      maxRedirects: 5,
      validateStatus: (status) => status != null && status < 400,
    ),
  );

  final Set<String> _probedUrls = {};

  void clearCache() {
    _probedUrls.clear();
  }

  Future<MediaProbeResult?> probe(
    String url, {
    required Map<String, String> headers,
    bool force = false,
  }) async {
    if (!force && _probedUrls.contains(url)) return null;
    _probedUrls.add(url);

    if (DetectedMedia.isAdOrNoiseUrl(url)) return null;

    // 1. Try fast HEAD request first
    try {
      final headRes = await _dio.head<void>(
        url,
        options: Options(headers: headers),
      );
      final contentType = headRes.headers.value('content-type') ?? '';
      final contentLength = _parseLength(
        headRes.headers.value('content-length'),
        headRes.headers.value('content-range'),
      );
      final format = DetectedMedia.detectFormat(url, mimeType: contentType);

      if (format != MediaFormat.unknown) {
        if (_isTooSmallAdClip(format, contentLength)) return null;
        return MediaProbeResult(
          format: format,
          mimeType: contentType.isNotEmpty ? contentType : null,
          contentLength: contentLength,
        );
      }
    } catch (_) {
      // Fall through to Range GET probe (many CDNs reject HEAD with 403/405)
    }

    // 2. Fallback: tiny 1 KB Range GET to inspect headers & magic bytes
    try {
      final rangeHeaders = <String, String>{
        ...headers,
        'Range': 'bytes=0-1023',
      };
      final getRes = await _dio.get<List<int>>(
        url,
        options: Options(
          headers: rangeHeaders,
          responseType: ResponseType.bytes,
        ),
      );

      final contentType = getRes.headers.value('content-type') ?? '';
      final contentLength = _parseLength(
        getRes.headers.value('content-length'),
        getRes.headers.value('content-range'),
      );
      final bytes = getRes.data ?? const <int>[];

      var format = DetectedMedia.detectFormat(url, mimeType: contentType);
      if (format == MediaFormat.unknown && bytes.isNotEmpty) {
        format = detectFormatFromBytes(bytes);
      }

      if (format == MediaFormat.unknown) return null;
      if (_isTooSmallAdClip(format, contentLength)) return null;

      return MediaProbeResult(
        format: format,
        mimeType: contentType.isNotEmpty ? contentType : null,
        contentLength: contentLength,
      );
    } catch (_) {
      return null;
    }
  }

  static bool _isTooSmallAdClip(MediaFormat format, int? contentLength) {
    if (format == MediaFormat.hls || format == MediaFormat.dash) {
      return false; // Manifests are small text files
    }
    if (contentLength != null &&
        contentLength > 0 &&
        contentLength < minProgressiveBytes) {
      return true;
    }
    return false;
  }

  static int? _parseLength(String? contentLength, String? contentRange) {
    if (contentRange != null && contentRange.contains('/')) {
      final totalStr = contentRange.split('/').last.trim();
      final total = int.tryParse(totalStr);
      if (total != null && total > 0) return total;
    }
    if (contentLength != null) {
      final len = int.tryParse(contentLength.trim());
      if (len != null && len > 0) return len;
    }
    return null;
  }

  static MediaFormat detectFormatFromBytes(List<int> bytes) {
    if (bytes.length >= 8) {
      // MP4 / MOV ISO BMFF box: bytes 4..7 == 'ftyp'
      if (bytes[4] == 0x66 &&
          bytes[5] == 0x74 &&
          bytes[6] == 0x79 &&
          bytes[7] == 0x70) {
        return MediaFormat.mp4;
      }
      // WebM / Matroska EBML header: 0x1A 0x45 0xDF 0xA3
      if (bytes[0] == 0x1A &&
          bytes[1] == 0x45 &&
          bytes[2] == 0xDF &&
          bytes[3] == 0xA3) {
        return MediaFormat.webm;
      }
    }

    // Text-based manifest sniffing (#EXTM3U or <MPD)
    final sample = utf8.decode(
      bytes.take(512).toList(),
      allowMalformed: true,
    ).trimLeft();

    if (sample.startsWith('#EXTM3U')) {
      return MediaFormat.hls;
    }
    if (sample.contains('<MPD') || sample.contains('<mpd')) {
      return MediaFormat.dash;
    }

    return MediaFormat.unknown;
  }
}
