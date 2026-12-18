class HlsAudioTrack {
  final String groupId;
  final String name;
  final String? language;
  final String url;
  final bool isDefault;
  final bool autoSelect;

  const HlsAudioTrack({
    required this.groupId,
    required this.name,
    this.language,
    required this.url,
    this.isDefault = false,
    this.autoSelect = false,
  });
}

class HlsVariant {
  final String url;
  final int? bandwidth;
  final String? resolution;
  final String? codecs;
  final String? audioGroupId;
  final String? audioUrl;
  final String? audioName;

  const HlsVariant({
    required this.url,
    this.bandwidth,
    this.resolution,
    this.codecs,
    this.audioGroupId,
    this.audioUrl,
    this.audioName,
  });

  String get label {
    final base = _baseLabel;
    if (audioUrl != null && audioName != null && audioName!.isNotEmpty) {
      return '$base • Audio: $audioName';
    }
    return base;
  }

  String get _baseLabel {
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

class HlsKeyInfo {
  final String method;
  final String? uri;
  final String? ivHex;
  final String? keyFormat;

  const HlsKeyInfo({
    required this.method,
    this.uri,
    this.ivHex,
    this.keyFormat,
  });

  bool get isNone => method == 'NONE' || method.isEmpty;

  bool get isAes128 => method == 'AES-128' && uri != null && uri!.isNotEmpty;

  bool get isDrm {
    final upperMethod = method.toUpperCase();
    final upperFmt = (keyFormat ?? '').toUpperCase();
    return upperMethod.contains('SAMPLE-AES') ||
        upperFmt.contains('COM.APPLE.STREAMINGKEYDELIVERY') ||
        upperFmt.contains('URN:UUID:') ||
        upperFmt.contains('WIDEVINE') ||
        upperFmt.contains('PLAYREADY');
  }
}

class HlsByteRange {
  final int length;
  final int offset;

  const HlsByteRange({
    required this.length,
    required this.offset,
  });

  String get rangeHeader => 'bytes=$offset-${offset + length - 1}';
}

class HlsSegment {
  final String url;
  final int sequenceNumber;
  final double durationSeconds;
  final HlsKeyInfo? key;
  final HlsByteRange? byteRange;

  const HlsSegment({
    required this.url,
    required this.sequenceNumber,
    this.durationSeconds = 0.0,
    this.key,
    this.byteRange,
  });
}

class HlsMediaPlaylist {
  final List<HlsSegment> segments;
  final String? initSegmentUrl;
  final HlsByteRange? initByteRange;
  final int mediaSequence;
  final double totalDurationSeconds;
  final bool isDrmProtected;
  final bool isEncrypted;
  final bool hasUnsupportedEncryption;

  const HlsMediaPlaylist({
    required this.segments,
    this.initSegmentUrl,
    this.initByteRange,
    this.mediaSequence = 0,
    this.totalDurationSeconds = 0.0,
    this.isDrmProtected = false,
    this.isEncrypted = false,
    this.hasUnsupportedEncryption = false,
  });

  List<String> get segmentUrls => segments.map((s) => s.url).toList();
}

class HlsParseResult {
  final bool isMaster;
  final List<HlsVariant> variants;
  final List<HlsAudioTrack> audioTracks;
  final HlsMediaPlaylist? mediaPlaylist;

  const HlsParseResult({
    required this.isMaster,
    this.variants = const [],
    this.audioTracks = const [],
    this.mediaPlaylist,
  });
}

class HlsParser {
  static Map<String, String> parseAttributes(String raw) {
    final result = <String, String>{};
    final regex = RegExp(r'([A-Z0-9\-]+)=("([^"]*)"|[^,]*)');
    for (final match in regex.allMatches(raw)) {
      final key = match.group(1)?.trim().toUpperCase();
      if (key == null || key.isEmpty) continue;
      final quoted = match.group(3);
      final value = quoted ?? (match.group(2) ?? '').trim();
      result[key] = value;
    }
    return result;
  }

  /// Computes a 16-byte AES-128 CBC IV according to RFC 8216 Section 5.2.
  /// If [ivHex] is present (e.g. `0x0000...0001`), parses it; otherwise
  /// encodes [sequenceNumber] as a big-endian 128-bit unsigned integer.
  static List<int> buildAes128Iv(String? ivHex, int sequenceNumber) {
    if (ivHex != null && ivHex.isNotEmpty) {
      var cleaned = ivHex.trim();
      if (cleaned.startsWith('0x') || cleaned.startsWith('0X')) {
        cleaned = cleaned.substring(2);
      }
      if (cleaned.length < 32) {
        cleaned = cleaned.padLeft(32, '0');
      } else if (cleaned.length > 32) {
        cleaned = cleaned.substring(cleaned.length - 32);
      }
      final bytes = List<int>.filled(16, 0);
      for (var i = 0; i < 16; i++) {
        bytes[i] = int.tryParse(cleaned.substring(i * 2, i * 2 + 2), radix: 16) ?? 0;
      }
      return bytes;
    }

    final bytes = List<int>.filled(16, 0);
    var seq = sequenceNumber;
    for (var i = 15; i >= 8; i--) {
      bytes[i] = seq & 0xFF;
      seq >>= 8;
    }
    return bytes;
  }

  static HlsByteRange? _parseByteRange(String raw, int previousEndOffset) {
    final cleaned = raw.trim().replaceAll('"', '');
    final parts = cleaned.split('@');
    final length = int.tryParse(parts[0].trim());
    if (length == null || length <= 0) return null;
    final offset = parts.length > 1
        ? (int.tryParse(parts[1].trim()) ?? previousEndOffset)
        : previousEndOffset;
    return HlsByteRange(length: length, offset: offset);
  }

  static HlsParseResult parse(String content, String baseUrl) {
    final cleanedContent = content.replaceFirst('\uFEFF', '');
    final baseUri = Uri.parse(baseUrl);
    final lines = cleanedContent
        .split(RegExp(r'\r?\n'))
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();

    final hasM3uMarker = lines.any(
      (l) =>
          l.startsWith('#EXTM3U') ||
          l.startsWith('#EXTINF') ||
          l.startsWith('#EXT-X-STREAM-INF'),
    );
    if (!hasM3uMarker) {
      throw const FormatException(
        'Server did not return a valid M3U8 playlist (possible Cloudflare or expired link).',
      );
    }

    final isMaster = lines.any((l) => l.startsWith('#EXT-X-STREAM-INF'));

    if (isMaster) {
      // 1. Parse separate audio tracks (#EXT-X-MEDIA:TYPE=AUDIO)
      final audioTracks = <HlsAudioTrack>[];
      for (final line in lines) {
        if (line.startsWith('#EXT-X-MEDIA:')) {
          final attrs = parseAttributes(line.substring('#EXT-X-MEDIA:'.length));
          if ((attrs['TYPE'] ?? '').toUpperCase() == 'AUDIO') {
            final rawUri = attrs['URI'];
            if (rawUri != null && rawUri.isNotEmpty) {
              audioTracks.add(
                HlsAudioTrack(
                  groupId: attrs['GROUP-ID'] ?? '',
                  name: attrs['NAME'] ?? attrs['LANGUAGE'] ?? 'Audio',
                  language: attrs['LANGUAGE'],
                  url: baseUri.resolve(rawUri).toString(),
                  isDefault: (attrs['DEFAULT'] ?? '').toUpperCase() == 'YES',
                  autoSelect:
                      (attrs['AUTOSELECT'] ?? '').toUpperCase() == 'YES',
                ),
              );
            }
          }
        }
      }

      HlsAudioTrack? findAudioForGroup(String? groupId) {
        if (groupId == null || groupId.isEmpty) return null;
        final matches =
            audioTracks.where((t) => t.groupId == groupId).toList();
        if (matches.isEmpty) return null;
        return matches.firstWhere(
          (t) => t.isDefault,
          orElse: () => matches.firstWhere(
            (t) => t.autoSelect,
            orElse: () => matches.first,
          ),
        );
      }

      // 2. Parse video variants (#EXT-X-STREAM-INF)
      final variants = <HlsVariant>[];
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        if (line.startsWith('#EXT-X-STREAM-INF:')) {
          final attrs =
              parseAttributes(line.substring('#EXT-X-STREAM-INF:'.length));
          final bandwidth = int.tryParse(attrs['BANDWIDTH'] ?? '');
          final resolution = attrs['RESOLUTION'];
          final codecs = attrs['CODECS'];
          final audioGroupId = attrs['AUDIO'];
          final audioTrack = findAudioForGroup(audioGroupId);

          var nextIdx = i + 1;
          while (nextIdx < lines.length && lines[nextIdx].startsWith('#')) {
            nextIdx++;
          }
          if (nextIdx < lines.length) {
            final resolvedUrl = baseUri.resolve(lines[nextIdx]).toString();
            variants.add(
              HlsVariant(
                url: resolvedUrl,
                bandwidth: bandwidth,
                resolution: resolution,
                codecs: codecs,
                audioGroupId: audioGroupId,
                audioUrl: audioTrack?.url,
                audioName: audioTrack?.name,
              ),
            );
          }
        }
      }

      variants.sort((a, b) => (b.bandwidth ?? 0).compareTo(a.bandwidth ?? 0));
      return HlsParseResult(
        isMaster: true,
        variants: variants,
        audioTracks: audioTracks,
      );
    }

    // Media playlist
    final segments = <HlsSegment>[];
    String? initSegmentUrl;
    HlsByteRange? initByteRange;
    var mediaSequence = 0;
    var currentSeq = 0;
    var totalDuration = 0.0;
    var pendingDuration = 0.0;
    var isDrmProtected = false;
    var isEncrypted = false;
    var hasUnsupportedEncryption = false;

    HlsKeyInfo? currentKey;
    HlsByteRange? pendingByteRange;
    var lastRangeEnd = 0;

    for (final line in lines) {
      if (line.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
        final seq = int.tryParse(
          line.substring('#EXT-X-MEDIA-SEQUENCE:'.length).trim(),
        );
        if (seq != null) {
          mediaSequence = seq;
          currentSeq = seq;
        }
      } else if (line.startsWith('#EXT-X-KEY:')) {
        final attrs = parseAttributes(line.substring('#EXT-X-KEY:'.length));
        final method = (attrs['METHOD'] ?? 'NONE').toUpperCase();
        final rawUri = attrs['URI'];
        final resolvedKeyUri = (rawUri != null && rawUri.isNotEmpty)
            ? baseUri.resolve(rawUri).toString()
            : null;
        final keyInfo = HlsKeyInfo(
          method: method,
          uri: resolvedKeyUri,
          ivHex: attrs['IV'],
          keyFormat: attrs['KEYFORMAT'],
        );

        if (keyInfo.isDrm) {
          isDrmProtected = true;
          isEncrypted = true;
          currentKey = keyInfo;
        } else if (keyInfo.isNone) {
          currentKey = null;
        } else if (keyInfo.isAes128) {
          isEncrypted = true;
          currentKey = keyInfo;
        } else {
          isEncrypted = true;
          hasUnsupportedEncryption = true;
          currentKey = keyInfo;
        }
      } else if (line.startsWith('#EXT-X-MAP:')) {
        final attrs = parseAttributes(line.substring('#EXT-X-MAP:'.length));
        final rawUri = attrs['URI'];
        if (rawUri != null && rawUri.isNotEmpty) {
          initSegmentUrl = baseUri.resolve(rawUri).toString();
        }
        final rawRange = attrs['BYTERANGE'];
        if (rawRange != null && rawRange.isNotEmpty) {
          initByteRange = _parseByteRange(rawRange, 0);
        }
      } else if (line.startsWith('#EXT-X-BYTERANGE:')) {
        final rawRange = line.substring('#EXT-X-BYTERANGE:'.length);
        pendingByteRange = _parseByteRange(rawRange, lastRangeEnd);
        if (pendingByteRange != null) {
          lastRangeEnd = pendingByteRange.offset + pendingByteRange.length;
        }
      } else if (line.startsWith('#EXTINF:')) {
        final rawDur = line.substring('#EXTINF:'.length).split(',').first.trim();
        pendingDuration = double.tryParse(rawDur) ?? 0.0;
      } else if (!line.startsWith('#')) {
        segments.add(
          HlsSegment(
            url: baseUri.resolve(line).toString(),
            sequenceNumber: currentSeq,
            durationSeconds: pendingDuration,
            key: currentKey,
            byteRange: pendingByteRange,
          ),
        );
        totalDuration += pendingDuration;
        pendingDuration = 0.0;
        pendingByteRange = null;
        currentSeq++;
      }
    }

    return HlsParseResult(
      isMaster: false,
      mediaPlaylist: HlsMediaPlaylist(
        segments: segments,
        initSegmentUrl: initSegmentUrl,
        initByteRange: initByteRange,
        mediaSequence: mediaSequence,
        totalDurationSeconds: totalDuration,
        isDrmProtected: isDrmProtected,
        isEncrypted: isEncrypted,
        hasUnsupportedEncryption: hasUnsupportedEncryption,
      ),
    );
  }
}
