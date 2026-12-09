import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'http_client.dart';

/// Client for the independent FGSI version-two lyric renderer.
class FgsiLyricStyle {
  FgsiLyricStyle({http.Client? client}) : _client = client ?? httpClient;

  static const baseUrl = 'https://vs.fgsi.dpdns.org';
  final http.Client _client;

  Future<Map<String, dynamic>> health() async {
    final response = await _client
        .get(Uri.parse('$baseUrl/health'))
        .timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) {
      throw HttpException('FGSI tidak tersedia (${response.statusCode})');
    }
    final value = _decodeMap(response.body, 'Respons health FGSI tidak valid');
    return value;
  }

  Future<FgsiTask> submit({
    required List<int> specBytes,
    required List<int> audioBytes,
    String audioName = 'audio.mp3',
  }) async {
    final request = http.MultipartRequest('POST', Uri.parse('$baseUrl/tasks'))
      ..files.add(
        http.MultipartFile.fromBytes(
          'spec',
          specBytes,
          filename: 'spec.json',
          contentType: http.MediaType('application', 'json'),
        ),
      )
      ..files.add(
        http.MultipartFile.fromBytes('audio', audioBytes, filename: audioName),
      );
    final response = await _client
        .send(request)
        .timeout(const Duration(minutes: 2));
    final body = await response.stream.bytesToString();
    if (response.statusCode != 202) {
      throw HttpException(
        'FGSI menolak render (${response.statusCode}): ${_errorMessage(body)}',
      );
    }
    final envelope = _decodeMap(body, 'Respons task FGSI tidak valid');
    final rawTask = envelope['task'];
    if (rawTask is! Map)
      throw const FormatException('Respons task FGSI tidak valid');
    final task = FgsiTask.fromJson(rawTask.cast<String, dynamic>());
    if (task.id.isEmpty)
      throw const FormatException('FGSI tidak mengirim ID task');
    return task;
  }

  Future<FgsiTask> status(String id) async {
    if (id.trim().isEmpty) throw const FormatException('ID task FGSI kosong');
    final response = await _client
        .get(Uri.parse('$baseUrl/tasks/${Uri.encodeComponent(id)}'))
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw HttpException(
        'Status FGSI gagal (${response.statusCode}): ${_errorMessage(response.body)}',
      );
    }
    final envelope = _decodeMap(
      response.body,
      'Respons status FGSI tidak valid',
    );
    final rawTask = envelope['task'];
    if (rawTask is! Map)
      throw const FormatException('Respons status FGSI tidak valid');
    return FgsiTask.fromJson(rawTask.cast<String, dynamic>());
  }

  Future<http.Response> download(String url) async {
    final uri = Uri.parse(url);
    if (uri.scheme != 'https' ||
        uri.host != Uri.parse(baseUrl).host ||
        !uri.path.startsWith('/files/')) {
      throw const FormatException('URL hasil FGSI tidak tepercaya');
    }
    final response = await _client.get(uri).timeout(const Duration(minutes: 3));
    if (response.statusCode != 200) {
      throw HttpException('Unduh hasil FGSI gagal (${response.statusCode})');
    }
    return response;
  }

  static Map<String, dynamic> _decodeMap(String text, String error) {
    final decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic>) throw FormatException(error);
    return decoded;
  }

  static String _errorMessage(String body) {
    try {
      final value = jsonDecode(body);
      if (value is Map)
        return (value['message'] ?? value['error'] ?? body).toString();
    } catch (_) {}
    return body;
  }
}

class FgsiTask {
  const FgsiTask({
    required this.id,
    required this.status,
    this.phase,
    this.pollUrl,
    this.progress = 0,
    this.downloadUrl,
    this.error,
    this.duration,
    this.width,
    this.height,
    this.fps,
  });

  final String id;
  final String status;
  final String? phase;
  final String? pollUrl;
  final double progress;
  final String? downloadUrl;
  final String? error;
  final double? duration;
  final int? width;
  final int? height;
  final int? fps;

  bool get done => status == 'done';
  bool get failed => status == 'failed' || status == 'cancelled';

  factory FgsiTask.fromJson(Map<String, dynamic> json) {
    // Respons API dibungkus envelope {"ok":true,"task":{...}}; terima keduanya.
    final envelope = json['task'];
    final raw = envelope is Map
        ? envelope.cast<String, dynamic>()
        : json;
    final rawVideo = raw['video'];
    final video = rawVideo is Map
        ? rawVideo.cast<String, dynamic>()
        : const <String, dynamic>{};
    return FgsiTask(
      id: (raw['id'] ?? '').toString(),
      status: (raw['status'] ?? '').toString(),
      phase: raw['phase']?.toString(),
      pollUrl: raw['pollUrl']?.toString(),
      progress: ((raw['progress'] as num?)?.toDouble() ?? 0)
          .clamp(0, 100)
          .toDouble(),
      downloadUrl:
          (raw['absoluteDownloadUrl'] ??
                  video['absoluteUrl'] ??
                  raw['downloadUrl'] ??
                  video['url'])
              ?.toString(),
      error: raw['error'] is Map
          ? (raw['error'] as Map)['message']?.toString()
          : raw['error']?.toString(),
      duration:
          (video['duration'] as num?)?.toDouble() ??
          (raw['duration'] as num?)?.toDouble(),
      width:
          (video['width'] as num?)?.toInt() ?? (raw['width'] as num?)?.toInt(),
      height:
          (video['height'] as num?)?.toInt() ??
          (raw['height'] as num?)?.toInt(),
      fps: (video['fps'] as num?)?.toInt() ?? (raw['fps'] as num?)?.toInt(),
    );
  }
}

class HttpException implements Exception {
  const HttpException(this.message);
  final String message;
  @override
  String toString() => message;
}
