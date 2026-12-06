import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'http_client.dart';

/// Satu style video lirik dari katalog server (palet x layout x efek).
class LyricStyle {
  const LyricStyle({required this.id, required this.palette, required this.layout, required this.fx});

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
  const LyricAudio({required this.id, required this.duration, required this.bytes});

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
  const LyricJob({required this.code, required this.state, this.error, this.seconds});

  final String code;
  final String state;
  final String? error;
  final int? seconds;

  bool get done => state == 'done';
  bool get failed => state == 'error';

  factory LyricJob.fromJson(Map<String, dynamic> j) => LyricJob(
        code: j['code']?.toString() ?? '',
        state: j['state']?.toString() ?? '',
        error: j['error']?.toString(),
        seconds: (j['seconds'] as num?)?.toInt(),
      );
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
    return list.whereType<Map<String, dynamic>>().map(LyricStyle.fromJson).toList();
  }

  Future<LyricAudio> uploadAudio(File file, {void Function(double progress)? onProgress}) async {
    final total = await file.length();
    if (total <= 0) throw HttpError('File audio kosong');
    final uri = Uri.parse('$base/api/audio');
    final req = _AudioUploadRequest('POST', uri, file, total, onProgress);
    req.headers['Content-Type'] = _mimeOf(file.path);

    try {
      final res = await _client.send(req).timeout(const Duration(minutes: 3));
      final body = await res.stream.bytesToString().timeout(const Duration(seconds: 60));
      if (res.statusCode != 200) {
        throw HttpError(_errorOf(body) ?? 'Upload audio gagal (${res.statusCode})', res.statusCode);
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
    String artist = 'ZaveDyaID',
    required List<MapEntry<double, String>> lines,
    required double duration,
    String? audio,
    String quality = '720',
    int fps = 30,
    String title = 'lirik',
  }) async {
    final chosen = variant ?? style;
    if (chosen == null || chosen.isEmpty) throw HttpError('Pilih gaya render dulu');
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
        'duration': duration,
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

  Future<LyricJob> status(String code) async {
    final json = await _json('$base/api/status?code=${Uri.encodeQueryComponent(code)}');
    return LyricJob.fromJson(json ?? const {});
  }

  String resultUrl(String code) => '$base/api/result?code=${Uri.encodeQueryComponent(code)}';

  Future<Map<String, dynamic>?> _json(String url, {String method = 'GET', String? body}) async {
    final uri = Uri.parse(url);
    final res = await (method == 'POST'
            ? _client.post(uri, headers: {'Content-Type': 'application/json'}, body: body)
            : _client.get(uri))
        .timeout(const Duration(seconds: 45));
    final text = utf8.decode(res.bodyBytes);
    if (res.statusCode != 200 && res.statusCode != 202) {
      throw HttpError(_errorOf(text) ?? 'Server balas ${res.statusCode}', res.statusCode);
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
  _AudioUploadRequest(super.method, super.url, this.file, this.total, this.onProgress);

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
