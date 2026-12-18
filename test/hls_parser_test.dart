import 'package:arj_video_downloader/services/hls_parser.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('parses master HLS playlist with separate audio tracks', () {
    const master = '''
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac-audio",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="audio/en.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac-audio",NAME="Indonesian",LANGUAGE="id",DEFAULT=NO,URI="audio/id.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="aac-audio"
low/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2800000,RESOLUTION=1280x720,CODECS="avc1.64001f,mp4a.40.2",AUDIO="aac-audio"
hd/index.m3u8
''';

    final result = HlsParser.parse(master, 'https://example.com/video/master.m3u8');
    expect(result.isMaster, isTrue);
    expect(result.variants.length, 2);
    expect(result.audioTracks.length, 2);
    expect(result.variants.first.resolution, '1280x720');
    expect(result.variants.first.url, 'https://example.com/video/hd/index.m3u8');
    expect(
      result.variants.first.audioUrl,
      'https://example.com/video/audio/en.m3u8',
    );
    expect(result.variants.first.audioName, 'English');
  });

  test('parses AES-128 encrypted HLS playlist with key rotation and IV derivation', () {
    const media = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-MEDIA-SEQUENCE:10
#EXT-X-KEY:METHOD=AES-128,URI="keys/k1.key"
#EXTINF:6.0,
seg10.ts
#EXT-X-KEY:METHOD=AES-128,URI="keys/k2.key",IV=0x0000000000000000000000000000002A
#EXTINF:6.0,
seg11.ts
#EXT-X-ENDLIST
''';

    final result = HlsParser.parse(media, 'https://cdn.example.com/v/index.m3u8');
    expect(result.isMaster, isFalse);
    final pl = result.mediaPlaylist!;
    expect(pl.isDrmProtected, isFalse);
    expect(pl.isEncrypted, isTrue);
    expect(pl.hasUnsupportedEncryption, isFalse);
    expect(pl.mediaSequence, 10);
    expect(pl.segments.length, 2);

    expect(pl.segments[0].key?.isAes128, isTrue);
    expect(pl.segments[0].key?.uri, 'https://cdn.example.com/v/keys/k1.key');
    final derivedIv = HlsParser.buildAes128Iv(
      pl.segments[0].key?.ivHex,
      pl.segments[0].sequenceNumber,
    );
    expect(derivedIv.length, 16);
    expect(derivedIv.last, 10);

    final explicitIv = HlsParser.buildAes128Iv(
      pl.segments[1].key?.ivHex,
      pl.segments[1].sequenceNumber,
    );
    expect(explicitIv.length, 16);
    expect(explicitIv.last, 0x2A);
  });

  test('parses fMP4 init segment and byte-range HLS segments', () {
    const media = '''
#EXTM3U
#EXT-X-VERSION:7
#EXT-X-MAP:URI="main.mp4",BYTERANGE="720@0"
#EXTINF:4.0,
#EXT-X-BYTERANGE:1000@720
main.mp4
#EXTINF:4.0,
#EXT-X-BYTERANGE:2000
main.mp4
#EXT-X-ENDLIST
''';

    final result = HlsParser.parse(media, 'https://example.com/fmp4/list.m3u8');
    final pl = result.mediaPlaylist!;
    expect(pl.initSegmentUrl, 'https://example.com/fmp4/main.mp4');
    expect(pl.initByteRange?.rangeHeader, 'bytes=0-719');
    expect(pl.segments.length, 2);
    expect(pl.segments[0].byteRange?.rangeHeader, 'bytes=720-1719');
    expect(pl.segments[1].byteRange?.rangeHeader, 'bytes=1720-3719');
  });

  test('detects FairPlay/Sample-AES DRM playlist', () {
    const media = '''
#EXTM3U
#EXT-X-VERSION:5
#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://key",KEYFORMAT="com.apple.streamingkeydelivery"
#EXTINF:6.0,
seg1.ts
#EXT-X-ENDLIST
''';

    final result = HlsParser.parse(media, 'https://example.com/drm/index.m3u8');
    expect(result.mediaPlaylist!.isDrmProtected, isTrue);
  });

  test('strips UTF-8 BOM and rejects non-M3U8 HTML responses', () {
    const bomMedia = '\uFEFF#EXTM3U\n#EXTINF:5.0,\nseg1.ts\n';
    final parsed = HlsParser.parse(bomMedia, 'https://example.com/bom.m3u8');
    expect(parsed.mediaPlaylist!.segments.length, 1);

    expect(
      () => HlsParser.parse('<html><body>403 Forbidden</body></html>', 'https://example.com/bad.m3u8'),
      throwsFormatException,
    );
  });
}
