import 'package:flutter/material.dart';

import 'screens/browser_screen.dart';
import 'screens/downloads_screen.dart';
import 'screens/library_screen.dart';
import 'services/download_service.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ArjVideoDownloaderApp());
}

class ArjVideoDownloaderApp extends StatefulWidget {
  const ArjVideoDownloaderApp({super.key});

  @override
  State<ArjVideoDownloaderApp> createState() => _ArjVideoDownloaderAppState();
}

class _ArjVideoDownloaderAppState extends State<ArjVideoDownloaderApp> {
  final DownloadService _downloadService = DownloadService();
  int _selectedIndex = 0;

  @override
  void initState() {
    super.initState();
    _downloadService.init();
  }

  @override
  void dispose() {
    _downloadService.dispose();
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
              downloadService: _downloadService,
              onOpenDownloads: () => setState(() => _selectedIndex = 1),
            ),
            DownloadsScreen(downloadService: _downloadService),
            LibraryScreen(downloadService: _downloadService),
          ],
        ),
        bottomNavigationBar: ListenableBuilder(
          listenable: _downloadService,
          builder: (context, _) {
            final activeCount = _downloadService.activeDownloads.length;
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
                const NavigationDestination(
                  icon: Icon(Icons.video_library_outlined),
                  selectedIcon: Icon(Icons.video_library),
                  label: 'Library',
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
