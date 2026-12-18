class HistoryItem {
  final String id;
  final String title;
  final String url;
  final DateTime visitedAt;

  const HistoryItem({
    required this.id,
    required this.title,
    required this.url,
    required this.visitedAt,
  });

  HistoryItem copyWith({
    String? title,
    String? url,
    DateTime? visitedAt,
  }) {
    return HistoryItem(
      id: id,
      title: title ?? this.title,
      url: url ?? this.url,
      visitedAt: visitedAt ?? this.visitedAt,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'url': url,
        'visitedAt': visitedAt.toIso8601String(),
      };

  factory HistoryItem.fromJson(Map<String, dynamic> json) {
    return HistoryItem(
      id: json['id'] as String? ?? '',
      title: json['title'] as String? ?? '',
      url: json['url'] as String? ?? '',
      visitedAt: DateTime.tryParse(json['visitedAt'] as String? ?? '') ??
          DateTime.now(),
    );
  }
}
