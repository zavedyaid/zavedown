import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'http_client.dart';

/// Satu style video lirik dari katalog server (palet x layout x efek).
class LyricStyle {
  const LyricStyle({
    required this.id,
    required this.palette,
    required this.layout,
    required this.fx,
  });

  final String id;
  final String palette;
  final String layout;
  final String fx;

  factory LyricStyle.fromJson(Map<String, dynamic> j) => LyricStyle(
    id: j['id']?.toString() ?? '',
    palette: j['palette']?.toString() ?? '',
    layout: j['layout']?.toString() ?? '',
    fx: j['fx']?.toString() ?? 'none',
  );

  String get paletteLabel => switch (palette) {
    'oled' => 'OLED',
    'neon' => 'Neon',
    'cream' => 'Krem',
    'forest' => 'Hutan',
    'sunset' => 'Senja',
    'mono' => 'Mono',
    _ => palette,
  };

  String get layoutLabel => switch (layout) {
    'center' => 'Tengah',
    'code' => 'Editor',
    'tag' => 'Judul',
    _ => layout,
  };

  String get fxLabel => fx == 'glow' ? 'Glow' : 'Polos';
}

/// Audio yang sudah diunggah; [id] dipakai saat minta render.
class LyricAudio {
  const LyricAudio({
    required this.id,
    required this.duration,
    required this.bytes,
  });

  final String id;
  final double duration;
  final int bytes;

  factory LyricAudio.fromJson(Map<String, dynamic> j) => LyricAudio(
    id: j['audio']?.toString() ?? '',
    duration: (j['duration'] as num?)?.toDouble() ?? 0,
    bytes: (j['bytes'] as num?)?.toInt() ?? 0,
  );
}

/// Status job render di server.
class LyricJob {
  const LyricJob({
    required this.code,
    required this.state,
    this.error,
    this.seconds,
    this.progress,
  });

  final String code;
  final String state;
  final String? error;
  final int? seconds;

  /// 0..1 selama `state == rendering` (null kalau server tidak bisa menghitung).
  final double? progress;

  bool get done => state == 'done';
  bool get failed => state == 'error';

  factory LyricJob.fromJson(Map<String, dynamic> j) => LyricJob(
    code: j['code']?.toString() ?? '',
    state: j['state']?.toString() ?? '',
    error: j['error']?.toString(),
    seconds: (j['seconds'] as num?)?.toInt(),
    progress: (j['progress'] as num?)?.toDouble(),
  );
}

/// Satu pilihan subtitle YouTube (bahasa + resmi/otomatis/terjemahan).
class LyricCaption {
  const LyricCaption({
    required this.lang,
    this.manual = false,
    this.base = '',
    this.translated = false,
    this.original,
  });

  /// Kode asli dari YouTube, mis. `en` atau `en-nP7-2PuUl7o`.
  final String lang;
  final bool manual;

  /// Bahasa dasar, mis. `en` (dipakai saat memilih caption).
  final String base;

  /// `true` = hasil terjemahan mesin dari bahasa lain, bukan lirik asli lagu.
  final bool translated;

  /// `false` = bahasa caption beda dari bahasa asli lagu (terjemahan),
  /// `null` = server lama tidak mengirim informasi ini.
  final bool? original;

  String get label {
    final code = base.isEmpty ? lang : base;
    if (translated || original == false) return '$code · terjemahan';
    return manual ? '$code · resmi' : '$code · otomatis';
  }

  factory LyricCaption.fromJson(Map<String, dynamic> j) => LyricCaption(
    lang: j['lang']?.toString() ?? '',
    manual: j['manual'] == true,
    base: j['base']?.toString() ?? '',
    translated: j['translated'] == true,
    original: j['original'] is bool ? j['original'] as bool : null,
  );
}

/// Satu hasil pencarian lagu di YouTube (`GET /api/search`).
class LyricSearchHit {
  const LyricSearchHit({
    required this.id,
    required this.url,
    required this.title,
    this.channel = '',
    this.duration = 0,
    this.thumb = '',
  });

  final String id;
  final String url;
  final String title;
  final String channel;
  final double duration;
  final String thumb;

  factory LyricSearchHit.fromJson(Map<String, dynamic> j) => LyricSearchHit(
    id: j['id']?.toString() ?? '',
    url: j['url']?.toString() ?? '',
    title: j['title']?.toString() ?? '',
    channel: j['channel']?.toString() ?? '',
    duration: (j['duration'] as num?)?.toDouble() ?? 0,
    thumb: j['thumb']?.toString() ?? '',
  );
}

/// Hasil "ambil lagu dari YouTube": audio di server + lirik yang sudah sesuai.
class LyricTrack {
  const LyricTrack({
    required this.audio,
    required this.title,
    required this.duration,
    required this.lines,
    this.source = 'none',
    this.captionLang,
    this.translated = false,
    this.captions = const [],
  });

  final String audio;
  final String title;
  final double duration;
  final List<MapEntry<double, String>> lines;

  /// `caption` (subtitle resmi), `auto-caption` (otomatis YouTube), `whisper`.
  final String source;
  final String? captionLang;

  /// `true` = lirik yang dipakai adalah terjemahan mesin, bukan bahasa asli.
  final bool translated;

  /// Semua bahasa caption yang tersedia (untuk ganti bahasa lirik).
  final List<LyricCaption> captions;

  LyricTrack copyWith({
    List<MapEntry<double, String>>? lines,
    String? source,
    String? captionLang,
    bool? translated,
  }) => LyricTrack(
    audio: audio,
    title: title,
    duration: duration,
    lines: lines ?? this.lines,
    source: source ?? this.source,
    captionLang: captionLang ?? this.captionLang,
    translated: translated ?? this.translated,
    captions: captions,
  );

  String get sourceLabel {
    final code = captionLang == null ? '' : ' ($captionLang)';
    if (translated) return 'lirik terjemahan$code';
    return switch (source) {
      'caption' => 'lirik resmi$code',
      'auto-caption' => 'caption otomatis$code',
      'whisper' => 'deteksi audio',
      _ => 'tanpa lirik',
    };
  }

  factory LyricTrack.fromJson(Map<String, dynamic> j) => LyricTrack(
    audio: j['audio']?.toString() ?? '',
    title: j['title']?.toString() ?? '',
    duration: (j['duration'] as num?)?.toDouble() ?? 0,
    source: j['source']?.toString() ?? 'none',
    captionLang: j['captionLang']?.toString(),
    translated: j['translated'] == true,
    captions: parseCaptions(j['captions']),
    lines: parseLineList(j['lines']),
  );
}

/// Ubah `[{lang, manual}]` dari server jadi daftar caption.
List<LyricCaption> parseCaptions(Object? raw) {
  if (raw is! List) return const [];
  final out = <LyricCaption>[];
  for (final item in raw) {
    if (item is! Map) continue;
    final c = LyricCaption.fromJson(item.cast<String, dynamic>());
    if (c.lang.isEmpty) continue;
    out.add(c);
  }
  out.sort((a, b) {
    if (a.translated != b.translated) return a.translated ? 1 : -1;
    if (a.manual != b.manual) return a.manual ? -1 : 1;
    return (a.base.isEmpty ? a.lang : a.base).compareTo(
      b.base.isEmpty ? b.lang : b.base,
    );
  });
  return out;
}

/// Nama file hasil render = judul video. Hanya karakter yang dilarang di nama
/// file yang dibuang, supaya "judul" dan "nama file" selalu sama.
String lyricFileName(String title) {
  final clean = title
      .replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  final clipped = clean.length > 40 ? clean.substring(0, 40).trim() : clean;
  return '${clipped.isEmpty ? 'lirik' : clipped}.mp4';
}

/// Ubah `[{t, text}]` dari server jadi baris bertimestamp.
List<MapEntry<double, String>> parseLineList(Object? raw) {
  if (raw is! List) return const [];
  final out = <MapEntry<double, String>>[];
  for (final item in raw) {
    if (item is! Map) continue;
    final t = (item['t'] as num?)?.toDouble();
    final text = item['text']?.toString();
    if (t == null || text == null || text.trim().isEmpty) continue;
    out.add(MapEntry(t, text.trim()));
  }
  out.sort((a, b) => a.key.compareTo(b.key));
  return out;
}

/// Client Studio Lirik (server/lyricstyle.js).
///
/// Alur: upload audio sekali -> dapat `id` -> POST render (style + lirik
/// bertimestamp) -> polling status -> unduh MP4. Render jalan di server, jadi
/// HP tidak perlu decode/encode apa pun.
class LyricStyleApi {
  const LyricStyleApi({this.base = kLyricStyleApi, this.client});

  final String base;

  /// Boleh diisi client tiruan di test; default memakai [httpClient] global.
  final http.Client? client;

  http.Client get _client => client ?? httpClient;

  String previewUrl(String styleId) => '$base/previews/$styleId.jpg';

  Future<List<LyricStyle>> styles() async {
    final json = await _json('$base/api/styles');
    final list = (json?['styles'] as List?) ?? const [];
    return list
        .whereType<Map<String, dynamic>>()
        .map(LyricStyle.fromJson)
        .toList();
  }

  /// URL audio di server — dipakai untuk preview (bisa di-seek, server kirim 206).
  String streamUrl(String audioId) => '$base/api/audio?id=$audioId';

  /// Cari lagu di YouTube pakai kata kunci (mis. "sempurna").
  Future<List<LyricSearchHit>> search(String q, {int limit = 8}) async {
    final query = Uri.encodeQueryComponent(q.trim());
    final json = await _json(
      '$base/api/search?limit=$limit&q=$query',
      timeout: const Duration(seconds: 90),
    );
    final list = (json?['results'] as List?) ?? const [];
    return list.whereType<Map<String, dynamic>>().map(LyricSearchHit.fromJson).toList();
  }

  Future<LyricAudio> uploadAudio(
    File file, {
    void Function(double progress)? onProgress,
  }) async {
    final total = await file.length();
    if (total <= 0) throw HttpError('File audio kosong');
    final uri = Uri.parse('$base/api/audio');
    final req = _AudioUploadRequest('POST', uri, file, total, onProgress);
    req.headers['Content-Type'] = _mimeOf(file.path);

    try {
      final res = await _client.send(req).timeout(const Duration(minutes: 3));
      final body = await res.stream.bytesToString().timeout(
        const Duration(seconds: 60),
      );
      if (res.statusCode != 200) {
        throw HttpError(
          _errorOf(body) ?? 'Upload audio gagal (${res.statusCode})',
          res.statusCode,
        );
      }
      return LyricAudio.fromJson(jsonDecode(body) as Map<String, dynamic>);
    } on TimeoutException {
      throw HttpError('Upload audio timeout — coba lagu yang lebih kecil.');
    }
  }

  Future<LyricJob> render({
    String? style,
    String? engine,
    String? variant,
    String? theme,
    String? fx,
    String artist = 'ZaveDown',
    required List<MapEntry<double, String>> lines,
    required double duration,
    double start = 0,
    double? end,
    String? intro,
    String? outro,
    String? audio,
    String quality = '720',
    int fps = 30,
    String title = 'lirik',
  }) async {
    final chosen = variant ?? style;
    if (chosen == null || chosen.isEmpty)
      throw HttpError('Pilih gaya render dulu');
    final json = await _json(
      '$base/api/render',
      method: 'POST',
      body: jsonEncode({
        ...(engine == null || engine.isEmpty
            ? <String, dynamic>{'style': chosen}
            : <String, dynamic>{
                'engine': engine,
                'variant': chosen,
                if (theme != null && theme.isNotEmpty) 'theme': theme,
                if (fx != null && fx.isNotEmpty) 'fx': fx,
              }),
        'artist': artist,
        'quality': quality,
        'fps': fps,
        'start': start,
        'duration': duration,
        if (end != null) 'end': end,
        if (intro != null && intro.trim().isNotEmpty) 'intro': intro.trim(),
        if (outro != null && outro.trim().isNotEmpty) 'outro': outro.trim(),
        'title': title,
        'audio': ?audio,
        'lines': [
          for (final e in lines) {'t': e.key, 'text': e.value},
        ],
      }),
    );
    final code = json?['code']?.toString();
    if (code == null) throw HttpError('Server tidak mengirim kode render');
    return LyricJob(code: code, state: 'queued');
  }

  /// Ambil audio + lirik dari link YouTube (audio disimpan di server).
  Future<LyricTrack> fromYoutube(
    String url, {
    String? lang,
    bool transcribe = true,
  }) async {
    final json = await _json(
      '$base/api/youtube',
      method: 'POST',
      body: jsonEncode({
        'url': url,
        if (lang != null) 'lang': lang,
        'transcribe': transcribe,
      }),
      timeout: const Duration(minutes: 5),
    );
    if (json == null) throw HttpError('Server tidak membalas');
    return LyricTrack.fromJson(json);
  }

  /// Ambil lirik caption bahasa lain untuk audio YouTube yang sudah di server.
  Future<List<MapEntry<double, String>>> captionLines({
    required String audio,
    required String lang,
  }) async {
    final json = await _json(
      '$base/api/captions',
      method: 'POST',
      body: jsonEncode({'audio': audio, 'lang': lang}),
      timeout: const Duration(minutes: 2),
    );
    return parseLineList(json?['lines']);
  }

  /// Deteksi lirik dari audio yang sudah di server (faster-whisper).
  Future<List<MapEntry<double, String>>> transcribe({
    required String audio,
    double start = 0,
    double duration = 0,
    String? lang,
  }) async {
    final json = await _json(
      '$base/api/transcribe',
      method: 'POST',
      body: jsonEncode({
        'audio': audio,
        'start': start,
        'duration': duration,
        if (lang != null && lang.isNotEmpty) 'lang': lang,
      }),
      timeout: const Duration(minutes: 8),
    );
    return parseLineList(json?['lines']);
  }

  Future<LyricJob> status(String code) async {
    final json = await _json(
      '$base/api/status?code=${Uri.encodeQueryComponent(code)}',
    );
    return LyricJob.fromJson(json ?? const {});
  }

  String resultUrl(String code) =>
      '$base/api/result?code=${Uri.encodeQueryComponent(code)}';

  Future<Map<String, dynamic>?> _json(
    String url, {
    String method = 'GET',
    String? body,
    Duration timeout = const Duration(seconds: 45),
  }) async {
    final uri = Uri.parse(url);
    final res =
        await (method == 'POST'
                ? _client.post(
                    uri,
                    headers: {'Content-Type': 'application/json'},
                    body: body,
                  )
                : _client.get(uri))
            .timeout(timeout);
    final text = utf8.decode(res.bodyBytes);
    if (res.statusCode != 200 && res.statusCode != 202) {
      throw HttpError(
        _errorOf(text) ?? 'Server balas ${res.statusCode}',
        res.statusCode,
      );
    }
    final decoded = jsonDecode(text);
    return decoded is Map<String, dynamic> ? decoded : null;
  }

  static String _mimeOf(String path) {
    final p = path.toLowerCase();
    if (p.endsWith('.wav')) return 'audio/wav';
    if (p.endsWith('.m4a')) return 'audio/mp4';
    if (p.endsWith('.ogg')) return 'audio/ogg';
    if (p.endsWith('.flac')) return 'audio/flac';
    return 'audio/mpeg';
  }

  static String? _errorOf(String body) {
    try {
      final json = jsonDecode(body);
      if (json is Map && json['error'] != null) return json['error'].toString();
    } catch (_) {}
    return null;
  }
}

/// Upload audio dengan backpressure: progres = byte yang benar-benar terkirim.
class _AudioUploadRequest extends http.BaseRequest {
  _AudioUploadRequest(
    super.method,
    super.url,
    this.file,
    this.total,
    this.onProgress,
  );

  final File file;
  final int total;
  final void Function(double progress)? onProgress;

  @override
  http.ByteStream finalize() {
    super.finalize();
    var sent = 0;
    return http.ByteStream(
      file.openRead().transform<List<int>>(
        StreamTransformer.fromHandlers(
          handleData: (chunk, sink) {
            sent += chunk.length;
            onProgress?.call(total <= 0 ? 0 : (sent / total).clamp(0.0, 1.0));
            sink.add(chunk);
          },
        ),
      ),
    );
  }
}
