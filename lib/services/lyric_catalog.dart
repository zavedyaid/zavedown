import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'http_client.dart';

/// Satu variant (gaya) dari katalog Studio Lirik.
///
/// Engine `lytune` memakai [name] + [description]; engine `lite` (style lama)
/// memakai [palette]/[layout]/[fx] dan tidak mengirim nama.
class LyricVariant {
  const LyricVariant({
    required this.id,
    this.name = '',
    this.description = '',
    this.bestFor = const [],
    this.palette = '',
    this.layout = '',
    this.fx = 'none',
  });

  final String id;
  final String name;
  final String description;
  final List<String> bestFor;

  /// Terisi hanya untuk engine `lite` (palet x layout x efek).
  final String palette;
  final String layout;
  final String fx;

  bool get isLite => palette.isNotEmpty && layout.isNotEmpty;

  String get label =>
      isLite ? '$paletteLabel · $layoutLabel' : (name.isEmpty ? id : name);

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

  factory LyricVariant.fromJson(Map<String, dynamic> j) => LyricVariant(
    id: j['id']?.toString() ?? '',
    name: j['name']?.toString() ?? '',
    description: j['description']?.toString() ?? '',
    bestFor: [
      for (final v in (j['best_for'] as List?) ?? const []) v.toString(),
    ],
    palette: j['palette']?.toString() ?? '',
    layout: j['layout']?.toString() ?? '',
    fx: j['fx']?.toString() ?? 'none',
  );
}

/// Tema warna untuk engine `lytune` ([bg]/[accent]/[text] berupa hex).
class LyricTheme {
  const LyricTheme({
    required this.id,
    required this.name,
    this.bg = '',
    this.accent = '',
    this.text = '',
  });

  final String id;
  final String name;
  final String bg;
  final String accent;
  final String text;

  factory LyricTheme.fromJson(Map<String, dynamic> j) => LyricTheme(
    id: j['id']?.toString() ?? '',
    name: j['name']?.toString() ?? j['id']?.toString() ?? '',
    bg: j['bg']?.toString() ?? '',
    accent: j['accent']?.toString() ?? '',
    text: j['text']?.toString() ?? '',
  );
}

/// Efek gerak untuk engine `lytune`.
class LyricFx {
  const LyricFx({required this.id, required this.name});

  final String id;
  final String name;

  factory LyricFx.fromJson(Map<String, dynamic> j) => LyricFx(
    id: j['id']?.toString() ?? '',
    name: j['name']?.toString() ?? j['id']?.toString() ?? '',
  );
}

/// Satu engine render beserta pilihan yang didukungnya.
///
/// `lytune` membawa [variants] + [themes] + [fx]; `enrai` hanya [variants]
/// (preset 3D); `lite` hanya [variants] (style lama 36 item).
class LyricEngine {
  const LyricEngine({
    required this.id,
    required this.label,
    this.kind = '',
    this.note = '',
    this.variants = const [],
    this.themes = const [],
    this.fx = const [],
  });

  final String id;
  final String label;

  /// `code` (pilihan variant+tema+fx), `cinema` (preset 3D), `lite` (36 gaya).
  final String kind;

  /// Keterangan singkat yang dikirim server (dipakai di bawah tab engine).
  final String note;

  final List<LyricVariant> variants;
  final List<LyricTheme> themes;
  final List<LyricFx> fx;

  String get _k => kind.isNotEmpty ? kind : id;

  bool get isLytune => _k == 'code' || id == 'lytune' || id == 'kode';
  bool get isEnrai => _k == 'cinema' || id == 'enrai' || id == 'sinema';
  bool get isLite => _k == 'lite' || id == 'lite' || id == 'cepat';

  factory LyricEngine.fromJson(Map<String, dynamic> j) => LyricEngine(
    id: j['id']?.toString() ?? '',
    label: j['label']?.toString() ?? j['id']?.toString() ?? '',
    kind: j['kind']?.toString() ?? '',
    note: j['note']?.toString() ?? '',
    variants: _parseList(
      j['variants'],
      LyricVariant.fromJson,
    ).where((v) => v.id.isNotEmpty).toList(),
    themes: _parseList(
      j['themes'],
      LyricTheme.fromJson,
    ).where((t) => t.id.isNotEmpty).toList(),
    fx: _parseList(
      j['fx'],
      LyricFx.fromJson,
    ).where((f) => f.id.isNotEmpty).toList(),
  );
}

List<T> _parseList<T>(Object? raw, T Function(Map<String, dynamic>) fromJson) {
  if (raw is! List) return <T>[];
  final out = <T>[];
  for (final item in raw) {
    if (item is Map) out.add(fromJson(item.cast<String, dynamic>()));
  }
  return out;
}

/// Satu pilihan dropdown di Studio (kualitas / fps). Label dikirim server,
/// jadi menambah atau mengganti opsi cukup mengubah data — bukan APK.
class LyricChoice {
  const LyricChoice({required this.value, required this.label});

  final String value;
  final String label;

  factory LyricChoice.fromJson(Object? raw) {
    if (raw is Map) {
      final value = raw['value']?.toString() ?? '';
      final label = raw['label']?.toString() ?? value;
      return LyricChoice(value: value, label: label.isEmpty ? value : label);
    }
    final value = raw?.toString() ?? '';
    return LyricChoice(value: value, label: value);
  }
}

/// Aturan studio dari `options` di `GET /api/catalog`.
///
/// Semua angka di sini bisa diubah di `server/lyricstyle/options.json` tanpa
/// merilis APK: daftar kualitas/fps, batas durasi segmen, teks outro.
class LyricOptions {
  const LyricOptions({
    this.quality = const [
      LyricChoice(value: '360', label: '360p'),
      LyricChoice(value: '720', label: '720p'),
      LyricChoice(value: '1080', label: '1080p'),
    ],
    this.fps = const [30, 60, 120],
    this.clipMin = 10,
    this.clipMax = 60,
    this.clipDefault = 30,
    this.cinemaMax = 10,
    this.outro = '© ZaveDown',
    this.updated = '',
  });

  /// Nilai aman kalau server belum punya `options` (app versi lama).
  static const fallback = LyricOptions();

  final List<LyricChoice> quality;
  final List<int> fps;
  final int clipMin;
  final int clipMax;
  final int clipDefault;

  /// Batas durasi engine Sinema 3D (render tanpa GPU).
  final int cinemaMax;
  final String outro;

  /// Tanggal data (`2026-12-06`), dipakai untuk tahu kapan terakhir diubah.
  final String updated;

  int get safeMin => clipMin < 1 ? 1 : clipMin;
  int get safeMax => clipMax < safeMin ? safeMin : clipMax;
  int get safeDefault => clipDefault.clamp(safeMin, safeMax);

  factory LyricOptions.fromJson(Object? raw) {
    if (raw is! Map) return fallback;
    final j = raw.cast<String, dynamic>();
    final quality = <LyricChoice>[];
    for (final item in (j['quality'] as List?) ?? const []) {
      final c = LyricChoice.fromJson(item);
      if (c.value.isNotEmpty) quality.add(c);
    }
    final fps = <int>[];
    for (final item in (j['fps'] as List?) ?? const []) {
      final n = item is num ? item.toInt() : int.tryParse(item.toString());
      if (n != null && n > 0) fps.add(n);
    }
    final clip = (j['clip'] as Map?)?.cast<String, dynamic>() ?? const {};
    int asInt(Object? v, int fb) =>
        v is num ? v.toInt() : int.tryParse('$v') ?? fb;
    final min = asInt(clip['min'], fallback.clipMin);
    final max = asInt(clip['max'], fallback.clipMax);
    return LyricOptions(
      quality: quality.isEmpty ? fallback.quality : quality,
      fps: fps.isEmpty ? fallback.fps : fps,
      clipMin: min,
      clipMax: max < min ? min : max,
      clipDefault: asInt(clip['default'], fallback.clipDefault),
      cinemaMax: asInt(clip['cinemaMax'], fallback.cinemaMax),
      outro: j['outro']?.toString() ?? fallback.outro,
      updated: j['updated']?.toString() ?? '',
    );
  }
}

/// Isi katalog sekali muat: engine + pilihan UI dari server.
class LyricCatalog {
  const LyricCatalog({
    required this.engines,
    this.options = LyricOptions.fallback,
    this.previews = '',
    this.raw = '',
  });

  final List<LyricEngine> engines;
  final LyricOptions options;

  /// Versi thumbnail dari server (mtime folder preview). Dipakai sebagai
  /// `?v=` supaya gambar baru tidak tertahan cache lama.
  final String previews;

  /// JSON asli, disimpan sebagai cache lokal supaya buka studio langsung
  /// terisi walau jaringan lambat.
  final String raw;
}

/// Client katalog Studio Lirik (`GET /api/catalog`).
///
/// Katalog menentukan engine yang tersedia (Lytune / Enrai 3D / Cepat),
/// variant, tema, dan efek. Thumbnail diambil dari
/// `previews/<engine>/<variant>.jpg`.
class LyricCatalogApi {
  const LyricCatalogApi({this.base = kLyricStyleApi, this.client});

  final String base;

  /// Boleh diisi client tiruan di test; default memakai [httpClient] global.
  final http.Client? client;

  String previewUrl(String engine, String variantId, {String? v}) {
    final path =
        '$base/previews/${Uri.encodeComponent(engine)}/${Uri.encodeComponent(variantId)}.jpg';
    return (v == null || v.isEmpty) ? path : '$path?v=$v';
  }

  /// Muat katalog + `options`. Pakai [LyricCatalog.parse] untuk cache lokal.
  Future<LyricCatalog> load() async {
    final uri = Uri.parse('$base/api/catalog');
    final http.Response res;
    try {
      res = await (client ?? httpClient)
          .get(uri)
          .timeout(const Duration(seconds: 30));
    } on TimeoutException {
      throw HttpError('Katalog timeout — coba lagi.');
    } on HttpError {
      rethrow;
    } catch (e) {
      throw HttpError(
        'Gagal memuat katalog: ${e.toString().split(':').last.trim()}',
      );
    }

    final body = utf8.decode(res.bodyBytes, allowMalformed: true);
    if (res.statusCode != 200) {
      throw HttpError(
        _errorOf(body) ?? 'Katalog gagal dimuat (${res.statusCode})',
        res.statusCode,
      );
    }
    return LyricCatalogApi.parse(body);
  }

  /// Parse JSON katalog (dari jaringan atau cache). Melempar [HttpError] kalau
  /// isinya tidak bisa dipakai — pemanggil boleh jatuh ke cache lama.
  static LyricCatalog parse(String body) {
    Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      throw HttpError('Katalog dari server bukan JSON yang valid');
    }
    if (decoded is! Map<String, dynamic>) {
      throw HttpError('Format katalog tidak dikenali');
    }
    final raw = decoded['engines'];
    if (raw is! List) throw HttpError('Katalog tidak memuat daftar engine');

    final engines = <LyricEngine>[];
    try {
      for (final item in raw) {
        if (item is Map) {
          engines.add(LyricEngine.fromJson(item.cast<String, dynamic>()));
        }
      }
    } catch (_) {
      throw HttpError('Katalog rusak: data engine tidak valid');
    }
    engines.removeWhere((e) => e.id.isEmpty);
    if (engines.isEmpty) throw HttpError('Katalog engine kosong');
    return LyricCatalog(
      engines: engines,
      options: LyricOptions.fromJson(decoded['options']),
      previews: decoded['previews']?.toString() ?? '',
      raw: body,
    );
  }

  /// Hanya daftar engine (API lama, dipakai test & kode lama).
  Future<List<LyricEngine>> catalog() async => (await load()).engines;

  static String? _errorOf(String body) {
    try {
      final json = jsonDecode(body);
      if (json is Map && json['error'] != null) return json['error'].toString();
    } catch (_) {}
    return null;
  }
}
