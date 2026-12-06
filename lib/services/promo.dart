import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'http_client.dart';

/// Satu slide iklan di beranda. Isinya datang dari `GET /promo.json` di server
/// mirror, jadi iklan baru bisa ditambah tanpa merilis APK baru.
@immutable
class PromoSlide {
  const PromoSlide({
    required this.id,
    required this.tag,
    required this.title,
    required this.body,
    required this.cta,
    required this.url,
    this.color = '#F02719',
    this.icon = 'download',
  });

  final String id;
  final String tag;
  final String title;
  final String body;
  final String cta;
  final String url;
  final String color;
  final String icon;

  static PromoSlide? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id']?.toString().trim() ?? '';
    final title = raw['title']?.toString().trim() ?? '';
    final url = raw['url']?.toString().trim() ?? '';
    if (id.isEmpty || title.isEmpty || !_http(url)) return null;

    // `active: false` dan `until` yang sudah lewat = iklan ditarik.
    if (raw['active'] == false) return null;
    final until = DateTime.tryParse(raw['until']?.toString() ?? '');
    if (until != null && until.isBefore(DateTime.now())) return null;

    return PromoSlide(
      id: id,
      tag: raw['tag']?.toString().trim().toUpperCase() ?? '',
      title: title,
      body: raw['body']?.toString().trim() ?? '',
      cta: raw['cta']?.toString().trim() ?? 'Buka',
      url: url,
      color: raw['color']?.toString() ?? '#F02719',
      icon: raw['icon']?.toString() ?? 'download',
    );
  }

  static bool _http(String url) =>
      url.startsWith('https://') || url.startsWith('http://');

  /// Daftar cadangan kalau server tidak bisa dihubungi (offline / mirror mati).
  /// Harus mencerminkan `server/promo.json` saat rilis.
  static const fallback = <PromoSlide>[
    PromoSlide(
      id: 'lirik',
      tag: 'BARU',
      title: 'STUDIO LIRIK',
      body:
          'Lagu dari HP atau link YouTube (liriknya ikut), deteksi lirik dari audio, '
          'potong 10-60 detik, fps 30/60/120. 90 gaya x 30 tema x 8 efek.',
      cta: 'Bikin video',
      url: 'https://zavedown.zavedya.id/lyricstyle/',
      color: '#7A5AF8',
      icon: 'music',
    ),
    PromoSlide(
      id: 'api',
      tag: 'API',
      title: 'ZAVEDYA API',
      body: 'Downloader + lirik lewat API. Key gratis 500 request/hari.',
      cta: 'Coba API',
      url: 'https://api.zavedya.id',
      color: '#2F6BFF',
      icon: 'code',
    ),
    PromoSlide(
      id: 'statushd',
      tag: 'HD',
      title: 'STATUS HD 1080p60',
      body: 'Render video 60fps di server, hasil dikirim lewat bot WhatsApp.',
      cta: 'Render sekarang',
      url: 'https://zavedown.zavedya.id/statushd',
      color: '#2E9E6B',
      icon: 'hd',
    ),
    PromoSlide(
      id: 'am',
      tag: 'PRESET',
      title: 'AM PANEL',
      body: 'Preset Alight Motion siap pakai — unduh lalu impor.',
      cta: 'Buka panel',
      url: 'https://am.zavedya.id',
      color: '#E2762D',
      icon: 'movie',
    ),
  ];
}

/// Ambil + saring iklan: buang yang sudah ditutup (30 hari), pakai cache kalau
/// masih segar, dan jatuh ke [PromoSlide.fallback] kalau jaringan gagal.
class PromoFeed {
  PromoFeed._();

  static const _kCache = 'promo_cache';
  static const _kCacheAt = 'promo_cache_at';
  static const _kDismissed = 'promo_dismissed';
  static const _freshMs = 6 * 60 * 60 * 1000; // 6 jam
  static const _dismissMs = 30 * 24 * 60 * 60 * 1000;

  static Future<List<PromoSlide>> load(SharedPreferences prefs) async {
    List<PromoSlide> slides = _fromCache(prefs) ?? const [];
    final at = prefs.getInt(_kCacheAt) ?? 0;
    final fresh = DateTime.now().millisecondsSinceEpoch - at < _freshMs;
    if (!fresh) {
      final remote = await _fetch();
      if (remote != null && remote.isNotEmpty) {
        slides = remote;
        await prefs.setString(
          _kCache,
          jsonEncode(remote.map((s) => _toJson(s)).toList()),
        );
        await prefs.setInt(_kCacheAt, DateTime.now().millisecondsSinceEpoch);
      }
    }
    if (slides.isEmpty) slides = PromoSlide.fallback;
    return _visible(slides, prefs);
  }

  /// Paksa ambil ulang dari server (tombol "lihat iklan lagi" / refresh).
  static Future<List<PromoSlide>> refresh(SharedPreferences prefs) async {
    final remote = await _fetch();
    if (remote != null && remote.isNotEmpty) {
      await prefs.setString(
        _kCache,
        jsonEncode(remote.map((s) => _toJson(s)).toList()),
      );
      await prefs.setInt(_kCacheAt, DateTime.now().millisecondsSinceEpoch);
    }
    return load(prefs);
  }

  /// Tutup satu iklan selama 30 hari; iklan baru (id lain) tetap muncul.
  static Future<void> dismiss(SharedPreferences prefs, String id) async {
    final map = _dismissed(prefs);
    map[id] = DateTime.now().millisecondsSinceEpoch;
    await prefs.setString(_kDismissed, jsonEncode(map));
  }

  static Future<void> restoreAll(SharedPreferences prefs) =>
      prefs.remove(_kDismissed);

  static List<PromoSlide> _visible(
    List<PromoSlide> slides,
    SharedPreferences prefs,
  ) {
    final dead = _dismissed(prefs);
    final now = DateTime.now().millisecondsSinceEpoch;
    dead.removeWhere((_, at) => now - at > _dismissMs);
    return slides.where((s) => !dead.containsKey(s.id)).toList();
  }

  static Map<String, int> _dismissed(SharedPreferences prefs) {
    final raw = prefs.getString(_kDismissed);
    if (raw == null || raw.isEmpty) return <String, int>{};
    try {
      final map = jsonDecode(raw);
      if (map is! Map) return <String, int>{};
      return map.map(
        (k, v) => MapEntry(k.toString(), (v as num?)?.toInt() ?? 0),
      );
    } catch (_) {
      return <String, int>{};
    }
  }

  static List<PromoSlide>? _fromCache(SharedPreferences prefs) {
    final raw = prefs.getString(_kCache);
    if (raw == null || raw.isEmpty) return null;
    try {
      final list = jsonDecode(raw);
      if (list is! List) return null;
      final slides = list
          .map(PromoSlide.fromJson)
          .whereType<PromoSlide>()
          .toList();
      return slides.isEmpty ? null : slides;
    } catch (_) {
      return null;
    }
  }

  static Future<List<PromoSlide>?> _fetch() async {
    try {
      final res = await httpClient
          .get(
            Uri.parse('$kZavedownWeb/promo.json'),
            headers: {'User-Agent': kBrowserUA, 'Accept': 'application/json'},
          )
          .timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) return null;
      final decoded = jsonDecode(utf8.decode(res.bodyBytes));
      final list = decoded is Map ? decoded['slides'] : decoded;
      if (list is! List) return null;
      return list.map(PromoSlide.fromJson).whereType<PromoSlide>().toList();
    } catch (e) {
      debugPrint('ZaveDown: promo fetch failed -> $e');
      return null;
    }
  }

  static Map<String, Object> _toJson(PromoSlide s) => {
    'id': s.id,
    'tag': s.tag,
    'title': s.title,
    'body': s.body,
    'cta': s.cta,
    'url': s.url,
    'color': s.color,
    'icon': s.icon,
  };
}
