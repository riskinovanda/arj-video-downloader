import 'package:flutter/material.dart';

import '../models/download_item.dart';
import '../services/download_service.dart';

class DownloadsScreen extends StatelessWidget {
  final DownloadService downloadService;

  const DownloadsScreen({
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
        title: const Text('Downloads'),
      ),
      body: ListenableBuilder(
        listenable: downloadService,
        builder: (context, _) {
          final items = downloadService.activeDownloads;
          if (items.isEmpty) {
            return const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  'Belum ada unduhan aktif.\nBuka tab Browser dan putar video untuk mulai mendeteksi.',
                  textAlign: TextAlign.center,
                ),
              ),
            );
          }

          return ListView.separated(
            padding: const EdgeInsets.all(12),
            itemCount: items.length,
            separatorBuilder: (_, __) => const SizedBox(height: 8),
            itemBuilder: (context, index) {
              final item = items[index];
              final percent = (item.progress * 100).round();

              String subtitle;
              switch (item.status) {
                case DownloadStatus.queued:
                  subtitle = 'Menunggu antrian...';
                  break;
                case DownloadStatus.downloading:
                  if (item.totalSegments > 0) {
                    subtitle =
                        '$percent% • Segmen ${item.completedSegments}/${item.totalSegments} (${_formatBytes(item.receivedBytes)})';
                  } else if (item.totalBytes > 0) {
                    subtitle =
                        '$percent% • ${_formatBytes(item.receivedBytes)} / ${_formatBytes(item.totalBytes)}';
                  } else {
                    subtitle = 'Mengunduh... ${_formatBytes(item.receivedBytes)}';
                  }
                  break;
                case DownloadStatus.failed:
                  subtitle = item.errorMessage ?? 'Unduhan gagal.';
                  break;
                case DownloadStatus.cancelled:
                  subtitle = 'Dibatalkan.';
                  break;
                case DownloadStatus.completed:
                  subtitle = 'Selesai';
                  break;
              }

              return Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              item.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                          ),
                          if (item.status == DownloadStatus.downloading ||
                              item.status == DownloadStatus.queued)
                            IconButton(
                              icon: const Icon(Icons.close),
                              tooltip: 'Batalkan',
                              onPressed: () =>
                                  downloadService.cancelDownload(item.id),
                            )
                          else
                            IconButton(
                              icon: const Icon(Icons.delete_outline),
                              tooltip: 'Hapus',
                              onPressed: () =>
                                  downloadService.deleteDownload(item.id),
                            ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      if (item.status == DownloadStatus.downloading ||
                          item.status == DownloadStatus.queued)
                        LinearProgressIndicator(
                          value: item.progress > 0 ? item.progress : null,
                        ),
                      const SizedBox(height: 6),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: 12,
                          color: item.status == DownloadStatus.failed
                              ? Theme.of(context).colorScheme.error
                              : Theme.of(context).textTheme.bodySmall?.color,
                        ),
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
