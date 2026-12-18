import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/history_item.dart';

class HistoryService extends ChangeNotifier {
  static const String _storageKey = 'arj_history_v1';
  static const int _maxEntries = 200;

  final List<HistoryItem> _items = [];

  List<HistoryItem> get items => List.unmodifiable(_items);

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_storageKey);
    if (raw == null || raw.isEmpty) return;

    try {
      final decoded = jsonDecode(raw) as List<dynamic>;
      _items
        ..clear()
        ..addAll(
          decoded
              .whereType<Map<String, dynamic>>()
              .map(HistoryItem.fromJson)
              .where((item) => item.url.isNotEmpty),
        );
      notifyListeners();
    } catch (_) {
      // Ignore corrupt persisted history
    }
  }

  Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _storageKey,
      jsonEncode(_items.map((e) => e.toJson()).toList()),
    );
  }

  Future<void> recordVisit({
    required String url,
    String? title,
  }) async {
    final cleanedUrl = url.trim();
    if (cleanedUrl.isEmpty) return;
    if (!cleanedUrl.startsWith('http://') &&
        !cleanedUrl.startsWith('https://')) {
      return;
    }

    final effectiveTitle = (title != null && title.trim().isNotEmpty)
        ? title.trim()
        : (Uri.tryParse(cleanedUrl)?.host ?? cleanedUrl);

    final now = DateTime.now();
    _items.removeWhere((e) => e.url == cleanedUrl);
    _items.insert(
      0,
      HistoryItem(
        id: '${now.microsecondsSinceEpoch}_${_items.length}',
        title: effectiveTitle,
        url: cleanedUrl,
        visitedAt: now,
      ),
    );

    if (_items.length > _maxEntries) {
      _items.removeRange(_maxEntries, _items.length);
    }

    notifyListeners();
    await _persist();
  }

  Future<void> removeItem(String id) async {
    _items.removeWhere((e) => e.id == id);
    notifyListeners();
    await _persist();
  }

  Future<void> clearAll() async {
    if (_items.isEmpty) return;
    _items.clear();
    notifyListeners();
    await _persist();
  }
}
