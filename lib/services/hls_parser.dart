class HlsVariant {
  final String url;
  final int? bandwidth;
  final String? resolution;

  const HlsVariant({
    required this.url,
    this.bandwidth,
    this.resolution,
  });

  String get label {
    if (resolution != null && resolution!.isNotEmpty) {
      final parts = resolution!.split('x');
      if (parts.length == 2) {
        return '${parts[1]}p ($resolution)';
      }
      return resolution!;
    }
    if (bandwidth != null) {
      final kbps = (bandwidth! / 1000).round();
      return '$kbps kbps';
    }
    return 'Default Quality';
  }
}

class HlsMediaPlaylist {
  final List<String> segmentUrls;
  final String? initSegmentUrl;
  final bool isDrmProtected;
  final bool isEncrypted;

  const HlsMediaPlaylist({
    required this.segmentUrls,
    this.initSegmentUrl,
    this.isDrmProtected = false,
    this.isEncrypted = false,
  });
}

class HlsParseResult {
  final bool isMaster;
  final List<HlsVariant> variants;
  final HlsMediaPlaylist? mediaPlaylist;

  const HlsParseResult({
    required this.isMaster,
    this.variants = const [],
    this.mediaPlaylist,
  });
}

class HlsParser {
  static HlsParseResult parse(String content, String baseUrl) {
    final baseUri = Uri.parse(baseUrl);
    final lines = content
        .split(RegExp(r'\r?\n'))
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();

    final isMaster = lines.any((l) => l.startsWith('#EXT-X-STREAM-INF'));

    if (isMaster) {
      final variants = <HlsVariant>[];
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        if (line.startsWith('#EXT-X-STREAM-INF:')) {
          final attrs = line.substring('#EXT-X-STREAM-INF:'.length);
          final bandwidthMatch = RegExp(r'BANDWIDTH=(\d+)').firstMatch(attrs);
          final resolutionMatch =
              RegExp(r'RESOLUTION=(\d+x\d+)').firstMatch(attrs);

          // Find next non-comment line as variant URL
          var nextIdx = i + 1;
          while (nextIdx < lines.length && lines[nextIdx].startsWith('#')) {
            nextIdx++;
          }
          if (nextIdx < lines.length) {
            final resolvedUrl = baseUri.resolve(lines[nextIdx]).toString();
            variants.add(
              HlsVariant(
                url: resolvedUrl,
                bandwidth: bandwidthMatch != null
                    ? int.tryParse(bandwidthMatch.group(1)!)
                    : null,
                resolution: resolutionMatch?.group(1),
              ),
            );
          }
        }
      }

      variants.sort((a, b) => (b.bandwidth ?? 0).compareTo(a.bandwidth ?? 0));
      return HlsParseResult(isMaster: true, variants: variants);
    }

    // Media playlist
    final segments = <String>[];
    String? initSegmentUrl;
    var isDrmProtected = false;
    var isEncrypted = false;

    for (final line in lines) {
      if (line.startsWith('#EXT-X-KEY:')) {
        final upper = line.toUpperCase();
        if (upper.contains('SAMPLE-AES') ||
            upper.contains('COM.APPLE.STREAMINGKEYDELIVERY') ||
            upper.contains('URN:UUID:')) {
          isDrmProtected = true;
          isEncrypted = true;
        } else if (!upper.contains('METHOD=NONE')) {
          isEncrypted = true;
        }
      } else if (line.startsWith('#EXT-X-MAP:')) {
        final uriMatch = RegExp(r'URI="([^"]+)"').firstMatch(line);
        if (uriMatch != null) {
          initSegmentUrl = baseUri.resolve(uriMatch.group(1)!).toString();
        }
      } else if (!line.startsWith('#')) {
        segments.add(baseUri.resolve(line).toString());
      }
    }

    return HlsParseResult(
      isMaster: false,
      mediaPlaylist: HlsMediaPlaylist(
        segmentUrls: segments,
        initSegmentUrl: initSegmentUrl,
        isDrmProtected: isDrmProtected,
        isEncrypted: isEncrypted,
      ),
    );
  }
}
