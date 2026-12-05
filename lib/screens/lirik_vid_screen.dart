import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../core/anim.dart';
import '../core/theme.dart';
import '../core/ui.dart';
import '../services/http_client.dart';
import '../services/lirik_vid.dart';
import '../services/storage.dart';

/// Studio Lirik — cari lagu, server yang mengunduh audionya (yt-dlp) dan
/// mengambil liriknya (lrclib, fallback transcript YouTube), lalu potongan yang
/// dipilih di-render jadi MP4 9:16.
///
/// Tidak ada upload dan tidak ada unduhan audio di HP: semua yang berat
/// dikerjakan mirror. Potongan bisa didengarkan dulu lewat stream audio sesi
/// sebelum render.
class LirikVidScreen extends StatefulWidget {
  const LirikVidScreen({super.key});

  @override
  State<LirikVidScreen> createState() => _LirikVidScreenState();
}

class _LirikVidScreenState extends State<LirikVidScreen> {
  final _vid = const LirikVid();
  final _query = TextEditingController();

  List<LirikCandidate> _results = const [];
  bool _searching = false;

  LirikFound? _found;

  double _start = 0;
  int _length = 15;
  String _style = 'oled';
  String _quality = 'p720';
  int _fps = 30;
  bool _dots = false;
  bool _plain = true;
  bool _watermark = true;
  bool _threeD = false;

  bool _busy = false;
  String _busyLabel = '';
  double _progress = 0;
  String? _error;

  LirikJob? _job;
  Timer? _poll;

  String? _resultUrl;
  VideoPlayerController? _vc;
  String? _savedPath;
  bool _saving = false;

  // Pratinjau audio potongan (stream dari server, bukan dari YouTube).
  VideoPlayerController? _sound;
  String? _soundCode;
  bool _previewing = false;
  Timer? _previewStop;

  static const _lengths = [10, 15, 20, 30, 45, 60, 90];
  static const _styles = {
    'oled': 'OLED',
    'crisp': 'CRISP',
    'bold': 'BOLD',
    'rose': 'ROSE',
  };

  @override
  void dispose() {
    _poll?.cancel();
    _previewStop?.cancel();
    _vc?.dispose();
    _sound?.dispose();
    _query.dispose();
    super.dispose();
  }

  // ── pencarian ────────────────────────────────────────────────────────────

  Future<void> _search() async {
    final q = _query.text.trim();
    if (q.isEmpty) return;
    setState(() {
      _searching = true;
      _error = null;
      _results = const [];
    });

    // Link YouTube ditempel langsung: serahkan ke server, tidak perlu list.
    if (YoutubeIds.of(q) != null) {
      setState(() => _searching = false);
      await _find(q);
      return;
    }

    try {
      final hits = await _vid.search(q);
      if (!mounted) return;
      setState(() {
        _results = hits;
        _searching = false;
        if (hits.isEmpty) _error = 'Lagu tidak ketemu — coba kata kunci lain';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _searching = false;
        _error = e.toString();
      });
    }
  }

  /// Serahkan ke server: cari video, unduh audionya, ambil lirik, balas sesi.
  Future<void> _find(String query) async {
    await _stopPreview();
    _poll?.cancel();
    setState(() {
      _busy = true;
      _busyLabel = 'Server mencari lagu + audio…';
      _progress = 0;
      _error = null;
      _found = null;
      _job = null;
      _resultUrl = null;
      _savedPath = null;
      _results = const [];
    });
    await _vc?.dispose();
    _vc = null;

    try {
      final found = await _vid.find(query);
      if (!mounted) return;
      setState(() {
        _found = found;
        _start = 0;
        _length = _defaultLength(found);
        _busy = false;
        if (!found.hasLyrics) {
          _error = 'Lirik tidak ditemukan untuk lagu ini. Coba link video lirik '
              'yang lain.';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Gagal: $e';
      });
    }
  }

  int _defaultLength(LirikFound found) {
    final dur = found.duration;
    if (dur <= 0) return 15;
    return dur < 20 ? (dur < 10 ? dur.ceil() : 10) : 15;
  }

  // ── pratinjau audio ──────────────────────────────────────────────────────

  Future<void> _togglePreview() async {
    if (_previewing) {
      await _stopPreview();
      return;
    }
    final found = _found;
    if (found == null) return;

    setState(() => _previewing = true);
    try {
      if (_sound == null || _soundCode != found.code) {
        await _sound?.dispose();
        final sound = VideoPlayerController.networkUrl(
          Uri.parse(_vid.audioUrl(found.code)),
        );
        await sound.initialize();
        _sound = sound;
        _soundCode = found.code;
      }
      final sound = _sound!;
      await sound.seekTo(Duration(milliseconds: (_start * 1000).round()));
      await sound.play();
      _previewStop?.cancel();
      _previewStop = Timer(Duration(seconds: _length), _stopPreview);
    } catch (e) {
      await _stopPreview();
      if (!mounted) return;
      setState(() => _error = 'Pratinjau audio gagal: $e');
    }
  }

  Future<void> _stopPreview() async {
    _previewStop?.cancel();
    _previewStop = null;
    final sound = _sound;
    if (sound != null && sound.value.isInitialized) {
      await sound.pause().catchError((_) {});
    }
    if (mounted && _previewing) setState(() => _previewing = false);
  }

  // ── render ───────────────────────────────────────────────────────────────

  double get _maxStart {
    final dur = _found?.duration ?? 0;
    if (dur <= 0) return 0;
    return (dur - _length).clamp(0, dur).toDouble();
  }

  Future<void> _render() async {
    final found = _found;
    if (found == null) return;
    final lines = LirikVid.window(found.lines, _start, _length);
    if (lines.isEmpty) {
      setState(() => _error = 'Tidak ada baris lirik di potongan ini — geser waktunya');
      return;
    }

    await _stopPreview();
    setState(() {
      _busy = true;
      _busyLabel = 'Menyiapkan render…';
      _progress = 0;
      _error = null;
      _job = null;
      _resultUrl = null;
      _savedPath = null;
    });

    try {
      final job = await _vid.render(
        code: found.code,
        start: _start,
        duration: _length,
        lines: lines,
        quality: _quality,
        fps: _fps,
        style: _style,
        dots: _dots,
        plain: _plain,
        watermark: _watermark ? 'ZaveDyaID' : '',
        engine: _threeD ? 'vscode3d' : 'kode2d',
        title: found.title,
        artist: found.artist,
      );
      if (!mounted) return;
      setState(() {
        _job = job;
        _busyLabel = 'Render ${_length}s…';
      });
      _startPoll(found.code);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _progress = 0;
        _error = 'Render gagal: $e';
      });
    }
  }

  void _startPoll(String code) {
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(milliseconds: 1300), (_) async {
      try {
        final job = await _vid.status(code);
        if (!mounted) return;
        setState(() {
          _job = job;
          if (job.busy) {
            _progress = (job.percent / 100).clamp(0.0, 1.0);
            _busyLabel = job.note.isEmpty ? 'Render…' : job.note;
          }
        });
        if (job.done) {
          _poll?.cancel();
          final rel = job.result;
          final url = rel == null || rel.isEmpty
              ? _vid.resultUrl(code)
              : (rel.startsWith('http') ? rel : '$kZavedownWeb$rel');
          await _openResult(url);
        } else if (job.state == 'error') {
          _poll?.cancel();
          setState(() {
            _busy = false;
            _error = job.error ?? 'Render gagal';
          });
        }
      } catch (_) {
        // Server sesekali 502 saat nginx reload — poll lagi, jangan matikan.
      }
    });
  }

  Future<void> _openResult(String url) async {
    await _vc?.dispose();
    final vc = VideoPlayerController.networkUrl(Uri.parse(url));
    try {
      await vc.initialize();
      await vc.setLooping(true);
      await vc.play();
      if (!mounted) {
        await vc.dispose();
        return;
      }
      setState(() {
        _vc = vc;
        _resultUrl = url;
        _busy = false;
        _progress = 1;
      });
    } catch (e) {
      await vc.dispose();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Hasil render tidak bisa diputar: $e';
      });
    }
  }

  Future<void> _save() async {
    final url = _resultUrl;
    if (url == null || _saving) return;
    setState(() => _saving = true);
    try {
      final dir = await PublicStorage.downloadsDir();
      final target = dir ?? await getApplicationDocumentsDirectory();
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final file = File('${target.path}/lirik-$stamp.mp4');
      final res = await httpClient
          .send(http.Request('GET', Uri.parse(url)))
          .timeout(const Duration(seconds: 45));
      if (res.statusCode != 200) {
        throw HttpError('Unduh hasil gagal (${res.statusCode})', res.statusCode);
      }
      final sink = file.openWrite();
      try {
        await for (final chunk in res.stream.timeout(const Duration(seconds: 60))) {
          sink.add(chunk);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (!mounted) return;
      setState(() {
        _savedPath = file.path;
        _saving = false;
      });
      zavToast(context, 'Video disimpan: ${file.path}');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = 'Simpan gagal: $e';
      });
    }
  }

  Future<void> _share() async {
    final path = _savedPath;
    if (path == null) return;
    try {
      await Share.shareXFiles([XFile(path)]);
    } catch (e) {
      if (mounted) zavToast(context, 'Bagikan gagal: $e');
    }
  }

  // ── UI ───────────────────────────────────────────────────────────────────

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
                title: 'LIRIK VID',
                actions: [
                  IconSquare(
                    icon: Icons.close,
                    onTap: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 40),
                  children: [
                    _searchCard(line, sub),
                    if (_busy) ...[
                      const SizedBox(height: 14),
                      _busyCard(line),
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 12),
                      _errorCard(line),
                    ],
                    if (_results.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      Text('HASIL PENCARIAN',
                          style: TextStyle(
                              fontFamily: 'Anton',
                              fontSize: 15,
                              letterSpacing: 0.5,
                              color: line)),
                      const SizedBox(height: 10),
                      for (final hit in _results) ...[
                        _resultRow(hit, line, sub),
                        const SizedBox(height: 8),
                      ],
                    ],
                    if (_found != null) ...[
                      const SizedBox(height: 16),
                      _songCard(line, sub),
                      const SizedBox(height: 16),
                      _segmentCard(line, sub),
                      const SizedBox(height: 16),
                      _renderCard(line, sub),
                    ],
                    if (_resultUrl != null) ...[
                      const SizedBox(height: 16),
                      _previewCard(line, sub),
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

  Widget _searchCard(Color line, Color sub) {
    return NeoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('CARI LAGU',
              style: TextStyle(
                  fontFamily: 'Anton',
                  fontSize: 15,
                  letterSpacing: 0.5,
                  color: line)),
          const SizedBox(height: 8),
          TextField(
            controller: _query,
            textInputAction: TextInputAction.search,
            style: const TextStyle(fontFamily: 'DMMono', fontSize: 13),
            onSubmitted: (_) => _search(),
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              hintText: 'Judul lagu, atau tempel link YouTube',
              suffixIcon: _query.text.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.close, size: 16),
                      onPressed: () {
                        _query.clear();
                        setState(() {});
                      },
                    ),
            ),
          ),
          const SizedBox(height: 10),
          NeoButton(
            label: _searching ? 'MENCARI…' : 'CARI & AMBIL LIRIK',
            icon: Icons.search,
            filled: true,
            expand: true,
            busy: _searching,
            onTap: _searching ? null : _search,
          ),
          const SizedBox(height: 6),
          Text(
            'Server yang unduh audionya (scrape yt-dlp) dan ambil lirik '
            'sinkronnya — HP tidak upload apa pun.',
            style: TextStyle(fontFamily: 'DMMono', fontSize: 10, height: 1.5, color: sub),
          ),
        ],
      ),
    );
  }

  Widget _busyCard(Color line) {
    return NeoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_busyLabel.isEmpty ? 'MEMPROSES…' : _busyLabel.toUpperCase(),
              style: TextStyle(
                  fontFamily: 'Anton',
                  fontSize: 14,
                  letterSpacing: 0.4,
                  color: line)),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: _progress <= 0 ? null : _progress.clamp(0.0, 1.0),
              minHeight: 8,
              color: ZavColors.accent,
              backgroundColor: ZavColors.accent.withValues(alpha: 0.15),
            ),
          ),
          const SizedBox(height: 6),
          Text('${(_progress * 100).round()}%',
              style: const TextStyle(fontFamily: 'DMMono', fontSize: 10)),
        ],
      ),
    );
  }

  Widget _errorCard(Color line) {
    return NeoCard(
      color: ZavColors.accent,
      borderColor: ZavColors.ink,
      child: Text(_error!,
          style: const TextStyle(
              fontFamily: 'DMMono', fontSize: 11.5, height: 1.5, color: Colors.white)),
    );
  }

  Widget _resultRow(LirikCandidate hit, Color line, Color sub) {
    return NeoCard(
      padding: const EdgeInsets.all(9),
      offset: ZavTheme.shadowBtn,
      onTap: () => _find(hit.url),
      child: Row(
        children: [
          Container(
            width: 52,
            height: 39,
            color: ZavColors.muted,
            child: hit.thumb == null
                ? const Icon(Icons.music_note, size: 16)
                : Image.network(
                    hit.thumb!,
                    fit: BoxFit.cover,
                    headers: imageHeaders(),
                    errorBuilder: (_, _, _) => const Icon(Icons.music_note, size: 16),
                  ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(hit.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontFamily: 'DMMono',
                        fontSize: 11.5,
                        height: 1.35,
                        fontWeight: FontWeight.w600,
                        color: line)),
                const SizedBox(height: 2),
                Text(
                  [if ((hit.author ?? '').isNotEmpty) hit.author!, hit.durationLabel]
                      .where((s) => s.isNotEmpty)
                      .join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontFamily: 'DMMono', fontSize: 9.5, color: sub),
                ),
              ],
            ),
          ),
          const Icon(Icons.chevron_right, size: 18),
        ],
      ),
    );
  }

  Widget _songCard(Color line, Color sub) {
    final found = _found!;
    final sourceLabel = switch (found.lyricSource) {
      'transcript' => 'TRANSCRIPT YOUTUBE',
      'lrclib' => 'LIRIK SINKRON (LRCLIB)',
      'lrclib-plain' => 'LIRIK (TANPA TIMING)',
      _ => 'TANPA LIRIK',
    };
    return NeoCard(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (found.thumbnail != null)
            Container(
              width: 58,
              height: 58,
              margin: const EdgeInsets.only(right: 10),
              color: ZavColors.muted,
              child: Image.network(
                found.thumbnail!,
                fit: BoxFit.cover,
                headers: imageHeaders(),
                errorBuilder: (_, _, _) => const Icon(Icons.music_note, size: 16),
              ),
            ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(found.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontFamily: 'Anton',
                        fontSize: 16,
                        letterSpacing: 0.3,
                        color: line)),
                const SizedBox(height: 4),
                Text(
                  [
                    if (found.artist.isNotEmpty) found.artist,
                    '${found.lines.length} baris lirik',
                    if (found.duration > 0) _clock(found.duration.toInt()),
                  ].join(' · '),
                  style: TextStyle(fontFamily: 'DMMono', fontSize: 10, color: sub),
                ),
                const SizedBox(height: 6),
                NeoTag(label: sourceLabel, color: ZavColors.accent, textColor: Colors.white),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _segmentCard(Color line, Color sub) {
    final found = _found!;
    final maxStart = _maxStart;
    final lines = LirikVid.window(found.lines, _start, _length);
    return NeoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('POTONGAN',
              style: TextStyle(
                  fontFamily: 'Anton',
                  fontSize: 15,
                  letterSpacing: 0.5,
                  color: line)),
          const SizedBox(height: 6),
          Text(
            'Mulai ${_clock(_start.toInt())} · durasi ${_length}s · '
            '${lines.length} baris lirik',
            style: TextStyle(fontFamily: 'DMMono', fontSize: 10.5, color: sub),
          ),
          if (found.duration > 0) ...[
            const SizedBox(height: 2),
            Slider(
              value: _start.clamp(0, maxStart == 0 ? 0.0 : maxStart),
              max: maxStart == 0 ? 1 : maxStart,
              divisions: (maxStart * 2).round() < 1 ? null : (maxStart * 2).round(),
              label: _clock(_start.toInt()),
              activeColor: ZavColors.accent,
              onChanged: maxStart == 0
                  ? null
                  : (v) {
                      setState(() => _start = (v * 2).round() / 2);
                      _stopPreview();
                    },
            ),
          ],
          const SizedBox(height: 6),
          NeoButton(
            label: _previewing ? 'STOP' : 'PUTAR POTONGAN',
            icon: _previewing ? Icons.stop : Icons.play_arrow,
            expand: true,
            small: true,
            onTap: _togglePreview,
          ),
          const SizedBox(height: 10),
          Text('DURASI',
              style: TextStyle(fontFamily: 'DMMono', fontSize: 9, letterSpacing: 0.6, color: sub)),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final len in _lengths)
                _chip('$len s', _length == len && !_threeD, () {
                  setState(() {
                    _threeD = false;
                    _length = len;
                    _start = _start.clamp(0, _maxStart).toDouble();
                  });
                  _stopPreview();
                }),
              _chip('3D 20s', _threeD, () {
                setState(() {
                  _threeD = true;
                  _length = _length > 20 ? 20 : _length;
                  _start = _start.clamp(0, _maxStart).toDouble();
                });
                _stopPreview();
              }),
            ],
          ),
          const SizedBox(height: 10),
          Text('GAYA',
              style: TextStyle(fontFamily: 'DMMono', fontSize: 9, letterSpacing: 0.6, color: sub)),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final entry in _styles.entries)
                _chip(entry.value, _style == entry.key,
                    () => setState(() => _style = entry.key)),
            ],
          ),
          const SizedBox(height: 10),
          Text('KUALITAS',
              style: TextStyle(fontFamily: 'DMMono', fontSize: 9, letterSpacing: 0.6, color: sub)),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _chip('360P', _quality == 'p360', () => setState(() => _quality = 'p360')),
              _chip('720P', _quality == 'p720', () => setState(() => _quality = 'p720')),
              _chip('1080P', _quality == 'p1080', () => setState(() => _quality = 'p1080')),
            ],
          ),
          const SizedBox(height: 10),
          Text('FRAME RATE',
              style: TextStyle(fontFamily: 'DMMono', fontSize: 9, letterSpacing: 0.6, color: sub)),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _chip('30 FPS', _fps == 30, () => setState(() => _fps = 30)),
              _chip('60 FPS', _fps == 60, () => setState(() => _fps = 60)),
            ],
          ),
          const SizedBox(height: 10),
          Text('LIRIK',
              style: TextStyle(fontFamily: 'DMMono', fontSize: 9, letterSpacing: 0.6, color: sub)),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _chip('LIRIK POLOS', _plain, () => setState(() => _plain = true)),
              _chip('KODE', !_plain, () => setState(() => _plain = false)),
              _chip('DO.YOU.THINK', _dots, () => setState(() => _dots = !_dots)),
              _chip('WATERMARK', _watermark, () => setState(() => _watermark = !_watermark)),
            ],
          ),
          if (lines.isNotEmpty) ...[
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(9),
              color: ZavColors.muted,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final l in lines.take(5))
                    Padding(
                      padding: const EdgeInsets.only(bottom: 2),
                      child: Text(
                        '${l.t.clamp(0, 999).toStringAsFixed(1)}s  ${l.text}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontFamily: 'DMMono', fontSize: 10),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _chip(String label, bool on, VoidCallback onTap) {
    return GestureDetector(
      onTap: _busy ? null : onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: on ? ZavColors.accent : Colors.transparent,
          border: Border.all(
              color: on ? ZavColors.accent : ZavColors.mutedFg, width: 1.5),
        ),
        child: Text(
          label.toUpperCase(),
          style: TextStyle(
            fontFamily: 'DMMono',
            fontSize: 10,
            letterSpacing: 0.4,
            fontWeight: FontWeight.w700,
            color: on ? Colors.white : ZavColors.mutedFg,
          ),
        ),
      ),
    );
  }

  Widget _renderCard(Color line, Color sub) {
    final job = _job;
    final canRender = !_busy && (_found?.hasLyrics ?? false);
    return NeoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('RENDER',
              style: TextStyle(
                  fontFamily: 'Anton',
                  fontSize: 15,
                  letterSpacing: 0.5,
                  color: line)),
          const SizedBox(height: 6),
          Text(
            job == null
                ? 'Video 9:16, teks diketik gaya editor kode. '
                    'Render jalan di server, HP cuma muter hasilnya.'
                : 'Status: ${job.state} · ${job.percent.toStringAsFixed(0)}%',
            style: TextStyle(fontFamily: 'DMMono', fontSize: 10, height: 1.5, color: sub),
          ),
          const SizedBox(height: 10),
          NeoButton(
            label: job?.busy == true ? 'RENDER…' : 'RENDER VIDEO LIRIK',
            icon: Icons.movie_creation_outlined,
            filled: true,
            expand: true,
            busy: _busy,
            onTap: canRender ? _render : null,
          ),
        ],
      ),
    );
  }

  Widget _previewCard(Color line, Color sub) {
    final vc = _vc;
    return NeoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('HASIL',
              style: TextStyle(
                  fontFamily: 'Anton',
                  fontSize: 15,
                  letterSpacing: 0.5,
                  color: line)),
          const SizedBox(height: 10),
          if (vc != null && vc.value.isInitialized)
            Center(
              child: AspectRatio(
                aspectRatio: vc.value.aspectRatio == 0 ? 9 / 16 : vc.value.aspectRatio,
                child: Stack(
                  alignment: Alignment.bottomCenter,
                  children: [
                    VideoPlayer(vc),
                    GestureDetector(
                      onTap: () => setState(() {
                        vc.value.isPlaying ? vc.pause() : vc.play();
                      }),
                      child: Container(
                        color: Colors.black12,
                        padding: const EdgeInsets.all(6),
                        child: Icon(
                          vc.value.isPlaying ? Icons.pause : Icons.play_arrow,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            )
          else
            Center(child: ZavLoader(label: 'MEMUAT HASIL…')),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: NeoButton(
                  label: _saving ? 'MENYIMPAN…' : 'SIMPAN',
                  icon: Icons.download,
                  filled: true,
                  busy: _saving,
                  expand: true,
                  onTap: _saving ? null : _save,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: NeoButton(
                  label: 'BAGIKAN',
                  icon: Icons.share,
                  expand: true,
                  onTap: _savedPath == null ? null : _share,
                ),
              ),
            ],
          ),
          if (_savedPath != null) ...[
            const SizedBox(height: 6),
            Text(_savedPath!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontFamily: 'DMMono', fontSize: 9, color: sub)),
          ],
        ],
      ),
    );
  }

  static String _clock(int seconds) {
    final s = seconds < 0 ? 0 : seconds;
    final m = s ~/ 60;
    return '$m:${(s % 60).toString().padLeft(2, '0')}';
  }
}
