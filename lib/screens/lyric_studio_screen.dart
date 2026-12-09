import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

import '../core/theme.dart';
import '../core/ui.dart';
import '../services/http_client.dart';
import '../services/lyric_catalog.dart';
import '../services/lyric_style.dart';
import '../services/fgsi_lyric_style.dart';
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
    this.fgsiApi,
  });

  /// Bisa diisi versi tiruan saat test; default memakai server asli.
  final LyricCatalogApi catalogApi;
  final LyricStyleApi styleApi;
  final FgsiLyricStyle? fgsiApi;

  @override
  State<LyricStudioScreen> createState() => _LyricStudioScreenState();
}

/// Posisi preview setelah geser/skip: tidak boleh < 0 dan tidak lewat durasi lagu.
double lyricSeekTarget(double pos, int deltaSeconds, double total) {
  final target = pos + deltaSeconds;
  if (target <= 0) return 0;
  if (total > 0 && target > total) return total;
  return target;
}

enum _Stage { idle, uploading, rendering, fetching, done }

class _LyricStudioScreenState extends State<LyricStudioScreen> {
  LyricStyleApi get _api => widget.styleApi;
  LyricCatalogApi get _catalogApi => widget.catalogApi;

  final _lyrics = TextEditingController();
  final _title = TextEditingController(text: 'lirik');
  final _ytUrl = TextEditingController();
  final _startCtl = TextEditingController(text: '0');
  final _endCtl = TextEditingController(text: '30');
  final _searchCtl = TextEditingController();
  final _introCtl = TextEditingController();
  final _outroCtl = TextEditingController(text: '© ZaveDown');
  /// Judul masih ikut judul lagu (user belum mengetik judul sendiri).
  bool _titleAuto = true;

  List<LyricEngine> _engines = const [];
  String _engineId = '';
  String? _variantId;
  String? _themeId;
  String _fxId = 'none';
  bool _loadingCatalog = true;
  String? _catalogError;

  /// Pilihan UI dari server (`options` di `/api/catalog`). Diubah lewat
  /// `server/lyricstyle/options.json`, bukan APK baru.
  LyricOptions _options = LyricOptions.fallback;

  File? _audioFile;
  String _audioName = '';
  double _audioDuration = 0;
  LyricAudio? _uploaded;

  /// `file` = upload dari HP, `yt` = ambil lagu + lirik dari YouTube.
  String _source = 'file';
  LyricTrack? _track;
  String _trackInfo = '';
  bool _detecting = false;
  bool _fetchingTrack = false;

  /// Detik awal lagu yang dipakai + panjang video (10-60 detik).
  double _clipStart = 0;
  int _clip = 30;

  /// Preview lagu (audio di server) + posisi putar saat ini.
  VideoPlayerController? _preview;
  double _previewPos = 0;
  bool _previewDragging = false; // sedang geser slider: listener jangan lawan posisi

  /// Hasil pencarian lagu (kata kunci di YouTube).
  final List<LyricSearchHit> _hits = [];
  bool _searching = false;

  String _quality = '720';
  int _fps = 30;
  _Stage _stage = _Stage.idle;
  double _progress = 0;
  LyricJob? _job;
  Timer? _timer;
  String? _error;

  /// Engine kedua: renderer vscode-lyric-studio (FGSI) lewat API publiknya.
  FgsiLyricStyle? _fgsi;
  FgsiTask? _fgsiTask;
  bool _useFgsi = false;

  String? _videoPath;
  VideoPlayerController? _player;
  int? _renderSeconds;

  @override
  void initState() {
    super.initState();
    _fgsi = widget.fgsiApi ?? FgsiLyricStyle();
    _loadCatalog();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _player?.dispose();
    _preview?.dispose();
    _lyrics.dispose();
    _title.dispose();
    _ytUrl.dispose();
    _startCtl.dispose();
    _endCtl.dispose();
    _searchCtl.dispose();
    _introCtl.dispose();
    _outroCtl.dispose();
    super.dispose();
  }

  bool get _busy =>
      _stage == _Stage.uploading ||
      _stage == _Stage.rendering ||
      _stage == _Stage.fetching ||
      _detecting ||
      _fetchingTrack;

  /// Batas durasi segmen dari server (default 10-60 detik).
  int get _clipMin => _options.safeMin;
  int get _clipMax => _options.safeMax;

  static const _kCatalogCache = 'lyric_catalog_cache';

  /// True setelah katalog dari server dipakai; cache yang datang telat
  /// (SharedPreferences lebih lambat dari jaringan) tidak boleh menimpanya.
  bool _netDone = false;

  /// Versi thumbnail dari katalog (`?v=`), supaya gambar baru tidak kena cache.
  String _previews = '';

  Future<void> _loadCatalog() async {
    setState(() {
      _loadingCatalog = true;
      _catalogError = null;
    });

    // 1. Cache lokal dulu: studio langsung terisi tanpa menunggu jaringan.
    //    Sengaja tidak di-await — jaringan jalan bersamaan, dan kalau data
    //    server sudah datang, cache yang telat dibuang (`_netDone`).
    final prefsFuture = _prefs();
    _netDone = false;
    unawaited(
      prefsFuture.then((prefs) {
        if (_netDone || !mounted) return;
        final cached = prefs?.getString(_kCatalogCache);
        if (cached == null) return;
        try {
          _applyCatalog(LyricCatalogApi.parse(cached));
        } catch (_) {
          // cache rusak / format lama — abaikan, jaringan yang benar.
        }
      }),
    );

    // 2. Segarkan dari server. Gaya, tema, opsi kualitas/fps, dan teks outro
    // datang dari data server, jadi mengubahnya tidak perlu APK baru.
    try {
      final cat = await _catalogApi.load();
      _netDone = true;
      if (!mounted) return;
      _applyCatalog(cat);
      final prefs = await prefsFuture;
      await prefs?.setString(_kCatalogCache, cat.raw);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        if (_engines.isEmpty) _catalogError = e.toString();
        _loadingCatalog = false;
      });
    }
  }

  /// SharedPreferences bisa tidak ada di test / platform tanpa plugin.
  static Future<SharedPreferences?> _prefs() async {
    try {
      return await SharedPreferences.getInstance();
    } catch (_) {
      return null;
    }
  }

  void _applyCatalog(LyricCatalog cat) {
    final list = cat.engines;
    if (list.isEmpty) return;
    final options = cat.options;
    final engine = _engineOf(list, _engineId) ?? list.first;

    setState(() {
      _engines = list;
      _options = options;
      _previews = cat.previews;
      _engineId = engine.id;
      if (_variantId == null ||
          !engine.variants.any((v) => v.id == _variantId)) {
        _variantId = _firstVariantId(engine);
      }
      if (_themeId == null || !engine.themes.any((t) => t.id == _themeId)) {
        _themeId = _firstThemeId(engine);
      }
      if (!engine.fx.any((f) => f.id == _fxId)) {
        _fxId = _firstFxId(engine);
      }
      // Nilai yang dipilih user dipertahankan; hanya dipaksa masuk daftar
      // kalau server sudah tidak menyediakannya (Dropdown butuh nilai valid).
      if (!options.quality.any((q) => q.value == _quality)) {
        _quality = options.quality.any((q) => q.value == '720')
            ? '720'
            : options.quality.first.value;
      }
      if (!options.fps.contains(_fps)) {
        _fps = options.fps.contains(30) ? 30 : options.fps.first;
      }
      if (_clip == LyricOptions.fallback.clipDefault) {
        _clip = options.safeDefault;
      }
      _clip = _clip.clamp(options.safeMin, options.safeMax);
      if (_outroCtl.text.isEmpty ||
          _outroCtl.text == LyricOptions.fallback.outro) {
        _outroCtl.text = options.outro;
      }
      _loadingCatalog = false;
      _catalogError = null;
    });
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
        _track = null;
        _trackInfo = '';
        _audioDuration = 0;
        _error = null;
        // Judul mengikuti nama file selama user belum mengetik sendiri;
        // dulu judul tetap "lirik" sehingga nama lagu tidak muncul di video.
        if (_titleAuto) {
          _title.text = _titleFromFileName(picked.name);
        }
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  /// Ambil lagu + lirik dari YouTube (audio disimpan di server ZaveDown).
  Future<void> _fetchTrack() async {
    final url = _ytUrl.text.trim();
    if (url.isEmpty) {
      setState(() => _error = 'Tempel link YouTube dulu.');
      return;
    }
    await _fetchUrl(url);
  }

  /// Cari lagu pakai kata kunci (mis. "sempurna").
  Future<void> _runSearch() async {
    final q = _searchCtl.text.trim();
    if (q.length < 2) {
      setState(() => _error = 'Ketik minimal 2 huruf buat cari lagu.');
      return;
    }
    setState(() {
      _searching = true;
      _error = null;
    });
    try {
      final hits = await _api.search(q);
      if (!mounted) return;
      setState(() {
        _hits
          ..clear()
          ..addAll(hits);
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  /// Putar preview lagu dari server (butuh Range; server sudah kirim 206).
  Future<void> _startPreview(String audioId) async {
    await _preview?.dispose();
    _preview = null;
    final c = VideoPlayerController.networkUrl(
      Uri.parse(_api.streamUrl(audioId)),
    );
    try {
      await c.initialize();
    } catch (_) {
      if (mounted) setState(() => _error = 'Preview lagu gagal diputar.');
      return;
    }
    if (!mounted) return;
    setState(() => _preview = c);
    c.addListener(() {
      if (!mounted || _previewDragging) return;
      final pos = c.value.position.inMilliseconds / 1000;
      if ((pos - _previewPos).abs() > 0.2) setState(() => _previewPos = pos);
    });
    await c.play();
  }

  void _togglePreview() {
    final c = _preview;
    if (c == null) return;
    c.value.isPlaying ? c.pause() : c.play();
    setState(() {});
  }

  /// Geser preview ke detik tertentu (slider / tombol skip).
  Future<void> _seekPreview(double seconds) async {
    final c = _preview;
    if (c == null) return;
    final total = c.value.duration.inMilliseconds / 1000.0;
    final target = total <= 0 ? (seconds < 0 ? 0.0 : seconds) : seconds.clamp(0.0, total);
    await c.seekTo(Duration(milliseconds: (target * 1000).round()));
    if (!mounted) return;
    setState(() => _previewPos = target);
  }

  /// Lompat 10 detik ke belakang/depan tanpa keluar dari durasi lagu.
  Future<void> _skipPreview(int deltaSeconds) async {
    final total = (_preview?.value.duration.inMilliseconds ?? 0) / 1000.0;
    await _seekPreview(lyricSeekTarget(_previewPos, deltaSeconds, total));
  }

  void _markStart() {
    final pos = _previewPos;
    setState(() {
      _clipStart = pos;
      _startCtl.text = pos.toStringAsFixed(1);
      if (_clipStart + _clip > (_track?.duration ?? _audioDuration)) {
        _clip = _clipMin;
      }
      _endCtl.text = (_clipStart + _clip).toStringAsFixed(1);
    });
  }

  void _markEnd() {
    final pos = _previewPos;
    final start = _clipStart;
    setState(() {
      final span = (pos - start).clamp(
        _clipMin.toDouble(),
        _clipMax.toDouble(),
      );
      _clip = span.round();
      _endCtl.text = (start + _clip).toStringAsFixed(1);
    });
  }

  Future<void> _fetchUrl(String url) async {
    setState(() {
      _fetchingTrack = true;
      _error = null;
      _trackInfo = 'Mengambil audio + lirik… (20-40 detik)';
    });
    try {
      final track = await _api.fromYoutube(url);
      if (!mounted) return;
      setState(() {
        _track = track;
        _audioFile = null;
        _audioName = '';
        _uploaded = null;
        _audioDuration = track.duration;
        _trackInfo =
            '${track.title.isEmpty ? 'audio' : track.title} · ${track.duration.round()}s · ${track.sourceLabel}';
        if (track.lines.isNotEmpty) {
          _lyrics.text = formatLrc(track.lines);
        }
        // Lagu panjang: mulai dari bagian yang biasanya sudah ada vokalnya.
        if (_clipStart == 0 && track.duration > 60) {
          final guess = (track.duration * 0.15).clamp(0.0, 90.0).round();
          _clipStart = guess.toDouble();
          _startCtl.text = guess.toString();
        }
        // Judul & nama file selalu sama dengan lagu yang dipilih. Selama user
        // belum mengedit judul, judul lagu lama diganti (dulu judul lagu
        // pertama tertinggal saat ganti lagu).
        if (_titleAuto) {
          final t = track.title.trim();
          if (t.isNotEmpty) {
            _title.text = t.length > 40 ? t.substring(0, 40) : t;
            _titleAuto = true;
          }
        }
        _endCtl.text = (_clipStart + _clip).toStringAsFixed(1);
      });
      if (track.audio.isNotEmpty) await _startPreview(track.audio);
      if (track.lines.isEmpty && mounted) {
        setState(
          () => _trackInfo =
              '${track.title} · ${track.duration.round()}s · lirik tidak ketemu, coba DETEKSI LIRIK',
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _trackInfo = '';
          _error = e.toString();
        });
      }
    } finally {
      if (mounted) setState(() => _fetchingTrack = false);
    }
  }

  /// Deteksi lirik dari audio yang dikirim user (faster-whisper di server).
  Future<void> _detectLyrics() async {
    setState(() {
      _detecting = true;
      _error = null;
    });
    try {
      String? audioId = _track?.audio ?? _uploaded?.id;
      if (audioId == null && _audioFile != null) {
        final up = await _api.uploadAudio(_audioFile!);
        _uploaded = up;
        audioId = up.id;
        if (mounted) setState(() => _audioDuration = up.duration);
      }
      if (audioId == null) throw HttpError('Pilih lagu dulu.');
      // Transkripsi cuma jendela yang dipakai (whisper ± 1x realtime), bukan
      // seluruh lagu. Server mengembalikan waktu absolut, jadi lirik tetap
      // pas walau `mulai` diubah setelah deteksi.
      final from = _clipStart < 0 ? 0.0 : _clipStart;
      final lines = await _api.transcribe(
        audio: audioId,
        start: from,
        duration: (_clip.clamp(_clipMin, _clipMax) + 10).toDouble(),
      );
      if (!mounted) return;
      if (lines.isEmpty)
        throw HttpError('Tidak ada suara yang bisa dideteksi.');
      setState(() {
        _lyrics.text = formatLrc(lines);
        _trackInfo = 'Lirik terdeteksi: ${lines.length} baris';
      });
      zavToast(context, '${lines.length} baris lirik terdeteksi');
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _detecting = false);
    }
  }

  /// Ganti bahasa lirik caption (YouTube punya banyak bahasa).
  Future<void> _switchCaption(LyricCaption cap) async {
    final track = _track;
    if (track == null || _busy) return;
    final base = cap.base.isEmpty ? cap.lang : cap.base;
    final sameLang = base == track.captionLang;
    if (sameLang && cap.translated == track.translated) return;
    setState(() {
      _detecting = true;
      _error = null;
    });
    try {
      final lines = await _api.captionLines(audio: track.audio, lang: cap.lang);
      if (!mounted) return;
      if (lines.isEmpty) throw HttpError('Caption ${cap.lang} kosong.');
      setState(() {
        _track = track.copyWith(
          captionLang: base,
          translated: cap.translated || cap.original == false,
          lines: lines,
        );
        _lyrics.text = formatLrc(lines);
        _trackInfo =
            '${track.title} · ${track.duration.round()}s · lirik: ${cap.label}';
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _detecting = false);
    }
  }

  /// Nama file -> judul: buang folder & ekstensi, rapikan garis bawah.
  static String _titleFromFileName(String name) {
    final base = name.split('/').last;
    final dot = base.lastIndexOf('.');
    final stem = dot > 0 ? base.substring(0, dot) : base;
    final clean = stem.replaceAll(RegExp(r'[_]+'), ' ').trim();
    return clean.isEmpty ? 'lirik' : (clean.length > 40 ? clean.substring(0, 40) : clean);
  }

  /// Judul yang dikirim ke server: ketikan user, lalu judul lagu, lalu nama file.
  String _titleForRender() {
    final typed = _title.text.trim();
    if (typed.isNotEmpty && typed.toLowerCase() != 'lirik') return typed;
    final track = (_track?.title ?? '').trim();
    if (track.isNotEmpty) return track;
    if (_audioName.trim().isNotEmpty) return _titleFromFileName(_audioName);
    return typed.isEmpty ? 'lirik' : typed;
  }

  /// Kalau dipilih, render lewat FGSI v2 terpisah yang memakai lagu file HP.
  /// Field dipakai saat `_start()`: kalau tidak null, `_startFgsi()` bikin
  /// spec.json dari `_audioFile` + lirik + pengaturan yang sama.

  Future<FgsiTask> _startFgsi(List<MapEntry<double, String>> lines, String title) async {
    final api = widget.fgsiApi;
    if (api == null) throw HttpError('Mode FGSI belum diaktifkan');
    final audioFile = _audioFile;
    if (audioFile == null) throw HttpError('Pilih file lagu dulu untuk mode FGSI');
    final audioBytes = await audioFile.readAsBytes();
    final spec = jsonEncode({
      'fps': _fps,
      'resolution': _quality == '360' ? 360 : 720,
      'format': 'txt',
      'title': title,
      'filename': _titleForRender(),
      'colors': {
        'kw': '#4fc1ff',
        'strGold': '#ffd75e',
        'accent': '#7a5af8',
        'comment': '#5b5b5b',
      },
      'zoom': 1.1,
      'audio': {
        'start': _clipStart < 0 ? 0.0 : _clipStart,
        'fadeIn': 0.15,
        'fadeOut': 1.5,
      },
      'duration': _clip.toDouble(),
      'lines': [
        for (var i = 0; i < lines.length; i++)
          {
            'num': (i + 1).toString().padLeft(2, '0'),
            'indent': 0,
            'tokens': [
              {
                'text': lines[i].value.trim(),
                'color': 'strGold',
                't0': lines[i].key - _clipStart,
                't1': (lines[i].key - _clipStart) + 2.2,
              },
            ],
          },
      ],
    });
    return api.submit(
      specBytes: utf8.encode(spec),
      audioBytes: audioBytes,
      audioName: _audioName.isEmpty ? 'audio.mp3' : _audioName,
    );
  }

  Future<void> _start() async {
    final variantId = _variantId;
    if (variantId == null) return;
    final songLen = _track?.duration ?? _audioDuration;
    final lines = smoothLines(
      parseLyrics(_lyrics.text, duration: songLen > 0 ? songLen : null),
    );
    if (lines.isEmpty) {
      setState(() => _error = 'Liriknya masih kosong. Tempel lirik dulu.');
      return;
    }
    final isCinema = _engine?.isEnrai ?? false;
    var clip = isCinema
        ? _options.cinemaMax
        : _clip.clamp(_clipMin, _clipMax);
    var start = _clipStart < 0 ? 0.0 : _clipStart;
    // Kalau jendela klip tidak berisi satu baris lirik pun (lirik polos yang
    // dibagi rata tanpa durasi lagu, atau klip digeser ke bagian instrumental),
    // pindahkan awal klip ke baris pertama. Dulu server tetap merender video
    // tanpa lirik sama sekali — kelihatan cepat, isinya kosong.
    final hasInside = lines.any(
      (l) => l.key >= start - 0.05 && l.key <= start + clip + 0.05,
    );
    if (!hasInside) {
      start = lines.first.key;
      final span = (lines.last.key - start + 4).ceil();
      clip = span.clamp(isCinema ? _options.cinemaMax : _clipMin, isCinema ? _options.cinemaMax : _clipMax);
      if (mounted) {
        setState(() {
          _clipStart = start;
          _clip = clip;
          _startCtl.text = start.toStringAsFixed(1);
          _endCtl.text = (start + clip).toStringAsFixed(1);
        });
      }
    }
    setState(() {
      _error = null;
      _job = null;
      _renderSeconds = null;
      _videoPath = null;
      _progress = 0;
    });

    if (_useFgsi) {
      final title = _titleForRender();
      try {
        setState(() {
          _stage = _Stage.uploading;
          _fgsiTask = null;
        });
        final task = await _startFgsi(lines, title);
        if (!mounted) return;
        setState(() {
          _fgsiTask = task;
          _stage = _Stage.rendering;
        });
        _pollFgsi();
      } catch (e) {
        if (mounted) {
          setState(() {
            _error = e.toString();
            _stage = _Stage.idle;
          });
        }
      }
      return;
    }

    try {
      // 1. Audio: dari YouTube sudah di server, file HP diunggah sekali.
      String? audioId = _track?.audio ?? _uploaded?.id;
      if (audioId == null && _audioFile != null) {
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
      final engine = _engine;
      final job = await _api.render(
        engine: _engineId,
        variant: variantId,
        theme: engine?.isLytune == true ? _themeId : null,
        fx: engine?.isLytune == true ? _fxId : null,
        artist: 'ZaveDown',
        lines: lines,
        start: start,
        duration: clip.toDouble(),
        end: start + clip,
        intro: _introCtl.text,
        outro: _outroCtl.text,
        audio: audioId,
        quality: _quality,
        fps: _fps,
        title: _titleForRender(),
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

  void _pollFgsi() {
    final api = _fgsi;
    var id = _fgsiTask?.id;
    if (api == null || id == null || id.isEmpty) {
      setState(() {
        _error = 'Task FGSI tidak punya ID';
        _stage = _Stage.idle;
      });
      return;
    }
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 3), (timer) async {
      try {
        var task = await api.status(id!);
        if (!mounted) return;
        setState(() => _fgsiTask = task);
        if (task.failed) {
          timer.cancel();
          setState(() {
            _error = task.error ?? 'Render FGSI gagal';
            _stage = _Stage.idle;
          });
          return;
        }
        if (!task.done) return;
        timer.cancel();
        final downloadUrl = task.downloadUrl;
        if (downloadUrl == null || downloadUrl.isEmpty) {
          setState(() {
            _error = 'FGSI selesai tanpa URL video';
            _stage = _Stage.idle;
          });
          return;
        }
        setState(() {
          _stage = _Stage.fetching;
          _progress = 0;
        });
        final response = await api.download(downloadUrl);
        final name = lyricFileName(_titleForRender());
        var file = await _target(name);
        if (await file.exists()) {
          final dot = name.lastIndexOf('.');
          file = await _target('${name.substring(0, dot)} ${DateTime.now().millisecondsSinceEpoch}.mp4');
        }
        await file.writeAsBytes(response.bodyBytes, flush: true);
        await PublicStorage.scanMedia(file.path);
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
          _renderSeconds = task.duration?.round();
        });
        zavToast(context, 'Video FGSI siap');
      } catch (e) {
        if (!mounted) return;
        if (e is SocketException || e is TimeoutException || e is HttpException) {
          // Gangguan jaringan sementara: terus polling sampai task siap atau gagal.
          return;
        }
        timer.cancel();
        setState(() {
          _error = e.toString();
          _stage = _Stage.idle;
        });
      }
    });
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
      // Nama file = judul yang tampil di video ("judul dan nama file harus sama").
      final name = lyricFileName(_title.text);
      var file = await _target(name);
      if (await file.exists()) {
        final dot = name.lastIndexOf('.');
        file = await _target(
          '${name.substring(0, dot)} ${DateTime.now().millisecondsSinceEpoch}.mp4',
        );
      }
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
    await PublicStorage.scanMedia(file.path);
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
    // Video -> Download/ZaveDown/video, gambar -> .../image.
    final dir = await PublicStorage.saveDir(SaveKind.ofPath(name));
    return File('${dir.path}/$name');
  }

  /// Label tombol utama menunjukkan renderer aktif supaya jelas hasil dari mana.
  String get _stageLabel {
    final renderer = _useFgsi ? 'FGSI' : 'server';
    return switch (_stage) {
      _Stage.uploading => 'Upload audio ke $renderer ${(_progress * 2 * 100).round()}%',
      _Stage.rendering => switch (_useFgsi) {
        true => switch (_fgsiTask?.phase) {
          null => 'Dirender di FGSI…',
          final p => 'Dirender di FGSI… $p',
        },
        false => switch (_job) {
          null => 'Kirim ke server…',
          final j when j.state == 'queued' => 'Dalam antrean…',
          final j => switch (j.progress) {
            null => 'Dirender di server…',
            final p => 'Dirender di server… ${(p * 100).round()}%',
          },
        },
      },
      _Stage.fetching => 'Ambil video ${(_progress * 100).round()}%',
      _Stage.done => 'Bikin lagi',
      _Stage.idle => _useFgsi ? 'Render FGSI v2' : 'Render video',
    };
  }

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
                    _clipCard(line, sub),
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
            _sourceTab('FILE', 'file', line, sub),
            const SizedBox(width: 8),
            _sourceTab('YOUTUBE', 'yt', line, sub),
          ],
        ),
        const SizedBox(height: 10),
        if (_source == 'file')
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
          )
        else ...[
          TextField(
            controller: _searchCtl,
            enabled: !_busy,
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _runSearch(),
            style: TextStyle(fontSize: 13, color: line),
            decoration: InputDecoration(
              hintText: 'Cari lagu… mis. sempurna',
              hintStyle: TextStyle(
                fontSize: 12,
                color: sub.withValues(alpha: 0.7),
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
              ),
              isDense: true,
              contentPadding: const EdgeInsets.all(12),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: NeoButton(
              label: _searching ? 'Mencari…' : 'Cari lagu',
              onTap: _busy ? null : _runSearch,
            ),
          ),
          if (_hits.isNotEmpty) ...[
            const SizedBox(height: 8),
            for (final hit in _hits)
              GestureDetector(
                onTap: _busy
                    ? null
                    : () {
                        _ytUrl.text = hit.url;
                        _fetchUrl(hit.url);
                      },
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 7),
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(color: sub.withValues(alpha: 0.25)),
                    ),
                  ),
                  child: Row(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: Image.network(
                          hit.thumb,
                          width: 64,
                          height: 36,
                          fit: BoxFit.cover,
                          headers: imageHeaders(),
                          errorBuilder: (_, _, _) =>
                              const SizedBox(width: 64, height: 36),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              hit.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, color: line),
                            ),
                            Text(
                              '${hit.channel}${hit.duration > 0 ? ' · ${hit.duration.round()}s' : ''}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 10, color: sub),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            const SizedBox(height: 10),
            Text(
              'ATAU TEMPEL LINK LANGSUNG',
              style: TextStyle(fontSize: 10, letterSpacing: 1.2, color: sub),
            ),
            const SizedBox(height: 6),
          ],
          TextField(
            controller: _ytUrl,
            enabled: !_busy,
            keyboardType: TextInputType.url,
            style: TextStyle(fontSize: 13, color: line),
            decoration: InputDecoration(
              hintText: 'https://youtu.be/…',
              hintStyle: TextStyle(
                fontSize: 12,
                color: sub.withValues(alpha: 0.7),
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
              ),
              isDense: true,
              contentPadding: const EdgeInsets.all(12),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: NeoButton(
              label: _fetchingTrack ? 'Mengambil…' : 'Ambil lagu',
              onTap: _busy ? null : _fetchTrack,
            ),
          ),
        ],
        if (_trackInfo.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(_trackInfo, style: TextStyle(fontSize: 11.5, color: sub)),
        ],
        if ((_track?.captions.length ?? 0) > 1) ...[
          const SizedBox(height: 8),
          SizedBox(
            height: 30,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: _track!.captions.length,
              separatorBuilder: (_, _) => const SizedBox(width: 6),
              itemBuilder: (context, i) {
                final cap = _track!.captions[i];
                final selected = cap.lang == _track!.captionLang;
                return GestureDetector(
                  onTap: _busy ? null : () => _switchCaption(cap),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: selected ? ZavColors.accent : Colors.transparent,
                      border: Border.all(
                        color: selected
                            ? ZavColors.accent
                            : sub.withValues(alpha: 0.45),
                      ),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      cap.label,
                      style: TextStyle(
                        fontSize: 10.5,
                        color: selected ? Colors.white : line,
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
        const SizedBox(height: 10),
        SizedBox(
          width: double.infinity,
          child: NeoButton(
            label: _detecting ? 'Mendeteksi…' : 'Deteksi lirik',
            onTap: _busy ? null : _detectLyrics,
          ),
        ),
      ],
    ),
  );

  Widget _sourceTab(String label, String value, Color line, Color sub) {
    final selected = _source == value;
    return GestureDetector(
      onTap: _busy ? null : () => setState(() => _source = value),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? ZavColors.accent : Colors.transparent,
          border: Border.all(
            color: selected ? ZavColors.accent : sub.withValues(alpha: 0.5),
            width: 1.5,
          ),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            letterSpacing: 0.6,
            color: selected ? Colors.white : line,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  Widget _clipCard(Color line, Color sub) {
    final songLen = _track?.duration ?? _audioDuration;
    final lines = parseLyrics(
      _lyrics.text,
      duration: songLen > 0 ? songLen : null,
    );
    final inWindow = lines
        .where((l) => l.key >= _clipStart && l.key <= _clipStart + _clip)
        .length;
    // Baris yang sedang berbunyi di posisi preview — ikut berubah saat audio
    // digeser / di-skip, bukan selalu baris pertama lagu.
    final nowLine = activeLyricLine(lines, _previewPos);
    final isCinema = _engine?.isEnrai ?? false;
    final clip = isCinema
        ? _options.cinemaMax
        : _clip.clamp(_clipMin, _clipMax);
    final maxStart = songLen > clip ? songLen - clip : 0;
    return NeoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '3. SEGMEN & PREVIEW',
            style: TextStyle(fontSize: 11, letterSpacing: 1.4, color: sub),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _startCtl,
                  enabled: !_busy,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  style: TextStyle(fontSize: 13, color: line),
                  onChanged: (v) {
                    final parsed = double.tryParse(v.replaceAll(',', '.'));
                    setState(() {
                      _clipStart = (parsed ?? 0).clamp(0, maxStart).toDouble();
                      _endCtl.text = (_clipStart + _clip).toStringAsFixed(1);
                    });
                  },
                  decoration: InputDecoration(
                    labelText: 'Mulai detik',
                    labelStyle: TextStyle(fontSize: 12, color: sub),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                    isDense: true,
                    contentPadding: const EdgeInsets.all(12),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _endCtl,
                  enabled: !_busy,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  style: TextStyle(fontSize: 13, color: line),
                  onChanged: (v) {
                    final parsed = double.tryParse(v.replaceAll(',', '.'));
                    if (parsed == null) return;
                    setState(() {
                      final span = (parsed - _clipStart)
                          .clamp(
                            _clipMin.toDouble(),
                            isCinema
                                ? _options.cinemaMax.toDouble()
                                : _clipMax.toDouble(),
                          )
                          .round();
                      _clip = span;
                      _endCtl.text = (_clipStart + _clip).toStringAsFixed(1);
                    });
                  },
                  decoration: InputDecoration(
                    labelText: 'Akhir detik',
                    labelStyle: TextStyle(fontSize: 12, color: sub),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                    isDense: true,
                    contentPadding: const EdgeInsets.all(12),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            'Durasi video: $clip detik (maks $_clipMax)',
            style: TextStyle(fontSize: 12, color: sub),
          ),
          if (_preview != null) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                border: Border.all(color: sub.withValues(alpha: 0.35)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Preview lagu — skip ±10 dtk atau geser slider, lalu tandai awal/akhir',
                    style: TextStyle(fontSize: 11, color: sub),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      GestureDetector(
                        onTap: _busy ? null : () => _skipPreview(-10),
                        child: Icon(
                          Icons.replay_10,
                          size: 26,
                          color: ZavColors.accent,
                        ),
                      ),
                      const SizedBox(width: 4),
                      GestureDetector(
                        onTap: _busy ? null : _togglePreview,
                        child: Icon(
                          (_preview?.value.isPlaying ?? false)
                              ? Icons.pause_circle_filled
                              : Icons.play_circle_filled,
                          size: 32,
                          color: ZavColors.accent,
                        ),
                      ),
                      const SizedBox(width: 4),
                      GestureDetector(
                        onTap: _busy ? null : () => _skipPreview(10),
                        child: Icon(
                          Icons.forward_10,
                          size: 26,
                          color: ZavColors.accent,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          '${_previewPos.toStringAsFixed(1)}s / '
                          '${(_preview?.value.duration.inSeconds ?? 0)}s',
                          style: TextStyle(fontSize: 11.5, color: line),
                        ),
                      ),
                    ],
                  ),
                  if ((_preview?.value.duration.inSeconds ?? 0) > 0)
                    Slider(
                      value: _previewPos.clamp(
                        0.0,
                        _preview!.value.duration.inMilliseconds / 1000.0,
                      ),
                      min: 0,
                      max: _preview!.value.duration.inMilliseconds / 1000.0,
                      activeColor: ZavColors.accent,
                      inactiveColor: sub.withValues(alpha: 0.3),
                      onChanged: _busy
                          ? null
                          : (v) => setState(() {
                                _previewDragging = true;
                                _previewPos = v;
                              }),
                      onChangeEnd: (v) {
                        _previewDragging = false;
                        _seekPreview(v);
                      },
                    ),
                  if (lines.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2, bottom: 2),
                      child: Text(
                        nowLine == null
                            ? '♪ ${_previewPos.toStringAsFixed(1)}s — belum masuk lirik'
                            : '♪ ${nowLine.value}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.3,
                          color: line,
                        ),
                      ),
                    ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: NeoButton(
                          label: 'Awal di sini',
                          onTap: _busy ? null : _markStart,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: NeoButton(
                          label: 'Akhir di sini',
                          onTap: _busy ? null : _markEnd,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 8),
          Text(
            isCinema
                ? 'Sinema 3D dibatasi ${_options.cinemaMax} detik (render tanpa GPU).'
                : '$inWindow baris lirik masuk segmen ini'
                      '${songLen > 0 ? ' · lagu ${(songLen / 60).toStringAsFixed(1)} menit' : ''}',
            style: TextStyle(
              fontSize: 11,
              color: inWindow == 0 && songLen > 0 ? ZavColors.accent : sub,
            ),
          ),
        ],
      ),
    );
  }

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
          maxLength: 40,
          onChanged: (_) => _titleAuto = false,
          style: TextStyle(fontSize: 13, color: line),
          decoration: InputDecoration(
            labelText: 'Judul / nama file',
            counterText: '',
            labelStyle: TextStyle(fontSize: 12, color: sub),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 12,
            ),
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _introCtl,
          enabled: !_busy,
          style: TextStyle(fontSize: 13, color: line),
          decoration: InputDecoration(
            labelText: 'Opening (teks pembuka, opsional)',
            hintText: 'mis. SEMPURNA · Andra and The Backbone',
            hintStyle: TextStyle(
              fontSize: 12,
              color: sub.withValues(alpha: 0.7),
            ),
            labelStyle: TextStyle(fontSize: 12, color: sub),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 12,
            ),
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _outroCtl,
          enabled: !_busy,
          style: TextStyle(fontSize: 13, color: line),
          decoration: InputDecoration(
            labelText: 'Ending / watermark (teks penutup)',
            hintText: '© ZaveDown',
            hintStyle: TextStyle(
              fontSize: 12,
              color: sub.withValues(alpha: 0.7),
            ),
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
            '4. GAYA',
            style: TextStyle(fontSize: 11, letterSpacing: 1.4, color: sub),
          ),
          const SizedBox(height: 8),
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('Studio Lama')),
              ButtonSegment(value: true, label: Text('Studio FGSI v2')),
            ],
            selected: {_useFgsi},
            onSelectionChanged: _busy
                ? null
                : (selection) => setState(() => _useFgsi = selection.first),
          ),
          if (_useFgsi) ...[
            const SizedBox(height: 8),
            Text(
              'Renderer FGSI publik · ${FgsiLyricStyle.baseUrl}\n'
              'Lagu YouTube tetap memakai Studio Lama. Pilih file audio untuk FGSI.',
              style: TextStyle(fontSize: 11, color: sub),
            ),
          ],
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
              previewUrl: (id) =>
                  _catalogApi.previewUrl(engine.id, id, v: _previews),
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
            // 30 gaya sinema: thumbnail 9:16 supaya bedanya kelihatan
            // sebelum render (dulu cuma 3 kartu teks).
            LyricVariantGrid(
              variants: engine.variants,
              selected: _variantId,
              previewUrl: (id) =>
                  _catalogApi.previewUrl(engine.id, id, v: _previews),
              enabled: !_busy,
              onPick: _pickVariant,
              height: 720,
            )
          else if (engine.isLite)
            LyricStyleGrid(
              styles: [for (final v in engine.variants) _legacyStyle(v)],
              selected: _variantId,
              previewUrl: (id) =>
                  _catalogApi.previewUrl(engine.id, id, v: _previews),
              enabled: !_busy,
              onPick: _pickVariant,
            )
          else
            LyricVariantGrid(
              variants: engine.variants,
              selected: _variantId,
              previewUrl: (id) =>
                  _catalogApi.previewUrl(engine.id, id, v: _previews),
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

  Widget _qualityRow(Color line, Color sub) {
    // Kualitas + fps bisa dipilih untuk semua engine termasuk sinema 3D
    // (dulu sinema dikunci 720p30). Resolusi/fps lebih tinggi = render lebih
    // mahal, tapi itu pilihan user; tinggi tetap 16:9 dari lebar.
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: _choiceCard(
            'Kualitas',
            line,
            sub,
            DropdownButton<String>(
              value: _quality,
              underline: const SizedBox.shrink(),
              isDense: true,
              isExpanded: true,
              style: TextStyle(fontSize: 13, color: line),
              items: [
                for (final q in _options.quality)
                  DropdownMenuItem(value: q.value, child: Text(q.label)),
              ],
              onChanged: _busy
                  ? null
                  : (v) => setState(() => _quality = v ?? _quality),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _choiceCard(
            'FPS',
            line,
            sub,
            DropdownButton<int>(
              value: _fps,
              underline: const SizedBox.shrink(),
              isDense: true,
              style: TextStyle(fontSize: 13, color: line),
              items: [
                for (final f in _options.fps)
                  DropdownMenuItem(value: f, child: Text('$f')),
              ],
              onChanged: _busy
                  ? null
                  : (v) => setState(() => _fps = v ?? _fps),
            ),
          ),
        ),
      ],
    );
  }

  static Widget _choiceCard(
    String label,
    Color line,
    Color sub,
    Widget child,
  ) => NeoCard(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(fontSize: 11, color: sub)),
        child,
      ],
    ),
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
                ? switch (_job?.progress) {
                    null => null,
                    final p => (0.5 + p * 0.5).clamp(0.0, 1.0),
                  }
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
