import 'dart:convert';

import '../models/search.dart';
import 'http_client.dart';
import 'search.dart';

/// Satu baris lirik dengan waktunya di lagu (detik, absolut dari awal audio).
class LirikLine {
  const LirikLine(this.t, this.text);

  final double t;
  final String text;

  /// Baris yang sudah digeser ke potongan yang dipilih (0 = awal potongan).
  LirikLine shifted(double start) => LirikLine(t - start, text);

  Map<String, dynamic> toJson() => {'t': t, 'text': text};

  @override
  String toString() => '${t.toStringAsFixed(2)} | $text';
}

/// Satu baris hasil pencarian lagu di YouTube.
class LirikCandidate {
  const LirikCandidate({
    required this.videoId,
    required this.url,
    required this.title,
    this.author,
    this.thumb,
    this.duration,
  });

  final String videoId;
  final String url;
  final String title;
  final String? author;
  final String? thumb;
  final int? duration;

  String get durationLabel {
    final s = duration ?? 0;
    if (s <= 0) return '';
    final m = s ~/ 60;
    return '$m:${(s % 60).toString().padLeft(2, '0')}';
  }

  factory LirikCandidate.fromHit(SearchHit hit) => LirikCandidate(
        videoId: YoutubeIds.of(hit.url) ?? '',
        url: hit.url,
        title: hit.title,
        author: hit.author,
        thumb: hit.thumb,
        duration: hit.duration?.inSeconds,
      );
}

/// Pola link YouTube yang dipakai studio lirik.
class YoutubeIds {
  static final _patterns = <RegExp>[
    RegExp(r'youtu\.be/([A-Za-z0-9_-]{11})'),
    RegExp(r'[?&]v=([A-Za-z0-9_-]{11})'),
    RegExp(r'/shorts/([A-Za-z0-9_-]{11})'),
    RegExp(r'/embed/([A-Za-z0-9_-]{11})'),
    RegExp(r'/live/([A-Za-z0-9_-]{11})'),
  ];

  static String? of(String url) {
    for (final re in _patterns) {
      final m = re.firstMatch(url);
      if (m != null) return m.group(1);
    }
    return null;
  }
}

/// Lagu yang sudah disiapkan server: audio diunduh lewat yt-dlp di mirror,
/// liriknya diambil dari lrclib (fallback transcript video), semuanya di
/// server — HP tidak mengunduh audio dan tidak mengunggah apa pun.
class LirikFound {
  const LirikFound({
    required this.code,
    required this.title,
    required this.artist,
    required this.duration,
    required this.lines,
    this.lyricSource = 'none',
    this.synced = false,
    this.thumbnail,
    this.fileName = '',
  });

  final String code;
  final String title;
  final String artist;
  final double duration;
  final List<LirikLine> lines;

  /// `lrclib`, `lrclib-plain` (waktunya dibagi rata), `transcript`, `none`.
  final String lyricSource;
  final bool synced;
  final String? thumbnail;
  final String fileName;

  bool get hasLyrics => lines.isNotEmpty;

  factory LirikFound.fromJson(Map<String, dynamic> json) {
    final raw = (json['lyrics'] as List?) ?? const [];
    final lines = <LirikLine>[];
    for (final item in raw.whereType<Map>()) {
      final text = item['text']?.toString().trim() ?? '';
      if (text.isEmpty) continue;
      lines.add(LirikLine((item['t'] as num?)?.toDouble() ?? 0, text));
    }
    lines.sort((a, b) => a.t.compareTo(b.t));
    return LirikFound(
      code: json['code']?.toString() ?? '',
      title: (json['songTitle'] ?? json['name'] ?? 'Lagu').toString(),
      artist: json['artist']?.toString() ?? '',
      duration: (json['duration'] as num?)?.toDouble() ?? 0,
      lines: lines,
      lyricSource:
          json['lyricsSource']?.toString() ?? (lines.isEmpty ? 'none' : 'lrclib'),
      synced: json['synced'] == true,
      thumbnail: json['thumbnail']?.toString(),
      fileName: json['name']?.toString() ?? '',
    );
  }
}

/// Progres render dari `/lirikvid/api/status`.
class LirikJob {
  const LirikJob({
    this.state = 'queued',
    this.percent = 0,
    this.note = '',
    this.error,
    this.result,
  });

  final String state;
  final double percent;
  final String note;
  final String? error;
  final String? result;

  bool get busy => state == 'queued' || state == 'rendering';
  bool get done => state == 'done';

  factory LirikJob.fromJson(Map<String, dynamic> json) => LirikJob(
        state: json['state']?.toString() ?? 'queued',
        percent: (json['percent'] as num?)?.toDouble() ?? 0,
        note: json['note']?.toString() ?? '',
        error: json['error']?.toString(),
        result: json['result']?.toString(),
      );
}

/// Client studio lirik (`server/lirikvid.js` di zavedown.zavedya.id).
class LirikVid {
  const LirikVid({
    this.base = '$kZavedownWeb/lirikvid',
    this.invidiousBase = kInvidiousBase,
  });

  final String base;
  final String invidiousBase;

  // --------------------------------------------------------------- pencarian

  /// Cari lagu di YouTube (audio) — supaya user memilih video yang benar
  /// sebelum server mengunduh audionya.
  Future<List<LirikCandidate>> search(String query) async {
    final q = query.trim();
    if (q.isEmpty) return const [];
    final outcome = await const MediaSearch().searchDetailed(
      q,
      SearchKind.audio,
      platform: SearchPlatform.youtube,
    );
    return [
      for (final hit in outcome.hits)
        if (YoutubeIds.of(hit.url) != null) LirikCandidate.fromHit(hit),
    ];
  }

  /// Server cari + unduh audio (yt-dlp) + ambil lirik, lalu balas sesi render
  /// siap pakai. Inilah jalur app — tidak ada upload dan tidak ada unduhan
  /// audio di HP (yang dulu kena 403 googlevideo).
  Future<LirikFound> find(String query) async {
    final q = query.trim();
    if (q.isEmpty) throw HttpError('Tulis judul lagu atau link YouTube');
    final json = await _json(
      '$base/api/find',
      body: jsonEncode({'q': q}),
      timeout: const Duration(seconds: 240),
    );
    if (json == null) throw HttpError('Server tidak menjawab');
    final code = json['code']?.toString() ?? '';
    if (code.isEmpty) throw HttpError('Server tidak memberi kode sesi');
    return LirikFound.fromJson(json);
  }

  /// Stream audio sesi — dipakai untuk pratinjau potongan sebelum render.
  String audioUrl(String code) => '$base/api/audio?code=${Uri.encodeQueryComponent(code)}';

  // ------------------------------------------------------------------- lirik

  /// Baris lirik untuk potongan [start, start+length], sudah digeser ke 0.
  static List<LirikLine> window(List<LirikLine> lines, double start, int length) {
    final end = start + length;
    final out = <LirikLine>[];
    for (final line in lines) {
      if (line.t < start - 0.15 || line.t > end + 0.15) continue;
      out.add(line.shifted(start));
    }
    return out;
  }

  // ------------------------------------------------------------------ render

  Future<LirikJob> render({
    required String code,
    required double start,
    required int duration,
    required List<LirikLine> lines,
    String quality = 'p720',
    int fps = 30,
    String style = 'oled',
    bool dots = false,
    bool plain = true,
    String watermark = 'ZaveDyaID',
    String engine = 'kode2d',
    required String title,
    String artist = '',
  }) async {
    final json = await _json(
      '$base/api/render',
      body: jsonEncode({
        'code': code,
        'start': start,
        'duration': duration,
        'quality': quality,
        'fps': fps,
        'style': style,
        'dots': dots,
        'plain': plain,
        'watermark': watermark,
        'engine': engine,
        'title': title,
        'artist': artist,
        'author': 'ZaveDyaID',
        'lyrics': [for (final l in lines) l.toJson()],
      }),
    );
    return LirikJob.fromJson(json?['job'] as Map<String, dynamic>? ?? const {});
  }

  Future<LirikJob> status(String code) async {
    final json = await _json('$base/api/status?code=${Uri.encodeQueryComponent(code)}');
    return LirikJob.fromJson(json ?? const {});
  }

  String resultUrl(String code) => '$base/api/result?code=${Uri.encodeQueryComponent(code)}';

  Future<Map<String, dynamic>?> _json(
    String url, {
    String? body,
    Duration timeout = const Duration(seconds: 45),
  }) async {
    final uri = Uri.parse(url);
    final res = await (body == null
            ? httpClient.get(uri)
            : httpClient.post(uri,
                headers: {'Content-Type': 'application/json'}, body: body))
        .timeout(timeout);
    final text = utf8.decode(res.bodyBytes);
    if (res.statusCode != 200) {
      throw HttpError(_errorOf(text) ?? 'Server balas ${res.statusCode}', res.statusCode);
    }
    final decoded = jsonDecode(text);
    return decoded is Map<String, dynamic> ? decoded : null;
  }

  static String? _errorOf(String body) {
    try {
      final json = jsonDecode(body);
      if (json is Map && json['error'] != null) return json['error'].toString();
    } catch (_) {}
    return null;
  }
}
