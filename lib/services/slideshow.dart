import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../models/media.dart';
import 'http_client.dart';
import 'storage.dart';

/// Turns a photo/slide post into something you can keep: a ZIP of the images or
/// a plain MP4 slideshow.
///
/// The ZIP is built in Dart ([Archive]). The video is encoded on-device by the
/// Kotlin `SlideshowEncoder` (MediaCodec + MediaMuxer) through a method channel
/// — no ffmpeg, so the APK does not grow by tens of MB.
class SlideBundle {
  static const _channel = MethodChannel('id.zavedya.zavedown/slideshow');

  static const int maxSlides = 30;

  /// Downloads every slide to a temp dir. [onProgress] reports (done, total).
  Future<List<File>> fetchSlides(
    MediaResult result, {
    void Function(int done, int total)? onProgress,
  }) async {
    final dir = await Directory.systemTemp.createTemp('zavedown-slides');
    final out = <File>[];
    final links = result.slides.take(maxSlides).toList();
    for (var i = 0; i < links.length; i++) {
      final file = File('${dir.path}/slide-${i + 1}.${_extFor(links[i])}');
      final req = http.Request('GET', Uri.parse(links[i]));
      req.headers.addAll(browserHeaders(extra: {'Accept': 'image/*,*/*'}));
      final res = await httpClient.send(req).timeout(const Duration(seconds: 30));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw HttpError('Foto ${i + 1} gagal diunduh (${res.statusCode})',
            res.statusCode);
      }
      final sink = file.openWrite();
      await res.stream.pipe(sink);
      if (await file.length() == 0) {
        throw HttpError('Foto ${i + 1} kosong');
      }
      out.add(file);
      onProgress?.call(i + 1, links.length);
    }
    if (out.isEmpty) throw HttpError('Tidak ada foto untuk diunduh');
    return out;
  }

  /// Bundles the slides plus a caption.txt into one ZIP in the download folder.
  Future<File> zip(MediaResult result, List<File> slides) async {
    final bytes = await buildZip(result, slides);
    final dir = await _outputDir(SaveKind.files);
    final file = File('${dir.path}/${_slug(result.title)}-slides.zip');
    await file.writeAsBytes(bytes, flush: true);
    await PublicStorage.scanMedia(file.path);
    return file;
  }

  /// The ZIP itself, split out so it can be verified without a device.
  static Future<List<int>> buildZip(
      MediaResult result, List<File> slides) async {
    final archive = Archive();
    for (var i = 0; i < slides.length; i++) {
      final data = await slides[i].readAsBytes();
      final name = '${_slug(result.title)}-${(i + 1).toString().padLeft(2, '0')}.'
          '${_extFor(slides[i].path)}';
      archive.addFile(ArchiveFile(name, data.length, data));
    }
    final captionBytes = utf8.encode(_caption(result));
    archive.addFile(
        ArchiveFile('caption.txt', captionBytes.length, captionBytes));
    return ZipEncoder().encode(archive)!;
  }

  /// Renders the slides into an MP4 (H.264) via the native encoder.
  Future<File> renderVideo(
    MediaResult result,
    List<File> slides, {
    int secondsPerSlide = 2,
  }) async {
    final dir = await _outputDir(SaveKind.video);
    final out = File('${dir.path}/${_slug(result.title)}-slides.mp4');
    if (await out.exists()) await out.delete();

    final ok = await _channel.invokeMethod<String>('renderSlides', {
      'paths': slides.map((f) => f.path).toList(),
      'output': out.path,
      'secondsPerSlide': secondsPerSlide,
    });
    if (ok == null || !await out.exists() || await out.length() < 1024) {
      throw HttpError('Gagal merender video (encoder menolak)');
    }
    await PublicStorage.scanMedia(out.path);
    return out;
  }

  Future<Directory> _outputDir(SaveKind kind) => PublicStorage.saveDir(kind);

  static String _caption(MediaResult r) {
    final b = StringBuffer()
      ..writeln(r.title)
      ..writeln()
      ..writeln('Platform : ${r.platform}');
    if (r.author != null) b.writeln('Author   : ${r.author}');
    if (r.authorHandle != null) b.writeln('Handle   : ${r.authorHandle}');
    if (r.sourceUrl != null) b.writeln('Sumber   : ${r.sourceUrl}');
    b.writeln('Diunduh  : ${DateTime.now().toIso8601String()}');
    return b.toString();
  }

  static String _slug(String input) {
    final cleaned = input
        .replaceAll(RegExp(r'[^\w\-. ]+'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty) return 'zavedown-slides';
    return cleaned.length > 50 ? cleaned.substring(0, 50).trim() : cleaned;
  }

  static String _extFor(String link) {
    final lower = link.toLowerCase();
    if (lower.contains('.png')) return 'png';
    if (lower.contains('.webp')) return 'webp';
    return 'jpg';
  }
}
