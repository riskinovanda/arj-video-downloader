import 'package:arj_video_downloader/services/hls_parser.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('parses master HLS playlist and sorts variants by bandwidth', () {
    const master = '''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360
low/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2800000,RESOLUTION=1280x720
hd/index.m3u8
''';

    final result = HlsParser.parse(master, 'https://example.com/video/master.m3u8');
    expect(result.isMaster, isTrue);
    expect(result.variants.length, 2);
    expect(result.variants.first.resolution, '1280x720');
    expect(result.variants.first.url, 'https://example.com/video/hd/index.m3u8');
  });

  test('parses media HLS playlist segments and detects DRM', () {
    const media = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://key",KEYFORMAT="com.apple.streamingkeydelivery"
#EXTINF:6.0,
seg1.ts
#EXTINF:6.0,
seg2.ts
#EXT-X-ENDLIST
''';

    final result = HlsParser.parse(media, 'https://example.com/video/hd/index.m3u8');
    expect(result.isMaster, isFalse);
    expect(result.mediaPlaylist, isNotNull);
    expect(result.mediaPlaylist!.isDrmProtected, isTrue);
    expect(result.mediaPlaylist!.segmentUrls.length, 2);
    expect(result.mediaPlaylist!.segmentUrls.first, 'https://example.com/video/hd/seg1.ts');
  });
}
