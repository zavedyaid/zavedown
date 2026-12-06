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
  const LyricStudioScreen({super.key});

  @override
  State<LyricStudioScreen> createState() => _LyricStudioScreenState();
}

enum _Stage { idle, uploading, rendering, fetching, done }

class _LyricStudioScreenState extends State<LyricStudioScreen> {
  static const _api = LyricStyleApi();

  final _lyrics = TextEditingController();
  final _title = TextEditingController(text: 'lirik');

  List<LyricStyle> _styles = const [];
  String? _styleId;
  bool _loadingStyles = true;
  String? _stylesError;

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
    _loadStyles();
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
      _stage == _Stage.uploading || _stage == _Stage.rendering || _stage == _Stage.fetching;

  Future<void> _loadStyles() async {
    setState(() {
      _loadingStyles = true;
      _stylesError = null;
    });
    try {
      final list = await _api.styles();
      if (!mounted) return;
      setState(() {
        _styles = list;
        _styleId ??= list.isEmpty ? null : list.first.id;
        _loadingStyles = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _stylesError = e.toString();
        _loadingStyles = false;
      });
    }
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
    final styleId = _styleId;
    if (styleId == null) return;
    final lines = smoothLines(parseLyrics(_lyrics.text, duration: _audioDuration > 0 ? _audioDuration : null));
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
        style: styleId,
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
      final res = await httpClient.send(req).timeout(const Duration(minutes: 2));
      if (res.statusCode != 200) throw HttpError('Unduh gagal (${res.statusCode})');
      final file = await _target('lirik-${DateTime.now().millisecondsSinceEpoch}.mp4');
      final sink = file.openWrite();
      var received = 0;
      final total = res.contentLength ?? 0;
      try {
        await for (final chunk in res.stream.timeout(const Duration(seconds: 45))) {
          sink.add(chunk);
          received += chunk.length;
          if (mounted && total > 0) {
            final p = (received / total).clamp(0.0, 1.0).toDouble() * 0.99;
            if (p - _progress > 0.01 || p >= 0.99) setState(() => _progress = p);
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
        _Stage.rendering => _job == null ? 'Kirim ke server…' : 'Dirender di server…',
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
                    onPressed: _busy ? null : _loadStyles,
                    icon: const Icon(Icons.refresh, size: 20),
                    tooltip: 'Muat ulang style',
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
                      Text(_error!, style: TextStyle(color: ZavColors.accent, fontSize: 13)),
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
            Text('1. LAGU', style: TextStyle(fontSize: 11, letterSpacing: 1.4, color: sub)),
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
            Text('2. LIRIK', style: TextStyle(fontSize: 11, letterSpacing: 1.4, color: sub)),
            const SizedBox(height: 8),
            TextField(
              controller: _lyrics,
              minLines: 6,
              maxLines: 12,
              enabled: !_busy,
              style: TextStyle(fontSize: 13, color: line, height: 1.45),
              decoration: InputDecoration(
                hintText: '[00:12.40] Baris pertama\n[00:16.10] Baris kedua\n\n'
                    '…atau tempel lirik polos tanpa timestamp —\nwaktunya dibagi rata sepanjang lagu.',
                hintStyle: TextStyle(fontSize: 12, color: sub.withValues(alpha: 0.7)),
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
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              ),
            ),
          ],
        ),
      );

  Widget _styleCard(Color line, Color sub) {
    if (_loadingStyles) {
      return NeoCard(
        child: Row(
          children: [
            const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
            const SizedBox(width: 12),
            Text('Memuat style…', style: TextStyle(fontSize: 13, color: sub)),
          ],
        ),
      );
    }
    if (_stylesError != null) {
      return NeoCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Style gagal dimuat', style: TextStyle(fontSize: 13, color: ZavColors.accent)),
            const SizedBox(height: 6),
            Text(_stylesError!, style: TextStyle(fontSize: 12, color: sub)),
            const SizedBox(height: 8),
            NeoButton(label: 'Coba lagi', onTap: _loadStyles),
          ],
        ),
      );
    }
    return NeoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('3. STYLE (${_styles.length})',
              style: TextStyle(fontSize: 11, letterSpacing: 1.4, color: sub)),
          const SizedBox(height: 10),
          LyricStyleGrid(
            styles: _styles,
            selected: _styleId,
            previewUrl: _api.previewUrl,
            enabled: !_busy,
            onPick: (id) => setState(() => _styleId = id),
          ),
        ],
      ),
    );
  }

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
                    onChanged: _busy ? null : (v) => setState(() => _quality = v ?? '720'),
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
            value: _stage == _Stage.rendering ? null : _progress.clamp(0.0, 1.0),
            minHeight: 6,
          ),
        ],
      );
    }
    return SizedBox(
      width: double.infinity,
      child: NeoButton(
        label: _stageLabel,
        onTap: _styles.isEmpty ? null : _start,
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
                  style: TextStyle(fontSize: 11, letterSpacing: 1.4, color: sub),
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
              aspectRatio: player.value.aspectRatio == 0 ? 9 / 16 : player.value.aspectRatio,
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
          Text(_videoPath!, style: TextStyle(fontSize: 11, color: sub), maxLines: 2),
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
                    errorBuilder: (context, error, stack) => ColoredBox(
                      color: Theme.of(context).colorScheme.surfaceContainerHighest,
                      child: Icon(Icons.broken_image_outlined, size: 18, color: sub),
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
