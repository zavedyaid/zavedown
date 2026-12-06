import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../core/theme.dart';
import '../core/ui.dart';
import '../services/http_client.dart';
import '../services/lyric_catalog.dart';
import '../services/lyric_style.dart';
import '../services/lyric_sync.dart';
import '../services/storage.dart';
import '../services/video_picker.dart';

/// Studio Lirik — pilih lagu, tempel lirik, pilih style, render MP4 di server.
///
/// Semua penggambaran frame terjadi di server (`server/lyricstyle.js`): app
/// cuma upload audio + lirik, lalu mengunduh hasilnya. Render 60 detik ≈ 16-28
/// detik, jadi tidak ada lagi tunggu 15-30 menit.
class LyricStudioScreen extends StatefulWidget {
  const LyricStudioScreen({
    super.key,
    this.catalogApi = const LyricCatalogApi(),
    this.styleApi = const LyricStyleApi(),
  });

  /// Bisa diisi versi tiruan saat test; default memakai server asli.
  final LyricCatalogApi catalogApi;
  final LyricStyleApi styleApi;

  @override
  State<LyricStudioScreen> createState() => _LyricStudioScreenState();
}

enum _Stage { idle, uploading, rendering, fetching, done }

class _LyricStudioScreenState extends State<LyricStudioScreen> {
  LyricStyleApi get _api => widget.styleApi;
  LyricCatalogApi get _catalogApi => widget.catalogApi;

  final _lyrics = TextEditingController();
  final _title = TextEditingController(text: 'lirik');

  List<LyricEngine> _engines = const [];
  String _engineId = 'lytune';
  String? _variantId;
  String? _themeId;
  String _fxId = 'none';
  bool _loadingCatalog = true;
  String? _catalogError;

  File? _audioFile;
  String _audioName = '';
  double _audioDuration = 0;
  LyricAudio? _uploaded;

  String _quality = '720';
  _Stage _stage = _Stage.idle;
  double _progress = 0;
  LyricJob? _job;
  Timer? _timer;
  String? _error;

  String? _videoPath;
  VideoPlayerController? _player;
  int? _renderSeconds;

  @override
  void initState() {
    super.initState();
    _loadCatalog();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _player?.dispose();
    _lyrics.dispose();
    _title.dispose();
    super.dispose();
  }

  bool get _busy =>
      _stage == _Stage.uploading ||
      _stage == _Stage.rendering ||
      _stage == _Stage.fetching;

  Future<void> _loadCatalog() async {
    setState(() {
      _loadingCatalog = true;
      _catalogError = null;
    });
    try {
      final list = await _catalogApi.catalog();
      if (!mounted) return;
      final engine = _engineOf(list, _engineId) ?? list.first;
      setState(() {
        _engines = list;
        _engineId = engine.id;
        _variantId = _firstVariantId(engine);
        _themeId = _firstThemeId(engine);
        _fxId = _firstFxId(engine);
        _loadingCatalog = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _catalogError = e.toString();
        _loadingCatalog = false;
      });
    }
  }

  static LyricEngine? _engineOf(List<LyricEngine> list, String id) {
    for (final e in list) {
      if (e.id == id) return e;
    }
    return null;
  }

  static String? _firstVariantId(LyricEngine e) =>
      e.variants.isEmpty ? null : e.variants.first.id;

  static String? _firstThemeId(LyricEngine e) =>
      e.themes.isEmpty ? null : e.themes.first.id;

  static String _firstFxId(LyricEngine e) {
    for (final f in e.fx) {
      if (f.id == 'none') return 'none';
    }
    return e.fx.isEmpty ? 'none' : e.fx.first.id;
  }

  LyricEngine? get _engine =>
      _engineOf(_engines, _engineId) ??
      (_engines.isEmpty ? null : _engines.first);

  void _pickEngine(String id) {
    if (_busy) return;
    final engine = _engineOf(_engines, id);
    if (engine == null || engine.id == _engineId) return;
    setState(() {
      _engineId = engine.id;
      _variantId = _firstVariantId(engine);
      if (engine.themes.isNotEmpty &&
          !engine.themes.any((t) => t.id == _themeId)) {
        _themeId = engine.themes.first.id;
      }
      if (engine.fx.isNotEmpty && !engine.fx.any((f) => f.id == _fxId)) {
        _fxId = _firstFxId(engine);
      }
    });
  }

  void _pickVariant(String id) {
    if (_busy) return;
    setState(() => _variantId = id);
  }

  Future<void> _pickAudio() async {
    try {
      final picked = await const VideoPicker().pickAudio();
      if (picked == null || !mounted) return;
      setState(() {
        _audioFile = File(picked.path);
        _audioName = picked.name;
        _uploaded = null;
        _audioDuration = 0;
        _error = null;
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _start() async {
    final variantId = _variantId;
    if (variantId == null) return;
    final lines = smoothLines(
      parseLyrics(
        _lyrics.text,
        duration: _audioDuration > 0 ? _audioDuration : null,
      ),
    );
    if (lines.isEmpty) {
      setState(() => _error = 'Liriknya masih kosong. Tempel lirik dulu.');
      return;
    }
    final duration = _audioDuration > 0 ? _audioDuration : lyricDuration(lines);
    setState(() {
      _error = null;
      _job = null;
      _renderSeconds = null;
      _videoPath = null;
      _progress = 0;
    });

    try {
      // 1. Upload audio (sekali saja per file).
      String? audioId = _uploaded?.id;
      if (_audioFile != null && audioId == null) {
        setState(() => _stage = _Stage.uploading);
        final up = await _api.uploadAudio(
          _audioFile!,
          onProgress: (p) {
            if (mounted) setState(() => _progress = p * 0.5);
          },
        );
        _uploaded = up;
        audioId = up.id;
        if (mounted) setState(() => _audioDuration = up.duration);
      }

      // 2. Minta render.
      if (!mounted) return;
      setState(() {
        _stage = _Stage.rendering;
        _progress = 0.5;
      });
      final job = await _api.render(
        engine: _engineId,
        variant: variantId,
        theme: _engineId == 'lytune' ? _themeId : null,
        fx: _engineId == 'lytune' ? _fxId : null,
        artist: 'ZaveDyaID',
        lines: lines,
        duration: duration,
        audio: audioId,
        quality: _quality,
        title: _title.text.trim().isEmpty ? 'lirik' : _title.text.trim(),
      );
      if (!mounted) return;
      setState(() => _job = job);
      _poll(job.code);
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _stage = _Stage.idle;
        });
      }
    }
  }

  void _poll(String code) {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (t) async {
      try {
        final job = await _api.status(code);
        if (!mounted) return;
        setState(() => _job = job);
        if (job.done) {
          t.cancel();
          _renderSeconds = job.seconds;
          await _download(code);
        } else if (job.failed) {
          t.cancel();
          setState(() {
            _error = job.error ?? 'Render gagal di server';
            _stage = _Stage.idle;
          });
        }
      } catch (_) {
        // Jaringan putus sesaat: biarkan timer jalan, jangan matikan job.
      }
    });
  }

  Future<void> _download(String code) async {
    if (!mounted) return;
    setState(() {
      _stage = _Stage.fetching;
      _progress = 0;
    });
    try {
      final req = http.Request('GET', Uri.parse(_api.resultUrl(code)));
      final res = await httpClient
          .send(req)
          .timeout(const Duration(minutes: 2));
      if (res.statusCode != 200)
        throw HttpError('Unduh gagal (${res.statusCode})');
      final file = await _target(
        'lirik-${DateTime.now().millisecondsSinceEpoch}.mp4',
      );
      final sink = file.openWrite();
      var received = 0;
      final total = res.contentLength ?? 0;
      try {
        await for (final chunk in res.stream.timeout(
          const Duration(seconds: 45),
        )) {
          sink.add(chunk);
          received += chunk.length;
          if (mounted && total > 0) {
            final p = (received / total).clamp(0.0, 1.0).toDouble() * 0.99;
            if (p - _progress > 0.01 || p >= 0.99)
              setState(() => _progress = p);
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (!mounted) return;
      await _player?.dispose();
      _player = VideoPlayerController.file(file);
      await _player!.initialize();
      await _player!.setLooping(true);
      await _player!.play();
      if (!mounted) return;
      setState(() {
        _videoPath = file.path;
        _stage = _Stage.done;
        _progress = 1;
      });
      zavToast(context, 'Video lirik siap');
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _stage = _Stage.idle;
        });
      }
    }
  }

  Future<File> _target(String name) async {
    final public = await PublicStorage.downloadsDir();
    if (public != null) return File('${public.path}/$name');
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/ZaveDown');
    if (!await dir.exists()) await dir.create(recursive: true);
    return File('${dir.path}/$name');
  }

  String get _stageLabel => switch (_stage) {
    _Stage.uploading => 'Upload audio ${(_progress * 2 * 100).round()}%',
    _Stage.rendering =>
      _job == null ? 'Kirim ke server…' : 'Dirender di server…',
    _Stage.fetching => 'Ambil video ${(_progress * 100).round()}%',
    _Stage.done => 'Bikin lagi',
    _Stage.idle => 'Render video',
  };

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    final sub = dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg;

    return Scaffold(
      body: DotBackground(
        child: SafeArea(
          child: Column(
            children: [
              NeoHeader(
                title: 'Studio Lirik',
                actions: [
                  IconButton(
                    onPressed: _busy ? null : _loadCatalog,
                    icon: const Icon(Icons.refresh, size: 20),
                    tooltip: 'Muat ulang katalog',
                  ),
                ],
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                  children: [
                    _audioCard(line, sub),
                    const SizedBox(height: 12),
                    _lyricsCard(line, sub),
                    const SizedBox(height: 12),
                    _styleCard(line, sub),
                    const SizedBox(height: 12),
                    _qualityRow(line, sub),
                    const SizedBox(height: 16),
                    _actionButton(dark),
                    if (_error != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        _error!,
                        style: TextStyle(color: ZavColors.accent, fontSize: 13),
                      ),
                    ],
                    if (_videoPath != null) ...[
                      const SizedBox(height: 16),
                      _resultCard(dark, line, sub),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _audioCard(Color line, Color sub) => NeoCard(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '1. LAGU',
          style: TextStyle(fontSize: 11, letterSpacing: 1.4, color: sub),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: Text(
                _audioName.isEmpty
                    ? 'Belum ada audio (video tanpa suara juga bisa)'
                    : '$_audioName${_audioDuration > 0 ? '  ·  ${_audioDuration.round()}s' : ''}',
                style: TextStyle(fontSize: 13, color: line),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 8),
            NeoButton(
              label: _audioName.isEmpty ? 'Pilih' : 'Ganti',
              onTap: _busy ? null : _pickAudio,
            ),
          ],
        ),
      ],
    ),
  );

  Widget _lyricsCard(Color line, Color sub) => NeoCard(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '2. LIRIK',
          style: TextStyle(fontSize: 11, letterSpacing: 1.4, color: sub),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _lyrics,
          minLines: 6,
          maxLines: 12,
          enabled: !_busy,
          style: TextStyle(fontSize: 13, color: line, height: 1.45),
          decoration: InputDecoration(
            hintText:
                '[00:12.40] Baris pertama\n[00:16.10] Baris kedua\n\n'
                '…atau tempel lirik polos tanpa timestamp —\nwaktunya dibagi rata sepanjang lagu.',
            hintStyle: TextStyle(
              fontSize: 12,
              color: sub.withValues(alpha: 0.7),
            ),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
            isDense: true,
            contentPadding: const EdgeInsets.all(12),
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _title,
          enabled: !_busy,
          style: TextStyle(fontSize: 13, color: line),
          decoration: InputDecoration(
            labelText: 'Judul / nama file',
            labelStyle: TextStyle(fontSize: 12, color: sub),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 12,
            ),
          ),
        ),
      ],
    ),
  );

  Widget _styleCard(Color line, Color sub) {
    if (_loadingCatalog) {
      return NeoCard(
        child: Row(
          children: [
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 12),
            Text('Memuat katalog…', style: TextStyle(fontSize: 13, color: sub)),
          ],
        ),
      );
    }
    if (_catalogError != null) {
      return NeoCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Katalog gagal dimuat',
              style: TextStyle(fontSize: 13, color: ZavColors.accent),
            ),
            const SizedBox(height: 6),
            Text(_catalogError!, style: TextStyle(fontSize: 12, color: sub)),
            const SizedBox(height: 8),
            NeoButton(label: 'Coba lagi', onTap: _loadCatalog),
          ],
        ),
      );
    }
    final engine = _engine;
    if (engine == null) {
      return NeoCard(
        child: Text(
          'Katalog style kosong.',
          style: TextStyle(fontSize: 13, color: sub),
        ),
      );
    }
    return NeoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '3. GAYA',
            style: TextStyle(fontSize: 11, letterSpacing: 1.4, color: sub),
          ),
          const SizedBox(height: 4),
          Text(
            _engineSummary(engine),
            style: TextStyle(fontSize: 10.5, color: sub),
          ),
          const SizedBox(height: 10),
          LyricEngineTabs(
            engines: _engines,
            selected: _engineId,
            enabled: !_busy,
            onPick: _pickEngine,
          ),
          const SizedBox(height: 14),
          if (engine.isLytune) ...[
            LyricVariantGrid(
              variants: engine.variants,
              selected: _variantId,
              previewUrl: (id) => _catalogApi.previewUrl('lytune', id),
              enabled: !_busy,
              onPick: _pickVariant,
            ),
            const SizedBox(height: 14),
            _miniLabel('TEMA', sub),
            const SizedBox(height: 8),
            LyricThemeChips(
              themes: engine.themes,
              selected: _themeId,
              enabled: !_busy,
              onPick: (id) => setState(() => _themeId = id),
            ),
            const SizedBox(height: 14),
            _miniLabel('EFEK', sub),
            const SizedBox(height: 8),
            LyricFxChips(
              fx: engine.fx,
              selected: _fxId,
              enabled: !_busy,
              onPick: (id) => setState(() => _fxId = id),
            ),
          ] else if (engine.isEnrai)
            LyricPresetCards(
              presets: engine.variants,
              selected: _variantId,
              enabled: !_busy,
              onPick: _pickVariant,
            )
          else if (engine.isLite)
            LyricStyleGrid(
              styles: [for (final v in engine.variants) _legacyStyle(v)],
              selected: _variantId,
              previewUrl: (id) => _catalogApi.previewUrl(engine.id, id),
              enabled: !_busy,
              onPick: _pickVariant,
            )
          else
            LyricVariantGrid(
              variants: engine.variants,
              selected: _variantId,
              previewUrl: (id) => _catalogApi.previewUrl(engine.id, id),
              enabled: !_busy,
              onPick: _pickVariant,
            ),
        ],
      ),
    );
  }

  static String _engineSummary(LyricEngine e) {
    if (e.isLytune) {
      return '${e.variants.length} variant · ${e.themes.length} tema · ${e.fx.length} efek';
    }
    if (e.isEnrai) return '${e.variants.length} preset 3D sinematik';
    return '${e.variants.length} style cepat';
  }

  /// Style Cepat (engine `lite`) masih memakai model lama [LyricStyle].
  static LyricStyle _legacyStyle(LyricVariant v) {
    var palette = v.palette;
    var layout = v.layout;
    var fx = v.fx;
    if (palette.isEmpty || layout.isEmpty) {
      final parts = v.id.split('-');
      if (palette.isEmpty && parts.isNotEmpty) palette = parts[0];
      if (layout.isEmpty && parts.length > 1) layout = parts[1];
      if (fx.isEmpty && parts.length > 2) fx = parts[2];
    }
    return LyricStyle(
      id: v.id,
      palette: palette,
      layout: layout,
      fx: fx.isEmpty ? 'none' : fx,
    );
  }

  static Widget _miniLabel(String text, Color sub) => Text(
    text,
    style: TextStyle(
      fontSize: 10,
      letterSpacing: 1.2,
      color: sub,
      fontWeight: FontWeight.w500,
    ),
  );

  Widget _qualityRow(Color line, Color sub) => Row(
    children: [
      Expanded(
        child: NeoCard(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('Kualitas', style: TextStyle(fontSize: 12, color: sub)),
              DropdownButton<String>(
                value: _quality,
                underline: const SizedBox.shrink(),
                isDense: true,
                style: TextStyle(fontSize: 13, color: line),
                items: const [
                  DropdownMenuItem(value: '720', child: Text('720p')),
                  DropdownMenuItem(value: '1080', child: Text('1080p')),
                ],
                onChanged: _busy
                    ? null
                    : (v) => setState(() => _quality = v ?? '720'),
              ),
            ],
          ),
        ),
      ),
    ],
  );

  Widget _actionButton(bool dark) {
    if (_busy) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_stageLabel, style: const TextStyle(fontSize: 12)),
          const SizedBox(height: 6),
          LinearProgressIndicator(
            value: _stage == _Stage.rendering
                ? null
                : _progress.clamp(0.0, 1.0),
            minHeight: 6,
          ),
        ],
      );
    }
    return SizedBox(
      width: double.infinity,
      child: NeoButton(
        label: _stageLabel,
        onTap: _variantId == null ? null : _start,
      ),
    );
  }

  Widget _resultCard(bool dark, Color line, Color sub) {
    final player = _player;
    return NeoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'HASIL${_renderSeconds != null ? '  ·  render ${_renderSeconds}s' : ''}',
                  style: TextStyle(
                    fontSize: 11,
                    letterSpacing: 1.4,
                    color: sub,
                  ),
                ),
              ),
              IconButton(
                onPressed: () async {
                  final path = _videoPath;
                  if (path == null) return;
                  try {
                    await Share.shareXFiles([XFile(path)]);
                  } catch (e) {
                    if (mounted) setState(() => _error = e.toString());
                  }
                },
                icon: const Icon(Icons.ios_share, size: 18),
                tooltip: 'Bagikan',
              ),
            ],
          ),
          const SizedBox(height: 6),
          if (player != null && player.value.isInitialized)
            AspectRatio(
              aspectRatio: player.value.aspectRatio == 0
                  ? 9 / 16
                  : player.value.aspectRatio,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Stack(
                  alignment: Alignment.bottomCenter,
                  children: [
                    VideoPlayer(player),
                    GestureDetector(
                      onTap: () => setState(() {
                        player.value.isPlaying ? player.pause() : player.play();
                      }),
                      child: Container(color: Colors.transparent),
                    ),
                  ],
                ),
              ),
            ),
          const SizedBox(height: 8),
          Text(
            _videoPath!,
            style: TextStyle(fontSize: 11, color: sub),
            maxLines: 2,
          ),
        ],
      ),
    );
  }
}

/// Grid pemilih style: thumbnail 9:16 + label palet/layout.
///
/// Dipisah dari layar supaya bisa diuji tanpa jaringan (thumbnail gagal load
/// tetap harus tampil sebagai kotak, bukan melempar error layout).
class LyricStyleGrid extends StatelessWidget {
  const LyricStyleGrid({
    super.key,
    required this.styles,
    required this.selected,
    required this.previewUrl,
    required this.onPick,
    this.enabled = true,
  });

  final List<LyricStyle> styles;
  final String? selected;
  final String Function(String id) previewUrl;
  final ValueChanged<String> onPick;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final sub = dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg;
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        childAspectRatio: 9 / 13,
        mainAxisSpacing: 8,
        crossAxisSpacing: 8,
      ),
      itemCount: styles.length,
      itemBuilder: (context, index) {
        final style = styles[index];
        final isSelected = style.id == selected;
        return GestureDetector(
          onTap: enabled ? () => onPick(style.id) : null,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: isSelected ? ZavColors.accent : Colors.transparent,
                      width: 2.5,
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Image.network(
                    previewUrl(style.id),
                    fit: BoxFit.cover,
                    // Thumbnail 9:16 kecil; decode dikecilkan supaya 90 tile
                    // tidak menghabiskan memori.
                    cacheWidth: 240,
                    errorBuilder: (context, error, stack) => ColoredBox(
                      color: Theme.of(context)
                          .colorScheme
                          .surfaceContainerHighest,
                      child: Icon(
                        Icons.broken_image_outlined,
                        size: 18,
                        color: sub,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '${style.paletteLabel} · ${style.layoutLabel}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10,
                  color: isSelected ? ZavColors.accent : sub,
                  fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Tab engine Studio Lirik: Lytune · Enrai 3D · Cepat.
class LyricEngineTabs extends StatelessWidget {
  const LyricEngineTabs({
    super.key,
    required this.engines,
    required this.selected,
    required this.onPick,
    this.enabled = true,
  });

  final List<LyricEngine> engines;
  final String selected;
  final ValueChanged<String> onPick;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    final fill = dark ? ZavColors.darkCard : ZavColors.card;
    return Row(
      children: [
        for (var i = 0; i < engines.length; i++) ...[
          if (i > 0) const SizedBox(width: 6),
          Expanded(
            child: GestureDetector(
              onTap: enabled ? () => onPick(engines[i].id) : null,
              behavior: HitTestBehavior.opaque,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 90),
                padding: const EdgeInsets.symmetric(
                  horizontal: 4,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: engines[i].id == selected ? ZavColors.accent : fill,
                  border: Border.all(color: line, width: 2),
                ),
                child: Text(
                  engines[i].label,
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: 'DMMono',
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    letterSpacing: 0.2,
                    color: engines[i].id == selected
                        ? ZavColors.accentFg
                        : line,
                  ),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// Grid thumbnail 9:16 untuk variant Lytune (90 item, scroll sendiri).
class LyricVariantGrid extends StatelessWidget {
  const LyricVariantGrid({
    super.key,
    required this.variants,
    required this.selected,
    required this.previewUrl,
    required this.onPick,
    this.enabled = true,
    this.columns = 3,
    this.height = 424,
  });

  final List<LyricVariant> variants;
  final String? selected;
  final String Function(String id) previewUrl;
  final ValueChanged<String> onPick;
  final bool enabled;
  final int columns;
  final double height;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final sub = dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg;
    if (variants.isEmpty) {
      return SizedBox(
        height: 56,
        child: Center(
          child: Text(
            'Belum ada variant',
            style: TextStyle(fontSize: 12, color: sub),
          ),
        ),
      );
    }
    return SizedBox(
      height: height,
      child: GridView.builder(
        padding: EdgeInsets.zero,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          // 9:16 thumbnail + baris label.
          childAspectRatio: 0.5,
          mainAxisSpacing: 8,
          crossAxisSpacing: 8,
        ),
        itemCount: variants.length,
        itemBuilder: (context, index) {
          final variant = variants[index];
          final isSelected = variant.id == selected;
          final label = variant.name.isEmpty ? variant.id : variant.name;
          return GestureDetector(
            onTap: enabled ? () => onPick(variant.id) : null,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: isSelected
                            ? ZavColors.accent
                            : Colors.transparent,
                        width: 2.5,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Image.network(
                      previewUrl(variant.id),
                      fit: BoxFit.cover,
                      // 90 thumbnail 9:16: decode dikecilkan, sisanya di-cache.
                      cacheWidth: 240,
                      errorBuilder: (context, error, stack) => ColoredBox(
                        color: Theme.of(context)
                            .colorScheme
                            .surfaceContainerHighest,
                        child: Icon(
                          Icons.broken_image_outlined,
                          size: 18,
                          color: sub,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10,
                    color: isSelected ? ZavColors.accent : sub,
                    fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Baris chip tema horizontal: lingkaran bg + border accent + nama tema.
class LyricThemeChips extends StatelessWidget {
  const LyricThemeChips({
    super.key,
    required this.themes,
    required this.selected,
    required this.onPick,
    this.enabled = true,
  });

  final List<LyricTheme> themes;
  final String? selected;
  final ValueChanged<String> onPick;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    final sub = dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg;
    if (themes.isEmpty) {
      return Text('Tidak ada tema', style: TextStyle(fontSize: 12, color: sub));
    }
    return SizedBox(
      height: 48,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: themes.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final theme = themes[index];
          final isSelected = theme.id == selected;
          final bg = _hexColor(theme.bg, const Color(0xFF191A24));
          final accent = _hexColor(theme.accent, ZavColors.accent);
          return GestureDetector(
            onTap: enabled ? () => onPick(theme.id) : null,
            child: Container(
              padding: const EdgeInsets.fromLTRB(8, 5, 12, 5),
              decoration: BoxDecoration(
                color: isSelected
                    ? (dark ? ZavColors.darkMuted : ZavColors.muted)
                    : Colors.transparent,
                border: Border.all(
                  color: isSelected
                      ? ZavColors.accent
                      : line.withValues(alpha: 0.25),
                  width: isSelected ? 2.5 : 1.5,
                ),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Row(
                children: [
                  Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: bg,
                      shape: BoxShape.circle,
                      border: Border.all(color: accent, width: 2.5),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    theme.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: isSelected ? ZavColors.accent : line,
                      fontWeight: isSelected
                          ? FontWeight.w700
                          : FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Baris chip efek (FX) horizontal untuk Lytune.
class LyricFxChips extends StatelessWidget {
  const LyricFxChips({
    super.key,
    required this.fx,
    required this.selected,
    required this.onPick,
    this.enabled = true,
  });

  final List<LyricFx> fx;
  final String selected;
  final ValueChanged<String> onPick;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    final sub = dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg;
    if (fx.isEmpty) {
      return Text('Tanpa efek', style: TextStyle(fontSize: 12, color: sub));
    }
    return SizedBox(
      height: 40,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: fx.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final item = fx[index];
          final isSelected = item.id == selected;
          return GestureDetector(
            onTap: enabled ? () => onPick(item.id) : null,
            child: Container(
              alignment: Alignment.center,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                color: isSelected ? ZavColors.accent : Colors.transparent,
                border: Border.all(
                  color: isSelected
                      ? ZavColors.accent
                      : line.withValues(alpha: 0.25),
                  width: isSelected ? 2.5 : 1.5,
                ),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                item.name,
                maxLines: 1,
                style: TextStyle(
                  fontSize: 11.5,
                  color: isSelected ? ZavColors.accentFg : line,
                  fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Tiga kartu preset Enrai 3D (cinematic / dark / bold).
class LyricPresetCards extends StatelessWidget {
  const LyricPresetCards({
    super.key,
    required this.presets,
    required this.selected,
    required this.onPick,
    this.enabled = true,
  });

  final List<LyricVariant> presets;
  final String? selected;
  final ValueChanged<String> onPick;
  final bool enabled;

  static const _fallback = {
    'cinematic': 'Kamera 3D sinematik, gerak lembut, fokus ke tipografi.',
    'dark': 'Suasana gelap, kontras tinggi, aksen neon.',
    'bold': 'Tipografi besar dan agresif untuk hook yang nendang.',
  };

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    final sub = dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg;
    return Column(
      children: [
        for (var i = 0; i < presets.length; i++) ...[
          if (i > 0) const SizedBox(height: 8),
          Builder(
            builder: (context) {
              final preset = presets[i];
              final isSelected = preset.id == selected;
              final desc = preset.description.isNotEmpty
                  ? preset.description
                  : (_fallback[preset.id] ?? '');
              return GestureDetector(
                onTap: enabled ? () => onPick(preset.id) : null,
                behavior: HitTestBehavior.opaque,
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: isSelected
                        ? (dark ? ZavColors.darkMuted : ZavColors.muted)
                        : Colors.transparent,
                    border: Border.all(
                      color: isSelected
                          ? ZavColors.accent
                          : line.withValues(alpha: 0.25),
                      width: isSelected ? 2.5 : 1.5,
                    ),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: 10,
                        height: 10,
                        margin: const EdgeInsets.only(top: 4),
                        decoration: BoxDecoration(
                          color: isSelected ? ZavColors.accent : line,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              preset.name.isEmpty ? preset.id : preset.name,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                                color: isSelected ? ZavColors.accent : line,
                              ),
                            ),
                            if (desc.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                desc,
                                maxLines: 3,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  height: 1.35,
                                  color: sub,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ],
      ],
    );
  }
}

Color _hexColor(String value, Color fallback) {
  var hex = value.trim();
  if (hex.startsWith('#')) hex = hex.substring(1);
  if (hex.length == 3) hex = hex.split('').map((c) => '$c$c').join();
  if (hex.length == 6) hex = 'FF$hex';
  if (hex.length != 8) return fallback;
  final parsed = int.tryParse(hex, radix: 16);
  return parsed == null ? fallback : Color(parsed);
}
