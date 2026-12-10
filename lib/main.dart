import 'dart:async';

import 'package:flutter/material.dart';

import 'core/theme.dart';
import 'screens/home_screen.dart';
import 'services/config.dart';
import 'services/download_manager.dart';
import 'services/engine.dart';
import 'services/history_store.dart';
import 'services/storage.dart';
void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final config = await AppConfig.load();
  final history = HistoryStore(config.prefs);
  final manager = DownloadManager(history: history, prefs: config.prefs);
  // Antrian + jadwal dari sesi sebelumnya dipulihkan sebelum UI tampil.
  unawaited(manager.restore());
  // File unduhan lama yang masih di akar folder ZaveDown (sebelum fitur
  // subfolder) dipindah ke image/video/audio/files, dan jejak galerinya
  // diarahkan ke lokasi baru.
  unawaited(_migrateLegacyFiles(history));
  runApp(ZaveDownApp(config: config, history: history, manager: manager));
}

Future<void> _migrateLegacyFiles(HistoryStore history) async {
  try {
    final root = await PublicStorage.saveRoot();
    final moves = <LegacyMove>[...PublicStorage.migrateRoot(root)];
    // Versi lama sempat menaruh media di Pictures/Movies/Music; sekarang semua
    // unduhan tinggal di Download/ZaveDown, jadi file lama dipindahkan balik.
    if (PublicStorage.granted) {
      moves.addAll(PublicStorage.migrateLegacyRoots(
        root,
        PublicStorage.legacyMediaRoots(root),
      ));
    }
    if (moves.isEmpty) return;
    final byFrom = {for (final m in moves) m.from: m.to};
    for (final r in List<HistoryRecord>.from(history.records)) {
      final to = byFrom[r.path];
      if (to != null) await history.relocate(r.path, to);
    }
    // Indeks ulang lokasi baru supaya Galeri tidak menunjuk path lama.
    for (final m in moves) {
      await PublicStorage.scanMedia(m.to);
    }
  } catch (_) {
    // Migrasi gagal: biarkan, jangan sampai menghalangi app dibuka.
  }
}

class ZaveDownApp extends StatefulWidget {
  const ZaveDownApp({
    super.key,
    required this.config,
    required this.history,
    required this.manager,
  });

  final AppConfig config;
  final HistoryStore history;
  final DownloadManager manager;

  @override
  State<ZaveDownApp> createState() => _ZaveDownAppState();
}

class _ZaveDownAppState extends State<ZaveDownApp> {
  late ThemeMode _mode;
  late final DownloadEngine _engine;

  @override
  void initState() {
    super.initState();
    _engine = DownloadEngine(teraboxCookie: widget.config.teraboxCookie);
    _mode = _parseMode(widget.config.themeMode);
  }

  ThemeMode _parseMode(String value) => switch (value) {
        'light' => ThemeMode.light,
        'dark' => ThemeMode.dark,
        _ => ThemeMode.system,
      };

  void _setMode(ThemeMode mode) {
    setState(() => _mode = mode);
    widget.config.themeMode = switch (mode) {
      ThemeMode.light => 'light',
      ThemeMode.dark => 'dark',
      ThemeMode.system => 'system',
    };
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ZaveDown',
      debugShowCheckedModeBanner: false,
      theme: ZavTheme.light(),
      darkTheme: ZavTheme.dark(),
      themeMode: _mode,
      home: HomeScreen(
        config: widget.config,
        engine: _engine,
        history: widget.history,
        manager: widget.manager,
        themeMode: _mode,
        onThemeMode: _setMode,
      ),
    );
  }
}
