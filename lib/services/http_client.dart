import 'dart:convert';

import 'package:http/http.dart' as http;

/// A realistic mobile-browser UA. Most downloader sites reject default
/// client UAs.
const kBrowserUA =
    'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36';

const kAppUA = 'ZaveDown/1.0 (Android)';

/// Scraped upstream APIs the app resolves links through directly — the same
/// resolvers the Zavedya server calls, but hit from the phone (no key, no
/// `api.zavedya.id` in the middle).
///
/// `kScrapeApiBase` serves `/api/d/{tiktok,sssinstagram,twitter,facebook}`;
/// `kInvidiousBase` is the Invidious instance used as the YouTube fallback.
const kScrapeApiBase = 'https://api.siputzx.my.id';
const kInvidiousBase = 'https://yt.chocolatemoo53.com';

/// Status HD: render service milik ZaveDown sendiri (server/statushd.js di
/// zavedown.zavedya.id) dan nomor WhatsApp bot yang mengirim hasilnya balik.
/// Keduanya bisa ditimpa lewat --dart-define.
const kStatusHdApi = String.fromEnvironment(
  'STATUS_HD_API',
  defaultValue: 'https://zavedown.zavedya.id/statushd',
);
const kStatusHdBot = String.fromEnvironment(
  'STATUS_HD_BOT',
  defaultValue: '84899084251',
);

/// Studio Lirik: katalog style + render video lirik (server/lyricstyle.js).
const kLyricStyleApi = String.fromEnvironment(
  'LYRIC_STYLE_API',
  defaultValue: 'https://zavedown.zavedya.id/lyricstyle',
);

/// Render Preset AM: katalog preset gaya Alight Motion (server/ampreset.js).
const kAmPresetApi = String.fromEnvironment(
  'AM_PRESET_API',
  defaultValue: 'https://zavedown.zavedya.id/ampreset',
);

/// Situs + mirror ZaveDown (server/ di port 3500). Dipakai untuk cek update dan
/// cadangan pencarian: halaman redux Pinterest (~1,4 MB) dipangkas di server
/// jadi JSON kecil, karena di jaringan seluler request 1,4 MB sering timeout
/// (dan sebagian jaringan memblokir pinterest.com sama sekali).
const kZavedownWeb = String.fromEnvironment(
  'ZAVEDOWN_WEB',
  defaultValue: 'https://zavedown.zavedya.id',
);

class HttpError implements Exception {
  HttpError(this.message, [this.status]);
  final String message;
  final int? status;
  @override
  String toString() => message;
}

final http.Client httpClient = http.Client();

Map<String, String> browserHeaders({Map<String, String>? extra, String? referer}) => {
      'User-Agent': kBrowserUA,
      'Accept': 'text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8',
      'Accept-Language': 'en-US,en;q=0.9,id;q=0.8',
      if (referer != null) 'Referer': referer,
      ...?extra,
    };

/// Header untuk memuat thumbnail/gambar remote (`Image.network`).
///
/// Tanpa ini Flutter mengirim UA `Dart/3.x (dart:io)` dan hampir tanpa header
/// lain; beberapa CDN gambar menolaknya (403 / halaman error), dan thumbnail
/// Pinterest butuh `Referer` pinterest.com. Akibatnya kartu hasil pencarian
/// jadi kotak abu-abu walau datanya ada.
Map<String, String> imageHeaders({String? referer}) => {
      'User-Agent': kBrowserUA,
      'Accept': 'image/avif,image/webp,image/apng,image/*,*/*;q=0.8',
      'Accept-Language': 'en-US,en;q=0.9,id;q=0.8',
      if (referer != null) 'Referer': referer,
    };

Future<http.Response> getUrl(
  String url, {
  Map<String, String>? headers,
  Duration timeout = const Duration(seconds: 25),
}) async {
  try {
    final res = await httpClient
        .get(Uri.parse(url), headers: headers ?? browserHeaders())
        .timeout(timeout);
    return res;
  } on Exception catch (e) {
    throw HttpError('Gagal konek: ${e.toString().split(':').last.trim()}');
  }
}

Future<http.Response> postForm(
  String url,
  Map<String, String> body, {
  Map<String, String>? headers,
  Duration timeout = const Duration(seconds: 25),
}) async {
  try {
    return await httpClient
        .post(Uri.parse(url),
            headers: headers ??
                browserHeaders(extra: {
                  'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8',
                }),
            body: body)
        .timeout(timeout);
  } on Exception catch (e) {
    throw HttpError('Gagal konek: ${e.toString().split(':').last.trim()}');
  }
}

/// POST with a raw string body (e.g. `{}` with a JSON content-type). The
/// `http` package refuses a Map body under an `application/json` header.
Future<http.Response> postRaw(
  String url, {
  String body = '',
  Map<String, String>? headers,
  Duration timeout = const Duration(seconds: 25),
}) async {
  try {
    return await httpClient
        .post(Uri.parse(url), headers: headers ?? browserHeaders(), body: body)
        .timeout(timeout);
  } on Exception catch (e) {
    throw HttpError('Gagal konek: ${e.toString().split(':').last.trim()}');
  }
}

Future<Map<String, dynamic>> getJson(
  String url, {
  Map<String, String>? headers,
  Duration timeout = const Duration(seconds: 25),
}) async {
  final res = await getUrl(url, headers: headers, timeout: timeout);
  if (res.statusCode < 200 || res.statusCode >= 300) {
    throw HttpError('Server balas ${res.statusCode}', res.statusCode);
  }
  try {
    return jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
  } catch (_) {
    throw HttpError('Balasan bukan JSON yang valid');
  }
}
