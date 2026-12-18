import 'package:arj_video_downloader/services/dash_parser.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('parses ISO-8601 durations accurately', () {
    expect(DashParser.parseIsoDuration('PT1M30.5S'), 90.5);
    expect(DashParser.parseIsoDuration('PT2H0M10S'), 7210.0);
    expect(DashParser.parseIsoDuration('PT45S'), 45.0);
  });

  test('parses SegmentTemplate + SegmentTimeline with separate video and audio', () {
    const mpd = '''
<?xml version="1.0" encoding="UTF-8"?>
<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" mediaPresentationDuration="PT12S">
  <Period>
    <AdaptationSet mimeType="video/mp4" contentType="video">
      <SegmentTemplate timescale="1000" initialization="init-\$RepresentationID\$.m4s" media="chunk-\$RepresentationID\$-\$Time\$.m4s">
        <SegmentTimeline>
          <S t="0" d="4000" r="2"/>
        </SegmentTimeline>
      </SegmentTemplate>
      <Representation id="360p" bandwidth="800000" width="640" height="360"/>
      <Representation id="1080p" bandwidth="4500000" width="1920" height="1080"/>
    </AdaptationSet>
    <AdaptationSet mimeType="audio/mp4" contentType="audio" lang="en">
      <SegmentTemplate timescale="1000" startNumber="1" duration="4000" initialization="audio-init.m4s" media="audio-\$Number%03d\$.m4s"/>
      <Representation id="a1" bandwidth="128000"/>
    </AdaptationSet>
  </Period>
</MPD>
''';

    final result = DashParser.parse(mpd, 'https://cdn.example.com/dash/manifest.mpd');
    expect(result.isDrmProtected, isFalse);
    expect(result.videoRepresentations.length, 2);
    expect(result.videoRepresentations.first.id, '1080p');
    expect(
      result.videoRepresentations.first.initSegmentUrl,
      'https://cdn.example.com/dash/init-1080p.m4s',
    );
    expect(result.videoRepresentations.first.segmentUrls, [
      'https://cdn.example.com/dash/chunk-1080p-0.m4s',
      'https://cdn.example.com/dash/chunk-1080p-4000.m4s',
      'https://cdn.example.com/dash/chunk-1080p-8000.m4s',
    ]);

    expect(result.audioRepresentations.length, 1);
    expect(result.bestAudio!.segmentUrls, [
      'https://cdn.example.com/dash/audio-001.m4s',
      'https://cdn.example.com/dash/audio-002.m4s',
      'https://cdn.example.com/dash/audio-003.m4s',
    ]);
  });

  test('detects Widevine DRM ContentProtection in MPD', () {
    const drmMpd = '''
<MPD mediaPresentationDuration="PT10S">
  <Period>
    <AdaptationSet mimeType="video/mp4">
      <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"/>
      <Representation id="v1" bandwidth="1000000">
        <SegmentList>
          <SegmentURL media="seg1.m4s"/>
        </SegmentList>
      </Representation>
    </AdaptationSet>
  </Period>
</MPD>
''';

    final result = DashParser.parse(drmMpd, 'https://example.com/drm.mpd');
    expect(result.isDrmProtected, isTrue);
  });
}
