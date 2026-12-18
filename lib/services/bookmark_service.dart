import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/bookmark_item.dart';

class BookmarkService extends ChangeNotifier {
  static const String _storageKey = 'arj_bookmarks_v1';

  final List<BookmarkItem> _bookmarks = [];

  List<BookmarkItem> get bookmarks => List.unmodifiable(_bookmarks);

  static String normalizeUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.endsWith('/') && trimmed.length > 8) {
      return trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  bool isBookmarked(String url) {
    final target = normalizeUrl(url);
    if (target.isEmpty) return false;
    return _bookmarks.any((b) => normalizeUrl(b.url) == target);
  }

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_storageKey);
    if (raw == null || raw.isEmpty) return;

    try {
      final decoded = jsonDecode(raw) as List<dynamic>;
      _bookmarks
        ..clear()
        ..addAll(
          decoded
              .whereType<Map<String, dynamic>>()
              .map(BookmarkItem.fromJson)
              .where((b) => b.url.isNotEmpty),
        );
      notifyListeners();
    } catch (_) {
      // Ignore corrupt persisted bookmarks
    }
  }

  Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _storageKey,
      jsonEncode(_bookmarks.map((b) => b.toJson()).toList()),
    );
  }

  Future<void> addBookmark({
    required String url,
    String? title,
  }) async {
    final cleanedUrl = url.trim();
    if (cleanedUrl.isEmpty) return;

    final normalized = normalizeUrl(cleanedUrl);
    final existingIdx =
        _bookmarks.indexWhere((b) => normalizeUrl(b.url) == normalized);

    final effectiveTitle = (title != null && title.trim().isNotEmpty)
        ? title.trim()
        : (Uri.tryParse(cleanedUrl)?.host ?? cleanedUrl);

    if (existingIdx != -1) {
      _bookmarks[existingIdx] = _bookmarks[existingIdx].copyWith(
        title: effectiveTitle,
        url: cleanedUrl,
      );
    } else {
      _bookmarks.insert(
        0,
        BookmarkItem(
          id: '${DateTime.now().millisecondsSinceEpoch}_${_bookmarks.length}',
          title: effectiveTitle,
          url: cleanedUrl,
          createdAt: DateTime.now(),
        ),
      );
    }
    notifyListeners();
    await _persist();
  }

  Future<bool> toggleBookmark({
    required String url,
    String? title,
  }) async {
    final normalized = normalizeUrl(url);
    final existingIdx =
        _bookmarks.indexWhere((b) => normalizeUrl(b.url) == normalized);
    if (existingIdx != -1) {
      _bookmarks.removeAt(existingIdx);
      notifyListeners();
      await _persist();
      return false;
    }
    await addBookmark(url: url, title: title);
    return true;
  }

  Future<void> removeBookmark(String id) async {
    _bookmarks.removeWhere((b) => b.id == id);
    notifyListeners();
    await _persist();
  }

  Future<void> renameBookmark(String id, String newTitle) async {
    final cleaned = newTitle.trim();
    if (cleaned.isEmpty) return;
    final idx = _bookmarks.indexWhere((b) => b.id == id);
    if (idx == -1) return;
    _bookmarks[idx] = _bookmarks[idx].copyWith(title: cleaned);
    notifyListeners();
    await _persist();
  }
}
