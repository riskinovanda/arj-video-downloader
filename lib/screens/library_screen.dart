import 'package:flutter/material.dart';
import 'package:flutter_file_dialog/flutter_file_dialog.dart';
import 'package:gal/gal.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import '../models/download_item.dart';
import '../models/vault_folder.dart';
import '../services/download_service.dart';
import '../utils/app_toast.dart';
import 'video_player_screen.dart';

class LibraryScreen extends StatefulWidget {
  final DownloadService downloadService;

  const LibraryScreen({
    super.key,
    required this.downloadService,
  });

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  String? _currentFolderId;
  final Set<String> _selectedIds = <String>{};

  bool get _isSelectionMode => _selectedIds.isNotEmpty;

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

  Future<void> _exportToFiles(DownloadItem item) async {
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

  Future<void> _exportToGallery(DownloadItem item) async {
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

  Future<void> _showRenameItemDialog(DownloadItem item) async {
    final controller = TextEditingController(text: item.title);
    final newTitle = await showDialog<String>(
      context: context,
      builder: (dialogCtx) {
        return AlertDialog(
          title: const Text('Rename File'),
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
      await widget.downloadService.renameDownload(item.id, newTitle);
    }
  }

  Future<VaultFolder?> _showCreateFolderDialog() async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (dialogCtx) {
        return AlertDialog(
          title: const Text('New Folder'),
          content: TextField(
            controller: controller,
            autofocus: true,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(
              hintText: 'Folder name',
            ),
            onSubmitted: (val) => Navigator.of(dialogCtx).pop(val.trim()),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.of(dialogCtx).pop(controller.text.trim()),
              child: const Text('Create'),
            ),
          ],
        );
      },
    );
    controller.dispose();

    if (name == null || name.isEmpty) return null;
    final folder = await widget.downloadService.createFolder(name);
    if (folder != null && mounted) {
      showAppToast(
        context,
        content: Text('Folder "${folder.name}" created'),
      );
    }
    return folder;
  }

  Future<void> _showRenameFolderDialog(VaultFolder folder) async {
    final controller = TextEditingController(text: folder.name);
    final newName = await showDialog<String>(
      context: context,
      builder: (dialogCtx) {
        return AlertDialog(
          title: const Text('Rename Folder'),
          content: TextField(
            controller: controller,
            autofocus: true,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(
              hintText: 'Enter folder name',
            ),
            onSubmitted: (val) => Navigator.of(dialogCtx).pop(val.trim()),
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

    if (newName != null && newName.isNotEmpty) {
      await widget.downloadService.renameFolder(folder.id, newName);
    }
  }

  Future<void> _confirmDeleteFolder(VaultFolder folder) async {
    final count = widget.downloadService.itemCountInFolder(folder.id);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) {
        return AlertDialog(
          title: const Text('Delete Folder'),
          content: Text(
            count > 0
                ? 'Delete "${folder.name}"? All $count ${count == 1 ? 'file' : 'files'} inside will be moved back to Private Vault (Root).'
                : 'Delete empty folder "${folder.name}"?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogCtx).pop(true),
              child: const Text('Delete'),
            ),
          ],
        );
      },
    );

    if (confirmed != true) return;
    if (_currentFolderId == folder.id) {
      setState(() {
        _currentFolderId = null;
        _selectedIds.clear();
      });
    }
    await widget.downloadService.deleteFolder(folder.id);
    if (!mounted) return;
    showAppToast(
      context,
      content: Text('Folder "${folder.name}" deleted'),
    );
  }

  Future<void> _showMoveToFolderSheet({
    required List<String> itemIds,
    String? currentFolderId,
  }) async {
    if (itemIds.isEmpty) return;
    final folders = widget.downloadService.folders;
    final count = itemIds.length;

    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetCtx) {
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(sheetCtx).size.height * 0.65,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                  child: Text(
                    count == 1
                        ? 'Move File to Folder'
                        : 'Move $count Files to Folder',
                    style: Theme.of(sheetCtx).textTheme.titleMedium,
                  ),
                ),
                const Divider(height: 1),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      ListTile(
                        leading: const Icon(Icons.lock_outline),
                        title: const Text('Private Vault (Root)'),
                        trailing: currentFolderId == null
                            ? const Icon(Icons.check, size: 20)
                            : null,
                        onTap: () async {
                          Navigator.of(sheetCtx).pop();
                          await widget.downloadService
                              .moveItemsToFolder(itemIds, null);
                          if (!mounted) return;
                          setState(() => _selectedIds.clear());
                          showAppToast(
                            context,
                            content: Text(
                              count == 1
                                  ? 'Moved to Private Vault (Root)'
                                  : 'Moved $count files to Private Vault (Root)',
                            ),
                          );
                        },
                      ),
                      for (final folder in folders)
                        ListTile(
                          leading: Icon(
                            Icons.folder,
                            color: Theme.of(sheetCtx).colorScheme.primary,
                          ),
                          title: Text(folder.name),
                          subtitle: Text(
                            '${widget.downloadService.itemCountInFolder(folder.id)} items',
                          ),
                          trailing: currentFolderId == folder.id
                              ? const Icon(Icons.check, size: 20)
                              : null,
                          onTap: () async {
                            Navigator.of(sheetCtx).pop();
                            await widget.downloadService
                                .moveItemsToFolder(itemIds, folder.id);
                            if (!mounted) return;
                            setState(() => _selectedIds.clear());
                            showAppToast(
                              context,
                              content: Text(
                                count == 1
                                    ? 'Moved to "${folder.name}"'
                                    : 'Moved $count files to "${folder.name}"',
                              ),
                            );
                          },
                        ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.create_new_folder_outlined),
                        title: const Text('New Folder & Move Here'),
                        onTap: () async {
                          Navigator.of(sheetCtx).pop();
                          final created = await _showCreateFolderDialog();
                          if (created == null || !mounted) return;
                          await widget.downloadService
                              .moveItemsToFolder(itemIds, created.id);
                          if (!mounted) return;
                          setState(() => _selectedIds.clear());
                          showAppToast(
                            context,
                            content: Text(
                              count == 1
                                  ? 'Moved to "${created.name}"'
                                  : 'Moved $count files to "${created.name}"',
                            ),
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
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

  Future<void> _openItem(DownloadItem item) async {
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

  void _toggleSelection(String itemId) {
    setState(() {
      if (_selectedIds.contains(itemId)) {
        _selectedIds.remove(itemId);
      } else {
        _selectedIds.add(itemId);
      }
    });
  }

  Widget _buildFolderCard(BuildContext context, VaultFolder folder) {
    final count = widget.downloadService.itemCountInFolder(folder.id);
    final bytes = widget.downloadService.bytesInFolder(folder.id);
    return Card(
      child: ListTile(
        leading: CircleAvatar(
          backgroundColor: Theme.of(context).colorScheme.primaryContainer,
          child: Icon(
            Icons.folder,
            color: Theme.of(context).colorScheme.onPrimaryContainer,
          ),
        ),
        title: Text(
          folder.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(
          '$count ${count == 1 ? 'item' : 'items'} • ${_formatBytes(bytes)}',
        ),
        onTap: () {
          setState(() {
            _currentFolderId = folder.id;
            _selectedIds.clear();
          });
        },
        trailing: PopupMenuButton<String>(
          onSelected: (value) async {
            if (value == 'open') {
              setState(() {
                _currentFolderId = folder.id;
                _selectedIds.clear();
              });
            } else if (value == 'rename') {
              await _showRenameFolderDialog(folder);
            } else if (value == 'delete') {
              await _confirmDeleteFolder(folder);
            }
          },
          itemBuilder: (_) => const [
            PopupMenuItem(value: 'open', child: Text('Open')),
            PopupMenuItem(value: 'rename', child: Text('Rename Folder')),
            PopupMenuDivider(),
            PopupMenuItem(value: 'delete', child: Text('Delete Folder')),
          ],
        ),
      ),
    );
  }

  Widget _buildFileCard(BuildContext context, DownloadItem item) {
    final isVideo = _isVideoFile(item);
    final isSelected = _selectedIds.contains(item.id);
    final extLabel = item.filePath?.split('.').last.toUpperCase() ??
        item.format.name.toUpperCase();

    return Card(
      color: isSelected
          ? Theme.of(context).colorScheme.secondaryContainer
          : null,
      child: ListTile(
        leading: _isSelectionMode
            ? Checkbox(
                value: isSelected,
                onChanged: (_) => _toggleSelection(item.id),
              )
            : CircleAvatar(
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
        subtitle: Text('$extLabel • ${_formatBytes(item.totalBytes)}'),
        onTap: () {
          if (_isSelectionMode) {
            _toggleSelection(item.id);
          } else {
            _openItem(item);
          }
        },
        onLongPress: () => _toggleSelection(item.id),
        trailing: _isSelectionMode
            ? null
            : PopupMenuButton<String>(
                onSelected: (value) async {
                  if (value == 'play') {
                    await _openItem(item);
                  } else if (value == 'move') {
                    await _showMoveToFolderSheet(
                      itemIds: [item.id],
                      currentFolderId: item.folderId,
                    );
                  } else if (value == 'rename') {
                    await _showRenameItemDialog(item);
                  } else if (value == 'export_gallery') {
                    await _exportToGallery(item);
                  } else if (value == 'export_files') {
                    await _exportToFiles(item);
                  } else if (value == 'share' && item.filePath != null) {
                    await Share.shareXFiles([XFile(item.filePath!)]);
                  } else if (value == 'delete') {
                    await widget.downloadService.deleteDownload(item.id);
                  }
                },
                itemBuilder: (_) => [
                  PopupMenuItem(
                    value: 'play',
                    child: Text(isVideo ? 'Play in App' : 'Open / Share'),
                  ),
                  const PopupMenuItem(
                    value: 'move',
                    child: Text('Move to Folder'),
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
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.downloadService,
      builder: (context, _) {
        final activeFolder = widget.downloadService.folderById(_currentFolderId);
        final effectiveFolderId = activeFolder?.id;
        final folders = effectiveFolderId == null
            ? widget.downloadService.folders
            : const <VaultFolder>[];
        final items =
            widget.downloadService.completedDownloadsInFolder(effectiveFolderId);

        final totalAllItems = widget.downloadService.completedDownloads.length;
        final totalAllSize = _formatBytes(widget.downloadService.totalVaultBytes);
        final folderBytes = effectiveFolderId != null
            ? _formatBytes(widget.downloadService.bytesInFolder(effectiveFolderId))
            : totalAllSize;

        final visibleItemIds = items.map((e) => e.id).toSet();
        _selectedIds.removeWhere((id) => !visibleItemIds.contains(id));

        return Scaffold(
          appBar: _isSelectionMode
              ? AppBar(
                  leading: IconButton(
                    icon: const Icon(Icons.close),
                    tooltip: 'Cancel Selection',
                    onPressed: () => setState(() => _selectedIds.clear()),
                  ),
                  title: Text('${_selectedIds.length} selected'),
                  actions: [
                    IconButton(
                      icon: const Icon(Icons.select_all),
                      tooltip: 'Select All',
                      onPressed: () {
                        setState(() {
                          if (_selectedIds.length == items.length) {
                            _selectedIds.clear();
                          } else {
                            _selectedIds
                              ..clear()
                              ..addAll(items.map((e) => e.id));
                          }
                        });
                      },
                    ),
                    IconButton(
                      icon: const Icon(Icons.drive_file_move_outlined),
                      tooltip: 'Move to Folder',
                      onPressed: () => _showMoveToFolderSheet(
                        itemIds: _selectedIds.toList(),
                        currentFolderId: effectiveFolderId,
                      ),
                    ),
                  ],
                )
              : AppBar(
                  leading: activeFolder != null
                      ? IconButton(
                          icon: const Icon(Icons.arrow_back),
                          tooltip: 'Back to Private Vault',
                          onPressed: () {
                            setState(() {
                              _currentFolderId = null;
                              _selectedIds.clear();
                            });
                          },
                        )
                      : null,
                  title: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        activeFolder != null
                            ? Icons.folder_open
                            : Icons.lock_outline,
                        size: 20,
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          activeFolder != null
                              ? activeFolder.name
                              : 'Private Vault',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                  actions: [
                    if (activeFolder == null)
                      IconButton(
                        icon: const Icon(Icons.create_new_folder_outlined),
                        tooltip: 'New Folder',
                        onPressed: _showCreateFolderDialog,
                      )
                    else
                      IconButton(
                        icon: const Icon(Icons.edit_outlined),
                        tooltip: 'Rename Folder',
                        onPressed: () => _showRenameFolderDialog(activeFolder),
                      ),
                    if (items.isNotEmpty)
                      IconButton(
                        icon: const Icon(Icons.checklist),
                        tooltip: 'Select Files',
                        onPressed: () {
                          setState(() {
                            _selectedIds.add(items.first.id);
                          });
                        },
                      ),
                  ],
                ),
          body: Column(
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
                      activeFolder != null
                          ? Icons.folder_outlined
                          : Icons.shield_outlined,
                      size: 18,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        activeFolder != null
                            ? '${items.length} ${items.length == 1 ? 'item' : 'items'} in "${activeFolder.name}" ($folderBytes)'
                            : 'Private in-app storage • ${widget.downloadService.folders.length} ${widget.downloadService.folders.length == 1 ? 'folder' : 'folders'} • $totalAllItems ${totalAllItems == 1 ? 'item' : 'items'} ($totalAllSize)',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: (folders.isEmpty && items.isEmpty)
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(
                            activeFolder != null
                                ? 'This folder is empty.\nUse "Move to Folder" on any file in Private Vault to organize it here.'
                                : 'No private files yet.\nDownloaded videos & files are stored privately here and remain hidden from Apple Files and Photos.',
                            textAlign: TextAlign.center,
                          ),
                        ),
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.all(12),
                        itemCount: folders.length + items.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 8),
                        itemBuilder: (context, index) {
                          if (index < folders.length) {
                            return _buildFolderCard(context, folders[index]);
                          }
                          final item = items[index - folders.length];
                          return _buildFileCard(context, item);
                        },
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}
