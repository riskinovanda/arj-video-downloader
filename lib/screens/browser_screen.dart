import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../models/bookmark_item.dart';
import '../models/detected_media.dart';
import '../services/bookmark_service.dart';
import '../services/dash_parser.dart';
import '../services/download_service.dart';
import '../services/history_service.dart';
import '../services/hls_parser.dart';
import '../services/media_probe_service.dart';
import '../services/media_sniffer_script.dart';

class _BrowserTab {
  final String id;
  final String initialUrl;
  final MediaProbeService probeService = MediaProbeService();
  final List<DetectedMedia> detectedMedia = [];
  final Map<String, int> detectedIndexByUrl = {};
  final ValueNotifier<double> loadProgressNotifier = ValueNotifier<double>(0.0);

  InAppWebViewController? controller;
  String title = 'New Tab';
  String url;
  bool canGoBack = false;
  bool canGoForward = false;
  bool isClosed = false;

  _BrowserTab({
    required this.id,
    required this.initialUrl,
  }) : url = initialUrl;

  void clearDetectedMedia() {
    detectedMedia.clear();
    detectedIndexByUrl.clear();
    probeService.clearCache();
  }

  void upsertDetectedMedia(DetectedMedia media) {
    final existingIdx = detectedIndexByUrl[media.url];
    if (existingIdx != null && existingIdx < detectedMedia.length) {
      detectedMedia[existingIdx] = detectedMedia[existingIdx].merge(media);
    } else {
      detectedMedia.insert(0, media);
      detectedIndexByUrl.clear();
      for (var i = 0; i < detectedMedia.length; i++) {
        detectedIndexByUrl[detectedMedia[i].url] = i;
      }
    }
  }
}

class BrowserScreen extends StatefulWidget {
  final DownloadService downloadService;
  final BookmarkService bookmarkService;
  final HistoryService historyService;
  final VoidCallback onOpenDownloads;

  const BrowserScreen({
    super.key,
    required this.downloadService,
    required this.bookmarkService,
    required this.historyService,
    required this.onOpenDownloads,
  });

  @override
  State<BrowserScreen> createState() => BrowserScreenState();
}

class BrowserScreenState extends State<BrowserScreen> {
  static const String _homeUrl = 'https://www.google.com';
  static const String _mobileSafariUserAgent =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1';
  static const String _desktopSafariUserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15';

  final TextEditingController _urlController = TextEditingController(
    text: _homeUrl,
  );
  final FocusNode _urlFocusNode = FocusNode();

  /// Permanent pool of mounted WKWebView slots (never unmounted on tab close
  /// to avoid iOS flutter_inappwebview WKWebView native disposal crashes).
  final List<_BrowserTab> _allSlots = [];
  final List<_BrowserTab> _recycledSlots = [];
  final List<_BrowserTab> _tabs = [];
  int _activeTabIndex = 0;
  int _tabCounter = 0;
  bool _isDesktopMode = false;
  bool _adBlockerEnabled = true;
  bool _safeSnifferMode = false;
  bool _blockExternalApps = true;
  bool _isEditingUrl = false;
  bool _isInspectingManifest = false;
  String? _inspectingMediaUrl;

  static final RegExp _externalAppHostRegex = RegExp(
    r'(^|\.)(apps\.apple\.com|itunes\.apple\.com|play\.google\.com|adjust\.com|onelink\.me|appsflyer\.com|app\.link|bnc\.lt|branch\.io|sng\.link|singular\.net|smart\.link|go\.link|shope\.ee|shopee\.co\.id|shopee\.com|tokopedia\.link|tokopedia\.com|lazada\.co\.id|lazada\.com|vt\.tiktok\.com|vm\.tiktok\.com|t\.me|wa\.me|invol\.co|invl\.io|clk\.omgt|go2cloud\.org|tracking\..*)$',
    caseSensitive: false,
  );

  _BrowserTab get _activeTab =>
      _tabs[_activeTabIndex.clamp(0, _tabs.length - 1)];
  String get _activeUserAgent =>
      _isDesktopMode ? _desktopSafariUserAgent : _mobileSafariUserAgent;

  @override
  void initState() {
    super.initState();
    final initialTab = _createSlot(url: _homeUrl);
    _allSlots.add(initialTab);
    _tabs.add(initialTab);
  }

  @override
  void dispose() {
    for (final slot in _allSlots) {
      slot.loadProgressNotifier.dispose();
    }
    _urlController.dispose();
    _urlFocusNode.dispose();
    super.dispose();
  }

  Future<void> _pauseTabMedia(_BrowserTab tab) async {
    if (tab.isClosed || tab.controller == null) return;
    try {
      await tab.controller!.evaluateJavascript(
        source:
            "document.querySelectorAll('video,audio').forEach(function(m){try{m.pause();}catch(e){}});",
      );
    } catch (_) {}
  }

  Future<void> _parkSlotToBlank(_BrowserTab slot) async {
    final controller = slot.controller;
    if (controller == null) return;
    try {
      await controller.evaluateJavascript(
        source:
            "window.stop(); document.querySelectorAll('video,audio').forEach(function(m){try{m.pause();m.removeAttribute('src');m.load();}catch(e){}});",
      );
    } catch (_) {}
    try {
      await controller.stopLoading();
    } catch (_) {}
    try {
      await controller.loadUrl(
        urlRequest: URLRequest(url: WebUri('about:blank')),
      );
    } catch (_) {}
  }

  Future<void> _loadUrlSafe(
    _BrowserTab tab,
    String url, {
    bool stopFirst = false,
  }) async {
    final controller = tab.controller;
    if (controller == null) return;
    if (stopFirst) {
      try {
        await controller.stopLoading();
      } catch (_) {}
    }
    try {
      await controller.loadUrl(
        urlRequest: URLRequest(url: WebUri(url)),
      );
    } catch (_) {}
  }

  _BrowserTab _createSlot({required String url}) {
    _tabCounter++;
    return _BrowserTab(
      id: 'slot_$_tabCounter',
      initialUrl: url,
    );
  }

  void openUrlInNewTab(String url) {
    _openNewTab(url, switchToTab: true);
  }

  void _openNewTab(
    String url, {
    bool switchToTab = true,
  }) {
    final target = url.trim().isEmpty ? _homeUrl : url.trim();
    if (switchToTab && _tabs.isNotEmpty) {
      unawaited(_pauseTabMedia(_activeTab));
    }

    _BrowserTab tab;
    var reused = false;
    if (_recycledSlots.isNotEmpty) {
      tab = _recycledSlots.removeLast();
      reused = true;
      tab.isClosed = false;
      tab.clearDetectedMedia();
      tab.url = target;
      tab.title = Uri.tryParse(target)?.host ?? 'New Tab';
      tab.canGoBack = false;
      tab.canGoForward = false;
      tab.loadProgressNotifier.value = 0.0;
    } else {
      tab = _createSlot(url: target);
      _allSlots.add(tab);
    }

    setState(() {
      _tabs.add(tab);
      if (switchToTab) {
        _activeTabIndex = _tabs.length - 1;
        _isEditingUrl = false;
        _urlController.text = tab.url;
      }
    });

    if (reused) {
      unawaited(_loadUrlSafe(tab, target));
    }
  }

  void _switchToTab(int index) {
    if (index < 0 || index >= _tabs.length) return;
    if (index != _activeTabIndex) {
      unawaited(_pauseTabMedia(_activeTab));
    }
    setState(() {
      _activeTabIndex = index;
      _isEditingUrl = false;
      _urlController.text = _tabs[index].url;
    });
    FocusScope.of(context).unfocus();
  }

  bool _isExternalAppUrl(Uri? uri) {
    if (uri == null) return false;
    final scheme = uri.scheme.toLowerCase();
    // Block all custom app URL schemes (shopee://, lazada://, itms-apps://, tel:, tg://, etc.)
    if (scheme.isNotEmpty &&
        scheme != 'http' &&
        scheme != 'https' &&
        scheme != 'about' &&
        scheme != 'blob') {
      return true;
    }
    // Block known App Store, e-commerce, and mobile ad-attribution Universal Link hosts
    if (_externalAppHostRegex.hasMatch(uri.host)) {
      return true;
    }
    return false;
  }

  void _closeTab(int index, {VoidCallback? onUpdated}) {
    if (index < 0 || index >= _tabs.length) return;
    final tab = _tabs[index];

    // Never destroy the last remaining tab; reset it cleanly to home instead.
    if (_tabs.length == 1) {
      tab.loadProgressNotifier.value = 0.0;
      setState(() {
        tab.clearDetectedMedia();
        tab.url = _homeUrl;
        tab.title = 'New Tab';
        tab.canGoBack = false;
        tab.canGoForward = false;
        _isEditingUrl = false;
        _urlController.text = _homeUrl;
      });
      onUpdated?.call();
      unawaited(_loadUrlSafe(tab, _homeUrl, stopFirst: true));
      return;
    }

    // Recycle the WKWebView slot instead of unmounting it (100% crash-free on iOS).
    tab.isClosed = true;
    tab.clearDetectedMedia();
    tab.loadProgressNotifier.value = 0.0;
    tab.canGoBack = false;
    tab.canGoForward = false;

    setState(() {
      _tabs.removeAt(index);
      if (_activeTabIndex >= _tabs.length) {
        _activeTabIndex = _tabs.length - 1;
      } else if (index < _activeTabIndex) {
        _activeTabIndex--;
      }
      _isEditingUrl = false;
      _urlController.text = _activeTab.url;
    });

    _recycledSlots.add(tab);
    unawaited(_parkSlotToBlank(tab));
    onUpdated?.call();
  }

  void _closeOtherTabs({VoidCallback? onUpdated}) {
    if (_tabs.length <= 1) return;
    final keepTab = _activeTab;
    final others = _tabs.where((t) => t != keepTab).toList();
    for (final tab in others) {
      tab.isClosed = true;
      tab.clearDetectedMedia();
      tab.loadProgressNotifier.value = 0.0;
      tab.canGoBack = false;
      tab.canGoForward = false;
      _recycledSlots.add(tab);
      unawaited(_parkSlotToBlank(tab));
    }
    setState(() {
      _tabs
        ..clear()
        ..add(keepTab);
      _activeTabIndex = 0;
      _isEditingUrl = false;
      _urlController.text = keepTab.url;
    });
    onUpdated?.call();
  }

  void _closeAllTabs({VoidCallback? onUpdated}) {
    final keepTab = _tabs.first;
    final others = _tabs.skip(1).toList();
    for (final tab in others) {
      tab.isClosed = true;
      tab.clearDetectedMedia();
      tab.loadProgressNotifier.value = 0.0;
      tab.canGoBack = false;
      tab.canGoForward = false;
      _recycledSlots.add(tab);
      unawaited(_parkSlotToBlank(tab));
    }

    keepTab.isClosed = false;
    keepTab.clearDetectedMedia();
    keepTab.loadProgressNotifier.value = 0.0;
    keepTab.url = _homeUrl;
    keepTab.title = 'New Tab';
    keepTab.canGoBack = false;
    keepTab.canGoForward = false;

    setState(() {
      _tabs
        ..clear()
        ..add(keepTab);
      _activeTabIndex = 0;
      _isEditingUrl = false;
      _urlController.text = _homeUrl;
    });

    unawaited(_loadUrlSafe(keepTab, _homeUrl, stopFirst: true));
    onUpdated?.call();
  }

  List<ContentBlocker> _buildContentBlockers() {
    const blockedHosts = [
      r'.*doubleclick\.net.*',
      r'.*googlesyndication\.com.*',
      r'.*googleadservices\.com.*',
      r'.*adservice\.google\.com.*',
      r'.*adnxs\.com.*',
      r'.*popads\.net.*',
      r'.*exoclick\.com.*',
      r'.*juicyads\.com.*',
      r'.*trafficjunky\..*',
      r'.*taboola\.com.*',
      r'.*outbrain\.com.*',
      r'.*criteo\.com.*',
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

  UserScript _buildMainUserScript() {
    return UserScript(
      source: MediaSnifferScript.buildSource(safeMode: _safeSnifferMode),
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
      forMainFrameOnly: false,
      groupName: 'arj_sniffer',
    );
  }

  UnmodifiableListView<UserScript> _buildUserScripts() {
    return UnmodifiableListView<UserScript>([_buildMainUserScript()]);
  }

  Uri? _resolveInputToUri(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return Uri.tryParse(trimmed);
    } else if (trimmed.contains('.') && !trimmed.contains(' ')) {
      return Uri.tryParse('https://$trimmed');
    } else {
      return Uri.https('www.google.com', '/search', {'q': trimmed});
    }
  }

  void _navigateActiveTab(String raw) {
    final uri = _resolveInputToUri(raw);
    if (uri != null) {
      _activeTab.controller?.loadUrl(
        urlRequest: URLRequest(url: WebUri.uri(uri)),
      );
    }
    FocusScope.of(context).unfocus();
  }

  Future<void> _toggleDesktopMode() async {
    final nextMode = !_isDesktopMode;
    setState(() => _isDesktopMode = nextMode);

    final nextUa =
        nextMode ? _desktopSafariUserAgent : _mobileSafariUserAgent;
    for (final tab in _allSlots) {
      await tab.controller?.setSettings(
        settings: InAppWebViewSettings(
          userAgent: nextUa,
          preferredContentMode: nextMode
              ? UserPreferredContentMode.DESKTOP
              : UserPreferredContentMode.MOBILE,
        ),
      );
    }
    await _activeTab.controller?.reload();

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(
          nextMode ? 'Desktop mode enabled' : 'Mobile Safari mode enabled',
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _toggleAdBlocker() async {
    final nextEnabled = !_adBlockerEnabled;
    setState(() => _adBlockerEnabled = nextEnabled);

    final blockers = nextEnabled ? _buildContentBlockers() : <ContentBlocker>[];
    for (final tab in _allSlots) {
      await tab.controller?.setSettings(
        settings: InAppWebViewSettings(contentBlockers: blockers),
      );
    }
    await _activeTab.controller?.reload();

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(
          nextEnabled
              ? 'Ad-Blocker enabled'
              : 'Ad-Blocker disabled (helps with anti-adblock sites)',
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _toggleSafeSnifferMode() async {
    final nextSafe = !_safeSnifferMode;
    setState(() => _safeSnifferMode = nextSafe);

    final updatedScript = _buildMainUserScript();
    for (final tab in _allSlots) {
      await tab.controller?.removeAllUserScripts();
      await tab.controller?.addUserScript(userScript: updatedScript);
    }
    await _activeTab.controller?.reload();

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(
          nextSafe
              ? 'Safe Sniffer enabled (non-invasive player mode)'
              : 'Full Sniffer enabled',
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _toggleCurrentBookmark() async {
    final tab = _activeTab;
    final added = await widget.bookmarkService.toggleBookmark(
      url: tab.url,
      title: tab.title,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          added ? 'Added to Bookmarks' : 'Removed from Bookmarks',
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _copyCurrentUrl() async {
    final text = _isEditingUrl && _urlController.text.trim().isNotEmpty
        ? _urlController.text.trim()
        : _activeTab.url;
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text('URL copied'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  void _clearUrlBar() {
    _urlController.clear();
    _urlFocusNode.requestFocus();
  }

  void _openUrlEditor() {
    setState(() {
      _urlController.text = _activeTab.url;
      _isEditingUrl = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_isEditingUrl) return;
      _urlFocusNode.requestFocus();
      _urlController.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _urlController.text.length,
      );
    });
  }

  void _closeUrlEditor({bool restoreUrl = true}) {
    _urlFocusNode.unfocus();
    if (!mounted) return;
    setState(() {
      _isEditingUrl = false;
      if (restoreUrl) {
        _urlController.text = _activeTab.url;
      }
    });
  }

  void _submitUrlEdit(String raw) {
    final cleaned = raw.replaceAll('\n', '').trim();
    _closeUrlEditor(restoreUrl: false);
    if (cleaned.isEmpty) {
      _urlController.text = _activeTab.url;
      return;
    }
    _navigateActiveTab(cleaned);
  }

  Future<void> _pasteAndGo() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final pasted = (data?.text ?? '').replaceAll('\n', '').trim();
    if (!mounted) return;
    if (pasted.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text('Clipboard is empty'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    _urlController.text = pasted;
    _submitUrlEdit(pasted);
  }

  Future<void> _updateNavButtons(_BrowserTab tab) async {
    if (tab.isClosed) return;
    try {
      final back = await tab.controller?.canGoBack() ?? false;
      final forward = await tab.controller?.canGoForward() ?? false;
      if (!mounted || tab.isClosed) return;
      setState(() {
        tab.canGoBack = back;
        tab.canGoForward = forward;
      });
    } catch (_) {}
  }

  Map<String, String> _extractBaseHeaders({
    required _BrowserTab tab,
    String? userAgent,
    String? pageUrl,
    String? origin,
    Map<String, String>? customHeaders,
  }) {
    final headers = <String, String>{};
    if (customHeaders != null) {
      headers.addAll(customHeaders);
    }
    if (userAgent != null && userAgent.isNotEmpty) {
      headers.putIfAbsent('User-Agent', () => userAgent);
    } else {
      headers.putIfAbsent('User-Agent', () => _activeUserAgent);
    }
    final effectivePageUrl =
        (pageUrl != null && pageUrl.isNotEmpty) ? pageUrl : tab.url;
    if (effectivePageUrl.isNotEmpty) {
      headers.putIfAbsent('Referer', () => effectivePageUrl);
    }
    if (origin != null && origin.isNotEmpty) {
      headers.putIfAbsent('Origin', () => origin);
    } else {
      final parsedPage = Uri.tryParse(effectivePageUrl);
      if (parsedPage != null &&
          (parsedPage.scheme == 'http' || parsedPage.scheme == 'https') &&
          parsedPage.hasAuthority) {
        headers.putIfAbsent('Origin', () => parsedPage.origin);
      }
    }
    return headers;
  }

  Future<Map<String, String>> _buildAuthHeadersForUrl(
    _BrowserTab tab,
    String targetUrl,
    String pageUrl,
    Map<String, String> baseHeaders,
  ) async {
    final headers = Map<String, String>.from(baseHeaders);
    try {
      final cookieMap = <String, String>{};
      final urlsToCheck = <String>{
        if (pageUrl.isNotEmpty) pageUrl,
        if (tab.url.isNotEmpty) tab.url,
        targetUrl,
      };

      for (final u in urlsToCheck) {
        final cookies = await CookieManager.instance().getCookies(
          url: WebUri(u),
        );
        for (final c in cookies) {
          cookieMap[c.name] = '${c.value}';
        }
      }

      if (cookieMap.isNotEmpty) {
        headers['Cookie'] =
            cookieMap.entries.map((e) => '${e.key}=${e.value}').join('; ');
      }
    } catch (_) {
      // Ignore cookie retrieval errors
    }
    return headers;
  }

  Future<void> _probeAndRegister({
    required _BrowserTab tab,
    required String url,
    required String source,
    required String pageTitle,
    required String pageUrl,
    required Map<String, String> baseHeaders,
  }) async {
    if (DetectedMedia.isAdOrNoiseUrl(url)) return;
    if (tab.detectedIndexByUrl.containsKey(url)) return;

    final authHeaders =
        await _buildAuthHeadersForUrl(tab, url, pageUrl, baseHeaders);
    final probed = await tab.probeService.probe(url, headers: authHeaders);
    if (probed == null || !mounted || tab.isClosed) return;

    setState(() {
      tab.upsertDetectedMedia(
        DetectedMedia(
          url: url,
          format: probed.format,
          source: '$source-probe',
          pageTitle: pageTitle.isNotEmpty ? pageTitle : tab.title,
          pageUrl: pageUrl.isNotEmpty ? pageUrl : tab.url,
          mimeType: probed.mimeType,
          contentLength: probed.contentLength,
          detectedAt: DateTime.now(),
          headers: baseHeaders,
        ),
      );
    });
  }

  void _handleMediaDetected(_BrowserTab tab, List<dynamic> args) {
    if (tab.isClosed || args.isEmpty || args.first is! Map) return;
    final data = Map<String, dynamic>.from(args.first as Map);
    final url = (data['url'] as String? ?? '').trim();
    if (url.isEmpty || DetectedMedia.isAdOrNoiseUrl(url)) return;

    final mimeType = data['mimeType'] as String?;
    final manifestBody = data['manifestBody'] as String?;
    final contentLength =
        data['contentLength'] is int ? data['contentLength'] as int : null;
    final needsProbe = data['needsProbe'] == true;
    final source = data['source'] as String? ?? 'js';
    final pageTitle = (data['pageTitle'] as String? ?? '').isNotEmpty
        ? data['pageTitle'] as String
        : tab.title;
    final pageUrl = (data['pageUrl'] as String? ?? '').isNotEmpty
        ? data['pageUrl'] as String
        : tab.url;

    final customHeaders = <String, String>{};
    if (data['headers'] is Map) {
      final rawMap = data['headers'] as Map;
      rawMap.forEach((key, value) {
        if (key != null && value != null) {
          customHeaders[key.toString()] = value.toString();
        }
      });
    }

    final headers = _extractBaseHeaders(
      tab: tab,
      userAgent: data['userAgent'] as String?,
      pageUrl: pageUrl,
      origin: data['origin'] as String?,
      customHeaders: customHeaders,
    );

    final format = DetectedMedia.detectFormat(url, mimeType: mimeType);

    if (format == MediaFormat.unknown) {
      if (needsProbe || DetectedMedia.isLikelyCandidateForProbe(url)) {
        unawaited(
          _probeAndRegister(
            tab: tab,
            url: url,
            source: source,
            pageTitle: pageTitle,
            pageUrl: pageUrl,
            baseHeaders: headers,
          ),
        );
      }
      return;
    }

    if ((format == MediaFormat.mp4 || format == MediaFormat.webm) &&
        contentLength != null &&
        contentLength > 0 &&
        contentLength < MediaProbeService.minProgressiveBytes) {
      return;
    }

    if (!mounted || tab.isClosed) return;
    setState(() {
      tab.upsertDetectedMedia(
        DetectedMedia(
          url: url,
          format: format,
          source: source,
          pageTitle: pageTitle,
          pageUrl: pageUrl,
          mimeType: mimeType,
          contentLength: contentLength,
          manifestBody: manifestBody,
          detectedAt: DateTime.now(),
          headers: headers,
        ),
      );
    });
  }

  void _handleNativeResourceLoaded(_BrowserTab tab, LoadedResource resource) {
    if (tab.isClosed) return;
    final url = resource.url?.toString().trim() ?? '';
    if (url.isEmpty || DetectedMedia.isAdOrNoiseUrl(url)) return;

    final headers = _extractBaseHeaders(tab: tab, pageUrl: tab.url);
    final directFormat = DetectedMedia.detectFormat(url);

    if (directFormat != MediaFormat.unknown) {
      if (!mounted) return;
      setState(() {
        tab.upsertDetectedMedia(
          DetectedMedia(
            url: url,
            format: directFormat,
            source: 'native-${resource.initiatorType ?? 'res'}',
            pageTitle: tab.title,
            pageUrl: tab.url,
            detectedAt: DateTime.now(),
            headers: headers,
          ),
        );
      });
      return;
    }

    final initiator = (resource.initiatorType ?? '').toLowerCase();
    if (initiator == 'video' ||
        initiator == 'audio' ||
        DetectedMedia.isLikelyCandidateForProbe(url)) {
      unawaited(
        _probeAndRegister(
          tab: tab,
          url: url,
          source: 'native',
          pageTitle: tab.title,
          pageUrl: tab.url,
          baseHeaders: headers,
        ),
      );
    }
  }

  void _handleLinkLongPress(List<dynamic> args) {
    if (args.isEmpty || args.first is! Map || !mounted) return;
    final data = Map<String, dynamic>.from(args.first as Map);
    final url = (data['url'] as String? ?? '').trim();
    final text = (data['text'] as String? ?? '').trim();
    if (url.isEmpty) return;

    _showLinkOptionsSheet(url: url, title: text);
  }

  void _showLinkOptionsSheet({
    required String url,
    required String title,
  }) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetCtx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (title.isNotEmpty)
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(sheetCtx).textTheme.titleSmall,
                      ),
                    Text(
                      url,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(sheetCtx).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.open_in_new),
                title: const Text('Open in New Tab'),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _openNewTab(url, switchToTab: true);
                },
              ),
              ListTile(
                leading: const Icon(Icons.tab),
                title: const Text('Open in New Background Tab'),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _openNewTab(url, switchToTab: false);
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: const Text('Opened in new tab'),
                      action: SnackBarAction(
                        label: 'Switch',
                        onPressed: () => _switchToTab(_tabs.length - 1),
                      ),
                    ),
                  );
                },
              ),
              ListTile(
                leading: const Icon(Icons.launch),
                title: const Text('Open in Current Tab'),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _navigateActiveTab(url);
                },
              ),
              ListTile(
                leading: const Icon(Icons.bookmark_add_outlined),
                title: const Text('Add to Bookmarks'),
                onTap: () async {
                  Navigator.of(sheetCtx).pop();
                  await widget.bookmarkService.addBookmark(
                    url: url,
                    title: title,
                  );
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Link added to Bookmarks')),
                  );
                },
              ),
              ListTile(
                leading: const Icon(Icons.copy),
                title: const Text('Copy Link'),
                onTap: () async {
                  Navigator.of(sheetCtx).pop();
                  await Clipboard.setData(ClipboardData(text: url));
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Link copied')),
                  );
                },
              ),
            ],
          ),
        );
      },
    );
  }

  Future<bool> _handleCreateWindow(
    InAppWebViewController controller,
    CreateWindowAction createWindowAction,
  ) async {
    final rawUri = createWindowAction.request.url;
    final targetUrl = rawUri?.toString() ?? '';
    if (targetUrl.isEmpty) return false;
    if (DetectedMedia.isAdOrNoiseUrl(targetUrl)) {
      return false;
    }
    if (_blockExternalApps && _isExternalAppUrl(rawUri)) {
      return false;
    }
    if (!targetUrl.startsWith('http://') && !targetUrl.startsWith('https://')) {
      return false;
    }

    if (!mounted) return false;
    // Open as an independent recycled/fresh tab (avoids iOS windowId parent-child crash)
    _openNewTab(targetUrl, switchToTab: true);
    return false;
  }

  String _formatFileSize(int bytes) {
    if (bytes <= 0) return '';
    const units = ['B', 'KB', 'MB', 'GB'];
    var value = bytes.toDouble();
    var unitIdx = 0;
    while (value >= 1024 && unitIdx < units.length - 1) {
      value /= 1024;
      unitIdx++;
    }
    return '${value.toStringAsFixed(1)} ${units[unitIdx]}';
  }

  Future<void> _handleDownloadStartRequest(
    _BrowserTab tab,
    DownloadStartRequest request,
  ) async {
    if (!mounted || tab.isClosed) return;
    final url = request.url.toString().trim();
    if (url.isEmpty) return;

    final suggested = request.suggestedFilename?.trim();
    final uri = Uri.tryParse(url);
    final fallbackName = (uri != null && uri.pathSegments.isNotEmpty)
        ? Uri.decodeComponent(uri.pathSegments.last)
        : 'Downloaded File';
    final displayName =
        (suggested != null && suggested.isNotEmpty) ? suggested : fallbackName;
    final int? sizeBytes = request.contentLength;
    final sizeLabel = (sizeBytes != null && sizeBytes > 0)
        ? _formatFileSize(sizeBytes)
        : null;
    final host = uri?.host ?? url;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) {
        return AlertDialog(
          title: const Text('Download File'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                displayName,
                style: Theme.of(dialogCtx).textTheme.titleSmall,
              ),
              const SizedBox(height: 6),
              Text(
                [
                  host,
                  if (sizeLabel != null) sizeLabel,
                  if (request.mimeType != null && request.mimeType!.isNotEmpty)
                    request.mimeType!,
                ].join(' • '),
                style: Theme.of(dialogCtx).textTheme.bodySmall,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.of(dialogCtx).pop(true),
              icon: const Icon(Icons.download, size: 18),
              label: const Text('Download'),
            ),
          ],
        );
      },
    );

    if (confirmed != true || !mounted) return;

    final baseHeaders = _extractBaseHeaders(
      tab: tab,
      userAgent: request.userAgent,
      pageUrl: tab.url,
    );
    final authHeaders = await _buildAuthHeadersForUrl(
      tab,
      url,
      tab.url,
      baseHeaders,
    );

    final detectedFmt = DetectedMedia.detectFormat(
      suggested != null && suggested.isNotEmpty ? suggested : url,
      mimeType: request.mimeType,
    );
    final effectiveFormat =
        detectedFmt == MediaFormat.unknown ? MediaFormat.file : detectedFmt;

    final media = DetectedMedia(
      url: url,
      format: effectiveFormat,
      source: 'web-download',
      pageTitle: displayName,
      pageUrl: tab.url,
      mimeType: request.mimeType,
      contentLength: (sizeBytes != null && sizeBytes > 0) ? sizeBytes : null,
      suggestedFilename: displayName,
      detectedAt: DateTime.now(),
      headers: authHeaders,
    );

    await widget.downloadService.startDownload(
      media,
      customTitle: displayName,
    );

    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 3),
          content: Row(
            children: [
              Icon(
                Icons.downloading,
                color: Theme.of(context).colorScheme.onInverseSurface,
                size: 18,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Download started: $displayName',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          action: SnackBarAction(
            label: 'View',
            onPressed: widget.onOpenDownloads,
          ),
        ),
      );
  }

  Future<NavigationActionPolicy> _handleShouldOverrideUrlLoading(
    _BrowserTab tab,
    NavigationAction navigationAction,
  ) async {
    if (tab.isClosed) return NavigationActionPolicy.CANCEL;
    final uri = navigationAction.request.url;
    if (uri == null) return NavigationActionPolicy.ALLOW;

    if (_blockExternalApps && _isExternalAppUrl(uri)) {
      return NavigationActionPolicy.CANCEL;
    }

    return NavigationActionPolicy.ALLOW;
  }

  Future<void> _onDownloadPressed(
    DetectedMedia media, {
    VoidCallback? onSheetStateChanged,
  }) async {
    if (_isInspectingManifest) return;
    setState(() {
      _isInspectingManifest = true;
      _inspectingMediaUrl = media.url;
    });
    onSheetStateChanged?.call();

    try {
      final tab = _activeTab;
      final headers = await _buildAuthHeadersForUrl(
        tab,
        media.url,
        media.pageUrl,
        media.headers,
      );
      final enriched = media.copyWith(headers: headers);

      if (enriched.format == MediaFormat.hls) {
        final parsed = await widget.downloadService.inspectHls(
          enriched.url,
          enriched.headers,
          cachedBody: enriched.manifestBody,
        );

        if (parsed != null && parsed.isMaster && parsed.variants.isNotEmpty) {
          if (parsed.variants.length > 1) {
            if (!mounted) return;
            final selectedVariant = await _showQualityPicker<HlsVariant>(
              title: 'Select Video Quality (HLS)',
              items: parsed.variants,
              labelBuilder: (v) => v.label,
            );
            if (selectedVariant == null) return;

            await widget.downloadService.startDownload(
              enriched,
              customTitle: '${enriched.displayTitle} (${selectedVariant.label})',
              overrideUrl: selectedVariant.url,
              separateAudioUrl: selectedVariant.audioUrl,
            );
          } else {
            final only = parsed.variants.first;
            await widget.downloadService.startDownload(
              enriched,
              overrideUrl: only.url,
              separateAudioUrl: only.audioUrl,
            );
          }
        } else {
          await widget.downloadService.startDownload(enriched);
        }
      } else if (enriched.format == MediaFormat.dash) {
        final parsed = await widget.downloadService.inspectDash(
          enriched.url,
          enriched.headers,
          cachedBody: enriched.manifestBody,
        );

        if (parsed != null && parsed.isDrmProtected) {
          if (!mounted) return;
          ScaffoldMessenger.of(context)
            ..clearSnackBars()
            ..showSnackBar(
              const SnackBar(
                behavior: SnackBarBehavior.floating,
                content: Text(
                  'This video is DRM-protected (Widevine/FairPlay) and cannot be downloaded.',
                ),
              ),
            );
          return;
        }

        if (parsed != null && parsed.videoRepresentations.isNotEmpty) {
          DashRepresentation? chosen = parsed.videoRepresentations.first;
          if (parsed.videoRepresentations.length > 1) {
            if (!mounted) return;
            chosen = await _showQualityPicker<DashRepresentation>(
              title: 'Select Video Quality (DASH)',
              items: parsed.videoRepresentations,
              labelBuilder: (r) => r.label,
            );
            if (chosen == null) return;
          }

          await widget.downloadService.startDownload(
            enriched,
            customTitle: '${enriched.displayTitle} (${chosen.label})',
            dashVideo: chosen,
            dashAudio: parsed.bestAudio,
          );
        } else {
          await widget.downloadService.startDownload(enriched);
        }
      } else {
        await widget.downloadService.startDownload(enriched);
      }

      if (!mounted) return;
      Navigator.of(context).maybePop();
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 3),
            content: Row(
              children: [
                Icon(
                  Icons.downloading,
                  color: Theme.of(context).colorScheme.onInverseSurface,
                  size: 18,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Download started: ${enriched.displayTitle}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            action: SnackBarAction(
              label: 'View',
              onPressed: widget.onOpenDownloads,
            ),
          ),
        );
    } finally {
      if (mounted) {
        setState(() {
          _isInspectingManifest = false;
          _inspectingMediaUrl = null;
        });
        onSheetStateChanged?.call();
      }
    }
  }

  Future<T?> _showQualityPicker<T>({
    required String title,
    required List<T> items,
    required String Function(T) labelBuilder,
  }) {
    return showDialog<T>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: Text(title),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView.separated(
              shrinkWrap: true,
              itemCount: items.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final item = items[index];
                return ListTile(
                  leading: const Icon(Icons.high_quality_outlined),
                  title: Text(labelBuilder(item)),
                  onTap: () => Navigator.of(context).pop(item),
                );
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
          ],
        );
      },
    );
  }

  Future<void> _triggerManualRescan([_BrowserTab? targetTab]) async {
    final tab = targetTab ?? _activeTab;
    if (tab.isClosed) return;
    try {
      await tab.controller?.evaluateJavascript(
        source: MediaSnifferScript.rescanCall,
      );
    } catch (_) {}
  }

  void _showTabsSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetCtx) {
        return StatefulBuilder(
          builder: (sheetCtx, setSheetState) {
            return DraggableScrollableSheet(
              expand: false,
              initialChildSize: 0.55,
              minChildSize: 0.35,
              maxChildSize: 0.85,
              builder: (_, scrollController) {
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
                            'Open Tabs (${_tabs.length})',
                            style: Theme.of(sheetCtx).textTheme.titleMedium,
                          ),
                          const Spacer(),
                          FilledButton.tonalIcon(
                            onPressed: () {
                              Navigator.of(sheetCtx).pop();
                              _openNewTab(_homeUrl, switchToTab: true);
                            },
                            icon: const Icon(Icons.add, size: 18),
                            label: const Text('New Tab'),
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: Row(
                        children: [
                          OutlinedButton.icon(
                            onPressed: _tabs.length > 1
                                ? () => _closeOtherTabs(
                                      onUpdated: () {
                                        if (sheetCtx.mounted) {
                                          setSheetState(() {});
                                        }
                                      },
                                    )
                                : null,
                            icon: const Icon(Icons.tab_unselected, size: 16),
                            label: const Text('Close Other Tabs'),
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                            ),
                          ),
                          const SizedBox(width: 8),
                          TextButton.icon(
                            onPressed: () => _closeAllTabs(
                              onUpdated: () {
                                if (sheetCtx.mounted) {
                                  setSheetState(() {});
                                }
                              },
                            ),
                            icon: Icon(
                              Icons.clear_all,
                              size: 16,
                              color: Theme.of(sheetCtx).colorScheme.error,
                            ),
                            label: Text(
                              'Close All Tabs',
                              style: TextStyle(
                                color: Theme.of(sheetCtx).colorScheme.error,
                              ),
                            ),
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: ListView.separated(
                        controller: scrollController,
                        itemCount: _tabs.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (_, index) {
                          final tab = _tabs[index];
                          final isActive = index == _activeTabIndex;
                          final videoCount = tab.detectedMedia.length;

                          return ListTile(
                            selected: isActive,
                            leading: CircleAvatar(
                              radius: 16,
                              backgroundColor: isActive
                                  ? Theme.of(sheetCtx).colorScheme.primary
                                  : Theme.of(sheetCtx)
                                      .colorScheme
                                      .surfaceContainerHighest,
                              child: Text(
                                '${index + 1}',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: isActive
                                      ? Theme.of(sheetCtx).colorScheme.onPrimary
                                      : null,
                                ),
                              ),
                            ),
                            title: Text(
                              tab.title.isNotEmpty ? tab.title : tab.url,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              videoCount > 0
                                  ? '$videoCount ${videoCount == 1 ? 'video' : 'videos'} • ${tab.url}'
                                  : tab.url,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12),
                            ),
                            onTap: () {
                              Navigator.of(sheetCtx).pop();
                              _switchToTab(index);
                            },
                            trailing: IconButton(
                              icon: const Icon(Icons.close, size: 18),
                              tooltip: 'Close Tab',
                              onPressed: () => _closeTab(
                                index,
                                onUpdated: () {
                                  if (sheetCtx.mounted) {
                                    setSheetState(() {});
                                  }
                                },
                              ),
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
      },
    );
  }

  Future<void> _showAddCustomBookmarkDialog() async {
    final titleCtrl = TextEditingController(text: _activeTab.title);
    final urlCtrl = TextEditingController(text: _activeTab.url);

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) {
        return AlertDialog(
          title: const Text('Add Bookmark'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: titleCtrl,
                decoration: const InputDecoration(labelText: 'Bookmark Name'),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: urlCtrl,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(labelText: 'URL'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogCtx).pop(true),
              child: const Text('Save'),
            ),
          ],
        );
      },
    );

    if (confirmed == true) {
      final resolved = _resolveInputToUri(urlCtrl.text);
      if (resolved != null) {
        await widget.bookmarkService.addBookmark(
          url: resolved.toString(),
          title: titleCtrl.text,
        );
      }
    }

    titleCtrl.dispose();
    urlCtrl.dispose();
  }

  Future<void> _showRenameBookmarkDialog(BookmarkItem bookmark) async {
    final ctrl = TextEditingController(text: bookmark.title);
    final nextTitle = await showDialog<String>(
      context: context,
      builder: (dialogCtx) {
        return AlertDialog(
          title: const Text('Rename Bookmark'),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: const InputDecoration(hintText: 'New name'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogCtx).pop(ctrl.text.trim()),
              child: const Text('Save'),
            ),
          ],
        );
      },
    );
    ctrl.dispose();

    if (nextTitle != null && nextTitle.isNotEmpty) {
      await widget.bookmarkService.renameBookmark(bookmark.id, nextTitle);
    }
  }

  void _showBookmarksSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetCtx) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.6,
          minChildSize: 0.35,
          maxChildSize: 0.85,
          builder: (_, scrollController) {
            return ListenableBuilder(
              listenable: widget.bookmarkService,
              builder: (_, __) {
                final bookmarks = widget.bookmarkService.bookmarks;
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
                            'Bookmarks (${bookmarks.length})',
                            style: Theme.of(sheetCtx).textTheme.titleMedium,
                          ),
                          const Spacer(),
                          FilledButton.tonalIcon(
                            onPressed: _showAddCustomBookmarkDialog,
                            icon: const Icon(Icons.bookmark_add, size: 18),
                            label: const Text('Add'),
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: bookmarks.isEmpty
                          ? const Center(
                              child: Padding(
                                padding: EdgeInsets.all(24),
                                child: Text(
                                  'No bookmarks yet.\nTap the star icon in the address bar to save the current page.',
                                  textAlign: TextAlign.center,
                                ),
                              ),
                            )
                          : ListView.separated(
                              controller: scrollController,
                              itemCount: bookmarks.length,
                              separatorBuilder: (_, __) =>
                                  const Divider(height: 1),
                              itemBuilder: (_, index) {
                                final item = bookmarks[index];
                                return ListTile(
                                  leading: const Icon(Icons.bookmark_outline),
                                  title: Text(
                                    item.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    item.url,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                  onTap: () {
                                    Navigator.of(sheetCtx).pop();
                                    _navigateActiveTab(item.url);
                                  },
                                  trailing: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      IconButton(
                                        icon: const Icon(
                                          Icons.open_in_new,
                                          size: 20,
                                        ),
                                        tooltip: 'Open in New Tab',
                                        onPressed: () {
                                          Navigator.of(sheetCtx).pop();
                                          _openNewTab(
                                            item.url,
                                            switchToTab: true,
                                          );
                                        },
                                      ),
                                      PopupMenuButton<String>(
                                        onSelected: (value) async {
                                          if (value == 'rename') {
                                            await _showRenameBookmarkDialog(
                                              item,
                                            );
                                          } else if (value == 'delete') {
                                            await widget.bookmarkService
                                                .removeBookmark(item.id);
                                          }
                                        },
                                        itemBuilder: (_) => const [
                                          PopupMenuItem(
                                            value: 'rename',
                                            child: Text('Rename'),
                                          ),
                                          PopupMenuItem(
                                            value: 'delete',
                                            child: Text('Delete'),
                                          ),
                                        ],
                                      ),
                                    ],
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
      },
    );
  }

  String _formatHistoryTime(DateTime dt) {
    final now = DateTime.now();
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
      return 'Today $hh:$mm';
    }
    final dd = dt.day.toString().padLeft(2, '0');
    final mo = dt.month.toString().padLeft(2, '0');
    return '$dd/$mo $hh:$mm';
  }

  Future<void> _confirmClearHistory() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) {
        return AlertDialog(
          title: const Text('Clear All History?'),
          content: const Text(
            'All visited URLs in your browsing history will be removed.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogCtx).pop(true),
              child: const Text('Clear'),
            ),
          ],
        );
      },
    );

    if (confirmed == true) {
      await widget.historyService.clearAll();
    }
  }

  void _showHistorySheet() {
    var searchQuery = '';
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetCtx) {
        return StatefulBuilder(
          builder: (sheetCtx, setSheetState) {
            return DraggableScrollableSheet(
              expand: false,
              initialChildSize: 0.65,
              minChildSize: 0.35,
              maxChildSize: 0.9,
              builder: (_, scrollController) {
                return ListenableBuilder(
                  listenable: widget.historyService,
                  builder: (_, __) {
                    final allHistory = widget.historyService.items;
                    final query = searchQuery.trim().toLowerCase();
                    final filtered = query.isEmpty
                        ? allHistory
                        : allHistory
                            .where(
                              (e) =>
                                  e.title.toLowerCase().contains(query) ||
                                  e.url.toLowerCase().contains(query),
                            )
                            .toList();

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
                                'History (${allHistory.length})',
                                style: Theme.of(sheetCtx).textTheme.titleMedium,
                              ),
                              const Spacer(),
                              if (allHistory.isNotEmpty)
                                TextButton.icon(
                                  onPressed: _confirmClearHistory,
                                  icon: const Icon(
                                    Icons.delete_sweep_outlined,
                                    size: 18,
                                  ),
                                  label: const Text('Clear All'),
                                ),
                            ],
                          ),
                        ),
                        if (allHistory.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                            child: TextField(
                              onChanged: (val) =>
                                  setSheetState(() => searchQuery = val),
                              decoration: InputDecoration(
                                hintText: 'Search history...',
                                prefixIcon: const Icon(Icons.search, size: 20),
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 8,
                                ),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(20),
                                ),
                              ),
                            ),
                          ),
                        const Divider(height: 1),
                        Expanded(
                          child: filtered.isEmpty
                              ? Center(
                                  child: Padding(
                                    padding: const EdgeInsets.all(24),
                                    child: Text(
                                      allHistory.isEmpty
                                          ? 'No browsing history yet.\nURLs you visit will automatically appear here.'
                                          : 'No matching history found.',
                                      textAlign: TextAlign.center,
                                    ),
                                  ),
                                )
                              : ListView.separated(
                                  controller: scrollController,
                                  itemCount: filtered.length,
                                  separatorBuilder: (_, __) =>
                                      const Divider(height: 1),
                                  itemBuilder: (_, index) {
                                    final item = filtered[index];
                                    return ListTile(
                                      leading: const Icon(Icons.history),
                                      title: Text(
                                        item.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      subtitle: Text(
                                        '${_formatHistoryTime(item.visitedAt)} • ${item.url}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(fontSize: 12),
                                      ),
                                      onTap: () {
                                        Navigator.of(sheetCtx).pop();
                                        _navigateActiveTab(item.url);
                                      },
                                      trailing: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          IconButton(
                                            icon: const Icon(
                                              Icons.open_in_new,
                                              size: 20,
                                            ),
                                            tooltip: 'Open in New Tab',
                                            onPressed: () {
                                              Navigator.of(sheetCtx).pop();
                                              _openNewTab(
                                                item.url,
                                                switchToTab: true,
                                              );
                                            },
                                          ),
                                          IconButton(
                                            icon: const Icon(
                                              Icons.close,
                                              size: 18,
                                            ),
                                            tooltip: 'Remove',
                                            onPressed: () => widget
                                                .historyService
                                                .removeItem(item.id),
                                          ),
                                        ],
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
          },
        );
      },
    );
  }

  void _showDetectedMediaSheet() {
    final tab = _activeTab;
    unawaited(_triggerManualRescan(tab));
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetCtx) {
        return StatefulBuilder(
          builder: (sheetCtx, setSheetState) {
            void refreshSheet() {
              if (sheetCtx.mounted) {
                setSheetState(() {});
              }
            }

            return DraggableScrollableSheet(
              expand: false,
              initialChildSize: 0.55,
              minChildSize: 0.35,
              maxChildSize: 0.85,
              builder: (_, scrollController) {
                final detected = tab.detectedMedia;
                if (detected.isEmpty) {
                  return Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text(
                            'No videos detected in this tab yet.\nPlay the video first or tap Rescan Page.',
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 16),
                          OutlinedButton.icon(
                            onPressed: () async {
                              await _triggerManualRescan(tab);
                              if (sheetCtx.mounted) {
                                Navigator.of(sheetCtx).pop();
                              }
                            },
                            icon: const Icon(Icons.radar),
                            label: const Text('Rescan Page'),
                          ),
                        ],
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
                            'Detected Videos (${detected.length})',
                            style: Theme.of(sheetCtx).textTheme.titleMedium,
                          ),
                          const Spacer(),
                          TextButton.icon(
                            onPressed: _isInspectingManifest
                                ? null
                                : () async {
                                    await _triggerManualRescan(tab);
                                    refreshSheet();
                                  },
                            icon: const Icon(Icons.refresh, size: 18),
                            label: const Text('Scan'),
                          ),
                          TextButton(
                            onPressed: _isInspectingManifest
                                ? null
                                : () {
                                    setState(tab.clearDetectedMedia);
                                    Navigator.of(sheetCtx).pop();
                                  },
                            child: const Text('Clear'),
                          ),
                        ],
                      ),
                    ),
                    if (_isInspectingManifest) ...[
                      const LinearProgressIndicator(minHeight: 2),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 6,
                        ),
                        child: Row(
                          children: [
                            const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              'Fetching stream info...',
                              style: Theme.of(sheetCtx).textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                    ],
                    const Divider(height: 1),
                    Expanded(
                      child: ListView.separated(
                        controller: scrollController,
                        itemCount: detected.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (_, index) {
                          final media = detected[index];
                          final isLoadingThis = _isInspectingManifest &&
                              _inspectingMediaUrl == media.url;
                          final sizeText = media.formattedSize;
                          final subtitleMeta = [
                            media.source,
                            if (sizeText != null) sizeText,
                            media.url,
                          ].join(' • ');

                          return ListTile(
                            leading: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: Theme.of(sheetCtx)
                                    .colorScheme
                                    .primaryContainer,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                media.formatLabel,
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 12,
                                  color: Theme.of(sheetCtx)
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
                              subtitleMeta,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12),
                            ),
                            trailing: FilledButton.icon(
                              onPressed: _isInspectingManifest
                                  ? null
                                  : () => _onDownloadPressed(
                                        media,
                                        onSheetStateChanged: refreshSheet,
                                      ),
                              icon: isLoadingThis
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.download, size: 18),
                              label: Text(
                                isLoadingThis ? 'Loading...' : 'Download',
                              ),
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
      },
    );
  }

  Widget _buildTabWebView(_BrowserTab tab) {
    return InAppWebView(
      key: ValueKey<String>(tab.id),
      initialUrlRequest: URLRequest(url: WebUri(tab.initialUrl)),
      initialUserScripts: _buildUserScripts(),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        useOnLoadResource: true,
        useOnDownloadStart: true,
        useShouldOverrideUrlLoading: true,
        javaScriptCanOpenWindowsAutomatically: true,
        supportMultipleWindows: true,
        allowsLinkPreview: false,
        mediaPlaybackRequiresUserGesture: false,
        allowsInlineMediaPlayback: true,
        allowsAirPlayForMediaPlayback: true,
        allowsPictureInPictureMediaPlayback: true,
        sharedCookiesEnabled: true,
        limitsNavigationsToAppBoundDomains: false,
        contentBlockers: _adBlockerEnabled
            ? _buildContentBlockers()
            : <ContentBlocker>[],
        userAgent: _activeUserAgent,
        preferredContentMode: _isDesktopMode
            ? UserPreferredContentMode.DESKTOP
            : UserPreferredContentMode.MOBILE,
      ),
      onWebViewCreated: (controller) {
        tab.controller = controller;
        controller.addJavaScriptHandler(
          handlerName: MediaSnifferScript.handlerName,
          callback: (args) => _handleMediaDetected(tab, args),
        );
        controller.addJavaScriptHandler(
          handlerName: MediaSnifferScript.linkLongPressHandlerName,
          callback: _handleLinkLongPress,
        );
      },
      onLoadResource: (_, resource) => _handleNativeResourceLoaded(tab, resource),
      onDownloadStartRequest: (_, request) =>
          _handleDownloadStartRequest(tab, request),
      shouldOverrideUrlLoading: (_, action) =>
          _handleShouldOverrideUrlLoading(tab, action),
      onCreateWindow: _handleCreateWindow,
      onCloseWindow: (_) {
        final idx = _tabs.indexOf(tab);
        if (idx != -1) _closeTab(idx);
      },
      onLoadStart: (controller, url) {
        if (!mounted || tab.isClosed) return;
        final newUrl = url?.toString() ?? '';
        if (newUrl == 'about:blank') {
          unawaited(() async {
            try {
              if (await controller.canGoForward()) {
                await controller.goForward();
              }
            } catch (_) {}
          }());
          return;
        }
        setState(() {
          if (newUrl.isNotEmpty) {
            final prevHost = Uri.tryParse(tab.url)?.host;
            final newHost = Uri.tryParse(newUrl)?.host;
            tab.url = newUrl;
            if (newHost != null && newHost.isNotEmpty && newHost != prevHost) {
              tab.title = newHost;
            }
            if (tab == _activeTab && !_isEditingUrl) {
              _urlController.text = newUrl;
            }
          }
          tab.clearDetectedMedia();
        });
        _updateNavButtons(tab);
      },
      onTitleChanged: (controller, title) {
        if (!mounted || tab.isClosed || title == null || title.trim().isEmpty) {
          return;
        }
        setState(() {
          tab.title = title.trim();
        });
      },
      onLoadStop: (controller, url) async {
        if (!mounted || tab.isClosed) return;
        final stoppedUrl = url?.toString() ?? '';
        if (stoppedUrl == 'about:blank') return;
        String title = '';
        try {
          title = await controller.getTitle() ?? '';
        } catch (_) {}
        if (!mounted || tab.isClosed) return;
        setState(() {
          if (title.isNotEmpty) tab.title = title;
          if (url != null) {
            tab.url = stoppedUrl;
            if (tab == _activeTab && !_isEditingUrl) {
              _urlController.text = tab.url;
            }
          }
        });
        await _updateNavButtons(tab);
        if (tab.url.isNotEmpty && !tab.isClosed) {
          unawaited(
            widget.historyService.recordVisit(
              url: tab.url,
              title: tab.title,
            ),
          );
        }
        await _triggerManualRescan(tab);
      },
      onProgressChanged: (controller, progress) {
        if (!mounted || tab.isClosed) return;
        tab.loadProgressNotifier.value = progress / 100.0;
      },
    );
  }

  Widget _buildUrlEditorBar(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        border: Border(
          bottom: BorderSide(color: colorScheme.outlineVariant, width: 0.8),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _urlController,
            focusNode: _urlFocusNode,
            minLines: 2,
            maxLines: 4,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.go,
            autocorrect: false,
            enableSuggestions: false,
            onSubmitted: _submitUrlEdit,
            style: Theme.of(context).textTheme.bodyMedium,
            decoration: InputDecoration(
              hintText: 'Search or enter URL...',
              filled: true,
              fillColor: colorScheme.surfaceContainerHighest,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 10,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide(color: colorScheme.outlineVariant),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide(color: colorScheme.primary, width: 1.5),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: ListenableBuilder(
                    listenable: _urlController,
                    builder: (_, __) {
                      final hasText = _urlController.text.isNotEmpty;
                      return Row(
                        children: [
                          OutlinedButton.icon(
                            onPressed: hasText ? _clearUrlBar : null,
                            icon: const Icon(Icons.close, size: 15),
                            label: const Text('Clear'),
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                              textStyle: const TextStyle(fontSize: 12),
                            ),
                          ),
                          const SizedBox(width: 6),
                          OutlinedButton.icon(
                            onPressed: hasText ? _copyCurrentUrl : null,
                            icon: const Icon(Icons.copy_outlined, size: 15),
                            label: const Text('Copy'),
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                              textStyle: const TextStyle(fontSize: 12),
                            ),
                          ),
                          const SizedBox(width: 6),
                          OutlinedButton.icon(
                            onPressed: _pasteAndGo,
                            icon: const Icon(Icons.content_paste, size: 15),
                            label: const Text('Paste & Go'),
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                              textStyle: const TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ),
              const SizedBox(width: 6),
              TextButton(
                onPressed: _closeUrlEditor,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                ),
                child: const Text('Cancel'),
              ),
              const SizedBox(width: 4),
              FilledButton(
                onPressed: () => _submitUrlEdit(_urlController.text),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                ),
                child: const Text('Go'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildBrowsingTopBar(BuildContext context, _BrowserTab tab) {
    final colorScheme = Theme.of(context).colorScheme;
    final isSecure = tab.url.startsWith('https://');
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 2),
          child: Material(
            color: colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(22),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _openUrlEditor,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
                child: Row(
                  children: [
                    Icon(
                      isSecure ? Icons.lock_outline : Icons.public,
                      size: 16,
                      color: colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        tab.url,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.refresh, size: 18),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 32,
                        minHeight: 32,
                      ),
                      visualDensity: VisualDensity.compact,
                      tooltip: 'Reload',
                      onPressed: () => tab.controller?.reload(),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              IconButton(
                icon: const Icon(Icons.arrow_back_ios_new, size: 18),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 38, minHeight: 36),
                visualDensity: VisualDensity.compact,
                tooltip: 'Back',
                onPressed: tab.canGoBack ? () => tab.controller?.goBack() : null,
              ),
              IconButton(
                icon: const Icon(Icons.arrow_forward_ios, size: 18),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 38, minHeight: 36),
                visualDensity: VisualDensity.compact,
                tooltip: 'Forward',
                onPressed:
                    tab.canGoForward ? () => tab.controller?.goForward() : null,
              ),
              IconButton(
                icon: const Icon(Icons.copy_outlined, size: 19),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 38, minHeight: 36),
                visualDensity: VisualDensity.compact,
                tooltip: 'Copy URL',
                onPressed: _copyCurrentUrl,
              ),
              ListenableBuilder(
                listenable: widget.bookmarkService,
                builder: (_, __) {
                  final isSaved = widget.bookmarkService.isBookmarked(tab.url);
                  return IconButton(
                    icon: Icon(
                      isSaved ? Icons.star : Icons.star_border,
                      size: 20,
                      color: isSaved ? Colors.amber : null,
                    ),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 38,
                      minHeight: 36,
                    ),
                    visualDensity: VisualDensity.compact,
                    tooltip: isSaved ? 'Remove Bookmark' : 'Add Bookmark',
                    onPressed: _toggleCurrentBookmark,
                  );
                },
              ),
              Tooltip(
                message: 'Tabs',
                child: InkWell(
                  onTap: _showTabsSheet,
                  borderRadius: BorderRadius.circular(8),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 4,
                    ),
                    child: Container(
                      width: 26,
                      height: 26,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        border: Border.all(
                          color: colorScheme.onSurfaceVariant,
                          width: 1.8,
                        ),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        '${_tabs.length}',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              PopupMenuButton<String>(
                icon: const Icon(Icons.more_vert, size: 20),
                padding: EdgeInsets.zero,
                onSelected: (value) async {
                  if (value == 'new_tab') {
                    _openNewTab(_homeUrl, switchToTab: true);
                  } else if (value == 'copy_url') {
                    await _copyCurrentUrl();
                  } else if (value == 'bookmarks') {
                    _showBookmarksSheet();
                  } else if (value == 'history') {
                    _showHistorySheet();
                  } else if (value == 'desktop') {
                    await _toggleDesktopMode();
                  } else if (value == 'adblocker') {
                    await _toggleAdBlocker();
                  } else if (value == 'block_apps') {
                    setState(() => _blockExternalApps = !_blockExternalApps);
                    if (!mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        behavior: SnackBarBehavior.floating,
                        content: Text(
                          _blockExternalApps
                              ? 'External app redirects blocked'
                              : 'External app redirects allowed',
                        ),
                        duration: const Duration(seconds: 2),
                      ),
                    );
                  } else if (value == 'safe_sniffer') {
                    await _toggleSafeSnifferMode();
                  } else if (value == 'reload') {
                    await tab.controller?.reload();
                  }
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(
                    value: 'new_tab',
                    child: Row(
                      children: [
                        Icon(Icons.add_box_outlined, size: 20),
                        SizedBox(width: 10),
                        Text('New Tab'),
                      ],
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'copy_url',
                    child: Row(
                      children: [
                        Icon(Icons.copy_outlined, size: 20),
                        SizedBox(width: 10),
                        Text('Copy URL'),
                      ],
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'bookmarks',
                    child: Row(
                      children: [
                        Icon(Icons.bookmarks_outlined, size: 20),
                        SizedBox(width: 10),
                        Text('Bookmarks'),
                      ],
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'history',
                    child: Row(
                      children: [
                        Icon(Icons.history, size: 20),
                        SizedBox(width: 10),
                        Text('History'),
                      ],
                    ),
                  ),
                  PopupMenuItem(
                    value: 'desktop',
                    child: Row(
                      children: [
                        Icon(
                          _isDesktopMode
                              ? Icons.smartphone
                              : Icons.desktop_mac,
                          size: 20,
                        ),
                        const SizedBox(width: 10),
                        Text(
                          _isDesktopMode ? 'Mobile Mode' : 'Desktop Mode',
                        ),
                      ],
                    ),
                  ),
                  PopupMenuItem(
                    value: 'adblocker',
                    child: Row(
                      children: [
                        Icon(
                          _adBlockerEnabled
                              ? Icons.shield
                              : Icons.shield_outlined,
                          size: 20,
                        ),
                        const SizedBox(width: 10),
                        Text(
                          _adBlockerEnabled
                              ? 'Ad-Blocker: ON'
                              : 'Ad-Blocker: OFF',
                        ),
                      ],
                    ),
                  ),
                  PopupMenuItem(
                    value: 'block_apps',
                    child: Row(
                      children: [
                        Icon(
                          _blockExternalApps
                              ? Icons.app_blocking
                              : Icons.open_in_browser,
                          size: 20,
                        ),
                        const SizedBox(width: 10),
                        Text(
                          _blockExternalApps
                              ? 'Block App Jumps: ON'
                              : 'Block App Jumps: OFF',
                        ),
                      ],
                    ),
                  ),
                  PopupMenuItem(
                    value: 'safe_sniffer',
                    child: Row(
                      children: [
                        Icon(
                          _safeSnifferMode
                              ? Icons.verified_user
                              : Icons.radar,
                          size: 20,
                        ),
                        const SizedBox(width: 10),
                        Text(
                          _safeSnifferMode
                              ? 'Safe Sniffer: ON'
                              : 'Safe Sniffer: OFF',
                        ),
                      ],
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'reload',
                    child: Row(
                      children: [
                        Icon(Icons.refresh, size: 20),
                        SizedBox(width: 10),
                        Text('Reload'),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final tab = _activeTab;
    final detectedCount = tab.detectedMedia.length;

    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            if (_isEditingUrl)
              _buildUrlEditorBar(context)
            else
              _buildBrowsingTopBar(context, tab),
            ValueListenableBuilder<double>(
              valueListenable: tab.loadProgressNotifier,
              builder: (_, progress, __) {
                if (progress <= 0 || progress >= 1.0) {
                  return const SizedBox.shrink();
                }
                return LinearProgressIndicator(value: progress, minHeight: 2);
              },
            ),
            Expanded(
              child: Stack(
                children: _allSlots.map((slot) {
                  final isActive = slot == tab && !slot.isClosed;
                  return Offstage(
                    key: ValueKey<String>('offstage_${slot.id}'),
                    offstage: !isActive,
                    child: _buildTabWebView(slot),
                  );
                }).toList(),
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
          detectedCount > 0
              ? '$detectedCount ${detectedCount == 1 ? 'Video' : 'Videos'}'
              : 'Detect Videos',
        ),
      ),
    );
  }
}
