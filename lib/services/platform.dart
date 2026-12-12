enum PlatformKind {
  tiktok,
  terabox,
  instagram,
  twitter,
  youtube,
  facebook,
  reddit,
  dailymotion,
  pinterest,
  spotify,
  soundcloud,
  threads,
  mediafire,
  generic,
}

class PlatformInfo {
  const PlatformInfo(this.kind, this.label);
  final PlatformKind kind;
  final String label;
}

const _hostMap = <String, PlatformKind>{
  'tiktok.com': PlatformKind.tiktok,
  'douyin.com': PlatformKind.tiktok,
  'terabox.com': PlatformKind.terabox,
  'terabox.app': PlatformKind.terabox,
  'teraboxapp.com': PlatformKind.terabox,
  '1024terabox.com': PlatformKind.terabox,
  '1024tera.com': PlatformKind.terabox,
  'terasharelink.com': PlatformKind.terabox,
  '4funbox.com': PlatformKind.terabox,
  'mirrobox.com': PlatformKind.terabox,
  'nephobox.com': PlatformKind.terabox,
  'freeterabox.com': PlatformKind.terabox,
  'terafileshare.com': PlatformKind.terabox,
  'instagram.com': PlatformKind.instagram,
  'instagr.am': PlatformKind.instagram,
  'twitter.com': PlatformKind.twitter,
  'x.com': PlatformKind.twitter,
  't.co': PlatformKind.twitter,
  'youtube.com': PlatformKind.youtube,
  'youtu.be': PlatformKind.youtube,
  'facebook.com': PlatformKind.facebook,
  'fb.watch': PlatformKind.facebook,
  'reddit.com': PlatformKind.reddit,
  'redd.it': PlatformKind.reddit,
  'dailymotion.com': PlatformKind.dailymotion,
  'dai.ly': PlatformKind.dailymotion,
  'pinterest.com': PlatformKind.pinterest,
  'pin.it': PlatformKind.pinterest,
  'spotify.com': PlatformKind.spotify,
  'soundcloud.com': PlatformKind.soundcloud,
  'threads.net': PlatformKind.threads,
  'threads.com': PlatformKind.threads,
  'mediafire.com': PlatformKind.mediafire,
};

String? _host(String url) {
  try {
    final uri = Uri.parse(url.trim());
    if (uri.host.isEmpty) return null;
    return uri.host.toLowerCase();
  } catch (_) {
    return null;
  }
}

/// Best-effort host match — matches `example.com` and any sub-domain.
PlatformKind detectPlatform(String url) {
  final host = _host(url);
  if (host == null) return PlatformKind.generic;
  for (final entry in _hostMap.entries) {
    if (host == entry.key || host.endsWith('.${entry.key}')) return entry.value;
  }
  return PlatformKind.generic;
}

String platformLabel(PlatformKind kind) {
  switch (kind) {
    case PlatformKind.tiktok:
      return 'tiktok';
    case PlatformKind.terabox:
      return 'terabox';
    case PlatformKind.instagram:
      return 'instagram';
    case PlatformKind.twitter:
      return 'twitter / x';
    case PlatformKind.youtube:
      return 'youtube';
    case PlatformKind.facebook:
      return 'facebook';
    case PlatformKind.reddit:
      return 'reddit';
    case PlatformKind.dailymotion:
      return 'dailymotion';
    case PlatformKind.pinterest:
      return 'pinterest';
    case PlatformKind.spotify:
      return 'spotify';
    case PlatformKind.soundcloud:
      return 'soundcloud';
    case PlatformKind.threads:
      return 'threads';
    case PlatformKind.mediafire:
      return 'mediafire';
    case PlatformKind.generic:
      return 'link';
  }
}

bool looksLikeUrl(String value) {
  final v = value.trim();
  if (v.isEmpty) return false;
  final uri = Uri.tryParse(v);
  return uri != null && (uri.scheme == 'http' || uri.scheme == 'https') && uri.host.isNotEmpty;
}
