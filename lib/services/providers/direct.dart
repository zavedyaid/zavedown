import '../../models/media.dart';
import '../http_client.dart';
import '../platform.dart';
import 'provider.dart';

/// Any direct media link (an .mp4/.m4a/.mp3/.jpg URL on a host we do not have a
/// scraper for). It is also what makes "copy the media URL" from a browser work
/// instead of dying with "link tidak dikenali".
class DirectMediaProvider implements DownloadProvider {
  @override
  String get name => 'direct';

  @override
  bool supports(PlatformKind kind) => kind == PlatformKind.generic;

  static const _exts = <String, String>{
    'mp4': 'MP4',
    'm4v': 'MP4',
    'mov': 'MOV',
    'webm': 'WEBM',
    'mkv': 'MKV',
    'm4a': 'M4A',
    'mp3': 'MP3',
    'aac': 'AAC',
    'ogg': 'OGG',
    'wav': 'WAV',
    'jpg': 'JPG',
    'jpeg': 'JPG',
    'png': 'PNG',
    'webp': 'WEBP',
    'gif': 'GIF',
    // File biasa (bukan media): arsip, dokumen, installer, subtitle.
    'zip': 'ZIP',
    'rar': 'RAR',
    '7z': '7Z',
    'tar': 'TAR',
    'gz': 'GZ',
    'apk': 'APK',
    'xapk': 'XAPK',
    'pdf': 'PDF',
    'epub': 'EPUB',
    'doc': 'DOC',
    'docx': 'DOCX',
    'xls': 'XLS',
    'xlsx': 'XLSX',
    'ppt': 'PPT',
    'pptx': 'PPTX',
    'txt': 'TXT',
    'csv': 'CSV',
    'json': 'JSON',
    'xml': 'XML',
    'srt': 'SRT',
    'exe': 'EXE',
    'iso': 'ISO',
    'bin': 'BIN',
    'torrent': 'TORRENT',
  };

  @override
  Future<MediaResult> resolve(String url) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw ResolveError('link tidak valid');
    }

    String? ext = _extFrom(uri.path);
    var contentType = '';

    // No usable extension: ask the server what it is.
    if (ext == null) {
      try {
        final head = await httpClient
            .head(uri, headers: browserHeaders())
            .timeout(const Duration(seconds: 15));
        contentType = (head.headers['content-type'] ?? '').toLowerCase();
        ext = _extFrom(contentType);
      } catch (_) {
        ext = null;
      }
    }
    if (ext == null || !_exts.containsKey(ext)) {
      throw ResolveError('bukan link media/file langsung (.mp4/.mp3/.jpg/.zip/…) — '
          'tempel link postingan platform, bukan halaman web biasa');
    }

    final format = _exts[ext]!;
    final audio = const {'M4A', 'MP3', 'AAC', 'OGG', 'WAV'}.contains(format);
    final image = const {'JPG', 'PNG', 'WEBP', 'GIF'}.contains(format);
    final video =
        const {'MP4', 'MOV', 'WEBM', 'MKV'}.contains(format);
    final name = Uri.decodeComponent(uri.pathSegments.isEmpty
        ? 'media.$ext'
        : uri.pathSegments.last);

    return MediaResult(
      platform: audio
          ? 'audio'
          : (image ? 'foto' : (video ? 'video' : 'file')),
      title: name,
      sourceUrl: url,
      thumbnail: image ? url : null,
      slides: image ? [url] : const [],
      downloads: [
        DownloadOption(
          label: audio
              ? 'Audio · $format'
              : image
                  ? 'Foto · $format'
                  : video
                      ? 'Video · $format'
                      : 'File · $format',
          url: url,
          quality: audio
              ? 'mp3'
              : (image ? 'image' : (video ? 'hd' : 'file')),
          format: format,
        ),
      ],
      provider: name,
    );
  }

  static String? _extFrom(String value) {
    final v = value.toLowerCase().split('?').first.split('#').first;
    final dot = v.lastIndexOf('.');
    if (dot < 0 || dot == v.length - 1) {
      // content-type like "video/mp4; charset=…"
      final slash = v.indexOf('/');
      if (slash >= 0) {
        final subtype = v.substring(slash + 1).split(';').first.trim();
        if (subtype == 'mpeg') return 'mp3';
        if (subtype.isNotEmpty && subtype.length <= 5) return subtype;
      }
      return null;
    }
    final ext = v.substring(dot + 1);
    if (ext.length > 5 || ext.contains('/')) return null;
    return ext;
  }
}
