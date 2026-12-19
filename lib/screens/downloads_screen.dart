import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/download_item.dart';
import '../services/download_service.dart';
import '../utils/app_toast.dart';

class DownloadsScreen extends StatelessWidget {
  final DownloadService downloadService;
  final ValueChanged<String>? onOpenWebsite;

  const DownloadsScreen({
    super.key,
    required this.downloadService,
    this.onOpenWebsite,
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

  String _formatSpeed(double bytesPerSec) {
    if (bytesPerSec <= 0) return '';
    if (bytesPerSec < 1024) return '${bytesPerSec.round()} B/s';
    if (bytesPerSec < 1024 * 1024) {
      return '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';
    }
    return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
  }

  String _formatEta(int? seconds) {
    if (seconds == null || seconds <= 0) return '';
    if (seconds < 60) return '~${seconds}s left';
    final mins = seconds ~/ 60;
    final remSec = seconds % 60;
    if (mins < 60) {
      return remSec > 0 ? '~${mins}m ${remSec}s left' : '~${mins}m left';
    }
    final hours = mins ~/ 60;
    final remMins = mins % 60;
    return '~${hours}h ${remMins}m left';
  }

  String _buildFallbackLog(DownloadItem item) {
    if (item.errorLog != null && item.errorLog!.trim().isNotEmpty) {
      return item.errorLog!;
    }
    return [
      '=== ARJ Video Downloader Error Log ===',
      'Title: ${item.title}',
      'Format: ${item.format.name}',
      'URL: ${item.url}',
      if (item.pageUrl != null) 'Website: ${item.pageUrl}',
      'Status: ${item.status.name}',
      'Error: ${item.errorMessage ?? 'Unknown error'}',
    ].join('\n');
  }

  Future<void> _copyErrorLog(BuildContext context, DownloadItem item) async {
    final logText = _buildFallbackLog(item);
    final messenger = ScaffoldMessenger.of(context);
    await Clipboard.setData(ClipboardData(text: logText));
    showAppToastWithMessenger(
      messenger,
      content: const Text('Error log copied to clipboard'),
    );
  }

  void _showErrorLogDialog(BuildContext context, DownloadItem item) {
    final logText = _buildFallbackLog(item);
    showDialog<void>(
      context: context,
      builder: (dialogCtx) {
        return AlertDialog(
          title: const Text('Error Log'),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: SelectableText(
                logText,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11,
                ),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(),
              child: const Text('Close'),
            ),
            FilledButton.icon(
              onPressed: () async {
                Navigator.of(dialogCtx).pop();
                await _copyErrorLog(context, item);
              },
              icon: const Icon(Icons.copy, size: 16),
              label: const Text('Copy Log'),
            ),
          ],
        );
      },
    );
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
                  'No active downloads yet.\nOpen the Browser tab and play a video to start detecting streams.',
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
                  subtitle = 'Queued...';
                  break;
                case DownloadStatus.downloading:
                  final speedStr = _formatSpeed(item.bytesPerSecond);
                  final etaStr = _formatEta(item.etaSeconds);
                  final parts = <String>[
                    if (item.totalSegments > 0 || item.totalBytes > 0)
                      '$percent%'
                    else
                      'Downloading...',
                    if (speedStr.isNotEmpty) speedStr,
                    if (etaStr.isNotEmpty) etaStr,
                    if (item.totalSegments > 0)
                      '${item.completedSegments}/${item.totalSegments} seg (${_formatBytes(item.receivedBytes)})'
                    else if (item.totalBytes > 0)
                      '${_formatBytes(item.receivedBytes)} / ${_formatBytes(item.totalBytes)}'
                    else
                      _formatBytes(item.receivedBytes),
                  ];
                  subtitle = parts.join(' • ');
                  break;
                case DownloadStatus.paused:
                  if (item.totalSegments > 0) {
                    subtitle =
                        'Paused • $percent% (${item.completedSegments}/${item.totalSegments} segments)';
                  } else if (item.totalBytes > 0) {
                    subtitle =
                        'Paused • $percent% (${_formatBytes(item.receivedBytes)} / ${_formatBytes(item.totalBytes)})';
                  } else {
                    subtitle = 'Paused • Tap Resume to continue';
                  }
                  break;
                case DownloadStatus.muxing:
                  subtitle = 'Merging video & audio into MP4...';
                  break;
                case DownloadStatus.failed:
                  subtitle = item.errorMessage ?? 'Download failed.';
                  break;
                case DownloadStatus.cancelled:
                  subtitle = 'Cancelled.';
                  break;
                case DownloadStatus.completed:
                  subtitle = 'Completed';
                  break;
              }

              final canOpenSite = item.pageUrl != null &&
                  item.pageUrl!.trim().isNotEmpty &&
                  onOpenWebsite != null;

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
                          if (item.canPause)
                            IconButton(
                              icon: const Icon(Icons.pause),
                              tooltip: 'Pause',
                              onPressed: () =>
                                  downloadService.pauseDownload(item.id),
                            ),
                          if (item.isInProgress)
                            IconButton(
                              icon: const Icon(Icons.close),
                              tooltip: 'Cancel',
                              onPressed: () =>
                                  downloadService.cancelDownload(item.id),
                            )
                          else ...[
                            if (downloadService.canRetry(item.id))
                              IconButton(
                                icon: Icon(
                                  (item.status == DownloadStatus.paused ||
                                          item.completedSegments > 0)
                                      ? Icons.play_arrow
                                      : Icons.refresh,
                                ),
                                tooltip: (item.status ==
                                            DownloadStatus.paused ||
                                        item.completedSegments > 0)
                                    ? 'Resume Download'
                                    : 'Retry',
                                onPressed: () =>
                                    downloadService.resumeDownload(item.id),
                              ),
                            IconButton(
                              icon: const Icon(Icons.delete_outline),
                              tooltip: 'Delete',
                              onPressed: () =>
                                  downloadService.deleteDownload(item.id),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 6),
                      if (item.isInProgress ||
                          item.status == DownloadStatus.paused)
                        LinearProgressIndicator(
                          value: item.status == DownloadStatus.muxing
                              ? null
                              : (item.progress > 0 ? item.progress : null),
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
                      if (item.status == DownloadStatus.failed) ...[
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            if (canOpenSite)
                              FilledButton.tonalIcon(
                                onPressed: () => onOpenWebsite!(item.pageUrl!),
                                icon: const Icon(Icons.public, size: 16),
                                label: const Text('Go to Website'),
                                style: FilledButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                ),
                              ),
                            OutlinedButton.icon(
                              onPressed: () => _copyErrorLog(context, item),
                              icon: const Icon(Icons.copy, size: 16),
                              label: const Text('Copy Error Log'),
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                            ),
                            TextButton.icon(
                              onPressed: () =>
                                  _showErrorLogDialog(context, item),
                              icon: const Icon(
                                Icons.article_outlined,
                                size: 16,
                              ),
                              label: const Text('View Log'),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                            ),
                          ],
                        ),
                      ],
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
