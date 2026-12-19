import 'package:flutter/material.dart';

import 'screens/browser_screen.dart';
import 'screens/downloads_screen.dart';
import 'screens/library_screen.dart';
import 'services/bookmark_service.dart';
import 'services/download_service.dart';
import 'services/history_service.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ArjVideoDownloaderApp());
}

class ArjVideoDownloaderApp extends StatefulWidget {
  const ArjVideoDownloaderApp({super.key});

  @override
  State<ArjVideoDownloaderApp> createState() => _ArjVideoDownloaderAppState();
}

class _ArjVideoDownloaderAppState extends State<ArjVideoDownloaderApp>
    with WidgetsBindingObserver {
  final GlobalKey<BrowserScreenState> _browserKey =
      GlobalKey<BrowserScreenState>();
  final DownloadService _downloadService = DownloadService();
  final BookmarkService _bookmarkService = BookmarkService();
  final HistoryService _historyService = HistoryService();
  int _selectedIndex = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _downloadService.init();
    _bookmarkService.init();
    _historyService.init();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _downloadService.onAppResumed();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _downloadService.onAppBackgrounded();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _downloadService.dispose();
    _bookmarkService.dispose();
    _historyService.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ARJ Video Downloader',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.indigo),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.indigo,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      themeMode: ThemeMode.system,
      home: Scaffold(
        body: IndexedStack(
          index: _selectedIndex,
          children: [
            BrowserScreen(
              key: _browserKey,
              downloadService: _downloadService,
              bookmarkService: _bookmarkService,
              historyService: _historyService,
              onOpenDownloads: () => setState(() => _selectedIndex = 1),
            ),
            DownloadsScreen(
              downloadService: _downloadService,
              onOpenWebsite: (url) {
                setState(() => _selectedIndex = 0);
                _browserKey.currentState?.openUrlInNewTab(url);
              },
            ),
            LibraryScreen(downloadService: _downloadService),
          ],
        ),
        bottomNavigationBar: ListenableBuilder(
          listenable: _downloadService,
          builder: (context, _) {
            final activeCount = _downloadService.activeDownloads.length;
            final vaultCount = _downloadService.completedDownloads.length;
            return NavigationBar(
              selectedIndex: _selectedIndex,
              onDestinationSelected: (idx) =>
                  setState(() => _selectedIndex = idx),
              destinations: [
                const NavigationDestination(
                  icon: Icon(Icons.public_outlined),
                  selectedIcon: Icon(Icons.public),
                  label: 'Browser',
                ),
                NavigationDestination(
                  icon: Badge(
                    isLabelVisible: activeCount > 0,
                    label: Text('$activeCount'),
                    child: const Icon(Icons.downloading_outlined),
                  ),
                  selectedIcon: const Icon(Icons.downloading),
                  label: 'Downloads',
                ),
                NavigationDestination(
                  icon: Badge(
                    isLabelVisible: vaultCount > 0,
                    label: Text('$vaultCount'),
                    child: const Icon(Icons.lock_outline),
                  ),
                  selectedIcon: Badge(
                    isLabelVisible: vaultCount > 0,
                    label: Text('$vaultCount'),
                    child: const Icon(Icons.lock),
                  ),
                  label: 'Private',
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
