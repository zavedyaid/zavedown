import 'dart:convert';

import '../../models/media.dart';
import '../http_client.dart';
import '../platform.dart';
import 'provider.dart';

/// MediaFire file shares (`mediafire.com/file/<key>/<nama>`, `?<key>`,
/// `download/<key>`, atau link langsung `downloadNNN.mediafire.com/...`).
///
/// Halaman file tidak menaruh link akhir di HTML-nya: tombol `#downloadButton`
/// cuma berisi URL perantara `.../file/<key>/<nama>/file?dkey=...`, dan link
/// `downloadNNN.mediafire.com` baru muncul di halaman perantara itu. Jadi
/// resolve = dua GET, lalu link CDN-nya dipakai langsung (tanpa cookie).
class MediaFireProvider implements DownloadProvider {
  @override
  String get name => 'mediafire';

  @override
  bool supports(PlatformKind kind) => kind == PlatformKind.mediafire;

  /// `https://download2263.mediafire.com/...` sudah link file langsung.
  static bool isDirect(String url) {
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    return host.startsWith('download') && host.endsWith('.mediafire.com');
  }

  @override
  Future<MediaResult> resolve(String url) async {
    final target = url.trim();
    final uri = Uri.tryParse(target);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw ResolveError('mediafire: link tidak valid');
    }
    if (uri.pathSegments.isNotEmpty && uri.pathSegments.first == 'folder') {
      throw ResolveError('mediafire: itu link folder — buka file-nya satu per satu');
    }

    if (isDirect(target)) {
      final file = _nameFromUri(uri);
      return _result(
        title: file,
        sourceUrl: target,
        direct: target,
        size: null,
      );
    }

    final page = await getUrl(target, headers: browserHeaders(), timeout: const Duration(seconds: 30));
    if (page.statusCode < 200 || page.statusCode >= 300) {
      throw ResolveError('mediafire: halaman balas ${page.statusCode}');
    }
    final html = utf8.decode(page.bodyBytes, allowMalformed: true);
    if (html.contains('id="download_link_password"') || html.contains('name="downloadp"')) {
      throw ResolveError('mediafire: file dikunci password');
    }

    final name = _fileName(uri, html);
    final size = RegExp(r'File size:\s*<span>\s*([^<]+)')
        .firstMatch(html)
        ?.group(1)
        ?.trim();

    // Halaman file: URL perantara dari tombol unduh. Kadang halaman sudah
    // memuat link CDN langsung (mis. link download lama).
    var direct = directLink(html);
    final href = downloadHref(html);
    if (direct == null && href != null) {
      final step = await getUrl(
        href,
        headers: browserHeaders(referer: target),
        timeout: const Duration(seconds: 30),
      );
      if (step.statusCode < 200 || step.statusCode >= 300) {
        throw ResolveError('mediafire: halaman unduh balas ${step.statusCode}');
      }
      direct = directLink(utf8.decode(step.bodyBytes, allowMalformed: true));
    }
    if (direct == null) {
      throw ResolveError('mediafire: link unduhan tidak ditemukan '
          '(file dihapus, atau MediaFire minta verifikasi)');
    }

    return _result(
      title: name,
      sourceUrl: target,
      direct: direct,
      size: size,
    );
  }

  MediaResult _result({
    required String title,
    required String sourceUrl,
    required String direct,
    required String? size,
  }) {
    final ext = _ext(title) ?? _ext(_nameFromUri(Uri.parse(direct))) ?? 'file';
    final format = ext.toUpperCase();
    const videos = {'MP4', 'MKV', 'WEBM', 'MOV', 'M4V', 'AVI', 'TS', '3GP'};
    const audios = {'MP3', 'M4A', 'AAC', 'OGG', 'WAV', 'FLAC', 'OPUS'};
    const images = {'JPG', 'JPEG', 'PNG', 'WEBP', 'GIF'};
    final isVideo = videos.contains(format);
    final isAudio = audios.contains(format);
    final isImage = images.contains(format);
    return MediaResult(
      platform: 'mediafire',
      title: title,
      thumbnail: null,
      slides: isImage ? [direct] : const [],
      sourceUrl: sourceUrl,
      provider: name,
      downloads: [
        DownloadOption(
          label: isVideo
              ? 'Video · $format'
              : isAudio
                  ? 'Audio · $format'
                  : isImage
                      ? 'Foto · $format'
                      : 'File · $format',
          url: direct,
          quality: isImage ? 'image' : (isAudio ? 'mp3' : (isVideo ? 'hd' : 'file')),
          format: format,
          size: size,
        ),
      ],
    );
  }

  /// Nama file dari path `/file/<key>/<nama>/file` (atau segmen terakhir).
  static String _nameFromUri(Uri uri) {
    final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segs.length >= 3 && segs.first == 'file' && segs.last == 'file') {
      return Uri.decodeComponent(segs[2]);
    }
    if (segs.isNotEmpty) return Uri.decodeComponent(segs.last);
    return 'mediafire';
  }

  static String _fileName(Uri uri, String html) {
    final fromPath = _nameFromUri(uri);
    if (fromPath != 'mediafire' && fromPath.isNotEmpty) return fromPath;
    final title = RegExp(r'<title>([^<]+)').firstMatch(html)?.group(1)?.trim();
    return (title == null || title.isEmpty) ? 'mediafire' : title;
  }

  /// URL perantara dari `#downloadButton`.
  ///
  /// Tidak bisa satu regex `<a[^>]*id="downloadButton"`: atribut `onclick`
  /// MediaFire berisi panah `=>`, jadi kelas `[^>]` berhenti sebelum `id`.
  /// Cari posisi id, mundur ke awal tag, lalu ambil href di antaranya.
  static String? downloadHref(String html) {
    final idAt = html.indexOf('id="downloadButton"');
    if (idAt < 0) return null;
    final tagStart = html.lastIndexOf('<a', idAt);
    if (tagStart < 0) return null;
    final href = RegExp(r'href="([^"]+)"')
        .firstMatch(html.substring(tagStart, idAt))
        ?.group(1);
    if (href == null) return null;
    final clean = href.replaceAll('&amp;', '&');
    if (clean.startsWith('//')) return 'https:$clean';
    if (clean.startsWith('/')) return 'https://www.mediafire.com$clean';
    return clean;
  }

  static String? directLink(String html) {
    final m = RegExp(r'''https?://download[\w.-]*\.mediafire\.com/[^"'\s<>\\]+''')
        .firstMatch(html);
    return m?.group(0)?.replaceAll('&amp;', '&');
  }

  static String? _ext(String name) {
    final dot = name.lastIndexOf('.');
    if (dot <= 0 || dot == name.length - 1) return null;
    final ext = name.substring(dot + 1).toLowerCase();
    return RegExp(r'^[a-z0-9]{1,5}$').hasMatch(ext) ? ext : null;
  }
}
