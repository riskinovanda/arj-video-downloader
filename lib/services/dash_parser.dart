import 'package:xml/xml.dart';

class DashRepresentation {
  final String id;
  final bool isVideo;
  final String mimeType;
  final String? codecs;
  final int? bandwidth;
  final int? width;
  final int? height;
  final String? language;
  final String? initSegmentUrl;
  final List<String> segmentUrls;

  const DashRepresentation({
    required this.id,
    required this.isVideo,
    required this.mimeType,
    this.codecs,
    this.bandwidth,
    this.width,
    this.height,
    this.language,
    this.initSegmentUrl,
    required this.segmentUrls,
  });

  String get label {
    if (height != null && width != null && height! > 0) {
      return '${height}p (${width}x$height)';
    }
    if (height != null && height! > 0) {
      return '${height}p';
    }
    if (bandwidth != null && bandwidth! > 0) {
      final kbps = (bandwidth! / 1000).round();
      return '$kbps kbps';
    }
    return id.isNotEmpty ? 'Stream $id' : 'Default Quality';
  }
}

class DashParseResult {
  final List<DashRepresentation> videoRepresentations;
  final List<DashRepresentation> audioRepresentations;
  final double durationSeconds;
  final bool isDrmProtected;

  const DashParseResult({
    required this.videoRepresentations,
    required this.audioRepresentations,
    this.durationSeconds = 0.0,
    this.isDrmProtected = false,
  });

  DashRepresentation? get bestAudio =>
      audioRepresentations.isNotEmpty ? audioRepresentations.first : null;
}

class DashParser {
  static const List<String> _drmIndicators = [
    'edef8ba9-79d6-4ace-a3c8-27dcd51d21ed', // Widevine
    '9a04f079-9840-4286-ab92-e65be0885f95', // PlayReady
    '94ce86fb-07ff-4f43-adb8-93d2fa968ca2', // FairPlay
    'mp4protection',
  ];

  static double parseIsoDuration(String? raw) {
    if (raw == null || raw.isEmpty) return 0.0;
    final match = RegExp(
      r'^P(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:([\d.]+)S)?)?$',
      caseSensitive: false,
    ).firstMatch(raw.trim());
    if (match == null) return 0.0;

    final days = int.tryParse(match.group(1) ?? '') ?? 0;
    final hours = int.tryParse(match.group(2) ?? '') ?? 0;
    final minutes = int.tryParse(match.group(3) ?? '') ?? 0;
    final seconds = double.tryParse(match.group(4) ?? '') ?? 0.0;

    return days * 86400.0 + hours * 3600.0 + minutes * 60.0 + seconds;
  }

  static bool _hasDrmProtection(XmlElement element) {
    for (final cp in element.childElements.where(
      (e) => e.localName == 'ContentProtection',
    )) {
      final scheme = (cp.getAttribute('schemeIdUri') ?? '').toLowerCase();
      final value = (cp.getAttribute('value') ?? '').toLowerCase();
      for (final indicator in _drmIndicators) {
        if (scheme.contains(indicator)) {
          return true;
        }
      }
      if (value == 'cenc' || value == 'cbcs' || value == 'cbc1') {
        return true;
      }
      for (final attr in cp.attributes) {
        if (attr.localName.toLowerCase().contains('default_kid')) {
          return true;
        }
      }
    }
    return false;
  }

  static XmlElement? _firstChild(XmlElement parent, String localName) {
    for (final child in parent.childElements) {
      if (child.localName == localName) return child;
    }
    return null;
  }

  static Uri _resolveBaseUrl(Uri currentBase, XmlElement element) {
    final baseUrlEl = _firstChild(element, 'BaseURL');
    if (baseUrlEl == null) return currentBase;
    final raw = baseUrlEl.innerText.trim();
    if (raw.isEmpty) return currentBase;
    return currentBase.resolve(raw);
  }

  static String _expandTemplate(
    String template, {
    required String repId,
    int? bandwidth,
    int? number,
    int? time,
  }) {
    var result = template.replaceAll(r'$$', '\u0000DOLLAR\u0000');
    result = result.replaceAll(r'$RepresentationID$', repId);

    String formatToken(String input, String tokenName, int? value) {
      if (value == null) return input;
      final regex = RegExp('\\\$$tokenName(%0(\\d+)d)?\\\$');
      return input.replaceAllMapped(regex, (m) {
        final widthStr = m.group(2);
        if (widthStr != null) {
          final pad = int.tryParse(widthStr) ?? 1;
          return value.toString().padLeft(pad, '0');
        }
        return value.toString();
      });
    }

    result = formatToken(result, 'Bandwidth', bandwidth);
    result = formatToken(result, 'Number', number);
    result = formatToken(result, 'Time', time);

    return result.replaceAll('\u0000DOLLAR\u0000', r'$');
  }

  static DashParseResult parse(String content, String manifestUrl) {
    final doc = XmlDocument.parse(content);
    final mpd = doc.rootElement;
    final mpdBaseUri = _resolveBaseUrl(Uri.parse(manifestUrl), mpd);

    final mpdDuration = parseIsoDuration(
      mpd.getAttribute('mediaPresentationDuration'),
    );

    final videoReps = <DashRepresentation>[];
    final audioReps = <DashRepresentation>[];
    var isDrmProtected = _hasDrmProtection(mpd);

    final periods =
        mpd.childElements.where((e) => e.localName == 'Period').toList();

    for (final period in periods) {
      if (_hasDrmProtection(period)) isDrmProtected = true;
      final periodBaseUri = _resolveBaseUrl(mpdBaseUri, period);
      final periodDuration = parseIsoDuration(period.getAttribute('duration'));
      final effectiveDuration =
          periodDuration > 0 ? periodDuration : mpdDuration;

      for (final adaptation in period.childElements.where(
        (e) => e.localName == 'AdaptationSet',
      )) {
        if (_hasDrmProtection(adaptation)) isDrmProtected = true;
        final adaptBaseUri = _resolveBaseUrl(periodBaseUri, adaptation);
        final adaptMime = (adaptation.getAttribute('mimeType') ?? '').trim();
        final adaptContentType =
            (adaptation.getAttribute('contentType') ?? '').toLowerCase().trim();
        final adaptLang = adaptation.getAttribute('lang');
        final adaptTemplate = _firstChild(adaptation, 'SegmentTemplate');
        final adaptList = _firstChild(adaptation, 'SegmentList');

        for (final rep in adaptation.childElements.where(
          (e) => e.localName == 'Representation',
        )) {
          if (_hasDrmProtection(rep)) isDrmProtected = true;
          final repBaseUri = _resolveBaseUrl(adaptBaseUri, rep);
          final repId = rep.getAttribute('id') ?? '';
          final mimeType =
              (rep.getAttribute('mimeType') ?? adaptMime).toLowerCase().trim();
          final codecs =
              rep.getAttribute('codecs') ?? adaptation.getAttribute('codecs');
          final bandwidth = int.tryParse(rep.getAttribute('bandwidth') ?? '');
          final width = int.tryParse(
            rep.getAttribute('width') ?? adaptation.getAttribute('width') ?? '',
          );
          final height = int.tryParse(
            rep.getAttribute('height') ??
                adaptation.getAttribute('height') ??
                '',
          );

          final isVideo = adaptContentType == 'video' ||
              mimeType.startsWith('video/') ||
              (width != null && height != null);
          final isAudio = !isVideo &&
              (adaptContentType == 'audio' || mimeType.startsWith('audio/'));
          if (!isVideo && !isAudio) continue;

          final repTemplate = _firstChild(rep, 'SegmentTemplate');
          final repList = _firstChild(rep, 'SegmentList');

          String? initUrl;
          final segmentUrls = <String>[];

          // Mode 1 & 2: SegmentTemplate (merged Representation + AdaptationSet)
          if (repTemplate != null || adaptTemplate != null) {
            String? getAttr(String name) =>
                repTemplate?.getAttribute(name) ??
                adaptTemplate?.getAttribute(name);

            final initTpl = getAttr('initialization');
            final mediaTpl = getAttr('media');
            final timescale = int.tryParse(getAttr('timescale') ?? '') ?? 1;
            final startNumber =
                int.tryParse(getAttr('startNumber') ?? '') ?? 1;
            final segDuration = int.tryParse(getAttr('duration') ?? '');

            if (initTpl != null && initTpl.isNotEmpty) {
              final expandedInit = _expandTemplate(
                initTpl,
                repId: repId,
                bandwidth: bandwidth,
              );
              initUrl = repBaseUri.resolve(expandedInit).toString();
            }

            final timeline = (repTemplate != null
                    ? _firstChild(repTemplate, 'SegmentTimeline')
                    : null) ??
                (adaptTemplate != null
                    ? _firstChild(adaptTemplate, 'SegmentTimeline')
                    : null);

            if (mediaTpl != null && mediaTpl.isNotEmpty) {
              if (timeline != null) {
                var currentTime = 0;
                var segNum = startNumber;
                final sElements = timeline.childElements
                    .where((e) => e.localName == 'S')
                    .toList();

                for (var sIdx = 0; sIdx < sElements.length; sIdx++) {
                  final s = sElements[sIdx];
                  final tAttr = int.tryParse(s.getAttribute('t') ?? '');
                  if (tAttr != null) currentTime = tAttr;
                  final dAttr = int.tryParse(s.getAttribute('d') ?? '') ?? 0;
                  if (dAttr <= 0) continue;

                  var repeat = int.tryParse(s.getAttribute('r') ?? '') ?? 0;
                  if (repeat < 0 && effectiveDuration > 0) {
                    final totalTicks = (effectiveDuration * timescale).round();
                    final remainingTicks = totalTicks - currentTime;
                    repeat = remainingTicks > dAttr
                        ? ((remainingTicks / dAttr).ceil() - 1)
                        : 0;
                  }
                  if (repeat < 0) repeat = 0;
                  // Guard against malformed huge repeat counts
                  if (repeat > 10000) repeat = 10000;

                  for (var r = 0; r <= repeat; r++) {
                    final expanded = _expandTemplate(
                      mediaTpl,
                      repId: repId,
                      bandwidth: bandwidth,
                      number: segNum,
                      time: currentTime,
                    );
                    segmentUrls.add(repBaseUri.resolve(expanded).toString());
                    currentTime += dAttr;
                    segNum++;
                  }
                }
              } else if (segDuration != null &&
                  segDuration > 0 &&
                  effectiveDuration > 0) {
                final segDurSec = segDuration / timescale;
                var count = (effectiveDuration / segDurSec).ceil();
                if (count < 1) count = 1;
                if (count > 10000) count = 10000;

                for (var i = 0; i < count; i++) {
                  final segNum = startNumber + i;
                  final expanded = _expandTemplate(
                    mediaTpl,
                    repId: repId,
                    bandwidth: bandwidth,
                    number: segNum,
                    time: i * segDuration,
                  );
                  segmentUrls.add(repBaseUri.resolve(expanded).toString());
                }
              }
            }
          } else if (repList != null || adaptList != null) {
            // Mode 3: SegmentList
            final listEl = repList ?? adaptList!;
            final initEl = _firstChild(listEl, 'Initialization');
            final initSrc = initEl?.getAttribute('sourceURL');
            if (initSrc != null && initSrc.isNotEmpty) {
              initUrl = repBaseUri.resolve(initSrc).toString();
            }
            for (final segEl in listEl.childElements.where(
              (e) => e.localName == 'SegmentURL',
            )) {
              final media = segEl.getAttribute('media');
              if (media != null && media.isNotEmpty) {
                segmentUrls.add(repBaseUri.resolve(media).toString());
              }
            }
          } else {
            // Mode 4: Single-file BaseURL (On-Demand profile)
            if (repBaseUri.toString() != manifestUrl) {
              segmentUrls.add(repBaseUri.toString());
            }
          }

          if (segmentUrls.isEmpty) continue;

          final parsedRep = DashRepresentation(
            id: repId,
            isVideo: isVideo,
            mimeType: mimeType,
            codecs: codecs,
            bandwidth: bandwidth,
            width: width,
            height: height,
            language: adaptLang,
            initSegmentUrl: initUrl,
            segmentUrls: segmentUrls,
          );

          if (isVideo) {
            videoReps.add(parsedRep);
          } else {
            audioReps.add(parsedRep);
          }
        }
      }
    }

    videoReps.sort((a, b) {
      final heightCmp = (b.height ?? 0).compareTo(a.height ?? 0);
      if (heightCmp != 0) return heightCmp;
      return (b.bandwidth ?? 0).compareTo(a.bandwidth ?? 0);
    });

    audioReps.sort(
      (a, b) => (b.bandwidth ?? 0).compareTo(a.bandwidth ?? 0),
    );

    return DashParseResult(
      videoRepresentations: videoReps,
      audioRepresentations: audioReps,
      durationSeconds: mpdDuration,
      isDrmProtected: isDrmProtected,
    );
  }
}
