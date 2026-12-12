import 'dart:convert';

import '../../models/media.dart';
import '../http_client.dart';
import '../platform.dart';
import 'provider.dart';

/// Instagram posts / reels via the public embed page. Same trick as Facebook:
/// the embed ships a bootstrap JSON with the media URLs, so no login is needed.
///
/// NOTE: Instagram serves a login wall to datacenter IPs, so this path can only
/// be exercised from a real device. It degrades to a clear error when blocked.
class InstagramProvider implements DownloadProvider {
  @override
  String get name => 'instagram';

  @override
  bool supports(PlatformKind kind) =>
      kind == PlatformKind.instagram || kind == PlatformKind.threads;

  static final _codeRe = RegExp(
    r'instagram\.com/(?:p|reel|reels|tv)/([A-Za-z0-9_-]+)',
    caseSensitive: false,
  );

  /// Halaman post versi crawler (Googlebot) tetap dirender tanpa login dan
  /// membawa `video_versions` / `image_versions2`; embed biasa sering hanya
  /// mengembalikan shell login dari IP datacenter.
  static const _googlebot =
      'Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)';

  @override
  Future<MediaResult> resolve(String url) async {
    final errors = <String>[];
    // Urutan: mirror (cache, paling cepat) -> crawler di HP -> embed lama.
    for (final attempt in <Future<MediaResult> Function()>[
      () => _fromMirror(url),
      () => _fromCrawler(url),
      () => _fromEmbed(url),
    ]) {
      try {
        return await attempt();
      } catch (e) {
        errors.add(e.toString());
      }
    }
    throw ResolveError(
      'instagram: media tidak ditemukan. ${errors.isEmpty ? '' : errors.last}',
    );
  }

  /// Server ZaveDown meresolve lewat crawler yang sama + cache 10 menit, jadi
  /// resolve kedua ~0,2 detik dan tetap jalan saat IP HP diblokir Instagram.
  Future<MediaResult> _fromMirror(String url) async {
    final res = await getUrl(
      '$kZavedownWeb/ig/resolve?url=${Uri.encodeComponent(url.trim())}',
      headers: const {'Accept': 'application/json'},
      timeout: const Duration(seconds: 12),
    );
    if (res.statusCode != 200) {
      throw ResolveError('instagram: mirror balas ${res.statusCode}');
    }
    final raw = jsonDecode(utf8.decode(res.bodyBytes));
    if (raw is! Map) throw ResolveError('instagram: mirror bukan JSON');
    final map = raw.cast<String, dynamic>();
    final err = map['error'];
    if (err != null) throw ResolveError('instagram: $err');

    final downloads = <DownloadOption>[];
    for (final item in (map['downloads'] as List? ?? const [])) {
      if (item is! Map) continue;
      final link = item['url']?.toString() ?? '';
      if (link.isEmpty) continue;
      downloads.add(DownloadOption(
        label: item['label']?.toString() ?? 'Video',
        url: link,
        quality: item['quality']?.toString(),
        format: item['format']?.toString(),
      ));
    }
    if (downloads.isEmpty) throw ResolveError('instagram: mirror tanpa media');

    final stats = map['stats'];
    return MediaResult(
      platform: 'instagram',
      title: map['title']?.toString() ?? 'Instagram',
      author: map['author']?.toString(),
      authorHandle: map['authorHandle']?.toString(),
      authorAvatar: map['authorAvatar']?.toString(),
      thumbnail: map['thumbnail']?.toString(),
      slides: (map['slides'] as List? ?? const [])
          .map((e) => e.toString())
          .where((e) => e.startsWith('http'))
          .toList(),
      duration: (map['duration'] as num?)?.toInt(),
      stats: stats is Map
          ? MediaStats(
              likes: (stats['likes'] as num?)?.toInt(),
              comments: (stats['comments'] as num?)?.toInt(),
              views: (stats['views'] as num?)?.toInt(),
            )
          : null,
      sourceUrl: map['sourceUrl']?.toString() ?? url,
      downloads: downloads,
      provider: name,
    );
  }

  /// Fallback di HP: baca halaman post sebagai Googlebot.
  Future<MediaResult> _fromCrawler(String url) async {
    final code = shortcode(url);
    if (code == null) throw ResolveError('instagram: link tidak dikenali');
    final res = await getUrl(
      'https://www.instagram.com/reel/$code/',
      headers: const {
        'User-Agent': _googlebot,
        'Accept': 'text/html,application/xhtml+xml',
        'Accept-Language': 'en-US,en;q=0.9,id;q=0.8',
      },
      timeout: const Duration(seconds: 15),
    );
    if (res.statusCode != 200) {
      throw ResolveError('instagram: halaman ${res.statusCode}');
    }
    final media = parseCrawler(utf8.decode(res.bodyBytes), url);
    if (media == null) throw ResolveError('instagram: crawler tanpa media');
    return media;
  }

  /// Nilai yang posisinya paling dekat dengan post utama. Halaman crawler ikut
  /// membawa postingan "suggested" yang punya caption/like sendiri.
  static String? _valueNear(
      String html, String key, int anchor, RegExp extract) {
    // Field media utama ada SETELAH `taken_at`; caption "suggested" biasanya
    // sebelum/sesudahnya. Utamakan kemunculan pertama setelah anchor, baru
    // jatuh ke yang paling dekat.
    var best = html.indexOf(key, anchor);
    if (best < 0) {
      var bestDistance = 1 << 30;
      for (var i = html.indexOf(key); i >= 0; i = html.indexOf(key, i + 1)) {
        final distance = (i - anchor).abs();
        if (distance < bestDistance) {
          bestDistance = distance;
          best = i;
        }
      }
    }
    if (best < 0) return null;
    final end = best + 600 < html.length ? best + 600 : html.length;
    return extract.firstMatch(html.substring(best, end))?.group(1);
  }

  /// `parseInstagram` versi Dart untuk halaman crawler. Statis supaya bisa
  /// dites dengan HTML contoh.
  static MediaResult? parseCrawler(String html, String url) {
    final anchor = html.indexOf('"taken_at"');
    final start = anchor < 0 ? 0 : (anchor > 2000 ? anchor - 2000 : 0);
    final end = anchor < 0
        ? html.length
        : (anchor + 60000 < html.length ? anchor + 60000 : html.length);
    final scope = html.substring(start, end);

    String? first(String source, RegExp re) => re.firstMatch(source)?.group(1);

    final items = _collectMedia(scope);
    final videos = items.where((i) => i.kind == 'video').toList();
    final images = items.where((i) => i.kind == 'image').toList();
    final ogImage = _unescape(_meta(html, 'og:image'));

    final downloads = <DownloadOption>[];
    for (var i = 0; i < videos.length; i++) {
      downloads.add(DownloadOption(
        label: videos.length > 1 ? 'Video ${i + 1} · MP4' : 'Video · MP4',
        url: videos[i].url,
        quality: 'hd',
        format: 'MP4',
      ));
    }
    for (var i = 0; i < images.length; i++) {
      downloads.add(DownloadOption(
        label: images.length > 1 ? 'Foto ${i + 1}' : 'Foto',
        url: images[i].url,
        quality: 'image',
        format: images[i].url.contains('.png') ? 'PNG' : 'JPG',
      ));
    }
    if (downloads.isEmpty && ogImage != null && ogImage.isNotEmpty) {
      downloads.add(DownloadOption(
        label: 'Foto',
        url: ogImage,
        quality: 'image',
        format: 'JPG',
      ));
    }
    if (downloads.isEmpty) return null;
    final slides = images.map((i) => i.url).toList();
    if (slides.isEmpty && videos.isEmpty && ogImage != null && ogImage.isNotEmpty) {
      slides.add(ogImage);
    }

    final captionRaw = _valueNear(
        html,
        '"caption"',
        anchor < 0 ? 0 : anchor,
        RegExp(r'"caption"\s*:\s*\{[\s\S]{0,400}?"text"\s*:\s*"((?:[^"\\]|\\.)*)"'));
    final caption = captionRaw == null ? null : _decode(captionRaw)?.trim();
    final ogTitle = _unescape(_meta(html, 'og:title'));
    var title = caption ??
        (ogTitle == null
            ? null
            : ogTitle.replaceFirst(RegExp(r'^.*?on Instagram:\s*'), ''));
    title = title?.replaceAll(RegExp(r'^["“]|["”]$'), '').trim();
    final description = _unescape(_meta(html, 'og:description')) ?? '';
    final author = RegExp(r'-\s*([A-Za-z0-9_.]+)\s+on\s')
            .firstMatch(description)
            ?.group(1) ??
        first(html, RegExp(r'"username"\s*:\s*"([A-Za-z0-9_.]{2,40})"'));
    final avatarRaw =
        first(html, RegExp(r'"profile_pic_url"\s*:\s*"((?:[^"\\]|\\.)*)"'));
    final avatar = avatarRaw == null ? null : _decode(avatarRaw);
    final likes = int.tryParse(_valueNear(html, '"like_count"',
            anchor < 0 ? 0 : anchor, RegExp(r'"like_count"\s*:\s*(\d+)')) ??
        '');
    final comments = int.tryParse(_valueNear(html, '"comment_count"',
            anchor < 0 ? 0 : anchor, RegExp(r'"comment_count"\s*:\s*(\d+)')) ??
        '');
    final duration = num.tryParse(
        first(scope, RegExp(r'"video_duration"\s*:\s*([0-9.]+)')) ?? '');

    return MediaResult(
      platform: 'instagram',
      title: (title == null || title.isEmpty) ? 'Instagram' : title,
      author: author,
      authorHandle: author == null ? null : '@$author',
      authorAvatar: avatar,
      thumbnail: ogImage ?? (images.isEmpty ? null : images.first.url),
      slides: slides,
      duration: duration?.round(),
      stats: (likes == null && comments == null)
          ? null
          : MediaStats(likes: likes, comments: comments),
      sourceUrl: url,
      downloads: downloads,
      provider: 'instagram',
    );
  }

  /// Potongan JSON seimbang (array/objek) mulai dari [from]; paham string.
  static String? _balanced(String s, int from, String open, String close) {
    final start = s.indexOf(open, from);
    if (start < 0) return null;
    var depth = 0;
    var inString = false;
    var escaped = false;
    for (var i = start; i < s.length; i++) {
      final c = s[i];
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (c == r'\') {
          escaped = true;
        } else if (c == '"') {
          inString = false;
        }
        continue;
      }
      if (c == '"') {
        inString = true;
      } else if (c == open) {
        depth++;
      } else if (c == close) {
        depth--;
        if (depth == 0) return s.substring(start, i + 1);
      }
    }
    return null;
  }

  /// Identitas media dari URL CDN: nama file tanpa ekstensi (media id ada di situ).
  static String _identity(String url) {
    final uri = Uri.tryParse(url);
    final name = uri == null || uri.pathSegments.isEmpty
        ? url.split('?').first
        : uri.pathSegments.last;
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  /// Skor kandidat foto: versi asli menang atas padded/crop, lalu yang terbesar.
  static double _score(Map c) {
    final url = c['url']?.toString() ?? '';
    final stp = RegExp(r'[?&]stp=([^&]+)').firstMatch(url)?.group(1) ?? '';
    final size = RegExp(r'_s(\d+)x\d+').firstMatch(stp)?.group(1) ??
        RegExp(r'_p(\d+)x\d+').firstMatch(stp)?.group(1);
    var score = size == null ? 100000.0 : double.parse(size);
    if (RegExp(r'^c[\d.]+a_').hasMatch(stp)) score *= 0.5;
    if (RegExp(r'_p\d+x\d+').hasMatch(stp)) score *= 0.8;
    final w = num.tryParse(c['width']?.toString() ?? '') ?? 0;
    final h = num.tryParse(c['height']?.toString() ?? '') ?? 0;
    if (w * h > 0) score += (w * h).clamp(0, 1e9) / 1e9;
    return score;
  }

  static List<Map> _parseArray(String raw) {
    try {
      final arr = jsonDecode(raw);
      return arr is List ? arr.whereType<Map>().toList() : const [];
    } catch (_) {
      return RegExp(r'"url"\s*:\s*"((?:[^"\\]|\\.)*)"')
          .allMatches(raw)
          .map((m) => <String, dynamic>{'url': _decode(m.group(1)!) ?? ''})
          .toList();
    }
  }

  static String? _bestImage(String block) {
    final at = block.indexOf('"image_versions2"');
    if (at < 0) return null;
    final raw = _balanced(block, at, '[', ']');
    if (raw == null) return null;
    final list = _parseArray(raw)
        .where((c) => c['url'] is String && (c['url'] as String).isNotEmpty)
        .toList();
    if (list.isEmpty) return null;
    list.sort((a, b) => _score(b).compareTo(_score(a)));
    return _decode(list.first['url'].toString());
  }

  static String? _bestVideo(String block) {
    final at = block.indexOf('"video_versions"');
    if (at < 0) return null;
    final raw = _balanced(block, at, '[', ']');
    if (raw == null) return null;
    final list = _parseArray(raw).where((v) => v['url'] is String).toList();
    if (list.isEmpty) return null;
    list.sort((a, b) =>
        (num.tryParse(b['width']?.toString() ?? '') ?? 0)
            .compareTo(num.tryParse(a['width']?.toString() ?? '') ?? 0));
    return _decode(list.first['url'].toString());
  }

  /// Semua media post utama, urut seperti di post, satu entri per media.
  /// Carousel punya satu blok media per slide; tiap slide juga membawa banyak
  /// kandidat resolusi untuk media yang SAMA, jadi di-dedupe per identitas.
  static List<_IgItem> _collectMedia(String scope) {
    final out = <_IgItem>[];
    final seen = <String>{};
    void push(String kind, String? url) {
      if (url == null || !url.startsWith('http')) return;
      if (!seen.add(_identity(url))) return;
      out.add(_IgItem(kind, url));
    }

    final carouselAt = scope.indexOf('"carousel_media"');
    if (carouselAt >= 0) {
      final arr = _balanced(scope, carouselAt, '[', ']');
      if (arr != null) {
        var cursor = 0;
        while (true) {
          final item = _balanced(arr, cursor, '{', '}');
          if (item == null) break;
          cursor = arr.indexOf(item, cursor) + item.length;
          final video = _bestVideo(item);
          if (video != null) {
            push('video', video);
          } else {
            push('image', _bestImage(item));
          }
        }
      }
      if (out.isNotEmpty) return out;
    }

    final video = _bestVideo(scope);
    if (video != null) {
      push('video', video);
      return out;
    }
    for (var at = scope.indexOf('"image_versions2"');
        at >= 0;
        at = scope.indexOf('"image_versions2"', at + 1)) {
      push('image', _bestImage(scope.substring(at)));
    }
    return out;
  }

  /// Jalur lama: halaman embed (kadang masih jalan di HP/IP tertentu) dan
  /// satu-satunya yang membawa komentar + avatar.
  Future<MediaResult> _fromEmbed(String url) async {
    final m = _codeRe.firstMatch(url);
    if (m == null) {
      throw ResolveError('instagram: link post/reel tidak dikenali');
    }
    final code = m.group(1)!;
    final isReel = url.toLowerCase().contains('/reel');
    final kind = isReel ? 'reel' : 'p';

    final res = await getUrl(
      'https://www.instagram.com/$kind/$code/embed/captioned/',
      headers: browserHeaders(referer: 'https://www.instagram.com/'),
      timeout: const Duration(seconds: 12),
    );
    if (res.statusCode != 200) {
      throw ResolveError('instagram: balasan ${res.statusCode}');
    }
    final html = utf8.decode(res.bodyBytes);

    final downloads = <DownloadOption>[];
    final video = _jsonString(html, 'video_url');
    if (video != null) {
      downloads.add(DownloadOption(
        label: 'Video · MP4',
        url: video,
        quality: 'hd',
        format: 'MP4',
      ));
    }

    final images = <String>[];
    for (final match in RegExp(r'"display_url":"((?:[^"\\]|\\.)*)"').allMatches(html)) {
      final u = _decode(match.group(1)!);
      if (u == null || !u.startsWith('http')) continue;
      // Halaman embed bisa menyebut media yang sama di beberapa ukuran.
      if (images.any((e) => _identity(e) == _identity(u))) continue;
      images.add(u);
    }
    final ogImage = _meta(html, 'og:image');
    if (images.isEmpty && ogImage != null && ogImage.isNotEmpty) images.add(ogImage);

    if (video == null) {
      for (var i = 0; i < images.length; i++) {
        downloads.add(DownloadOption(
          label: images.length > 1 ? 'Foto ${i + 1}' : 'Foto',
          url: images[i],
          quality: 'image',
          format: 'JPG',
        ));
      }
    }

    if (downloads.isEmpty) {
      throw ResolveError('instagram: embed tanpa media');
    }

    final identity = parseEmbed(html);
    return MediaResult(
      platform: 'instagram',
      title: _unescape(_meta(html, 'og:title')) ?? 'Instagram',
      author: identity.username ?? _unescape(_meta(html, 'og:description')),
      authorHandle: identity.username == null ? null : '@${identity.username}',
      authorAvatar: identity.avatar,
      thumbnail: images.isNotEmpty ? images.first : ogImage,
      slides: images,
      stats: identity.commentCount > 0
          ? MediaStats(comments: identity.commentCount)
          : null,
      comments: identity.comments,
      sourceUrl: url,
      downloads: downloads,
      provider: name,
    );
  }

  /// `instagram.com/p|reel|tv/<code>` -> `<code>`.
  static String? shortcode(String url) => _codeRe.firstMatch(url)?.group(1);

  /// The bits of the embed page that identify the *account*, which the plain
  /// media URLs do not carry: who posted it, their profile picture, the media
  /// id (needed for the comments endpoint) and any preview comments.
  static EmbedIdentity parseEmbed(String html) {
    final owner = RegExp(
      r'"owner"\s*:\s*\{.{0,400}?"username"\s*:\s*"([^"]+)"',
      dotAll: true,
    ).firstMatch(html)?.group(1) ??
        RegExp(
          r'"(?:xdt_shortcode_media|user)"\s*:\s*\{.{0,400}?"username"\s*:\s*"([^"]+)"',
          dotAll: true,
        ).firstMatch(html)?.group(1) ??
        RegExp(r'"username"\s*:\s*"([A-Za-z0-9_.]{2,40})"').firstMatch(html)?.group(1);
    final avatar = _jsonString(html, 'profile_pic_url_hd') ??
        _jsonString(html, 'profile_pic_url');
    final mediaId = _jsonString(html, 'media_id') ??
        RegExp(r'"pk"\s*:\s*"?([0-9]{6,})"?').firstMatch(html)?.group(1);
    final description = _unescape(_meta(html, 'og:description'));
    return EmbedIdentity(
      username: owner,
      avatar: avatar,
      mediaId: mediaId,
      commentCount: _commentCount(description),
      comments: _previewComments(html),
    );
  }

  /// "1,234 likes, 56 comments - user on Instagram" -> 56.
  static int _commentCount(String? description) {
    if (description == null) return 0;
    final m = RegExp(r'([\d.,]+)\s*(k|m)?\s*comments?', caseSensitive: false)
        .firstMatch(description);
    if (m == null) return 0;
    final raw = m.group(1)!.replaceAll(',', '');
    final value = double.tryParse(raw) ?? 0;
    final unit = (m.group(2) ?? '').toLowerCase();
    final scale = unit == 'k' ? 1000 : (unit == 'm' ? 1000000 : 1);
    return (value * scale).round();
  }

  /// The embed ships a couple of comments inline (`edge_media_preview_comment`
  /// or, in the newer page, `edge_media_to_parent_comment`); use them rather
  /// than showing nothing when the comments endpoint is blocked.
  static List<MediaComment> _previewComments(String html) {
    for (final key in const [
      'edge_media_to_parent_comment',
      'edge_media_preview_comment',
    ]) {
      final start = html.indexOf('"$key"');
      if (start < 0) continue;
      final block = _balancedObject(html, start);
      if (block == null) continue;
      final out = _commentNodes(block);
      if (out.isNotEmpty) return out;
    }
    return const [];
  }

  /// Every `{"node":{...}}` inside [block] -> text + the first username found in
  /// it (the comment's author).
  static List<MediaComment> _commentNodes(String block) {
    final out = <MediaComment>[];
    final textRe = RegExp(r'"text"\s*:\s*"((?:[^"\\]|\\.)*)"');
    final userRe = RegExp(r'"username"\s*:\s*"([^"]+)"');
    for (final node in _nodes(block)) {
      final textMatch = textRe.firstMatch(node);
      if (textMatch == null) continue;
      final text = _decode(textMatch.group(1)!);
      if (text == null || text.trim().isEmpty) continue;
      final author = userRe.firstMatch(node)?.group(1) ?? 'instagram';
      out.add(MediaComment(text: text, author: author));
      if (out.length >= 6) break;
    }
    return out;
  }

  static Iterable<String> _nodes(String block) sync* {
    var cursor = 0;
    while (true) {
      final at = block.indexOf('"node"', cursor);
      if (at < 0) return;
      final start = block.indexOf('{', at);
      if (start < 0) return;
      final node = _balancedObject(block, start);
      if (node == null) return;
      yield node;
      cursor = start + node.length;
    }
  }

  /// The JSON object literal starting at [from] (a `{`), braces balanced.
  /// Naive but enough for the flat objects Instagram embeds in its HTML.
  static String? _balancedObject(String source, int from) {
    final open = source.indexOf('{', from);
    if (open < 0) return null;
    var depth = 0;
    var inString = false;
    var escaped = false;
    for (var i = open; i < source.length; i++) {
      final c = source[i];
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (c == '\\') {
          escaped = true;
        } else if (c == '"') {
          inString = false;
        }
        continue;
      }
      if (c == '"') {
        inString = true;
      } else if (c == '{') {
        depth++;
      } else if (c == '}') {
        depth--;
        if (depth == 0) return source.substring(open, i + 1);
      }
    }
    return null;
  }

  /// `"key":"<escaped>"` -> decoded value.
  static String? _jsonString(String html, String key) {
    final m = RegExp('"$key"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)"').firstMatch(html);
    if (m == null) return null;
    return _decode(m.group(1)!);
  }

  static String? _decode(String raw) {
    try {
      final v = jsonDecode('"$raw"') as String;
      return v.isEmpty ? null : v;
    } catch (_) {
      return raw.isEmpty ? null : raw.replaceAll(r'\/', '/');
    }
  }

  static String? _meta(String html, String property) {
    final escaped = RegExp.escape(property);
    final m = RegExp(
      '<meta[^>]+(?:property|name)="$escaped"[^>]+content="([^"]*)"',
      caseSensitive: false,
    ).firstMatch(html);
    return m?.group(1);
  }

  static String? _unescape(String? s) {
    if (s == null || s.isEmpty) return null;
    return s
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&#039;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>');
  }
}

/// Satu media post Instagram yang sudah dibersihkan: `video` atau `image`.
class _IgItem {
  const _IgItem(this.kind, this.url);
  final String kind;
  final String url;
}

/// Account-level facts the Instagram embed exposes, shared by the resolver and
/// the enricher (which runs for links resolved by another source).
class EmbedIdentity {
  const EmbedIdentity({
    this.username,
    this.avatar,
    this.mediaId,
    this.commentCount = 0,
    this.comments = const [],
  });

  final String? username;
  final String? avatar;
  final String? mediaId;
  final int commentCount;
  final List<MediaComment> comments;
}
