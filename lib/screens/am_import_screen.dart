import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../core/theme.dart';
import '../core/ui.dart';
import '../services/am_project.dart';
import '../services/video_picker.dart';
import '../services/storage.dart';
import '../services/http_client.dart';

/// Import preset Alight Motion: tempel link share / file XML → server baca
/// project-nya (detect) → edit layer (foto, efek, teks) → render MP4
/// 360p-1080p 30-60fps.
class AmImportScreen extends StatefulWidget {
  const AmImportScreen({super.key});

  @override
  State<AmImportScreen> createState() => _AmImportScreenState();
}

enum _Stage { idle, detecting, ready, rendering, fetching, done }

class _AmImportScreenState extends State<AmImportScreen> {
  static const _api = AmProjectApi();

  final _url = TextEditingController();
  AmProject? _project;
  AmJob? _job;
  Timer? _timer;
  _Stage _stage = _Stage.idle;
  String? _error;
  double _progress = 0;
  int _previewMs = 600;
  int _quality = 720;
  int _fps = 30;
  int _durationSec = 5;
  Map<String, Map<String, dynamic>> _edits = {};
  File? _result;
  VideoPlayerController? _player;
  VideoPlayerController? _clipPlayer;
  bool _playing = false;
  bool _busyClip = false;
  String _backend = 'fast';

  @override
  void dispose() {
    _timer?.cancel();
    _player?.dispose();
    _clipPlayer?.dispose();
    _url.dispose();
    super.dispose();
  }

  Future<void> _detect() async {
    final raw = _url.text.trim();
    if (raw.isEmpty) {
      setState(() => _error = 'Tempel link preset atau URL XML dulu');
      return;
    }
    setState(() {
      _stage = _Stage.detecting;
      _error = null;
      _project = null;
      _edits = {};
      _result = null;
      _playing = false;
      _clipPlayer?.dispose();
      _clipPlayer = null;
    });
    try {
      final project = await _api.detect(raw);
      if (!mounted) return;
      setState(() {
        _project = project;
        _stage = _Stage.ready;
        _previewMs = (project.durationMs * 0.15).round().clamp(0, project.durationMs);
        _durationSec = (project.durationSec).clamp(1, 10);
        _fps = project.fps >= 60 ? 60 : 30;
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
    final project = _project;
    if (project == null) return;
    setState(() {
      _stage = _Stage.rendering;
      _progress = 0;
      _error = null;
      _job = const AmJob(state: 'queued', percent: 0);
    });
    try {
      final job = await _api.render(
        project.id,
        width: _quality,
        height: _backend == 'engine' ? _quality : 0,
        backend: _backend,
        fps: _fps,
        durationMs: _durationSec * 1000,
        edits: _edits,
      );
      if (!mounted) return;
      setState(() => _job = job);
      _poll();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _stage = _Stage.ready;
        _job = null;
        _error = e.toString();
      });
    }
  }

  void _poll() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 2), (timer) async {
      final project = _project;
      if (project == null) {
        timer.cancel();
        return;
      }
      try {
        final job = await _api.status(project.id);
        if (!mounted) return;
        setState(() {
          _job = job;
          if (job.isRunning) _progress = job.percent / 100;
        });
        if (job.isDone) {
          timer.cancel();
          await _download(project.id);
        } else if (job.isError) {
          timer.cancel();
          setState(() {
            _error = job.error ?? 'Render gagal';
            _stage = _Stage.ready;
          });
        }
      } catch (_) {
        // jaringan putus sesaat: biarkan polling lanjut
      }
    });
  }

  Future<void> _download(String id) async {
    if (!mounted) return;
    setState(() {
      _stage = _Stage.fetching;
      _progress = 0;
    });
    try {
      final res = await httpClient
          .send(http.Request('GET', Uri.parse(_api.resultUrl(id))))
          .timeout(const Duration(minutes: 5));
      if (res.statusCode != 200) throw HttpError('Unduh gagal (${res.statusCode})');
      final file = await _target('preset-am-${_stamp()}.mp4');
      final sink = file.openWrite();
      var received = 0;
      final total = res.contentLength ?? 0;
      try {
        await for (final chunk in res.stream.timeout(const Duration(seconds: 60))) {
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
        _stage = _Stage.ready;
      });
    }
  }

  String _stamp() {
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}${two(now.second)}';
  }

  Future<File> _target(String name) async {
    final public = await PublicStorage.downloadsDir();
    if (public != null) {
      final direct = File('${public.path}/$name');
      if (!await direct.exists()) return direct;
    }
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/ZaveDown');
    if (!await dir.exists()) await dir.create(recursive: true);
    return File('${dir.path}/${DateTime.now().millisecondsSinceEpoch}-$name');
  }

  Future<void> _selectProject(String name) async {
    final project = _project;
    if (project == null) return;
    setState(() => _stage = _Stage.detecting);
    try {
      final updated = await _api.select(project.id, name);
      if (!mounted) return;
      setState(() {
        _project = updated;
        _stage = _Stage.ready;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _stage = _Stage.ready;
        _error = e.toString();
      });
    }
  }

  Future<void> _replaceSlot(AmMediaSlot slot) async {
    final project = _project;
    if (project == null) return;
    try {
      final picked = slot.isVideo
          ? await const VideoPicker().pick()
          : await const VideoPicker().pickImage();
      if (picked == null) return;
      final file = File(picked.path);
      final bytes = await file.readAsBytes();
      if (bytes.length > 90 * 1024 * 1024) {
        setState(() => _error = 'File terlalu besar (maks 90 MB)');
        return;
      }
      setState(() => _error = null);
      await _api.replaceMedia(project.id, slot.index, bytes, picked.name);
      if (!mounted) return;
      zavToast(context, 'Media slot diganti');
      // pratinjau baru butuh frame ulang
      setState(() => _previewMs = _previewMs + 1);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    }
  }

  Future<void> _playClip() async {
    final project = _project;
    if (project == null || _busyClip) return;
    setState(() {
      _busyClip = true;
      _error = null;
    });
    try {
      final res = await httpClient
          .send(http.Request('POST', Uri.parse('${_api.clipUrl(project.id)}'))
            ..headers['Content-Type'] = 'application/json'
            ..body = '{"id":"${project.id}","startMs":${_previewMs},"durationMs":3000,"height":360,"fps":15}')
          .timeout(const Duration(minutes: 5));
      if (res.statusCode != 200) {
        final txt = await res.stream.bytesToString();
        throw HttpError('Klip gagal (${res.statusCode}) $txt');
      }
      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/am-clip-${project.id}.mp4');
      final sink = file.openWrite();
      await res.stream.pipe(sink);
      await sink.close();
      if (!mounted) return;
      await _clipPlayer?.dispose();
      _clipPlayer = VideoPlayerController.file(file);
      await _clipPlayer!.initialize();
      await _clipPlayer!.setLooping(true);
      await _clipPlayer!.play();
      if (!mounted) return;
      setState(() {
        _playing = true;
        _busyClip = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busyClip = false;
        _error = e.toString();
      });
    }
  }

  void _toggle(AmLayer layer, bool visible) {
    final e = Map<String, dynamic>.from(_edits[layer.id] ?? {});
    e['hidden'] = !visible;
    setState(() => _edits[layer.id] = e);
  }

  bool _visible(AmLayer layer) => _edits[layer.id]?['hidden'] != true;

  double _numOf(AmLayer layer, String key, double fallback) {
    final v = _edits[layer.id]?[key];
    return (v as num?)?.toDouble() ?? fallback;
  }

  void _setEdit(AmLayer layer, String key, dynamic value) {
    final e = Map<String, dynamic>.from(_edits[layer.id] ?? {});
    if (value == null) {
      e.remove(key);
    } else {
      e[key] = value;
    }
    setState(() => _edits[layer.id] = e);
  }

  Future<void> _editLayer(AmLayer layer) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).brightness == Brightness.dark
          ? ZavColors.darkCard
          : ZavColors.card,
      builder: (sheetCtx) => StatefulBuilder(builder: (ctx, setSheet) {
        final sub = Theme.of(context).brightness == Brightness.dark
            ? const Color(0xFFB4B4B8)
            : ZavColors.mutedFg;
        final line = Theme.of(context).brightness == Brightness.dark
            ? ZavColors.darkInk
            : ZavColors.ink;
        Widget slider(String label, String key, double min, double max, double fallback) {
          final value = _numOf(layer, key, fallback).clamp(min, max).toDouble();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('$label ${value.toStringAsFixed(2)}',
                  style: TextStyle(fontFamily: 'DMMono', fontSize: 10, color: line)),
              Slider(
                value: value,
                min: min,
                max: max,
                activeColor: ZavColors.accent,
                onChanged: (v) {
                  _setEdit(layer, key, (v - fallback).abs() < 0.01 ? null : v);
                  setSheet(() {});
                  setState(() {});
                },
              ),
            ],
          );
        }

        return SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + MediaQuery.of(ctx).viewInsets.bottom),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(layer.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontFamily: 'Anton', fontSize: 16, color: line)),
                  Text(
                    '${layer.type} · ${(layer.endMs - layer.startMs) / 1000}s'
                    '${layer.effects.isEmpty ? '' : ' · ${layer.effects.join(', ')}'}',
                    style: TextStyle(fontFamily: 'DMMono', fontSize: 9, color: sub),
                  ),
                  if (layer.text != null) ...[
                    const SizedBox(height: 10),
                    TextField(
                      controller: TextEditingController(
                          text: _edits[layer.id]?['text']?.toString() ?? layer.text ?? ''),
                      maxLines: 3,
                      style: TextStyle(fontFamily: 'DMMono', fontSize: 12, color: line),
                      decoration: const InputDecoration(labelText: 'Teks'),
                      onChanged: (v) => _setEdit(layer, 'text', v),
                    ),
                  ],
                  const SizedBox(height: 6),
                  slider('Opasitas', 'opacity', 0, 1, 1),
                  slider('Skala', 'scale', -0.6, 1.2, 0),
                  slider('Rotasi', 'rot', -180, 180, 0),
                  slider('Geser X', 'dx', -400, 400, 0),
                  slider('Geser Y', 'dy', -400, 400, 0),
                  slider('Exposure', 'exposure', -0.8, 0.8, 0),
                  const SizedBox(height: 6),
                  NeoButton(
                    label: 'Reset layer ini',
                    small: true,
                    expand: true,
                    onTap: () {
                      setState(() => _edits.remove(layer.id));
                      setSheet(() {});
                    },
                  ),
                ],
              ),
            ),
          ),
        );
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    final sub = dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg;
    final project = _project;
    final busy = _stage == _Stage.detecting ||
        _stage == _Stage.rendering ||
        _stage == _Stage.fetching;

    return Scaffold(
      body: DotBackground(
        child: SafeArea(
          child: Column(
            children: [
              NeoHeader(
                title: 'Preset dari AM',
                actions: [
                  IconSquare(icon: Icons.close, onTap: () => Navigator.of(context).pop()),
                ],
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 40),
                  children: [
                    NeoCard(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('IMPORT PRESET ALIGHT MOTION',
                              style: TextStyle(
                                  fontFamily: 'Anton',
                                  fontSize: 16,
                                  letterSpacing: 0.4,
                                  color: line)),
                          const SizedBox(height: 6),
                          Text(
                            'Tempel link share alightcreative.com atau URL file XML '
                            '(Google Drive juga bisa). Server yang membaca preset, '
                            'kamu tinggal atur layer lalu render.',
                            style: TextStyle(
                                fontFamily: 'DMMono', fontSize: 10, height: 1.55, color: sub),
                          ),
                          const SizedBox(height: 10),
                          TextField(
                            controller: _url,
                            maxLines: 2,
                            minLines: 1,
                            style: TextStyle(fontFamily: 'DMMono', fontSize: 11, color: line),
                            decoration: const InputDecoration(
                              labelText: 'Link preset / XML',
                              hintText: 'https://alightcreative.com/am/share/...',
                            ),
                          ),
                          const SizedBox(height: 10),
                          NeoButton(
                            label: _stage == _Stage.detecting ? 'Membaca preset…' : 'Deteksi preset',
                            icon: Icons.travel_explore,
                            filled: true,
                            expand: true,
                            busy: _stage == _Stage.detecting,
                            onTap: busy ? null : _detect,
                          ),
                        ],
                      ),
                    ),
                    if (project != null) ...[
                      const SizedBox(height: 12),
                      if (project.hasChoices) ...[
                        _projectsCard(project, line: line, sub: sub),
                        const SizedBox(height: 12),
                      ],
                      _previewCard(project, dark: dark, line: line, sub: sub),
                      const SizedBox(height: 12),
                      if (project.slots.isNotEmpty) ...[
                        _slotsCard(project, line: line, sub: sub),
                        const SizedBox(height: 12),
                      ],
                      _layersCard(project, dark: dark, line: line, sub: sub),
                      const SizedBox(height: 12),
                      _renderCard(project, dark: dark, line: line, sub: sub),
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 12),
                      NeoCard(
                        padding: const EdgeInsets.all(12),
                        child: Text(_error!,
                            style: TextStyle(
                                fontFamily: 'DMMono',
                                fontSize: 10.5,
                                height: 1.5,
                                color: ZavColors.accent)),
                      ),
                    ],
                    if (_result != null && _stage == _Stage.done) ...[
                      const SizedBox(height: 12),
                      _resultCard(line: line, sub: sub),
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

  Widget _previewCard(AmProject project, {required bool dark, required Color line, required Color sub}) {
    final maxMs = project.durationMs <= 0 ? 1000 : project.durationMs;
    return NeoCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(project.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontFamily: 'Anton', fontSize: 15, color: line)),
          Text(
            '${project.width}×${project.height} · ${project.fps} fps · '
            '${project.durationSec}s · ${project.layers.length} layer'
            '${project.audio ? ' · audio' : ''}',
            style: TextStyle(fontFamily: 'DMMono', fontSize: 9.5, color: sub),
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: AspectRatio(
              aspectRatio: project.width / project.height,
              child: Image.network(
                _api.previewUrl(project.id, atMs: _previewMs),
                fit: BoxFit.contain,
                gaplessPlayback: true,
                loadingBuilder: (_, child, progress) => progress == null
                    ? child
                    : Container(
                        color: dark ? ZavColors.darkMuted : ZavColors.muted,
                        alignment: Alignment.center,
                        child: const SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                errorBuilder: (_, __, ___) => Container(
                  color: dark ? ZavColors.darkMuted : ZavColors.muted,
                  alignment: Alignment.center,
                  child: Text('preview belum siap',
                      style: TextStyle(fontFamily: 'DMMono', fontSize: 10, color: sub)),
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          if (_playing && _clipPlayer != null && _clipPlayer!.value.isInitialized)
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: AspectRatio(
                aspectRatio: _clipPlayer!.value.aspectRatio == 0
                    ? 1
                    : _clipPlayer!.value.aspectRatio,
                child: VideoPlayer(_clipPlayer!),
              ),
            ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: NeoButton(
                  label: _busyClip
                      ? 'Menyiapkan klip…'
                      : (_playing ? 'Putar ulang' : 'Putar pratinjau'),
                  icon: Icons.play_circle_outline,
                  small: true,
                  expand: true,
                  busy: _busyClip,
                  onTap: _busyClip ? null : _playClip,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: NeoButton(
                  label: 'Frame akurat',
                  icon: Icons.image_outlined,
                  small: true,
                  expand: true,
                  onTap: () => setState(() => _previewMs = _previewMs + 1),
                ),
              ),
            ],
          ),
          Slider(
            value: _previewMs.toDouble().clamp(0, maxMs.toDouble()),
            min: 0,
            max: maxMs.toDouble(),
            activeColor: ZavColors.accent,
            onChanged: (v) => setState(() => _previewMs = v.round()),
          ),
          Text('Pratinjau ${(_previewMs / 1000).toStringAsFixed(1)}s / ${project.durationSec}s',
              style: TextStyle(fontFamily: 'DMMono', fontSize: 9, color: sub)),
        ],
      ),
    );
  }

  Widget _projectsCard(AmProject project, {required Color line, required Color sub}) {
    return NeoCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('PILIH PROJECT',
              style: TextStyle(
                  fontFamily: 'Anton', fontSize: 15, letterSpacing: 0.4, color: line)),
          const SizedBox(height: 4),
          Text('Paket share ini berisi ${project.projects.length} project — pilih satu.',
              style: TextStyle(fontFamily: 'DMMono', fontSize: 9.5, height: 1.5, color: sub)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: project.projects.map((choice) {
              final active = choice.name == project.selectedProject;
              return NeoButton(
                label: choice.title.isEmpty ? choice.name : choice.title,
                small: true,
                filled: active,
                onTap: _stage == _Stage.detecting || active
                    ? null
                    : () => _selectProject(choice.name),
              );
            }).toList(),
          ),
        ],
      ),
    );
  }

  Widget _slotsCard(AmProject project, {required Color line, required Color sub}) {
    return NeoCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('FOTO / VIDEO',
              style: TextStyle(
                  fontFamily: 'Anton', fontSize: 15, letterSpacing: 0.4, color: line)),
          const SizedBox(height: 4),
          Text('Ketuk Ganti untuk memasukkan gambar/video milikmu ke slot itu.',
              style: TextStyle(fontFamily: 'DMMono', fontSize: 9.5, height: 1.5, color: sub)),
          const SizedBox(height: 8),
          ...project.slots.where((s) => s.replaceable).map((slot) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(
                  children: [
                    Icon(
                      slot.isVideo ? Icons.videocam_outlined : Icons.image_outlined,
                      size: 16,
                      color: sub,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        slot.isVideo ? 'Video ${slot.index}' : 'Foto ${slot.index}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontFamily: 'DMMono', fontSize: 10.5, color: line),
                      ),
                    ),
                    NeoButton(
                      label: 'Ganti',
                      small: true,
                      onTap: _busyClip || _stage == _Stage.rendering
                          ? null
                          : () => _replaceSlot(slot),
                    ),
                  ],
                ),
              )),
        ],
      ),
    );
  }

  Widget _layersCard(AmProject project, {required bool dark, required Color line, required Color sub}) {
    return NeoCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('LAYER (${project.layers.length})',
              style: TextStyle(
                  fontFamily: 'Anton', fontSize: 15, letterSpacing: 0.4, color: line)),
          const SizedBox(height: 4),
          Text('Matikan yang tidak dipakai, ketuk untuk atur posisi/opasitas/teks.',
              style: TextStyle(fontFamily: 'DMMono', fontSize: 9.5, height: 1.5, color: sub)),
          const SizedBox(height: 6),
          ...project.layers.reversed.map((layer) {
            final visible = _visible(layer);
            final kind = layer.isVideo
                ? 'video'
                : layer.isImage
                    ? 'foto'
                    : layer.text != null
                        ? 'teks'
                        : layer.isNull
                            ? 'null'
                            : 'shape';
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: InkWell(
                onTap: () => _editLayer(layer),
                child: Row(
                  children: [
                    SizedBox(
                      width: 34,
                      child: Switch(
                        value: visible,
                        activeThumbColor: ZavColors.accent,
                        onChanged: _stage == _Stage.rendering ? null : (v) => _toggle(layer, v),
                      ),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(layer.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontFamily: 'DMMono',
                                  fontSize: 10.5,
                                  color: visible ? line : sub)),
                          Text(
                            '$kind · ${((layer.startMs) / 1000).toStringAsFixed(1)}-'
                            '${(layer.endMs / 1000).toStringAsFixed(1)}s'
                            '${layer.effects.isEmpty ? '' : ' · ${layer.effects.take(3).join(', ')}'}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontFamily: 'DMMono', fontSize: 8.5, color: sub),
                          ),
                        ],
                      ),
                    ),
                    Icon(Icons.tune, size: 16, color: sub),
                  ],
                ),
              ),
            );
          }),
        ],
      ),
    );
  }

  Widget _renderCard(AmProject project, {required bool dark, required Color line, required Color sub}) {
    final running = _stage == _Stage.rendering || _stage == _Stage.fetching;
    final label = switch (_stage) {
      _Stage.rendering => (_job?.state == 'queued')
          ? 'Dalam antrean…'
          : 'Render di server… ${(_progress * 100).toStringAsFixed(0)}%',
      _Stage.fetching => 'Ambil video ${(_progress * 100).toStringAsFixed(0)}%',
      _Stage.done => 'Render versi lain',
      _ => 'Render preset ini',
    };
    final engine = _backend == 'engine';
    // Engine asli CPU-only: 360p ±4,5 dtk/frame, 480p ±7 dtk, 720p ±15 dtk.
    final maxDur = project.durationSec.clamp(1, engine ? 20 : 15);
    return NeoCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('RENDER MP4',
              style: TextStyle(
                  fontFamily: 'Anton', fontSize: 15, letterSpacing: 0.4, color: line)),
          const SizedBox(height: 8),
          Row(
            children: [
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: NeoButton(
                  label: 'Cepat',
                  small: true,
                  filled: _backend == 'fast',
                  onTap: running ? null : () => setState(() => _backend = 'fast'),
                ),
              ),
              NeoButton(
                label: 'Akurat (engine AM)',
                small: true,
                filled: _backend == 'engine',
                onTap: running
                    ? null
                    : () => setState(() {
                          _backend = 'engine';
                          if (_quality > 720 || _quality < 360) _quality = 360;
                          if (_fps > 30) _fps = 30;
                        }),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _chips('Kualitas', engine ? const [360, 480, 720] : const [720, 1080],
              _quality.clamp(engine ? 360 : 720, engine ? 720 : 1080),
              (v) => setState(() => _quality = v),
              running: running, sub: sub, line: line),
          _chips('FPS', engine ? const [30] : const [30, 60], _fps, (v) => setState(() => _fps = v),
              running: running, sub: sub, line: line),
          _chips(
            'Durasi',
            [3, 5, 10, maxDur],
            _durationSec.clamp(1, maxDur),
            (v) => setState(() => _durationSec = v),
            labels: {3: '3s', 5: '5s', 10: '10s', maxDur: maxDur > 10 ? '${maxDur}s' : '${maxDur}s'},
            running: running,
            sub: sub,
            line: line,
          ),
          const SizedBox(height: 8),
          if (running) ...[
            ClipRRect(
              child: LinearProgressIndicator(
                value: _progress == 0 ? null : _progress.clamp(0.0, 1.0),
                minHeight: 10,
                backgroundColor: dark ? ZavColors.darkMuted : ZavColors.muted,
                color: ZavColors.accent,
              ),
            ),
            const SizedBox(height: 8),
            if (engine && _job != null && _job!.etaMs != null)
              Text(
                _job!.isRunning
                    ? '±${((_job!.remainingMs + 59999) ~/ 60000).clamp(1, 999)} menit lagi · '
                        '${_job!.frames ?? 0}/${_job!.totalFrames ?? 0} frame · '
                        '${_job!.segments ?? 1} segmen paralel'
                    : 'Total ±${(_job!.etaMs! / 60000).toStringAsFixed(0)} menit',
                style: TextStyle(fontFamily: 'DMMono', fontSize: 9.5, height: 1.5, color: line),
              ),
            const SizedBox(height: 10),
          ],
          NeoButton(
            label: label,
            icon: running ? null : Icons.movie_creation_outlined,
            filled: true,
            expand: true,
            busy: running,
            onTap: running ? null : _render,
          ),
          const SizedBox(height: 6),
          Text(
            engine
                ? 'Mesin akurat = engine Alight Motion asli, hasil identik AM. '
                  'CPU-only: ±4,5 dtk/frame di 360p, ±7 dtk di 480p, ±15 dtk di 720p. '
                  'Render dipecah 3 segmen paralel, jadi total dibagi ~3. '
                  'Di atas ~20 menit ditolak — turunkan resolusi/durasi, atau pakai mesin Cepat.'
                : 'Mesin cepat (canvas): ±10 detik per detik video di 1080p60, '
                  'lebih cepat di 360p/720p. Hasil masuk folder Download.',
            style: TextStyle(fontFamily: 'DMMono', fontSize: 9.5, height: 1.5, color: sub),
          ),
        ],
      ),
    );
  }

  Widget _chips(
    String label,
    List<int> values,
    int active,
    void Function(int) onPick, {
    Map<int, String> labels = const {},
    required bool running,
    required Color sub,
    required Color line,
  }) {
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        children: [
          SizedBox(
            width: 58,
            child: Text(label,
                style: TextStyle(
                    fontFamily: 'DMMono', fontSize: 9, letterSpacing: 0.5, color: sub)),
          ),
          ...values.map((v) => Padding(
                padding: const EdgeInsets.only(right: 6),
                child: NeoButton(
                  label: labels[v] ?? '$v${label == 'FPS' ? '' : 'p'}',
                  small: true,
                  filled: v == active,
                  onTap: running ? null : () => onPick(v),
                ),
              )),
        ],
      ),
    );
  }

  Widget _resultCard({required Color line, required Color sub}) {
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
                aspectRatio: player.value.aspectRatio == 0 ? 1 : player.value.aspectRatio,
                child: VideoPlayer(player),
              ),
            ),
          const SizedBox(height: 8),
          Text(_result?.path ?? '',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontFamily: 'DMMono', fontSize: 9, color: sub)),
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
