import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../models/detected_media.dart';
import '../services/download_service.dart';
import '../services/hls_parser.dart';
import '../services/media_sniffer_script.dart';

class BrowserScreen extends StatefulWidget {
  final DownloadService downloadService;
  final VoidCallback onOpenDownloads;

  const BrowserScreen({
    super.key,
    required this.downloadService,
    required this.onOpenDownloads,
  });

  @override
  State<BrowserScreen> createState() => _BrowserScreenState();
}

class _BrowserScreenState extends State<BrowserScreen> {
  static const String _homeUrl = 'https://www.google.com';

  InAppWebViewController? _webViewController;
  final TextEditingController _urlController = TextEditingController(
    text: _homeUrl,
  );

  final List<DetectedMedia> _detectedMedia = [];
  final Set<String> _detectedUrls = {};

  double _loadProgress = 0.0;
  bool _canGoBack = false;
  bool _canGoForward = false;
  String _currentPageTitle = '';
  String _currentPageUrl = _homeUrl;

  List<ContentBlocker> _buildContentBlockers() {
    const blockedHosts = [
      r'.*doubleclick\.net.*',
      r'.*googlesyndication\.com.*',
      r'.*googleadservices\.com.*',
      r'.*adservice\.google\.com.*',
      r'.*adnxs\.com.*',
      r'.*popads\.net.*',
    ];

    return blockedHosts
        .map(
          (pattern) => ContentBlocker(
            trigger: ContentBlockerTrigger(urlFilter: pattern),
            action: ContentBlockerAction(type: ContentBlockerActionType.BLOCK),
          ),
        )
        .toList();
  }

  @override
  void dispose() {
    _urlController.dispose();
    super.dispose();
  }

  void _navigateToInput(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return;

    Uri? uri;
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      uri = Uri.tryParse(trimmed);
    } else if (trimmed.contains('.') && !trimmed.contains(' ')) {
      uri = Uri.tryParse('https://$trimmed');
    } else {
      uri = Uri.https('www.google.com', '/search', {'q': trimmed});
    }

    if (uri != null) {
      _webViewController?.loadUrl(
        urlRequest: URLRequest(url: WebUri.uri(uri)),
      );
    }
    FocusScope.of(context).unfocus();
  }

  Future<void> _updateNavButtons() async {
    final back = await _webViewController?.canGoBack() ?? false;
    final forward = await _webViewController?.canGoForward() ?? false;
    if (!mounted) return;
    setState(() {
      _canGoBack = back;
      _canGoForward = forward;
    });
  }

  void _handleMediaDetected(List<dynamic> args) {
    if (args.isEmpty || args.first is! Map) return;
    final data = Map<String, dynamic>.from(args.first as Map);
    final url = (data['url'] as String? ?? '').trim();
    if (url.isEmpty || _detectedUrls.contains(url)) return;

    final mimeType = data['mimeType'] as String?;
    final format = DetectedMedia.detectFormat(url, mimeType: mimeType);
    if (format == MediaFormat.unknown) return;

    final headers = <String, String>{};
    final ua = data['userAgent'] as String? ?? '';
    if (ua.isNotEmpty) headers['User-Agent'] = ua;
    final pageUrl = data['pageUrl'] as String? ?? _currentPageUrl;
    if (pageUrl.isNotEmpty) headers['Referer'] = pageUrl;

    final media = DetectedMedia(
      url: url,
      format: format,
      source: data['source'] as String? ?? 'js',
      pageTitle: (data['pageTitle'] as String? ?? '').isNotEmpty
          ? data['pageTitle'] as String
          : _currentPageTitle,
      pageUrl: pageUrl,
      mimeType: mimeType,
      contentLength: data['contentLength'] is int
          ? data['contentLength'] as int
          : null,
      detectedAt: DateTime.now(),
      headers: headers,
    );

    if (!mounted) return;
    setState(() {
      _detectedUrls.add(url);
      _detectedMedia.insert(0, media);
    });
  }

  Future<Map<String, String>> _buildAuthHeaders(DetectedMedia media) async {
    final headers = Map<String, String>.from(media.headers);
    try {
      final targetUri = WebUri(media.pageUrl.isNotEmpty
          ? media.pageUrl
          : _currentPageUrl);
      final cookies = await CookieManager.instance().getCookies(url: targetUri);
      if (cookies.isNotEmpty) {
        headers['Cookie'] =
            cookies.map((c) => '${c.name}=${c.value}').join('; ');
      }
    } catch (_) {
      // Ignore cookie retrieval errors
    }
    return headers;
  }

  Future<void> _onDownloadPressed(DetectedMedia media) async {
    final headers = await _buildAuthHeaders(media);
    final enriched = media.copyWith(headers: headers);

    if (enriched.format == MediaFormat.hls) {
      if (!mounted) return;
      final parsed = await widget.downloadService.inspectHls(
        enriched.url,
        enriched.headers,
      );

      if (parsed != null && parsed.isMaster && parsed.variants.length > 1) {
        if (!mounted) return;
        final selectedVariant = await _showQualityPicker(parsed.variants);
        if (selectedVariant == null) return;

        await widget.downloadService.startDownload(
          enriched,
          customTitle: '${enriched.displayTitle} (${selectedVariant.label})',
          overrideUrl: selectedVariant.url,
        );
      } else {
        await widget.downloadService.startDownload(enriched);
      }
    } else {
      await widget.downloadService.startDownload(enriched);
    }

    if (!mounted) return;
    Navigator.of(context).maybePop();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Mulai mengunduh: ${enriched.displayTitle}'),
        action: SnackBarAction(
          label: 'Lihat',
          onPressed: widget.onOpenDownloads,
        ),
      ),
    );
  }

  Future<HlsVariant?> _showQualityPicker(List<HlsVariant> variants) {
    return showDialog<HlsVariant>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Pilih Kualitas Video'),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView.separated(
              shrinkWrap: true,
              itemCount: variants.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final v = variants[index];
                return ListTile(
                  leading: const Icon(Icons.high_quality_outlined),
                  title: Text(v.label),
                  onTap: () => Navigator.of(context).pop(v),
                );
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Batal'),
            ),
          ],
        );
      },
    );
  }

  void _showDetectedMediaSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.55,
          minChildSize: 0.35,
          maxChildSize: 0.85,
          builder: (context, scrollController) {
            if (_detectedMedia.isEmpty) {
              return const Center(
                child: Padding(
                  padding: EdgeInsets.all(24),
                  child: Text(
                    'Belum ada video terdeteksi di halaman ini.\nCoba putar videonya terlebih dahulu agar stream terbaca.',
                    textAlign: TextAlign.center,
                  ),
                ),
              );
            }

            return Column(
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 4,
                  ),
                  child: Row(
                    children: [
                      Text(
                        'Video Terdeteksi (${_detectedMedia.length})',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const Spacer(),
                      TextButton(
                        onPressed: () {
                          setState(() {
                            _detectedMedia.clear();
                            _detectedUrls.clear();
                          });
                          Navigator.of(context).pop();
                        },
                        child: const Text('Bersihkan'),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: ListView.separated(
                    controller: scrollController,
                    itemCount: _detectedMedia.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (context, index) {
                      final media = _detectedMedia[index];
                      return ListTile(
                        leading: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: Theme.of(context)
                                .colorScheme
                                .primaryContainer,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            media.formatLabel,
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 12,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onPrimaryContainer,
                            ),
                          ),
                        ),
                        title: Text(
                          media.displayTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          '${media.source} • ${media.url}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12),
                        ),
                        trailing: FilledButton.icon(
                          onPressed: () => _onDownloadPressed(media),
                          icon: const Icon(Icons.download, size: 18),
                          label: const Text('Unduh'),
                        ),
                      );
                    },
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final detectedCount = _detectedMedia.length;

    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
              child: Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.arrow_back_ios_new, size: 18),
                    onPressed: _canGoBack
                        ? () => _webViewController?.goBack()
                        : null,
                  ),
                  IconButton(
                    icon: const Icon(Icons.arrow_forward_ios, size: 18),
                    onPressed: _canGoForward
                        ? () => _webViewController?.goForward()
                        : null,
                  ),
                  Expanded(
                    child: TextField(
                      controller: _urlController,
                      keyboardType: TextInputType.url,
                      textInputAction: TextInputAction.go,
                      onSubmitted: _navigateToInput,
                      decoration: InputDecoration(
                        hintText: 'Cari atau masukkan URL...',
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(24),
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.refresh, size: 20),
                    onPressed: () => _webViewController?.reload(),
                  ),
                ],
              ),
            ),
            if (_loadProgress > 0 && _loadProgress < 1.0)
              LinearProgressIndicator(value: _loadProgress, minHeight: 2),
            Expanded(
              child: InAppWebView(
                initialUrlRequest: URLRequest(url: WebUri(_homeUrl)),
                initialUserScripts: UnmodifiableListView<UserScript>([
                  UserScript(
                    source: MediaSnifferScript.source,
                    injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
                    forMainFrameOnly: false,
                  ),
                ]),
                initialSettings: InAppWebViewSettings(
                  javaScriptEnabled: true,
                  mediaPlaybackRequiresUserGesture: false,
                  allowsInlineMediaPlayback: true,
                  allowsAirPlayForMediaPlayback: true,
                  allowsPictureInPictureMediaPlayback: true,
                  contentBlockers: _buildContentBlockers(),
                ),
                onWebViewCreated: (controller) {
                  _webViewController = controller;
                  controller.addJavaScriptHandler(
                    handlerName: MediaSnifferScript.handlerName,
                    callback: _handleMediaDetected,
                  );
                },
                onLoadStart: (controller, url) {
                  final newUrl = url?.toString() ?? '';
                  if (newUrl.isNotEmpty) {
                    _currentPageUrl = newUrl;
                    _urlController.text = newUrl;
                  }
                  setState(() {
                    _detectedMedia.clear();
                    _detectedUrls.clear();
                  });
                  _updateNavButtons();
                },
                onLoadStop: (controller, url) async {
                  final title = await controller.getTitle() ?? '';
                  if (!mounted) return;
                  setState(() {
                    _currentPageTitle = title;
                    if (url != null) {
                      _currentPageUrl = url.toString();
                      _urlController.text = _currentPageUrl;
                    }
                  });
                  await _updateNavButtons();
                },
                onProgressChanged: (controller, progress) {
                  if (!mounted) return;
                  setState(() {
                    _loadProgress = progress / 100.0;
                  });
                },
              ),
            ),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _showDetectedMediaSheet,
        icon: Badge(
          isLabelVisible: detectedCount > 0,
          label: Text('$detectedCount'),
          child: const Icon(Icons.download_for_offline_outlined),
        ),
        label: Text(
          detectedCount > 0 ? '$detectedCount Video' : 'Deteksi Video',
        ),
      ),
    );
  }
}
