import 'package:flutter/material.dart';
import 'package:flutter_file_dialog/flutter_file_dialog.dart';
import 'package:gal/gal.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import '../models/download_item.dart';
import '../services/download_service.dart';
import '../utils/app_toast.dart';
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

  String _buildExportFileName(DownloadItem item, String filePath) {
    final ext = p.extension(filePath);
    final sanitized = item.title
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (sanitized.isEmpty) {
      return p.basename(filePath);
    }
    if (ext.isNotEmpty && !sanitized.toLowerCase().endsWith(ext.toLowerCase())) {
      return '$sanitized$ext';
    }
    return sanitized;
  }

  Future<void> _exportToFiles(BuildContext context, DownloadItem item) async {
    final filePath = item.filePath;
    if (filePath == null) return;
    final messenger = ScaffoldMessenger.of(context);

    try {
      final fileName = _buildExportFileName(item, filePath);
      final savedPath = await FlutterFileDialog.saveFile(
        params: SaveFileDialogParams(
          sourceFilePath: filePath,
          fileName: fileName,
        ),
      );
      if (savedPath != null) {
        showAppToastWithMessenger(
          messenger,
          content: const Text('File copy exported to Files.'),
        );
      }
    } catch (e) {
      showAppToastWithMessenger(
        messenger,
        content: Text('Failed to export to Files: $e'),
      );
    }
  }

  Future<void> _exportToGallery(BuildContext context, DownloadItem item) async {
    final filePath = item.filePath;
    if (filePath == null) return;
    final messenger = ScaffoldMessenger.of(context);

    try {
      await Gal.putVideo(filePath, album: 'ARJ Video Downloader');
      showAppToastWithMessenger(
        messenger,
        content: const Text('Video copy exported to Photos.'),
      );
    } on GalException catch (e) {
      showAppToastWithMessenger(
        messenger,
        content: Text('Failed to export to Photos: ${e.type.message}'),
      );
    } catch (e) {
      showAppToastWithMessenger(
        messenger,
        content: Text('Failed to export to Photos: $e'),
      );
    }
  }

  Future<void> _showRenameDialog(
    BuildContext context,
    DownloadItem item,
  ) async {
    final controller = TextEditingController(text: item.title);
    final newTitle = await showDialog<String>(
      context: context,
      builder: (dialogCtx) {
        return AlertDialog(
          title: const Text('Rename Video'),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: const InputDecoration(
              hintText: 'Enter new title',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.of(dialogCtx).pop(controller.text.trim()),
              child: const Text('Save'),
            ),
          ],
        );
      },
    );
    controller.dispose();

    if (newTitle != null && newTitle.isNotEmpty) {
      await downloadService.renameDownload(item.id, newTitle);
    }
  }

  bool _isVideoFile(DownloadItem item) {
    final ext = item.filePath?.split('.').last.toLowerCase() ?? '';
    return ext == 'mp4' ||
        ext == 'm4v' ||
        ext == 'mov' ||
        ext == 'webm' ||
        ext == 'ts' ||
        ext == 'mkv';
  }

  Future<void> _openItem(BuildContext context, DownloadItem item) async {
    if (item.filePath == null) return;
    if (_isVideoFile(item)) {
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => VideoPlayerScreen(
            title: item.title,
            filePath: item.filePath!,
          ),
        ),
      );
    } else {
      await Share.shareXFiles([XFile(item.filePath!)]);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.lock_outline, size: 20),
            SizedBox(width: 8),
            Text('Private Vault'),
          ],
        ),
      ),
      body: ListenableBuilder(
        listenable: downloadService,
        builder: (context, _) {
          final videos = downloadService.completedDownloads;
          final totalSize = _formatBytes(downloadService.totalVaultBytes);

          return Column(
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: Row(
                  children: [
                    Icon(
                      Icons.shield_outlined,
                      size: 18,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Private in-app storage (hidden from Files & Photos) • ${videos.length} ${videos.length == 1 ? 'item' : 'items'} ($totalSize)',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: videos.isEmpty
                    ? const Center(
                        child: Padding(
                          padding: EdgeInsets.all(24),
                          child: Text(
                            'No private videos yet.\nDownloaded videos are stored privately here and remain hidden from Apple Files and Photos.',
                            textAlign: TextAlign.center,
                          ),
                        ),
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.all(12),
                        itemCount: videos.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 8),
                        itemBuilder: (context, index) {
                          final item = videos[index];
                          final isVideo = _isVideoFile(item);
                          final extLabel =
                              item.filePath?.split('.').last.toUpperCase() ??
                                  item.format.name.toUpperCase();

                          return Card(
                            child: ListTile(
                              leading: CircleAvatar(
                                child: Icon(
                                  isVideo
                                      ? Icons.play_arrow
                                      : Icons.insert_drive_file_outlined,
                                ),
                              ),
                              title: Text(
                                item.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                '$extLabel • ${_formatBytes(item.totalBytes)}',
                              ),
                              onTap: () => _openItem(context, item),
                              trailing: PopupMenuButton<String>(
                                onSelected: (value) async {
                                  if (value == 'play') {
                                    await _openItem(context, item);
                                  } else if (value == 'rename') {
                                    await _showRenameDialog(context, item);
                                  } else if (value == 'export_gallery') {
                                    await _exportToGallery(context, item);
                                  } else if (value == 'export_files') {
                                    await _exportToFiles(context, item);
                                  } else if (value == 'share' &&
                                      item.filePath != null) {
                                    await Share.shareXFiles(
                                      [XFile(item.filePath!)],
                                    );
                                  } else if (value == 'delete') {
                                    await downloadService
                                        .deleteDownload(item.id);
                                  }
                                },
                                itemBuilder: (_) => [
                                  PopupMenuItem(
                                    value: 'play',
                                    child: Text(
                                      isVideo ? 'Play in App' : 'Open / Share',
                                    ),
                                  ),
                                  const PopupMenuItem(
                                    value: 'rename',
                                    child: Text('Rename'),
                                  ),
                                  const PopupMenuDivider(),
                                  if (isVideo)
                                    const PopupMenuItem(
                                      value: 'export_gallery',
                                      child: Text('Export Copy to Photos'),
                                    ),
                                  const PopupMenuItem(
                                    value: 'export_files',
                                    child: Text('Export Copy to Files'),
                                  ),
                                  const PopupMenuItem(
                                    value: 'share',
                                    child: Text('Share Copy'),
                                  ),
                                  const PopupMenuDivider(),
                                  const PopupMenuItem(
                                    value: 'delete',
                                    child: Text('Delete'),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          );
        },
      ),
    );
  }
}
