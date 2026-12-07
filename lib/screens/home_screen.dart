import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/anim.dart';
import '../core/theme.dart';
import '../core/ui.dart';
import '../models/media.dart';
import '../services/config.dart';
import '../services/download_manager.dart';
import '../services/engine.dart';
import '../services/history_store.dart';
import '../services/http_client.dart';
import '../services/link_tools.dart';
import '../services/platform.dart';
import '../services/promo.dart';
import '../services/providers/provider.dart';
import '../services/share_intake.dart';
import '../services/storage.dart';
import '../services/updater.dart';
import '../widgets/howto.dart';
import '../widgets/permissions.dart';
import '../widgets/promo_carousel.dart';
import 'about_screen.dart';
import 'backup_screen.dart';
import 'bulk_rename_screen.dart';
import 'compressor_screen.dart';
import 'converter_screen.dart';
import 'gallery_cleaner_screen.dart';
import 'am_preset_screen.dart';
import 'lyric_studio_screen.dart';
import 'gallery_screen.dart';
import 'gif_screen.dart';
import 'hd_screen.dart';
import 'poster_screen.dart';
import 'queue_screen.dart';
import 'result_screen.dart';
import 'search_screen.dart';
import 'slide_studio_screen.dart';
import 'send_to_pc_screen.dart';
import 'settings_screen.dart';
import 'status_hd_screen.dart';
import 'tools_screen.dart';
import 'update_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.config,
    required this.engine,
    required this.history,
    required this.manager,
    required this.themeMode,
    required this.onThemeMode,
  });

  final AppConfig config;
  final DownloadEngine engine;
  final HistoryStore history;
  final DownloadManager manager;
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeMode;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final _controller = TextEditingController();
  bool _busy = false;
  String _status = '';
  late List<String> _history;

  /// A link sitting in the clipboard that the user hasn't pasted yet.
  String? _clipUrl;

  /// Status mirror (dicek dari /healthz). null = belum tahu.
  bool? _serverOk;
  String? _serverVersion;

  /// Iklan slide dari server (`/promo.json`); kosong = tidak ditampilkan.
  List<PromoSlide> _promos = const [];
  int? _serverLatencyMs;
  DateTime? _serverCheckedAt;

  /// Hasil cek izin simpan terakhir (dipakai waktu app resume dari Settings).
  bool _storageGranted = false;

  /// (icon, label, live) — `live` means the engine handles it (via the API).
  /// (icon, label, live) — `live` means a provider in the engine chain can
  /// actually resolve it. A platform only claims support when it truly does:
  /// the old list advertised CapCut/Spotify/VK/Streamable, which always failed.
  static const _platforms = <(IconData, String, bool)>[
    (Icons.music_note, 'TikTok', true),
    (Icons.play_circle_outline, 'YouTube', true),
    (Icons.facebook, 'Facebook', true),
    (Icons.close, 'Twitter/X', true),
    (Icons.camera_alt_outlined, 'Instagram', true),
    (Icons.push_pin_outlined, 'Pinterest', true),
    (Icons.cloud_queue, 'TeraBox', true),
    (Icons.link, 'Link langsung', true),
    (Icons.reddit, 'Reddit', true),
    (Icons.ondemand_video_outlined, 'Dailymotion', true),
    (Icons.graphic_eq, 'SoundCloud', false),
    (Icons.library_music_outlined, 'Spotify', false),
    (Icons.add_to_drive, 'Google Drive', false),
    (Icons.cloud_outlined, 'Mega', false),
  ];

  @override
  void initState() {
    super.initState();
    _history = widget.config.history;
    _loadPromos();
    WidgetsBinding.instance.addObserver(this);
    ShareIntake.listen(onText: _handleSharedText, onShortcut: _handleShortcut);
    ShareIntake.take().then((pending) {
      if (!mounted) return;
      final text = pending.text;
      if (text != null && text.trim().isNotEmpty) _handleSharedText(text);
      final shortcut = pending.shortcut;
      if (shortcut != null) _handleShortcut(shortcut);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      // Izin simpan diminta DI AWAL (bukan pas mau unduh): Android 11+ membuka
      // layar "akses semua file", Android 6–10 memunculkan dialog biasa.
      _storageGranted = await askStoragePermissionOnStart(context, widget.config);
      if (!mounted) return;
      // The update check runs FIRST and unconditionally — it is what gates the
      // download buttons, so a first launch must not skip it. (The old code
      // returned early after the dev notice, which is exactly how "the update
      // never shows up on open" happens.)
      await checkAndPromptUpdate(context, widget.config);
      if (!mounted) return;
      if (widget.config.devNoticeDue) {
        // Tandai SEBELUM dialog tampil: kalau app ditutup paksa saat popup
        // terbuka, jangan muncul lagi di buka berikutnya (maks 1×/24 jam).
        await widget.config.markDevNoticeShown();
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => const _DevNotice(),
        );
      }
      if (!mounted) return;
      _checkClipboard();
      _checkServer();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    _checkStorageOnResume();
    _checkClipboard();
    _checkUpdateOnResume();
    _checkServer();
  }

  /// Status nyata dari mirror — dulu tulisan "SYSTEM STATUS: ACTIVE" statis,
  /// padahal server bisa saja sedang mati.
  Future<void> _checkServer() async {
    final watch = Stopwatch()..start();
    try {
      final res = await getUrl('$kZavedownWeb/healthz',
          timeout: const Duration(seconds: 8));
      watch.stop();
      String? version;
      if (res.statusCode == 200) {
        try {
          version = (jsonDecode(res.body) as Map)['version']?.toString();
        } catch (_) {}
      }
      if (!mounted) return;
      setState(() {
        _serverOk = res.statusCode == 200;
        _serverVersion = version;
        _serverLatencyMs = watch.elapsedMilliseconds;
        _serverCheckedAt = DateTime.now();
      });
    } catch (_) {
      watch.stop();
      if (mounted) {
        setState(() {
          _serverOk = false;
          _serverLatencyMs = null;
          _serverCheckedAt = DateTime.now();
        });
      }
    }
  }

  /// Iklan slide: dimuat dari cache/server sekali saat buka, di-refresh saat
  /// tarik-untuk-menyegarkan. Server bisa menambah iklan tanpa rilis APK.
  Future<void> _loadPromos({bool refresh = false}) async {
    final slides = refresh
        ? await PromoFeed.refresh(widget.config.prefs)
        : await PromoFeed.load(widget.config.prefs);
    if (!mounted) return;
    setState(() => _promos = slides);
  }

  Future<void> _openPromo(PromoSlide slide) async {
    final ok = await launchUrl(Uri.parse(slide.url),
        mode: LaunchMode.externalApplication);
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Tidak bisa membuka ${Uri.parse(slide.url).host}')),
      );
    }
  }

  /// Tutup satu iklan (30 hari); sisanya tetap bergeser.
  Future<void> _dismissPromo(PromoSlide slide) async {
    await PromoFeed.dismiss(widget.config.prefs, slide.id);
    if (!mounted) return;
    setState(() {
      _promos = _promos.where((p) => p.id != slide.id).toList();
    });
  }

  /// Tarik-untuk-menyegarkan: cek mirror + update tanpa menutup app.
  Future<void> _refresh() async {
    await Future.wait([
      _checkServer(),
      _checkClipboard(),
      _loadPromos(refresh: true),
      checkAndPromptUpdate(context, widget.config),
    ]);
    if (!mounted) return;
    setState(() => _history = widget.config.history);
  }

  /// User habis balik dari layar izin Android 11+ — kalau sudah diizinkan,
  /// kasih tahu sekali.
  Future<void> _checkStorageOnResume() async {
    if (_storageGranted) return;
    final st = await PublicStorage.status();
    if (!mounted || !st.granted) return;
    _storageGranted = true;
    zavToast(context, 'Izin file aktif — hasil masuk Download/ZaveDown');
  }

  /// A release published while the app sat in the background has to pop up the
  /// next time the app comes back — a cold start already checks on launch, a
  /// resume used to only re-read the clipboard.
  Future<void> _checkUpdateOnResume() async {
    if (!mounted || updateGate.value != null) return;
    final ago = DateTime.now().millisecondsSinceEpoch - widget.config.lastUpdateCheck;
    if (ago >= 0 && ago < Updater.autoCheckInterval.inMilliseconds) return;
    await checkAndPromptUpdate(context, widget.config);
  }

  /// Surfaces a link from the clipboard as a one-tap chip. Copying a link and
  /// reopening the app is the normal flow, so this saves the paste step.
  Future<void> _checkClipboard() async {
    if (!widget.config.autoClipboard) {
      if (_clipUrl != null && mounted) setState(() => _clipUrl = null);
      return;
    }
    final data = await Clipboard.getData('text/plain');
    final text = data?.text?.trim() ?? '';
    String? url;
    for (final word in text.split(RegExp(r'\s+'))) {
      if (looksLikeUrl(word)) {
        url = word;
        break;
      }
    }
    if (!mounted) return;
    if (url == null || url == _controller.text.trim()) {
      if (_clipUrl != null) setState(() => _clipUrl = null);
      return;
    }
    if (_clipUrl != url) setState(() => _clipUrl = url);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller.dispose();
    super.dispose();
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData('text/plain');
    final text = data?.text?.trim();
    if (text == null || text.isEmpty) {
      zavToast(context, 'Clipboard kosong');
      return;
    }
    _controller.text = text;
    setState(() {});
  }

  /// Ambil SEMUA link dari clipboard, isi kolom, lalu langsung submit.
  /// Caption Instagram/TikTok sering berisi beberapa tautan sekaligus.
  Future<void> _pasteAll() async {
    final data = await Clipboard.getData('text/plain');
    final links = extractUrls(data?.text ?? '');
    if (links.isEmpty) {
      zavToast(context, 'Tidak ada link di clipboard');
      return;
    }
    _controller.text = links.join('\n');
    setState(() {});
    if (links.length == 1) {
      await _submitSingle(links.first);
    } else {
      await _submitBatch(links);
    }
  }

  void _openQueue() {
    Navigator.of(context).push(
      zavRoute(QueueScreen(manager: widget.manager)),
    );
  }

  void _openGallery() {
    Navigator.of(context).push(
      zavRoute(GalleryScreen(history: widget.history)),
    );
  }

  void _openSearch() {
    Navigator.of(context).push(zavRoute(SearchScreen(
      config: widget.config,
      engine: widget.engine,
      manager: widget.manager,
    )));
  }

  void _openStatusHd() {
    Navigator.of(context).push(zavRoute(const StatusHdScreen()));
  }

  void _openPoster() {
    Navigator.of(context).push(zavRoute(const PosterScreen()));
  }

  void _openHd() {
    Navigator.of(context).push(zavRoute(const HdScreen()));
  }

  void _openSendToPc() {
    Navigator.of(context).push(zavRoute(SendToPcScreen(history: widget.history)));
  }

  void _openAbout() {
    Navigator.of(context).push(zavRoute(const AboutScreen()));
  }

  void _openTools() {
    Navigator.of(context).push(zavRoute(ToolsScreen(
      config: widget.config,
      engine: widget.engine,
      manager: widget.manager,
      history: widget.history,
    )));
  }

  void _openCompressor() => Navigator.of(context)
      .push(zavRoute(CompressorScreen(history: widget.history)));

  void _openConverter() => Navigator.of(context)
      .push(zavRoute(ConverterScreen(history: widget.history)));

  void _openGif() =>
      Navigator.of(context).push(zavRoute(GifScreen(history: widget.history)));

  void _openSlideStudio() => Navigator.of(context)
      .push(zavRoute(SlideStudioScreen(history: widget.history)));

  /// Preset AM: tempel efek gaya Alight Motion ke video, dirender di server.
  void _openAmPreset() {
    Navigator.of(context).push(zavRoute(const AmPresetScreen()));
  }

  /// Studio Lirik: pilih lagu + lirik, render MP4 di server (90 variant).
  void _openLyricStudio() {
    Navigator.of(context).push(zavRoute(const LyricStudioScreen()));
  }

  void _openCleaner() => Navigator.of(context)
      .push(zavRoute(GalleryCleanerScreen(history: widget.history)));

  void _openBulkRename() => Navigator.of(context)
      .push(zavRoute(BulkRenameScreen(history: widget.history)));

  void _openBackup() => Navigator.of(context).push(zavRoute(
        BackupScreen(config: widget.config, history: widget.history),
      ));

  Future<void> _openDownloadFolder() async {
    final dir = await PublicStorage.downloadsDir();
    if (!mounted) return;
    if (dir == null) {
      zavToast(context, 'Izin folder belum aktif — buka Pengaturan');
      return;
    }
    await OpenFilex.open(dir.path);
  }

  /// Link dari share sheet Android — langsung diresolusi tanpa mengetik.
  void _handleSharedText(String raw) {
    final link = raw
        .split(RegExp(r'\s+'))
        .firstWhere(looksLikeUrl, orElse: () => '');
    if (link.isEmpty) {
      if (mounted) zavToast(context, 'Teks yang dibagikan bukan link');
      return;
    }
    _controller.text = link;
    _submit(link);
  }

  /// Shortcut long-press ikon.
  void _handleShortcut(String id) {
    if (id == 'search') {
      _openSearch();
      return;
    }
    if (id == 'queue') {
      _openQueue();
      return;
    }
    if (id == 'paste') {
      Clipboard.getData('text/plain').then((data) {
        final text = data?.text ?? '';
        if (!mounted) return;
        if (text.trim().isEmpty) {
          zavToast(context, 'Clipboard kosong — salin link dulu');
          return;
        }
        _handleSharedText(text);
      });
    }
  }

  Future<void> _submit([String? preset]) async {
    final raw = (preset ?? _controller.text).trim();
    final found = raw.split(RegExp(r'\s+')).where(looksLikeUrl).toList();
    // Dedupe dulu: satu link dobel di daftar tempel tidak boleh masuk antrian
    // dua kali, dan urutan yang diketik tetap dipertahankan.
    final seen = <String>{};
    final links = <String>[];
    for (final link in found) {
      if (seen.add(link)) links.add(link);
    }
    if (links.isEmpty) {
      zavToast(context, 'Tempel link yang valid dulu');
      return;
    }
    if (links.length == 1) {
      FocusScope.of(context).unfocus();
      await _submitSingle(links.first);
    } else {
      FocusScope.of(context).unfocus();
      await _submitBatch(links);
    }
  }

  Future<void> _submitSingle(String url) async {
    setState(() {
      _busy = true;
      _status = 'Menghubungi sumber…';
    });

    try {
      final result = await widget.engine.resolve(url);
      await widget.config.addHistory(url);
      final duplicate = widget.history.hasSource(result.sourceUrl ?? url);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _history = widget.config.history;
        _status = '';
      });
      if (duplicate) {
        zavToast(context, 'Link ini sudah pernah diunduh — cek Galeri');
      }
      await Navigator.of(context).push(zavRoute(ResultScreen(
        result: result,
        config: widget.config,
        manager: widget.manager,
      )));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = '';
      });
      final msg = e is ResolveError ? e.message : e.toString();
      _showError(msg);
    }
  }

  Future<void> _submitBatch(List<String> links) async {
    setState(() {
      _busy = true;
      _status = 'Menyelesaikan 0/${links.length}…';
    });

    var ok = 0;
    var failed = 0;
    var skipped = 0;
    for (var i = 0; i < links.length; i++) {
      if (!mounted) return;
      setState(() => _status = 'Menyelesaikan ${i + 1}/${links.length}…');
      if (widget.history.hasSource(links[i])) {
        skipped++;
        continue;
      }
      try {
        final result = await widget.engine.resolve(links[i]);
        widget.manager.enqueue(result, bestOption(result));
        await widget.config.addHistory(links[i]);
        ok++;
      } catch (_) {
        failed++;
      }
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _status = '';
      _history = widget.config.history;
    });
    final parts = <String>[
      '$ok link masuk antrian',
      if (skipped > 0) '$skipped sudah ada',
      if (failed > 0) '$failed gagal',
    ];
    zavToast(context, parts.join(', '));
    _openQueue();
  }

  void _showError(String message) {
    showDialog<void>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: Theme.of(context).brightness == Brightness.dark
            ? ZavColors.darkCard
            : ZavColors.card,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.zero,
          side: BorderSide(color: ZavColors.ink, width: 2),
        ),
        title: const Text('Gagal mengambil link',
            style: TextStyle(fontFamily: 'Anton', letterSpacing: 0.5)),
        content: SingleChildScrollView(
          child: Text(message,
              style: const TextStyle(fontFamily: 'DMMono', fontSize: 12, height: 1.5)),
        ),
        actions: [
          NeoButton(
            label: 'Tutup',
            filled: true,
            small: true,
            onTap: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      body: Stack(
        children: [
          DotBackground(
            child: SafeArea(
              child: Column(
                children: [
                  ListenableBuilder(
                    listenable: widget.manager,
                    builder: (context, _) => NeoHeader(
                      title: 'ZaveDown',
                      actions: [
                        IconSquare(icon: Icons.search, onTap: _openSearch),
                        IconSquare(
                          icon: Icons.download_for_offline_outlined,
                          badge: widget.manager.activeCount,
                          onTap: _openQueue,
                        ),
                        IconSquare(icon: Icons.photo_library_outlined, onTap: _openGallery),
                        IconSquare(icon: Icons.info_outline, onTap: _openAbout),
                        IconSquare(
                          icon: Icons.settings,
                          onTap: () async {
                            await Navigator.of(context).push(zavRoute(
                              SettingsScreen(
                                config: widget.config,
                                history: widget.history,
                                themeMode: widget.themeMode,
                                onThemeMode: widget.onThemeMode,
                              ),
                            ));
                            setState(() {});
                          },
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: RefreshIndicator(
                      color: ZavColors.accent,
                      onRefresh: _refresh,
                      child: ListView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: const EdgeInsets.fromLTRB(16, 18, 16, 40),
                        children: [
                        _hero(dark),
                        const SizedBox(height: 14),
                        _statusBar(dark),
                        if (_promos.isNotEmpty) ...[
                          const SizedBox(height: 14),
                          PromoCarousel(
                            slides: _promos,
                            onOpen: _openPromo,
                            onDismiss: _dismissPromo,
                          ),
                        ],
                        const SizedBox(height: 12),
                        _queueBanner(dark),
                        const SizedBox(height: 18),
                        ValueListenableBuilder<UpdateInfo?>(
                          valueListenable: updateGate,
                          builder: (_, pending, __) =>
                              pending == null ? const SizedBox.shrink() : _updateBanner(pending),
                        ),
                        _inputCard(),
                        const SizedBox(height: 16),
                        _platformMarquee(),
                        const SizedBox(height: 18),
                        _libraryStats(dark),
                        const SizedBox(height: 18),
                        _statusHdCard(dark),
                        const SizedBox(height: 10),
                        _toolCard(
                          dark,
                          badge: 'LV',
                          title: 'STUDIO LIRIK',
                          subtitle:
                              'Lagu + lirik jadi video 9:16. 30 gaya 3D '
                              'sinematik, dirender di server.',
                          onTap: _openLyricStudio,
                          color: const Color(0xFF7A5AF8),
                        ),
                        const SizedBox(height: 10),
                        _toolCard(
                          dark,
                          badge: 'AM',
                          title: 'PRESET AM',
                          subtitle:
                              'Tempel efek gaya Alight Motion ke videomu — zoom '
                              'punch, shake, glitch, VHS. Resolusi tetap.',
                          onTap: _openAmPreset,
                          color: const Color(0xFFF02719),
                        ),
                        const SizedBox(height: 10),
                        _toolCard(
                          dark,
                          badge: 'PL',
                          title: 'POSTER LAGU',
                          subtitle:
                              '4 kartu pemutar musik 3D di sekeliling fotomu. '
                              'Ukuran poster ikut rasio fotonya (9:16, 1:1, 4:5, …).',
                          onTap: _openPoster,
                          color: const Color(0xFF8E5CF7),
                        ),
                        const SizedBox(height: 10),
                        _toolCard(
                          dark,
                          badge: 'HD',
                          title: 'HD FOTO & VIDEO 2×',
                          subtitle:
                              'Foto di-upscale 2× di HP. Video 2× di server '
                              'render (lanczos + unsharp), hasilnya bisa di-share.',
                          onTap: _openHd,
                          color: const Color(0xFF2E9E6B),
                        ),
                        const SizedBox(height: 10),
                        _toolCard(
                          dark,
                          badge: 'PC',
                          title: 'KIRIM KE PC',
                          subtitle:
                              'HP jadi server Wi-Fi kecil: buka alamatnya di '
                              'browser PC, unduh file tanpa kabel.',
                          onTap: _openSendToPc,
                          color: const Color(0xFF2F6BFF),
                        ),
                        const SizedBox(height: 10),
                        _toolCard(
                          dark,
                          badge: 'TK',
                          title: 'PERKAKAS',
                          subtitle:
                              'Ekstrak banyak link, bersihkan tautan, estimasi '
                              'ukuran, nama file aman, ringkasan galeri.',
                          onTap: _openTools,
                          color: const Color(0xFFE2762D),
                        ),
                        const SizedBox(height: 24),
                        _toolsGrid(dark),
                        if (_history.isNotEmpty) ...[
                          const SizedBox(height: 24),
                          _historySection(dark),
                        ],
                        const SizedBox(height: 30),
                        const HowToSection(),
                        const SizedBox(height: 30),
                        const FeatureGrid(),
                        const SizedBox(height: 30),
                        _aboutStrip(dark),
                        const SizedBox(height: 22),
                        _footer(dark),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (_busy) LoadingOverlay(label: _status.isEmpty ? 'Memproses' : _status),
        ],
      ),
    );
  }

  /// Kartu pintu masuk fitur tambahan (poster, HD foto/video).
  Widget _toolCard(
    bool dark, {
    required String badge,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    Color? color,
  }) {
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    final sub = dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg;
    return NeoCard(
      padding: const EdgeInsets.all(12),
      offset: ZavTheme.shadowBtn,
      onTap: onTap,
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            alignment: Alignment.center,
            color: color ?? ZavColors.accent,
            child: Text(badge,
                style: const TextStyle(
                    fontFamily: 'Anton',
                    fontSize: 15,
                    color: Colors.white)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: TextStyle(
                        fontFamily: 'Anton',
                        fontSize: 15,
                        letterSpacing: 0.4,
                        color: line)),
                const SizedBox(height: 2),
                Text(subtitle,
                    style: TextStyle(
                        fontFamily: 'DMMono',
                        fontSize: 9.5,
                        height: 1.5,
                        color: sub)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Icon(Icons.chevron_right, size: 20, color: line),
        ],
      ),
    );
  }

  /// Ringkasan antrian di beranda: kalau ada unduhan jalan, tampilkan judul
  /// dan progresnya tanpa harus membuka layar Unduhan.
  Widget _queueBanner(bool dark) {
    return ListenableBuilder(
      listenable: widget.manager,
      builder: (context, _) {
        final active = widget.manager.tasks.where((t) => t.isActive).toList();
        if (active.isEmpty) return const SizedBox.shrink();
        final current = active.firstWhere(
          (t) => t.status == TaskStatus.downloading,
          orElse: () => active.first,
        );
        final progress = current.progress;
        final line = dark ? ZavColors.darkInk : ZavColors.ink;
        return Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: NeoCard(
            padding: const EdgeInsets.all(12),
            onTap: _openQueue,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      widget.manager.isPaused
                          ? Icons.pause_circle_outline
                          : Icons.downloading,
                      size: 16,
                      color: ZavColors.accent,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      widget.manager.isPaused
                          ? 'ANTRIAN DIJEDA'
                          : '${active.length} UNDUHAN AKTIF',
                      style: TextStyle(
                          fontFamily: 'DMMono',
                          fontSize: 9.5,
                          letterSpacing: 0.8,
                          fontWeight: FontWeight.w500,
                          color: line),
                    ),
                    const Spacer(),
                    const Text('LIHAT',
                        style: TextStyle(
                            fontFamily: 'DMMono',
                            fontSize: 9,
                            color: ZavColors.accent)),
                  ],
                ),
                const SizedBox(height: 5),
                Text(current.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11)),
                if (progress != null) ...[
                  const SizedBox(height: 6),
                  LinearProgressIndicator(
                    value: progress.fraction,
                    minHeight: 6,
                    backgroundColor: ZavColors.accent.withValues(alpha: 0.15),
                    valueColor:
                        const AlwaysStoppedAnimation(ZavColors.accent),
                  ),
                  const SizedBox(height: 3),
                  Text(progress.detailLine,
                      style: const TextStyle(
                          fontFamily: 'DMMono', fontSize: 8.5)),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  /// Statistik galeri + pintasan folder unduhan.
  Widget _libraryStats(bool dark) {
    return ListenableBuilder(
      listenable: widget.history,
      builder: (context, _) {
        final (files, bytes) = widget.history.totals;
        final favorites =
            widget.history.records.where((r) => r.favorite).length;
        final muted = dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg;
        Widget stat(String value, String label) => Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(value,
                    style: TextStyle(
                        fontFamily: 'Anton',
                        fontSize: 15,
                        letterSpacing: 0.3,
                        color: dark ? ZavColors.darkInk : ZavColors.ink)),
                Text(label,
                    style: TextStyle(
                        fontFamily: 'DMMono',
                        fontSize: 8,
                        letterSpacing: 0.6,
                        color: muted)),
              ],
            );
        return NeoCard(
          padding: const EdgeInsets.all(12),
          onTap: _openGallery,
          child: Row(
            children: [
              stat('$files', 'FILE'),
              const SizedBox(width: 18),
              stat(formatBytes(bytes), 'UKURAN'),
              const SizedBox(width: 18),
              stat('$favorites', 'FAVORIT'),
              const Spacer(),
              GestureDetector(
                onTap: _openDownloadFolder,
                child: const Icon(Icons.folder_open_outlined,
                    size: 20, color: ZavColors.accent),
              ),
            ],
          ),
        );
      },
    );
  }

  /// Pintu masuk alat-alat kecil (bukan Status HD / Perkakas).
  Widget _toolsGrid(bool dark) {
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text('ALAT LAIN',
                style: TextStyle(
                    fontFamily: 'Anton',
                    fontSize: 15,
                    letterSpacing: 0.5,
                    color: line)),
            const Spacer(),
            Text('7 ALAT',
                style: TextStyle(
                    fontFamily: 'DMMono',
                    fontSize: 9,
                    color: dark
                        ? const Color(0xFFB4B4B8)
                        : ZavColors.mutedFg)),
          ],
        ),
        const SizedBox(height: 10),
        GridView.count(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          crossAxisCount: 2,
          crossAxisSpacing: 10,
          mainAxisSpacing: 10,
          childAspectRatio: 1.55,
          children: [
            _miniTool(Icons.photo_size_select_large, 'KOMPRES',
                'Perkecil foto', _openCompressor, const Color(0xFF8E5CF7)),
            _miniTool(Icons.swap_horiz, 'KONVERSI', 'JPG ↔ PNG', _openConverter,
                const Color(0xFF2F6BFF)),
            _miniTool(Icons.gif_box_outlined, 'GIF', 'Foto → animasi', _openGif,
                const Color(0xFFD64C7F)),
            _miniTool(Icons.movie_creation_outlined, 'SLIDE STUDIO',
                'Foto → MP4', _openSlideStudio, const Color(0xFF2E9E6B)),
            _miniTool(Icons.cleaning_services_outlined, 'PEMBERSIH',
                'Duplikat & file hilang', _openCleaner, const Color(0xFFE2762D)),
            _miniTool(Icons.drive_file_rename_outline, 'GANTI NAMA',
                'Massal dengan pola', _openBulkRename, const Color(0xFF9A6B3F)),
            _miniTool(Icons.cloud_upload_outlined, 'BACKUP', 'Setelan & favorit',
                _openBackup, const Color(0xFF3B8A8A)),
          ],
        ),
      ],
    );
  }

  Widget _miniTool(IconData icon, String title, String subtitle,
      VoidCallback onTap, Color color) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return NeoCard(
      padding: const EdgeInsets.all(10),
      onTap: onTap,
      offset: ZavTheme.shadowBtn,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            width: 26,
            height: 26,
            alignment: Alignment.center,
            color: color,
            child: Icon(icon, size: 15, color: Colors.white),
          ),
          const SizedBox(height: 7),
          Text(title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontFamily: 'Anton',
                  fontSize: 11.5,
                  letterSpacing: 0.2,
                  color: dark ? ZavColors.darkInk : ZavColors.ink)),
          Text(subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontFamily: 'DMMono',
                  fontSize: 8,
                  color: dark
                      ? const Color(0xFFB4B4B8)
                      : ZavColors.mutedFg)),
        ],
      ),
    );
  }

  /// Entry point for the WhatsApp Status HD render (panel + bot round trip).
  Widget _statusHdCard(bool dark) {
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    return NeoCard(
      padding: const EdgeInsets.all(12),
      offset: ZavTheme.shadowBtn,
      onTap: _openStatusHd,
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            alignment: Alignment.center,
            color: ZavColors.accent,
            child: const Text('HD',
                style: TextStyle(
                    fontFamily: 'Anton',
                    fontSize: 16,
                    color: Colors.white)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('STATUS HD 1080p 60fps',
                    style: TextStyle(
                        fontFamily: 'Anton',
                        fontSize: 15,
                        letterSpacing: 0.4,
                        color: line)),
                const SizedBox(height: 2),
                Text('Upload video di app, pilih 1080p/720p 60fps, bot WhatsApp '
                    'kirim hasilnya balik + tips biar tidak kekompres.',
                    style: TextStyle(
                        fontFamily: 'DMMono',
                        fontSize: 9.5,
                        height: 1.5,
                        color: dark
                            ? const Color(0xFFB4B4B8)
                            : ZavColors.mutedFg)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Icon(Icons.chevron_right, size: 20, color: line),
        ],
      ),
    );
  }

  Widget _hero(bool dark) {
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        StaggerText(
          'SATU APP,',
          style: TextStyle(
            fontFamily: 'Anton',
            fontSize: 38,
            height: 1.02,
            letterSpacing: 0.5,
            color: line,
          ),
        ),
        StaggerText(
          'SEMUA VIDEO',
          delay: 260,
          style: TextStyle(
            fontFamily: 'Anton',
            fontSize: 38,
            height: 1.02,
            letterSpacing: 0.5,
            color: ZavColors.accent,
          ),
        ),
        const SizedBox(height: 10),
        EnterFade(
          delay: const Duration(milliseconds: 620),
          child: Text(
            'Tempel link TikTok, Instagram, X, YouTube, Facebook, Pinterest, '
            'TeraBox — atau cari langsung di dalam app. Resolusi jalan di HP, '
            'tanpa watermark, tanpa iklan.',
            style: TextStyle(
              fontFamily: 'DMMono',
              fontSize: 11.5,
              height: 1.6,
              color: dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg,
            ),
          ),
        ),
      ],
    );
  }

  Widget _statusBar(bool dark) {
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    return EnterFade(
      delay: const Duration(milliseconds: 140),
      child: GestureDetector(
        onTap: _showServerSheet,
        behavior: HitTestBehavior.opaque,
        child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: dark ? ZavColors.darkCard : ZavColors.card,
          border: Border.all(color: line, width: 2),
        ),
        child: Row(
          children: [
            const PulsingDot(),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _serverOk == null
                    ? 'SYSTEM STATUS: CHECKING…'
                    : (_serverOk!
                        ? 'SYSTEM STATUS: ACTIVE'
                        : 'MIRROR OFFLINE · UNDUH TETAP JALAN'),
                style: TextStyle(
                  fontFamily: 'DMMono',
                  fontSize: 10.5,
                  letterSpacing: 1,
                  fontWeight: FontWeight.w500,
                  color: _serverOk == false
                      ? ZavColors.accent
                      : (dark ? ZavColors.darkInk : ZavColors.ink),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              _serverVersion != null ? 'v$_serverVersion' : 'HOME DOWNLOADER',
              style: TextStyle(
                fontFamily: 'DMMono',
                fontSize: 9.5,
                letterSpacing: 1,
                color: dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg,
              ),
            ),
          ],
        ),
        ),
      ),
    );
  }

  /// Detail status mirror saat bar status disentuh: versi, latensi, kapan
  /// terakhir dicek, dan alamatnya — supaya "ACTIVE" bisa dibuktikan.
  void _showServerSheet() {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final checked = _serverCheckedAt;
    final when = checked == null
        ? 'belum pernah'
        : '${checked.hour.toString().padLeft(2, '0')}:'
            '${checked.minute.toString().padLeft(2, '0')}:'
            '${checked.second.toString().padLeft(2, '0')}';
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: dark ? ZavColors.darkCard : ZavColors.card,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.zero),
      builder: (_) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('STATUS MIRROR',
                  style: TextStyle(
                      fontFamily: 'Anton',
                      fontSize: 17,
                      letterSpacing: 0.5,
                      color: dark ? ZavColors.darkInk : ZavColors.ink)),
              const SizedBox(height: 10),
              _sheetRow('Kondisi',
                  _serverOk == null ? 'memeriksa…' : (_serverOk! ? 'online' : 'offline')),
              _sheetRow('Versi', _serverVersion ?? '—'),
              _sheetRow('Latensi',
                  _serverLatencyMs == null ? '—' : '${_serverLatencyMs} ms'),
              _sheetRow('Dicek', when),
              _sheetRow('Alamat', kZavedownWeb.replaceFirst('https://', '')),
              const SizedBox(height: 12),
              const Text(
                'Unduhan tetap jalan langsung di HP walau mirror mati; mirror '
                'hanya dipakai untuk cek update dan pencarian Pinterest.',
                style: TextStyle(fontFamily: 'DMMono', fontSize: 10, height: 1.5),
              ),
              const SizedBox(height: 14),
              NeoButton(
                label: 'Cek ulang',
                icon: Icons.refresh,
                small: true,
                onTap: () {
                  Navigator.of(context).pop();
                  _checkServer();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _sheetRow(String label, String value) => Padding(
        padding: const EdgeInsets.only(bottom: 5),
        child: Row(
          children: [
            SizedBox(
              width: 78,
              child: Text(label,
                  style: const TextStyle(
                      fontFamily: 'DMMono',
                      fontSize: 10,
                      color: ZavColors.mutedFg)),
            ),
            Expanded(
              child: Text(value,
                  style: const TextStyle(
                      fontFamily: 'DMMono',
                      fontSize: 11,
                      fontWeight: FontWeight.w500)),
            ),
          ],
        ),
      );

  /// Blocks the page while a newer build is pending — downloading media on an
  /// outdated scraper is what breaks, so the buttons stay off until it's done.
  Widget _updateBanner(UpdateInfo info) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: EnterFade(
        offset: const Offset(0, -0.06),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: ZavColors.accent,
            border: Border.all(color: line, width: 2),
            boxShadow: [BoxShadow(color: line, offset: ZavTheme.shadowCard, blurRadius: 0)],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.system_update_alt, size: 17, color: Colors.white),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'UPDATE v${info.versionName} TERSEDIA',
                      style: const TextStyle(
                          fontFamily: 'Anton',
                          fontSize: 15,
                          letterSpacing: 0.5,
                          color: Colors.white),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              const Text(
                'Download dimatikan sampai app-nya di-update — biar '
                'resolusinya gak ketinggalan versi.',
                style: TextStyle(
                    fontFamily: 'DMMono', fontSize: 11, height: 1.5, color: Colors.white),
              ),
              const SizedBox(height: 10),
              NeoButton(
                label: 'Update sekarang',
                icon: Icons.download,
                small: true,
                color: dark ? ZavColors.darkCard : ZavColors.card,
                onTap: () => checkAndPromptUpdate(context, widget.config),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _inputCard() {
    return NeoCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_clipUrl != null) _clipChip(),
          TextField(
            controller: _controller,
            maxLines: 5,
            minLines: 1,
            keyboardType: TextInputType.multiline,
            style: const TextStyle(fontFamily: 'DMMono', fontSize: 13),
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              hintText: 'https://... (bisa banyak, 1 per baris)',
              suffixIcon: _controller.text.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.close, size: 16),
                      onPressed: () {
                        _controller.clear();
                        setState(() {});
                      },
                    ),
            ),
          ),
          _detectionLine(),
          if (_controller.text.trim().isEmpty && _history.isNotEmpty)
            _recentChips(),
          const SizedBox(height: 12),
          Row(
            children: [
              NeoButton(label: 'Tempel', icon: Icons.content_paste, small: true, onTap: _paste),
              const SizedBox(width: 8),
              NeoButton(
                  label: 'Tempel semua',
                  icon: Icons.playlist_add,
                  small: true,
                  onTap: _pasteAll),
              const Spacer(),
              DownloadGateButton(
                busy: _busy,
                onDownload: () => _submit(),
                onBlocked: () => checkAndPromptUpdate(context, widget.config),
              ),
            ],
          ),
          if (_status.isNotEmpty) ...[
            const SizedBox(height: 12),
            ZavLoader(label: _status),
          ],
        ],
      ),
    );
  }

  /// Baris kecil di bawah kolom link: platform apa yang terdeteksi (atau
  /// berapa link sekaligus), dihitung ulang tiap ketikan.
  Widget _detectionLine() {
    final text = _controller.text.trim();
    if (text.isEmpty) return const SizedBox.shrink();
    final links = extractUrls(text);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final muted = dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg;
    if (links.isEmpty) {
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Row(
          children: [
            const Icon(Icons.error_outline, size: 13, color: ZavColors.warn),
            const SizedBox(width: 5),
            Text('Belum ada link http(s) yang valid',
                style: TextStyle(fontFamily: 'DMMono', fontSize: 9.5, color: muted)),
          ],
        ),
      );
    }
    final platforms = <String>{};
    for (final link in links) {
      final p = platformOf(link);
      if (p != 'Lainnya') platforms.add(p);
    }
    final label = links.length == 1
        ? '${platforms.isEmpty ? 'Link langsung' : platforms.first} · ${hostOf(links.first)}'
        : '${links.length} link · ${platforms.isEmpty ? 'campuran' : platforms.join(', ')}';
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          Icon(
            platforms.isEmpty ? Icons.link : Icons.check_circle_outline,
            size: 13,
            color: platforms.isEmpty ? muted : ZavColors.accent,
          ),
          const SizedBox(width: 5),
          Expanded(
            child: Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontFamily: 'DMMono', fontSize: 9.5, color: muted)),
          ),
        ],
      ),
    );
  }

  /// Chip tautan terakhir: satu ketukan langsung mengulang link yang pernah
  /// dipakai tanpa membuka bagian riwayat.
  Widget _recentChips() {
    final recent = _history.take(6).toList();
    if (recent.isEmpty) return const SizedBox.shrink();
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final url in recent) ...[
            GestureDetector(
              onTap: () {
                _controller.text = url;
                _submit(url);
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                decoration: BoxDecoration(
                  color: ZavColors.accent.withValues(alpha: 0.12),
                  border: Border.all(color: ZavColors.accent, width: 1.5),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.history, size: 11, color: ZavColors.accent),
                    const SizedBox(width: 4),
                    Text(platformOf(url) == 'Lainnya' ? hostOf(url) : platformOf(url),
                        style: const TextStyle(
                            fontFamily: 'DMMono',
                            fontSize: 9.5,
                            fontWeight: FontWeight.w500,
                            color: ZavColors.accent)),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 6),
          ],
        ],
      ),
    );
  }

  /// "Ada link di clipboard" shortcut, shown above the input.
  Widget _clipChip() {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    return EnterFade(
      offset: const Offset(0, -0.06),
      child: Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: GestureDetector(
          onTap: () {
            _controller.text = _clipUrl!;
            setState(() => _clipUrl = null);
            zavToast(context, 'Link dari clipboard ditempel');
          },
          behavior: HitTestBehavior.opaque,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            decoration: BoxDecoration(
              color: dark ? ZavColors.darkMuted : ZavColors.muted,
              border: Border.all(color: ZavColors.accent, width: 2),
            ),
            child: Row(
              children: [
                const Icon(Icons.content_paste_go,
                    size: 15, color: ZavColors.accent),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _clipUrl!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontFamily: 'DMMono', fontSize: 11, color: line),
                  ),
                ),
                const SizedBox(width: 6),
                const Text('TEMPEL',
                    style: TextStyle(
                        fontFamily: 'DMMono',
                        fontSize: 10,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 0.5,
                        color: ZavColors.accent)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _platformMarquee() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'SEMUA PLATFORM, SATU APP',
          style: TextStyle(
            fontFamily: 'DMMono',
            fontSize: 10,
            letterSpacing: 1.6,
            fontWeight: FontWeight.w500,
            color: Theme.of(context).brightness == Brightness.dark
                ? const Color(0xFFB4B4B8)
                : ZavColors.mutedFg,
          ),
        ),
        const SizedBox(height: 10),
        Marquee(
          children: [
            for (final (icon, label, live) in _platforms)
              NeoTag(
                label: live ? label : '$label · segera',
                icon: icon,
                color: live ? ZavColors.accent : null,
                textColor: live ? Colors.white : null,
              ),
          ],
        ),
      ],
    );
  }

  Widget _historySection(bool dark) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text('TERAKHIR',
                style: TextStyle(
                    fontFamily: 'Anton',
                    fontSize: 16,
                    letterSpacing: 0.5,
                    color: dark ? ZavColors.darkInk : ZavColors.ink)),
            const Spacer(),
            GestureDetector(
              onTap: () async {
                await widget.config.clearHistory();
                setState(() => _history = widget.config.history);
              },
              child: const Text('HAPUS',
                  style: TextStyle(
                      fontFamily: 'DMMono',
                      fontSize: 11,
                      color: ZavColors.accent,
                      fontWeight: FontWeight.w500)),
            ),
          ],
        ),
        const SizedBox(height: 12),
        for (final url in _history.take(4))
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: NeoCard(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              offset: ZavTheme.shadowBtn,
              onTap: () {
                _controller.text = url;
                _submit(url);
              },
              child: Row(
                children: [
                  const Icon(Icons.link, size: 16, color: ZavColors.accent),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      url,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontFamily: 'DMMono', fontSize: 11.5),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _aboutStrip(bool dark) {
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    return NeoCard(
      onTap: _openAbout,
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: ZavColors.accent,
              border: Border.all(color: line, width: 2),
            ),
            child: const Icon(Icons.info_outline, size: 20, color: Colors.white),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('TENTANG APLIKASI',
                    style: TextStyle(
                        fontFamily: 'Anton',
                        fontSize: 15,
                        letterSpacing: 0.4,
                        color: line)),
                const SizedBox(height: 3),
                Text('Tentang ZaveDown dan pembuatnya',
                    style: TextStyle(
                        fontFamily: 'DMMono',
                        fontSize: 10.5,
                        color: dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg)),
              ],
            ),
          ),
          Icon(Icons.chevron_right, color: line),
        ],
      ),
    );
  }

  Widget _footer(bool dark) {
    final sub = dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg;
    return Center(
      child: Column(
        children: [
          Container(width: 46, height: 3, color: ZavColors.accent),
          const SizedBox(height: 12),
          Text(
            '© 2026 ZaveDown',
            style: TextStyle(
              fontFamily: 'Anton',
              fontSize: 14,
              letterSpacing: 0.5,
              color: dark ? ZavColors.darkInk : ZavColors.ink,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'Crafted by zavedya',
            style: TextStyle(
              fontFamily: 'DMMono',
              fontSize: 10.5,
              letterSpacing: 0.6,
              color: sub,
            ),
          ),
        ],
      ),
    );
  }
}

/// One-time notice that the build is still being worked on. Shown from
/// [HomeScreen] so it has a Navigator to attach to.
class _DevNotice extends StatelessWidget {
  const _DevNotice();

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    final sub = dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg;
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(22),
      child: NeoCard(
        padding: const EdgeInsets.all(18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: ZavColors.accent,
                    border: Border.all(color: line, width: 2),
                  ),
                  child: const Icon(Icons.construction, size: 17, color: Colors.white),
                ),
                const SizedBox(width: 10),
                Text('MASIH PENGEMBANGAN',
                    style: TextStyle(
                        fontFamily: 'Anton',
                        fontSize: 18,
                        letterSpacing: 0.5,
                        color: line)),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              'APK ini masih tahap pengembangan. Fitur, tampilan, dan daftar '
              'platform yang didukung bisa berubah kapan aja. Kalau ada yang '
              'error, wajar — lagi diperbaiki terus.',
              style: TextStyle(
                  fontFamily: 'DMMono', fontSize: 11.5, height: 1.6, color: sub),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                const PulsingDot(size: 8),
                const SizedBox(width: 8),
                Text('System Status: Active',
                    style: TextStyle(
                        fontFamily: 'DMMono',
                        fontSize: 10,
                        letterSpacing: 0.5,
                        color: sub)),
              ],
            ),
            const SizedBox(height: 16),
            NeoButton(
              label: 'Mengerti',
              icon: Icons.check,
              filled: true,
              expand: true,
              onTap: () => Navigator.of(context).pop(),
            ),
          ],
        ),
      ),
    );
  }
}
