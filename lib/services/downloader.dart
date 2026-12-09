import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/media.dart';
import 'http_client.dart';
import 'media_mux.dart';
import 'storage.dart';

class DownloadProgress {
  const DownloadProgress(this.received, this.total, {this.speed = 0, this.overall});
  final int received;
  final int total;

  /// Bytes per second, smoothed over the last few chunks. 0 until the first
  /// measurement lands (the UI then just omits it).
  final int speed;

  /// Progres gabungan seluruh tugas (0..1). Dipakai video yang butuh dua
  /// unduhan (video + audio) plus penggabungan, supaya bar tidak mentok 100%
  /// pas video selesai lalu diam lama waktu audio + mux jalan.
  final double? overall;

  double? get fraction =>
      overall ?? (total > 0 ? received / total : null);

  int get percent => ((fraction ?? 0) * 100).clamp(0, 100).round();

  /// `1,2 MB / 5,4 MB` — the download size the user asked to see, like the APK
  /// updater shows. Falls back to the bytes received when the server sends no
  /// content-length.
  String get sizeLine =>
      total > 0 ? '$receivedLabel / $totalLabel' : receivedLabel;

  /// `3,1 MB/s`, empty when not measurable yet.
  String get speedLabel => speed > 0 ? '${_fmt(speed)}/s' : '';

  String get receivedLabel => _fmt(received);
  String get totalLabel => total > 0 ? _fmt(total) : '?';

  /// `42%  ·  1,2 MB / 5,4 MB  ·  3,1 MB/s` — one line for a progress card.
  String get detailLine {
    final parts = <String>[
      if (total > 0) '$percent%',
      sizeLine,
      if (speedLabel.isNotEmpty) speedLabel,
    ];
    return parts.join('  ·  ');
  }

  static String _fmt(int bytes) {
    const units = ['B', 'KB', 'MB', 'GB'];
    var value = bytes.toDouble();
    var unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    return '${value >= 100 || unit == 0 ? value.toStringAsFixed(0) : value.toStringAsFixed(1)} ${units[unit]}';
  }
}

/// Saves a resolved stream to disk. Files land in the public Downloads folder
/// (`/storage/emulated/0/Download/ZaveDown`), dipisah per jenis ke subfolder
/// `image`, `video`, `audio`, atau `files`, so they show up in the phone's
/// file manager and survive an uninstall. When the storage permission has not
/// been granted yet the app falls back to its private folder, so a download
/// never fails just because of the permission prompt.
///
/// A video-only stream ([DownloadOption.needsMux]) is downloaded twice — video
/// and audio — and remuxed on-device (MediaMuxer, no re-encode), because the
/// phone has no ffmpeg and a silent MP4 is not a download.
class FileDownloader {
  FileDownloader();

  /// True when the last file landed in the public Downloads folder.
  static bool lastWasPublic = false;

  Future<Directory> _targetDir(DownloadOption option) async {
    // Prompt izin sekali; kalau ditolak, file tetap tersimpan di folder app.
    // Tiap jenis punya subfolder sendiri: image / video / audio / files.
    final dir = await PublicStorage.saveDir(
      SaveKind.ofExt(option.ext),
      prompt: !PublicStorage.permissionAsked,
    );
    lastWasPublic = PublicStorage.granted;
    return dir;
  }

  /// Streams [option] to disk. When [shouldCancel] returns true mid-stream the
  /// partial file is returned un-deleted so the caller can clean it up; a
  /// completed-but-canceled download is the caller's call to make.
  Future<File> download(
    DownloadOption option,
    MediaResult result, {
    void Function(DownloadProgress)? onProgress,
    void Function(String)? onStage,
    bool Function()? shouldCancel,
  }) async {
    final dir = await _targetDir(option);
    final file = FileDownloader.uniqueFile(dir, _fileName(result, option));
    if (option.needsMux) {
      return _downloadAndMux(
        option,
        file,
        onProgress: onProgress,
        onStage: onStage,
        shouldCancel: shouldCancel,
      );
    }
    await _fetch(
      option.url,
      file,
      headers: option.headers,
      onProgress: onProgress,
      shouldCancel: shouldCancel,
    );
    await PublicStorage.scanMedia(file.path);
    return file;
  }

  /// Fetches the video and the audio stream into temp files, then lets the
  /// Kotlin side copy both tracks into one MP4. If remuxing fails the video is
  /// still saved and the audio kept beside it, so nothing downloaded is lost.
  Future<File> _downloadAndMux(
    DownloadOption option,
    File file, {
    void Function(DownloadProgress)? onProgress,
    void Function(String)? onStage,
    bool Function()? shouldCancel,
  }) async {
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final dir = file.parent.path;
    final videoTmp = File('$dir/.zav-$stamp.video.mp4');
    final audioExt = (option.audioFormat ?? 'M4A').toLowerCase();
    final audioTmp = File('$dir/.zav-$stamp.audio.$audioExt');

    // Progres gabungan: video 0–70%, audio 70–94%, mux 96–99%. Tanpa ini bar
    // mentok 100% pas video kelar, padahal audio + penggabungan masih jalan
    // (persis yang bikin unduhan video kerasa "diam lama di 100%").
    void Function(DownloadProgress)? span(double from, double to) {
      if (onProgress == null) return null;
      return (p) {
        final f = p.fraction ?? 0;
        onProgress(DownloadProgress(
          p.received,
          p.total,
          speed: p.speed,
          overall: from + (to - from) * f,
        ));
      };
    }

    try {
      onStage?.call('Mengunduh video');
      await _fetch(
        option.url,
        videoTmp,
        headers: option.headers,
        onProgress: span(0, 0.70),
        shouldCancel: shouldCancel,
      );
      if (shouldCancel?.call() ?? false) return videoTmp;

      onStage?.call('Mengunduh audio');
      await _fetch(
        option.audioUrl!,
        audioTmp,
        onProgress: span(0.70, 0.94),
        shouldCancel: shouldCancel,
      );
      if (shouldCancel?.call() ?? false) return videoTmp;

      onProgress?.call(const DownloadProgress(0, 0, overall: 0.96));
      onStage?.call('Menggabung suara (jangan tutup app)');
      try {
        final muxed = await MediaMux.remux(
          video: videoTmp.path,
          audio: audioTmp.path,
          output: file.path,
        );
        await _quietDelete(videoTmp);
        await _quietDelete(audioTmp);
        await PublicStorage.scanMedia(muxed);
        onProgress?.call(const DownloadProgress(0, 0, overall: 1));
        return File(muxed);
      } catch (e) {
        debugPrint('ZaveDown: gabung audio gagal -> $e');
        // Keep what we have: the video plus the audio track as a sidecar file.
        final base = _fileNameWithoutExt(file);
        final sidecar = File('$dir/$base-audio.$audioExt');
        try {
          await audioTmp.rename(sidecar.path);
          await videoTmp.rename(file.path);
        } catch (_) {}
        await PublicStorage.scanMedia(file.path);
        await PublicStorage.scanMedia(sidecar.path);
        onStage?.call('Audio disimpan terpisah — gabung gagal');
        return file;
      }
    } catch (e) {
      await _quietDelete(videoTmp);
      await _quietDelete(audioTmp);
      rethrow;
    }
  }

  /// CDN Instagram/Facebook kadang menolak IP tertentu (403). Untuk host itu
  /// unduhan diulang lewat `/stream` di mirror yang meneruskan Range.
  static bool _cdnProxyable(String url) {
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    return host.endsWith('cdninstagram.com') || host.endsWith('fbcdn.net');
  }

  Future<void> _fetch(
    String url,
    File file, {
    Map<String, String>? headers,
    void Function(DownloadProgress)? onProgress,
    bool Function()? shouldCancel,
  }) async {
    final part = File('${file.path}.part');
    Object? lastError;
    var canceled = false;
    var target = url;
    var triedProxy = false;

    for (var attempt = 0; attempt < _maxAttempts; attempt++) {
      var offset = 0;
      try {
        if (await part.exists()) offset = await part.length();
      } catch (_) {
        offset = 0;
      }

      final request = http.Request('GET', Uri.parse(target));
      request.headers
        ..addAll(browserHeaders(extra: {'Accept': '*/*'}))
        ..addAll(headers ?? const {});
      // Lanjutkan dari byte terakhir yang sudah tersimpan.
      if (offset > 0) request.headers['Range'] = 'bytes=$offset-';

      final http.StreamedResponse response;
      try {
        response = await httpClient
            .send(request)
            .timeout(const Duration(seconds: 30));
      } catch (e) {
        lastError = e;
        if (shouldCancel?.call() ?? false) return;
        if (attempt + 1 < _maxAttempts) {
          await Future<void>.delayed(Duration(milliseconds: 400 * (attempt + 1)));
          continue;
        }
        rethrow;
      }

      // 416: file .part sudah sepanjang file asli — selesai.
      if (response.statusCode == 416) {
        try {
          await part.rename(file.path);
        } catch (_) {}
        return;
      }
      if (response.statusCode != 200 && response.statusCode != 206) {
        // Sumber menolak koneksi langsung: coba sekali lewat proxy mirror.
        if (!triedProxy && _cdnProxyable(url)) {
          triedProxy = true;
          target = '$kZavedownWeb/stream?url=${Uri.encodeComponent(url)}';
          continue;
        }
        throw HttpError('Server balas ${response.statusCode}', response.statusCode);
      }

      // Server yang mengabaikan Range membalas 200: mulai dari nol.
      final append = response.statusCode == 206 && offset > 0;
      if (!append) offset = 0;
      final total = (response.contentLength ?? 0) + offset;

      final sink = part.openWrite(mode: append ? FileMode.append : FileMode.write);
      var received = offset;
      var failed = false;
      final clock = Stopwatch()..start();
      var speed = 0;
      var lastBytes = offset;
      var lastMs = 0;
      try {
        await for (final chunk in response.stream.timeout(const Duration(seconds: 60))) {
          if (shouldCancel?.call() ?? false) {
            canceled = true;
            break;
          }
          sink.add(chunk);
          received += chunk.length;
          final ms = clock.elapsedMilliseconds;
          if (ms - lastMs >= 300) {
            final dt = ms - lastMs;
            if (dt > 0) {
              final instant = ((received - lastBytes) * 1000 / dt).round();
              speed = speed == 0 ? instant : (speed * 0.6 + instant * 0.4).round();
            }
            lastBytes = received;
            lastMs = ms;
          }
          onProgress?.call(DownloadProgress(received, total, speed: speed));
        }
        await sink.flush();
      } catch (e) {
        // Koneksi putus di tengah: simpan .part, coba lagi dari offset.
        failed = true;
        lastError = e;
      } finally {
        await sink.close();
      }

      if (canceled) {
        await _quietDelete(part);
        return;
      }
      if (!failed && total > 0 && received < total) {
        // Stream selesai tapi byte kurang (server memutus tanpa error).
        failed = true;
      }
      if (!failed) {
        try {
          if (await file.exists()) await file.delete();
          await part.rename(file.path);
        } catch (_) {
          // Rename bisa gagal lintas filesystem; salin sebagai cadangan.
          await part.copy(file.path);
          await _quietDelete(part);
        }
        if (received == 0) {
          await _quietDelete(file);
          throw HttpError('File kosong — sumber menolak unduhan');
        }
        return;
      }

      // Masih ada jatah percobaan? Lanjut dari .part yang tersisa.
      if (attempt + 1 >= _maxAttempts) break;
      await Future<void>.delayed(Duration(milliseconds: 400 * (attempt + 1)));
    }

    if (lastError != null) {
      throw lastError is Exception
          ? lastError
          : HttpError('Unduhan terputus: $lastError');
    }
    throw HttpError('Unduhan gagal');
  }

  /// Dipakai tes untuk mengunduh ke path tertentu tanpa lewat folder publik.
  @visibleForTesting
  Future<void> fetchTo(
    String url,
    File target, {
    Map<String, String>? headers,
    void Function(DownloadProgress)? onProgress,
    bool Function()? shouldCancel,
  }) =>
      _fetch(
        url,
        target,
        headers: headers,
        onProgress: onProgress,
        shouldCancel: shouldCancel,
      );

  static const _maxAttempts = 3;

  Future<void> _quietDelete(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  String _fileNameWithoutExt(File file) {
    final name = file.uri.pathSegments.isEmpty ? file.path : file.uri.pathSegments.last;
    return name.replaceAll(RegExp(r'\.[^.]+$'), '');
  }

  /// Jangan pernah menimpa file yang sudah ada di folder.
  ///
  /// Nama file cuma dari judul + kualitas, dan judul itu sering kembar: setiap
  /// foto Pinterest hasil satu pencarian berjudul sama ("Pinterest · kucing
  /// lucu"), jadi unduhan kedua menimpa yang pertama. Sekarang jadi `-2`, `-3`,
  /// dst. — dua foto berbeda selalu jadi dua file.
  @visibleForTesting
  static File uniqueFile(Directory dir, String name) {
    final dot = name.lastIndexOf('.');
    final base = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    var file = File('${dir.path}/$name');
    var n = 2;
    while (file.existsSync()) {
      file = File('${dir.path}/$base-$n$ext');
      n++;
    }
    return file;
  }

  String _fileName(MediaResult result, DownloadOption option) {
    final base = _slug(result.title);
    final tag = option.quality ?? option.ext;
    return '${base.isEmpty ? 'zavedown' : base}-$tag.${option.ext}';
  }

  String _slug(String input) {
    final cleaned = input
        .replaceAll(RegExp(r'[^\w\-. ]+'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return cleaned.length > 60 ? cleaned.substring(0, 60).trim() : cleaned;
  }
}
