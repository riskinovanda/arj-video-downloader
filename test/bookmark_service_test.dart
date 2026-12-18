import 'package:arj_video_downloader/services/bookmark_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('adds, toggles, renames, and persists bookmarks', () async {
    final service = BookmarkService();
    await service.init();

    expect(service.bookmarks, isEmpty);

    final added = await service.toggleBookmark(
      url: 'https://example.com/watch/',
      title: 'Example Watch',
    );
    expect(added, isTrue);
    expect(service.bookmarks.length, 1);
    expect(service.isBookmarked('https://example.com/watch'), isTrue);

    final id = service.bookmarks.first.id;
    await service.renameBookmark(id, 'Favorite Video Site');
    expect(service.bookmarks.first.title, 'Favorite Video Site');

    // Reload from persisted SharedPreferences
    final reloaded = BookmarkService();
    await reloaded.init();
    expect(reloaded.bookmarks.length, 1);
    expect(reloaded.bookmarks.first.title, 'Favorite Video Site');

    // Toggle again removes it
    final removedState = await reloaded.toggleBookmark(
      url: 'https://example.com/watch',
    );
    expect(removedState, isFalse);
    expect(reloaded.bookmarks, isEmpty);
  });
}
