import 'dart:math' as math;

/// Pure helpers behind the "Perkakas" screen and the input field badges:
/// pulling links out of arbitrary text, stripping tracking parameters,
/// guessing the platform, and estimating/normalising file names and sizes.
/// Everything here is network-free so it can be unit-tested.

/// Sites ZaveDown can resolve. Longest suffixes first so `youtu.be` does not
/// get swallowed by a shorter match.
const _hosts = <String, String>{
  'youtube.com': 'YouTube',
  'youtu.be': 'YouTube',
  'music.youtube.com': 'YouTube',
  'tiktok.com': 'TikTok',
  'vt.tiktok.com': 'TikTok',
  'vm.tiktok.com': 'TikTok',
  'instagram.com': 'Instagram',
  'instagr.am': 'Instagram',
  'facebook.com': 'Facebook',
  'fb.watch': 'Facebook',
  'fb.com': 'Facebook',
  'twitter.com': 'X',
  'x.com': 'X',
  't.co': 'X',
  'pinterest.com': 'Pinterest',
  'pin.it': 'Pinterest',
  'terabox.com': 'TeraBox',
  '1024tera.com': 'TeraBox',
  'terabox.app': 'TeraBox',
  'mediafire.com': 'MediaFire',
  'reddit.com': 'Reddit',
  'redd.it': 'Reddit',
  'dailymotion.com': 'Dailymotion',
  'dai.ly': 'Dailymotion',
  'douyin.com': 'Douyin',
  'threads.net': 'Threads',
  'vk.com': 'VK',
  'vimeo.com': 'Vimeo',
  'soundcloud.com': 'SoundCloud',
  'snapchat.com': 'Snapchat',
  'likee.video': 'Likee',
  'kwai.com': 'Kwai',
  'bilibili.com': 'Bilibili',
  'tumblr.com': 'Tumblr',
};

/// Query parameters that only carry tracking/attribution noise. `si` on
/// youtu.be and `igsh`/`igshid` on Instagram are share tags; `v`, `id`, `p`
/// and `story_fbid` identify the post and are never removed.
const _trackingParams = <String>{
  'fbclid',
  'gclid',
  'igsh',
  'igshid',
  'ig_mid',
  'si',
  'feature',
  'ref',
  'ref_src',
  'ref_url',
  'referrer',
  'share_id',
  'share_source',
  'share_medium',
  'share_platform',
  'is_from_webapp',
  'sender_device',
  'web_id',
  'utm_source',
  'utm_medium',
  'utm_campaign',
  'utm_term',
  'utm_content',
  'utm_id',
  'trk',
  'tracking_id',
  'spm',
  'scm',
  'mkt_tok',
  '_r',
  '_t',
};

final _urlPattern = RegExp(r'https?://[^\s<>"`]+', caseSensitive: false);

/// Every http(s) link in [text], in order, with trailing punctuation removed
/// and duplicates collapsed. Used by "Tempel semua" and the link extractor.
List<String> extractUrls(String text) {
  final seen = <String>{};
  final out = <String>[];
  for (final match in _urlPattern.allMatches(text)) {
    var url = match.group(0)!;
    url = _trimUrl(url);
    if (url.length < 8) continue;
    if (seen.add(url)) out.add(url);
  }
  return out;
}

String _trimUrl(String url) {
  var s = url.trim();
  // Punctuation that usually follows a pasted link in chat/captions.
  while (s.isNotEmpty && '.,;:!?)]}\'"'.contains(s[s.length - 1])) {
    s = s.substring(0, s.length - 1);
  }
  while (s.isNotEmpty && '([{\'"'.contains(s[0])) {
    s = s.substring(1);
  }
  return s;
}

/// Strips tracking parameters and the fragment. Returns the input unchanged
/// (trimmed) when it cannot be parsed, so the UI never loses the user's link.
String cleanUrl(String url) {
  final raw = _trimUrl(url);
  final uri = Uri.tryParse(raw);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return raw;
  final kept = <String, String>{};
  uri.queryParameters.forEach((key, value) {
    if (_trackingParams.contains(key.toLowerCase())) return;
    if (key.toLowerCase().startsWith('utm_')) return;
    kept[key] = value;
  });
  var cleaned = Uri(
    scheme: uri.scheme,
    userInfo: uri.userInfo.isEmpty ? null : uri.userInfo,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: uri.path,
    queryParameters: kept.isEmpty ? null : kept,
  ).toString();
  // Uri() re-encodes some paths; keep it readable for the common case.
  if (cleaned.endsWith('?')) cleaned = cleaned.substring(0, cleaned.length - 1);
  return cleaned;
}

/// Friendly platform name for a link, or 'Lainnya'.
String platformOf(String url) {
  final host = hostOf(url);
  if (host.isEmpty) return 'Lainnya';
  for (final entry in _hosts.entries) {
    if (host == entry.key || host.endsWith('.${entry.key}')) return entry.value;
  }
  return 'Lainnya';
}

/// Host without `www.` — the chip label for quick links.
String hostOf(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return '';
  return uri.host.toLowerCase().replaceFirst(RegExp(r'^www\.'), '');
}

/// True when [platformOf] knows a provider for this link.
bool looksSupported(String url) => platformOf(url) != 'Lainnya';

/// "12.3 MB" / "1,5 GB" -> bytes. Returns null for '?', '' or garbage.
int? parseSizeLabel(String? label) {
  if (label == null) return null;
  final text = label.trim().replaceAll(',', '.').toUpperCase();
  final match = RegExp(r'^([0-9]+(?:\.[0-9]+)?)\s*(B|KB|MB|GB|TB)$').firstMatch(text);
  if (match == null) return null;
  final value = double.tryParse(match.group(1)!);
  if (value == null) return null;
  const power = {'B': 0, 'KB': 1, 'MB': 2, 'GB': 3, 'TB': 4};
  final unit = power[match.group(2)]!;
  return (value * math.pow(1024, unit)).round();
}

/// Human-readable byte count for the tools screen (same shape as
/// `formatBytes` in models/media.dart).
String humanBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final digits = value >= 100 || unit == 0 ? 0 : 1;
  return '${value.toStringAsFixed(digits)} ${units[unit]}';
}

/// Rough download size: [seconds] of video at [kbps] kilobits per second.
int estimateBytes(int seconds, int kbps) {
  if (seconds <= 0 || kbps <= 0) return 0;
  return seconds * kbps * 125; // bits -> bytes
}

/// "1:23" or "01:02:03" or "83" -> seconds (0 when unparseable).
int parseDuration(String text) {
  final parts = text.trim().split(':');
  if (parts.isEmpty || parts.length > 3) return 0;
  var total = 0;
  for (final part in parts) {
    final n = int.tryParse(part.trim());
    if (n == null || n < 0) return 0;
    total = total * 60 + n;
  }
  return total;
}

/// A filename a phone will actually accept: no path separators, no reserved
/// characters, bounded length, one extension. Mirrors the sanitiser the
/// downloader applies, exposed so the tools screen can preview it.
String safeFileName(String title, {String ext = 'mp4'}) {
  var base = title
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim()
      // Leading/trailing dots make hidden or truncated names on some file
      // managers; strip them.
      .replaceAll(RegExp(r'^\.+|\.+$'), '')
      .trim();
  if (base.isEmpty) base = 'zavedown';
  final suffix = ext.replaceAll('.', '').trim();
  if (base.length > 120) base = base.substring(0, 120).trim();
  return suffix.isEmpty ? base : '$base.$suffix';
}

/// `a.mp4`, `a-2.mp4`, `a-3.mp4` … — what the downloader uses so a second
/// download never overwrites the first.
String numberedName(String fileName, int index) {
  if (index <= 1) return fileName;
  final dot = fileName.lastIndexOf('.');
  if (dot <= 0) return '$fileName-$index';
  return '${fileName.substring(0, dot)}-$index${fileName.substring(dot)}';
}
