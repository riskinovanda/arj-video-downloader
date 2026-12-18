class BookmarkItem {
  final String id;
  final String title;
  final String url;
  final DateTime createdAt;

  const BookmarkItem({
    required this.id,
    required this.title,
    required this.url,
    required this.createdAt,
  });

  BookmarkItem copyWith({
    String? title,
    String? url,
  }) {
    return BookmarkItem(
      id: id,
      title: title ?? this.title,
      url: url ?? this.url,
      createdAt: createdAt,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'url': url,
        'createdAt': createdAt.toIso8601String(),
      };

  factory BookmarkItem.fromJson(Map<String, dynamic> json) {
    return BookmarkItem(
      id: json['id'] as String? ?? '',
      title: json['title'] as String? ?? '',
      url: json['url'] as String? ?? '',
      createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ??
          DateTime.now(),
    );
  }
}
