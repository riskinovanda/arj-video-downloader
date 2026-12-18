import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../services/download_service.dart';
import 'video_player_screen.dart';

class LibraryScreen extends StatelessWidget {
  final DownloadService downloadService;

  const LibraryScreen({
    super.key,
    required this.downloadService,
  });

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB'];
    var value = bytes.toDouble();
    var unitIdx = 0;
    while (value >= 1024 && unitIdx < units.length - 1) {
      value /= 1024;
      unitIdx++;
    }
    return '${value.toStringAsFixed(1)} ${units[unitIdx]}';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Library'),
      ),
      body: ListenableBuilder(
        listenable: downloadService,
        builder: (context, _) {
          final videos = downloadService.completedDownloads;
          if (videos.isEmpty) {
            return const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  'Belum ada video tersimpan.\nVideo yang selesai diunduh akan muncul di sini.',
                  textAlign: TextAlign.center,
                ),
              ),
            );
          }

          return ListView.separated(
            padding: const EdgeInsets.all(12),
            itemCount: videos.length,
            separatorBuilder: (_, __) => const SizedBox(height: 8),
            itemBuilder: (context, index) {
              final item = videos[index];
              return Card(
                child: ListTile(
                  leading: const CircleAvatar(
                    child: Icon(Icons.play_arrow),
                  ),
                  title: Text(
                    item.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    '${item.format.name.toUpperCase()} • ${_formatBytes(item.totalBytes)}',
                  ),
                  onTap: item.filePath == null
                      ? null
                      : () {
                          Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => VideoPlayerScreen(
                                title: item.title,
                                filePath: item.filePath!,
                              ),
                            ),
                          );
                        },
                  trailing: PopupMenuButton<String>(
                    onSelected: (value) async {
                      if (value == 'share' && item.filePath != null) {
                        await Share.shareXFiles(
                          [XFile(item.filePath!)],
                          text: item.title,
                        );
                      } else if (value == 'delete') {
                        await downloadService.deleteDownload(item.id);
                      }
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(
                        value: 'share',
                        child: Text('Simpan / Bagikan'),
                      ),
                      PopupMenuItem(
                        value: 'delete',
                        child: Text('Hapus'),
                      ),
                    ],
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}
