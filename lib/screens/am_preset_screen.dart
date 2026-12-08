import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:share_plus/share_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:http/http.dart' as http;
import 'package:video_player/video_player.dart';

import '../core/theme.dart';
import '../core/anim.dart';
import '../core/ui.dart';
import '../services/am_preset.dart';
import '../services/storage.dart';
import '../services/http_client.dart';
import '../services/video_picker.dart';
import 'am_import_screen.dart';

/// Render Preset AM — tempel efek bergaya Alight Motion ke video sendiri.
///
/// Server yang merender (ffmpeg, `server/ampreset.js`), jadi resolusi dan fps
/// video tetap seperti aslinya; yang berubah cuma gerak/grade sesuai preset.
class AmPresetScreen extends StatefulWidget {
  const AmPresetScreen({super.key});

  @override
  State<AmPresetScreen> createState() => _AmPresetScreenState();
}

enum _Stage { idle, uploading, rendering, fetching, done }

class _AmPresetScreenState extends State<AmPresetScreen> {
  static const _api = AmPreset();
  static const _maxBytes = 90 * 1024 * 1024;

  AmPresetCatalog _catalog = AmPresetCatalog.fallback;
  File? _file;
  String _fileName = '';
  int _fileSize = 0;
  AmPresetSession? _session;
  String? _presetId;
  double _intensity = 1;
  AmPresetJob? _job;
  Timer? _timer;
  _Stage _stage = _Stage.idle;
  double _progress = 0;
  String? _error;
  File? _result;
  VideoPlayerController? _player;

  @override
  void initState() {
    super.initState();
    _loadCatalog();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _player?.dispose();
    super.dispose();
  }

  Future<void> _loadCatalog() async {
    try {
      final catalog = await _api.catalog();
      if (!mounted || catalog.isEmpty) return;
      setState(() {
        _catalog = catalog;
        final ids = catalog.presets.map((p) => p.id).toSet();
        if (_presetId == null || !ids.contains(_presetId)) {
          _presetId = catalog.presets.first.id;
        }
      });
    } catch (_) {
      // Katalog bawaan sudah dipakai; jangan ganggu user dengan error jaringan.
    }
  }

  Future<void> _pick() async {
    setState(() => _error = null);
    try {
      final picked = await const VideoPicker().pick();
      if (picked == null) return;
      final file = File(picked.path);
      if (picked.size > _maxBytes) {
        setState(() => _error =
            'Video ${_fmt(picked.size)} — maksimal ${_fmt(_maxBytes)}. Potong dulu.');
        return;
      }
      await _player?.dispose();
      _player = null;
      setState(() {
        _file = file;
        _fileName = picked.name;
        _fileSize = picked.size;
        _session = null;
        _job = null;
        _result = null;
        _stage = _Stage.idle;
        _progress = 0;
      });
    } catch (e) {
      setState(() => _error = e.toString());
    }
  }

  Future<void> _upload() async {
    final file = _file;
    if (file == null || _stage == _Stage.uploading) return;
    setState(() {
      _stage = _Stage.uploading;
      _progress = 0;
      _error = null;
    });
    try {
      final session = await _api.upload(
        file,
        onProgress: (p) {
          if (mounted) setState(() => _progress = p.clamp(0, 1));
        },
      );
      if (!mounted) return;
      setState(() {
        _session = session;
        _stage = _Stage.idle;
        _progress = 1;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _stage = _Stage.idle;
        _error = e.toString();
      });
    }
  }

  Future<void> _render() async {
    final session = _session;
    final preset = _presetId;
    if (session == null || preset == null) return;
    setState(() {
      _error = null;
      _result = null;
      _job = const AmPresetJob(state: 'queued', percent: 0);
      _stage = _Stage.rendering;
      _progress = 0;
    });
    try {
      final job = await _api.render(session.code, preset, intensity: _intensity);
      if (!mounted) return;
      setState(() => _job = job);
      _poll();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _job = null;
        _stage = _Stage.idle;
        _error = e.toString();
      });
    }
  }

  void _poll() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 2), (timer) async {
      final session = _session;
      final preset = _presetId;
      if (session == null || preset == null) {
        timer.cancel();
        return;
      }
      try {
        final job = await _api.status(session.code);
        if (!mounted) return;
        setState(() {
          _job = job;
          if (job.isRunning) _progress = job.percent / 100;
        });
        if (job.isDone) {
          timer.cancel();
          await _download(session.code, preset);
        } else if (job.isError) {
          timer.cancel();
          setState(() {
            _error = job.error ?? 'Render gagal di server';
            _stage = _Stage.idle;
          });
        }
      } catch (_) {
        // Jaringan putus sesaat: biarkan timer lanjut, jangan bunuh job.
      }
    });
  }

  Future<void> _download(String code, String preset) async {
    if (!mounted) return;
    setState(() {
      _stage = _Stage.fetching;
      _progress = 0;
    });
    try {
      final res = await httpClient
          .send(http.Request('GET', Uri.parse(_api.resultUrl(code, preset))))
          .timeout(const Duration(minutes: 3));
      if (res.statusCode != 200) {
        throw HttpError('Unduh gagal (${res.statusCode})');
      }
      final file = await _target('${_baseName()}-$preset.mp4');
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
        _result = file;
        _stage = _Stage.done;
        _progress = 1;
      });
      zavToast(context, 'Video preset siap');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _stage = _Stage.idle;
      });
    }
  }

  String _baseName() {
    final name = _fileName.isEmpty ? 'video' : _fileName;
    final dot = name.lastIndexOf('.');
    final base = dot > 0 ? name.substring(0, dot) : name;
    return base.replaceAll(RegExp(r'[^A-Za-z0-9 _-]'), '_').trim();
  }

  Future<File> _target(String name) async {
    final base = name.endsWith('.mp4') ? name.substring(0, name.length - 4) : name;
    final public = await PublicStorage.downloadsDir();
    if (public != null) {
      final direct = File('${public.path}/$name');
      if (!await direct.exists()) return direct;
      return File('${public.path}/$base ${DateTime.now().millisecondsSinceEpoch}.mp4');
    }
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/ZaveDown');
    if (!await dir.exists()) await dir.create(recursive: true);
    return File('${dir.path}/$base ${DateTime.now().millisecondsSinceEpoch}.mp4');
  }

  static String _fmt(int bytes) {
    if (bytes >= 1048576) return '${(bytes / 1048576).toStringAsFixed(1)} MB';
    return '${(bytes / 1024).toStringAsFixed(0)} KB';
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    final sub = dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg;
    final busy = _busy;

    return Scaffold(
      body: DotBackground(
        child: SafeArea(
          child: Column(
            children: [
              NeoHeader(
                title: 'Preset AM',
                actions: [
                  IconSquare(
                    icon: Icons.close,
                    onTap: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 18, 16, 40),
                  children: [
                    NeoCard(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('PRESET DARI ALIGHT MOTION',
                              style: TextStyle(
                                  fontFamily: 'Anton',
                                  fontSize: 16,
                                  letterSpacing: 0.4,
                                  color: line)),
                          const SizedBox(height: 6),
                          Text(
                            'Punya preset dari app AM? Tempel link share atau file '
                            'XML-nya, server yang baca project-nya. Layer, teks, '
                            'dan efek bisa diatur sebelum render.',
                            style: TextStyle(
                                fontFamily: 'DMMono',
                                fontSize: 10,
                                height: 1.55,
                                color: sub),
                          ),
                          const SizedBox(height: 10),
                          NeoButton(
                            label: 'Import preset AM',
                            icon: Icons.cloud_download_outlined,
                            filled: true,
                            expand: true,
                            onTap: busy
                                ? null
                                : () => Navigator.of(context)
                                    .push(zavRoute(const AmImportScreen())),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    NeoCard(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('EFEK PRESET',
                              style: TextStyle(
                                  fontFamily: 'Anton',
                                  fontSize: 18,
                                  letterSpacing: 0.4,
                                  color: line)),
                          const SizedBox(height: 6),
                          Text(
                            'Tempel efek gaya Alight Motion ke videomu. Resolusi '
                            'dan fps tetap seperti aslinya — yang berubah cuma '
                            'gerak & grade. Dirender di server, hasil MP4 masuk '
                            'folder Download.',
                            style: TextStyle(
                                fontFamily: 'DMMono',
                                fontSize: 10.5,
                                height: 1.55,
                                color: sub),
                          ),
                          const SizedBox(height: 12),
                          NeoButton(
                            label: _file == null ? 'Pilih video' : 'Ganti video',
                            icon: Icons.video_library_outlined,
                            expand: true,
                            onTap: busy ? null : _pick,
                          ),
                          if (_file != null) ...[
                            const SizedBox(height: 8),
                            Text(
                              '$_fileName · ${_fmt(_fileSize)}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontFamily: 'DMMono', fontSize: 10, color: sub),
                            ),
                          ],
                          if (_file != null && _session == null) ...[
                            const SizedBox(height: 10),
                            NeoButton(
                              label: _stage == _Stage.uploading
                                  ? 'Upload ${(_progress * 100).toStringAsFixed(0)}%'
                                  : 'Upload ke server',
                              icon: Icons.cloud_upload_outlined,
                              filled: true,
                              expand: true,
                              busy: _stage == _Stage.uploading,
                              onTap: _stage == _Stage.uploading ? null : _upload,
                            ),
                          ],
                          if (_session != null) ...[
                            const SizedBox(height: 10),
                            Text(
                              '${_session!.width}×${_session!.height} · '
                              '${_session!.fps.toStringAsFixed(0)} fps · '
                              '${_session!.duration}s · ${_fmt(_session!.size)}',
                              style: TextStyle(
                                  fontFamily: 'DMMono', fontSize: 9.5, color: sub),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (_session != null) ...[
                      const SizedBox(height: 12),
                      _presetPicker(dark: dark, line: line, sub: sub),
                      const SizedBox(height: 12),
                      _renderCard(dark: dark, line: line, sub: sub),
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 12),
                      NeoCard(
                        padding: const EdgeInsets.all(12),
                        child: Text(
                          _error!,
                          style: TextStyle(
                              fontFamily: 'DMMono',
                              fontSize: 10.5,
                              height: 1.5,
                              color: ZavColors.accent),
                        ),
                      ),
                    ],
                    if (_result != null && _stage == _Stage.done) ...[
                      const SizedBox(height: 12),
                      _resultCard(dark: dark, line: line, sub: sub),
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

  Widget _presetPicker({required bool dark, required Color line, required Color sub}) {
    return NeoCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('PILIH PRESET',
              style: TextStyle(
                  fontFamily: 'Anton', fontSize: 15, letterSpacing: 0.4, color: line)),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: _catalog.presets.map((p) {
              final active = p.id == _presetId;
              return GestureDetector(
                onTap: (_stage == _Stage.idle || _stage == _Stage.done)
                    ? () => setState(() {
                          _presetId = p.id;
                          if (_stage == _Stage.done) _result = null;
                        })
                    : null,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  decoration: BoxDecoration(
                    color: active
                        ? ZavColors.accent
                        : (dark ? ZavColors.darkMuted : ZavColors.muted),
                    border: Border.all(
                      color: active ? ZavColors.accent : line,
                      width: active ? 2 : 1.5,
                    ),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        p.name,
                        style: TextStyle(
                          fontFamily: 'DMMono',
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: active ? Colors.black : line,
                        ),
                      ),
                      Text(
                        p.tag,
                        style: TextStyle(
                          fontFamily: 'DMMono',
                          fontSize: 8.5,
                          color: active ? Colors.black54 : sub,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }).toList(),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Text('KEKUATAN',
                  style: TextStyle(
                      fontFamily: 'DMMono',
                      fontSize: 9,
                      letterSpacing: 1,
                      color: sub)),
              const SizedBox(width: 10),
              ..._catalog.intensities.map((o) {
                final active = (o.value - _intensity).abs() < 0.01;
                return Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: NeoButton(
                    label: o.label,
                    small: true,
                    filled: active,
                      onTap: _busy
                        ? null
                        : () => setState(() => _intensity = o.value),
                  ),
                );
              }),
            ],
          ),
        ],
      ),
    );
  }

  bool get _busy =>
      _stage == _Stage.uploading ||
      _stage == _Stage.rendering ||
      _stage == _Stage.fetching;

  Widget _renderCard({required bool dark, required Color line, required Color sub}) {
    final running = _stage == _Stage.rendering || _stage == _Stage.fetching;
    final label = switch (_stage) {
      _Stage.rendering => (_job?.state == 'queued')
          ? 'Dalam antrean…'
          : 'Render di server… ${(_progress * 100).toStringAsFixed(0)}%',
      _Stage.fetching => 'Ambil video ${(_progress * 100).toStringAsFixed(0)}%',
      _Stage.done => 'Render preset lain',
      _ => 'Render preset ini',
    };
    return NeoCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (running) ...[
            ClipRRect(
              child: LinearProgressIndicator(
                value: _progress == 0 ? null : _progress.clamp(0.0, 1.0),
                minHeight: 10,
                backgroundColor: dark ? ZavColors.darkMuted : ZavColors.muted,
                color: ZavColors.accent,
              ),
            ),
            const SizedBox(height: 10),
          ],
          NeoButton(
            label: label,
            icon: running ? null : Icons.auto_awesome,
            filled: true,
            expand: true,
            busy: running,
            onTap: running ? null : _render,
          ),
          const SizedBox(height: 6),
          Text(
            'Render ±10–30 detik per 5 detik video (CPU). Jangan tutup app '
            'sampai bar selesai.',
            style: TextStyle(fontFamily: 'DMMono', fontSize: 9.5, height: 1.5, color: sub),
          ),
        ],
      ),
    );
  }

  Widget _resultCard({required bool dark, required Color line, required Color sub}) {
    final player = _player;
    final ready = player != null && player.value.isInitialized;
    return NeoCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('HASIL',
              style: TextStyle(
                  fontFamily: 'Anton', fontSize: 15, letterSpacing: 0.4, color: line)),
          const SizedBox(height: 10),
          if (ready)
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: AspectRatio(
                aspectRatio: player.value.aspectRatio == 0
                    ? 9 / 16
                    : player.value.aspectRatio,
                child: VideoPlayer(player),
              ),
            ),
          const SizedBox(height: 10),
          Text(
            _result?.path ?? '',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontFamily: 'DMMono', fontSize: 9, color: sub),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: NeoButton(
                  label: 'Buka video',
                  icon: Icons.play_circle_outline,
                  expand: true,
                  onTap: () async {
                    final file = _result;
                    if (file != null) await OpenFilex.open(file.path);
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: NeoButton(
                  label: 'Bagikan',
                  icon: Icons.share_outlined,
                  expand: true,
                  onTap: () {
                    final path = _result?.path;
                    if (path != null) Share.shareXFiles([XFile(path)]);
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
