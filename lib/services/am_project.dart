import 'dart:convert';

import 'http_client.dart';

/// Import preset Alight Motion: link share / file XML → deteksi → edit layer →
/// render MP4 di server (`server/ampreset/amjob.js`).
class AmProjectApi {
  const AmProjectApi({this.base = kAmPresetApi});

  final String base;

  Future<AmProject> detect(String url) async {
    final json = await _json('$base/api/am/detect', body: {'url': url});
    final project = json?['project'];
    if (project is! Map) throw HttpError('Preset tidak terbaca');
    return AmProject.fromJson(project.cast<String, dynamic>());
  }

  String previewUrl(String id, {int atMs = 0}) =>
      '$base/api/am/preview?id=${Uri.encodeQueryComponent(id)}&t=$atMs';

  Future<AmJob> render(
    String id, {
    int width = 720,
    int fps = 30,
    int startMs = 0,
    int durationMs = 0,
    Map<String, dynamic> edits = const {},
  }) async {
    final json = await _json('$base/api/am/render', body: {
      'id': id,
      'width': width,
      'fps': fps,
      'startMs': startMs,
      'durationMs': durationMs,
      'edits': edits,
    });
    return AmJob.fromJson(json?['job'] as Map<String, dynamic>? ?? const {});
  }

  Future<AmJob> status(String id) async {
    final json = await _json('$base/api/am/status?id=${Uri.encodeQueryComponent(id)}');
    return AmJob.fromJson(json ?? const {});
  }

  String resultUrl(String id, {bool download = false}) =>
      '$base/api/am/result?id=${Uri.encodeQueryComponent(id)}'
      '${download ? '&download=1' : ''}';

  Future<Map<String, dynamic>?> _json(String url, {Map<String, dynamic>? body}) async {
    final uri = Uri.parse(url);
    final res = await (body == null
            ? httpClient.get(uri)
            : httpClient.post(uri,
                headers: {'Content-Type': 'application/json'}, body: jsonEncode(body)))
        .timeout(const Duration(minutes: 4));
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

class AmLayer {
  const AmLayer({
    required this.id,
    required this.type,
    required this.name,
    required this.startMs,
    required this.endMs,
    this.shape = '',
    this.hasMedia = false,
    this.mediaType,
    this.text,
    this.effects = const [],
  });

  final String id;
  final String type;
  final String name;
  final int startMs;
  final int endMs;
  final String shape;
  final bool hasMedia;
  final String? mediaType;
  final String? text;
  final List<String> effects;

  bool get isVideo => (mediaType ?? '').contains('video');
  bool get isImage => (mediaType ?? '').contains('image');
  bool get isNull => type == 'null';

  factory AmLayer.fromJson(Map<String, dynamic> j) => AmLayer(
        id: (j['id'] ?? '').toString(),
        type: (j['type'] ?? 'shape').toString(),
        name: (j['name'] ?? '').toString(),
        startMs: (j['startMs'] as num?)?.toInt() ?? 0,
        endMs: (j['endMs'] as num?)?.toInt() ?? 0,
        shape: (j['shape'] ?? '').toString(),
        hasMedia: j['hasMedia'] == true,
        mediaType: j['mediaType']?.toString(),
        text: j['text']?.toString(),
        effects: ((j['effects'] as List?) ?? const []).map((e) => e.toString()).toList(),
      );
}

class AmProject {
  const AmProject({
    required this.id,
    required this.title,
    required this.width,
    required this.height,
    required this.fps,
    required this.durationMs,
    this.audio = false,
    this.layers = const [],
  });

  final String id;
  final String title;
  final int width;
  final int height;
  final int fps;
  final int durationMs;
  final bool audio;
  final List<AmLayer> layers;

  int get durationSec => (durationMs / 1000).round();

  factory AmProject.fromJson(Map<String, dynamic> j) => AmProject(
        id: (j['id'] ?? '').toString(),
        title: (j['title'] ?? 'Preset AM').toString(),
        width: (j['width'] as num?)?.toInt() ?? 1080,
        height: (j['height'] as num?)?.toInt() ?? 1080,
        fps: (j['fps'] as num?)?.toInt() ?? 30,
        durationMs: (j['durationMs'] as num?)?.toInt() ?? 0,
        audio: j['audio'] == true,
        layers: ((j['layers'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => AmLayer.fromJson(e.cast<String, dynamic>()))
            .toList(),
      );
}

class AmJob {
  const AmJob({
    required this.state,
    required this.percent,
    this.width,
    this.height,
    this.fps,
    this.error,
    this.result,
    this.size = 0,
  });

  final String state; // idle | queued | rendering | done | error
  final int percent;
  final int? width;
  final int? height;
  final int? fps;
  final String? error;
  final String? result;
  final int size;

  bool get isDone => state == 'done';
  bool get isRunning => state == 'queued' || state == 'rendering';
  bool get isError => state == 'error';

  factory AmJob.fromJson(Map<String, dynamic> j) => AmJob(
        state: (j['state'] ?? 'idle').toString(),
        percent: (j['percent'] as num?)?.toInt() ?? 0,
        width: (j['width'] as num?)?.toInt(),
        height: (j['height'] as num?)?.toInt(),
        fps: (j['fps'] as num?)?.toInt(),
        error: j['error']?.toString(),
        result: j['result']?.toString(),
        size: (j['size'] as num?)?.toInt() ?? 0,
      );
}
