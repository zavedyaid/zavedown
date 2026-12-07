import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'http_client.dart';

/// Client untuk layanan Render Preset AM (server ZaveDown, ffmpeg).
///
/// Alurnya: upload video sekali → dapat kode → pilih preset → render di server
/// → poll status → unduh MP4 yang sudah ditempeli efek.
class AmPreset {
  const AmPreset({this.base = kAmPresetApi});

  final String base;

  Future<AmPresetCatalog> catalog() async {
    final json = await _json('$base/api/catalog');
    return AmPresetCatalog.fromJson(json ?? const {});
  }

  Future<AmPresetSession> upload(
    File file, {
    void Function(double progress)? onProgress,
  }) async {
    final name = file.uri.pathSegments.isEmpty ? 'video.mp4' : file.uri.pathSegments.last;
    final uri = Uri.parse('$base/api/upload?title=${Uri.encodeQueryComponent(name)}');
    final total = await file.length();
    if (total <= 0) throw HttpError('File kosong');

    final req = _AmUploadRequest('POST', uri, file, total, onProgress);
    req.headers['Content-Type'] = 'video/mp4';

    try {
      final res = await httpClient.send(req).timeout(const Duration(minutes: 5));
      final body = await res.stream.bytesToString().timeout(const Duration(seconds: 60));
      if (res.statusCode != 200) {
        throw HttpError(_errorOf(body) ?? 'Upload gagal (${res.statusCode})', res.statusCode);
      }
      return AmPresetSession.fromJson(jsonDecode(body) as Map<String, dynamic>);
    } on TimeoutException {
      throw HttpError('Upload timeout — coba lagi atau pakai video lebih kecil.');
    }
  }

  Future<AmPresetJob> render(String code, String preset, {double intensity = 1}) async {
    final json = await _json(
      '$base/api/render',
      method: 'POST',
      body: jsonEncode({'code': code, 'preset': preset, 'intensity': intensity}),
    );
    return AmPresetJob.fromJson(json?['job'] as Map<String, dynamic>? ?? const {});
  }

  Future<AmPresetJob> status(String code) async {
    final json = await _json('$base/api/status?code=${Uri.encodeQueryComponent(code)}');
    return AmPresetJob.fromJson(json ?? const {});
  }

  String resultUrl(String code, String preset, {bool download = false}) =>
      '$base/api/result?code=${Uri.encodeQueryComponent(code)}'
      '&preset=${Uri.encodeQueryComponent(preset)}'
      '${download ? '&download=1' : ''}';

  Future<Map<String, dynamic>?> _json(
    String url, {
    String method = 'GET',
    String? body,
  }) async {
    final uri = Uri.parse(url);
    final res = await (method == 'POST'
            ? httpClient.post(uri, headers: {'Content-Type': 'application/json'}, body: body)
            : httpClient.get(uri))
        .timeout(const Duration(seconds: 45));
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

/// Upload dengan backpressure — persen mengikuti byte yang benar-benar terkirim.
class _AmUploadRequest extends http.BaseRequest {
  _AmUploadRequest(super.method, super.url, this.file, this.total, this.onProgress);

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

class AmPresetOption {
  const AmPresetOption({
    required this.id,
    required this.name,
    required this.tag,
    this.note = '',
  });

  final String id;
  final String name;
  final String tag;
  final String note;

  factory AmPresetOption.fromJson(Map<String, dynamic> j) => AmPresetOption(
        id: (j['id'] ?? '').toString(),
        name: (j['name'] ?? '').toString(),
        tag: (j['tag'] ?? '').toString(),
        note: (j['note'] ?? '').toString(),
      );
}

class AmIntensityOption {
  const AmIntensityOption({required this.value, required this.label});

  final double value;
  final String label;

  factory AmIntensityOption.fromJson(Map<String, dynamic> j) => AmIntensityOption(
        value: (j['value'] as num?)?.toDouble() ?? 1,
        label: (j['label'] ?? '').toString(),
      );
}

class AmPresetCatalog {
  const AmPresetCatalog({
    this.presets = const [],
    this.intensities = const [],
    this.maxSeconds = 90,
  });

  final List<AmPresetOption> presets;
  final List<AmIntensityOption> intensities;
  final int maxSeconds;

  bool get isEmpty => presets.isEmpty;

  /// Katalog cadangan kalau jaringan mati saat halaman dibuka; server tetap
  /// sumber kebenaran dan akan menimpa daftar ini begitu berhasil dimuat.
  static const fallback = AmPresetCatalog(
    presets: [
      AmPresetOption(id: 'zoom-punch', name: 'Zoom Punch', tag: 'Goyang beat', note: 'Zoom ritmis.'),
      AmPresetOption(id: 'shake-bass', name: 'Shake Bass', tag: 'Getar', note: 'Kamera goyang.'),
      AmPresetOption(id: 'glitch', name: 'Glitch', tag: 'Distorsi', note: 'RGB split.'),
      AmPresetOption(id: 'vhs', name: 'VHS', tag: 'Retro', note: 'Grain + scanline.'),
      AmPresetOption(id: 'flash-beat', name: 'Flash Beat', tag: 'Kilat', note: 'Kilatan putih.'),
      AmPresetOption(id: 'kenburns', name: 'Slow Zoom', tag: 'Sinematik', note: 'Zoom pelan.'),
      AmPresetOption(id: 'sway', name: 'Sway Tilt', tag: 'Miring', note: 'Frame bergoyang.'),
      AmPresetOption(id: 'bw-cinema', name: 'B&W Cinema', tag: 'Monokrom', note: 'Hitam-putih.'),
    ],
    intensities: [
      AmIntensityOption(value: 0.6, label: 'Lembut'),
      AmIntensityOption(value: 1, label: 'Normal'),
      AmIntensityOption(value: 1.5, label: 'Kuat'),
    ],
  );

  factory AmPresetCatalog.fromJson(Map<String, dynamic> j) => AmPresetCatalog(
        presets: ((j['presets'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => AmPresetOption.fromJson(e.cast<String, dynamic>()))
            .where((p) => p.id.isNotEmpty)
            .toList(),
        intensities: ((j['intensities'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => AmIntensityOption.fromJson(e.cast<String, dynamic>()))
            .toList(),
        maxSeconds: (j['maxSeconds'] as num?)?.toInt() ?? 90,
      );
}

class AmPresetSession {
  const AmPresetSession({
    required this.code,
    this.width = 0,
    this.height = 0,
    this.duration = 0,
    this.size = 0,
    this.fps = 30,
    this.audio = true,
  });

  final String code;
  final int width;
  final int height;
  final int duration;
  final int size;
  final double fps;
  final bool audio;

  factory AmPresetSession.fromJson(Map<String, dynamic> j) => AmPresetSession(
        code: (j['code'] ?? '').toString(),
        width: (j['width'] as num?)?.toInt() ?? 0,
        height: (j['height'] as num?)?.toInt() ?? 0,
        duration: ((j['duration'] as num?)?.toDouble() ?? 0).round(),
        size: (j['size'] as num?)?.toInt() ?? 0,
        fps: (j['fps'] as num?)?.toDouble() ?? 30,
        audio: j['audio'] != false,
      );
}

class AmPresetJob {
  const AmPresetJob({
    required this.state,
    required this.percent,
    this.preset,
    this.error,
    this.result,
    this.size = 0,
  });

  final String state; // idle | queued | rendering | done | error
  final int percent;
  final String? preset;
  final String? error;
  final String? result;
  final int size;

  bool get isDone => state == 'done';
  bool get isRunning => state == 'queued' || state == 'rendering';
  bool get isError => state == 'error';

  factory AmPresetJob.fromJson(Map<String, dynamic> j) => AmPresetJob(
        state: (j['state'] ?? 'idle').toString(),
        percent: (j['percent'] as num?)?.toInt() ?? 0,
        preset: j['preset']?.toString(),
        error: j['error']?.toString(),
        result: j['result']?.toString(),
        size: (j['size'] as num?)?.toInt() ?? 0,
      );
}
