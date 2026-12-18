import 'package:arj_video_downloader/services/history_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('records, deduplicates, persists, and clears browsing history', () async {
    final service = HistoryService();
    await service.init();

    await service.recordVisit(
      url: 'https://example.com/page1',
      title: 'Page 1',
    );
    await service.recordVisit(
      url: 'https://example.com/page2',
      title: 'Page 2',
    );
    // Re-visiting page1 moves it to the top without creating duplicates
    await service.recordVisit(
      url: 'https://example.com/page1',
      title: 'Page 1 Updated',
    );

    expect(service.items.length, 2);
    expect(service.items.first.url, 'https://example.com/page1');
    expect(service.items.first.title, 'Page 1 Updated');

    // Ignores non-http URLs
    await service.recordVisit(url: 'about:blank', title: 'Blank');
    expect(service.items.length, 2);

    // Persists across restarts
    final reloaded = HistoryService();
    await reloaded.init();
    expect(reloaded.items.length, 2);
    expect(reloaded.items.first.title, 'Page 1 Updated');

    await reloaded.clearAll();
    expect(reloaded.items, isEmpty);
  });
}
