class VaultFolder {
  final String id;
  final String name;
  final DateTime createdAt;

  const VaultFolder({
    required this.id,
    required this.name,
    required this.createdAt,
  });

  VaultFolder copyWith({
    String? name,
  }) {
    return VaultFolder(
      id: id,
      name: name ?? this.name,
      createdAt: createdAt,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'createdAt': createdAt.toIso8601String(),
      };

  factory VaultFolder.fromJson(Map<String, dynamic> json) {
    return VaultFolder(
      id: json['id'] as String,
      name: json['name'] as String? ?? 'Folder',
      createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ??
          DateTime.now(),
    );
  }
}
