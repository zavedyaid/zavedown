/// One downloadable stream resolved from a platform.
class DownloadOption {
  DownloadOption({
    required this.label,
    required this.url,
    this.quality,
    this.format,
    this.watermark = false,
    this.size,
    this.headers,
    this.audioUrl,
    this.audioFormat,
  });

  final String label; // "HD · no watermark"
  final String url; // direct media URL
  final String? quality; // hd / sd / mp3 / ...
  final String? format; // MP4 / MP3 / JPG
  final bool watermark;
  final String? size;

  /// Extra request headers the CDN insists on (TeraBox wants a Referer + the
  /// account cookie, some Instagram/Facebook CDNs want a Referer).
  final Map<String, String>? headers;

  /// Audio track to mux into [url] before handing the file over — YouTube
  /// serves 720p+ as video-only, and a phone has no ffmpeg. The app downloads
  /// both streams and remuxes them with Android's MediaMuxer (no re-encode),
  /// so the saved MP4 has sound.
  final String? audioUrl;
  final String? audioFormat;

  bool get needsMux => audioUrl != null && audioUrl!.isNotEmpty;

  String get ext {
    if (format != null && format!.isNotEmpty) return format!.toLowerCase();
    final u = url.toLowerCase();
    if (u.contains('.mp3')) return 'mp3';
    if (u.contains('.m4a')) return 'm4a';
    if (u.contains('.jpg') || u.contains('.jpeg')) return 'jpg';
    if (u.contains('.png')) return 'png';
    if (u.contains('.webp')) return 'webp';
    return 'mp4';
  }

  bool get isAudio => ext == 'mp3' || ext == 'm4a';
  bool get isImage => ext == 'jpg' || ext == 'jpeg' || ext == 'png' || ext == 'webp';

  /// Ekstensi video yang benar-benar bisa diputar/di-preview. File lain
  /// (zip/apk/pdf dari MediaFire atau link file langsung) bukan video walau
  /// bukan audio/gambar.
  static const _videoExts = {
    'mp4', 'm4v', 'mov', 'webm', 'mkv', 'ts', '3gp', 'avi', 'flv', 'wmv',
  };
  bool get isVideo => _videoExts.contains(ext);
  bool get isFile => !isAudio && !isImage && !isVideo;
}

/// Engagement counters shown on the result card.
class MediaStats {
  const MediaStats({this.views, this.likes, this.comments, this.shares, this.saves});

  final int? views;
  final int? likes;
  final int? comments;
  final int? shares;
  final int? saves;

  bool get isEmpty =>
      (views ?? 0) == 0 &&
      (likes ?? 0) == 0 &&
      (comments ?? 0) == 0 &&
      (shares ?? 0) == 0 &&
      (saves ?? 0) == 0;
}

/// One comment on the post, with its author and avatar.
class MediaComment {
  const MediaComment({
    required this.text,
    required this.author,
    this.handle,
    this.avatar,
    this.likes = 0,
  });

  final String text;
  final String author;
  final String? handle;
  final String? avatar;
  final int likes;
}

/// The normalised result every provider returns, regardless of source site.
class MediaResult {
  MediaResult({
    required this.platform,
    required this.title,
    required this.downloads,
    this.author,
    this.authorHandle,
    this.authorAvatar,
    this.authorUrl,
    this.thumbnail,
    this.animatedThumbnail,
    this.slides = const [],
    this.musicTitle,
    this.musicUrl,
    this.stats,
    this.comments = const [],
    this.duration,
    this.sourceUrl,
    this.provider = '',
  });

  final String platform;
  final String title;
  final List<DownloadOption> downloads;
  final String? author;
  final String? authorHandle;
  final String? authorAvatar;
  final String? authorUrl;

  /// Still cover image.
  final String? thumbnail;

  /// Animated cover (gif / "dynamic cover") when the source offers one.
  final String? animatedThumbnail;

  /// Slideshow / photo-post images, in order — slideable in the preview.
  final List<String> slides;
  final String? musicTitle;
  final String? musicUrl;
  final MediaStats? stats;
  final List<MediaComment> comments;
  final int? duration;
  final String? sourceUrl;
  final String provider;

  bool get isSlideshow => slides.isNotEmpty;

  /// Used by the enricher, which fills in the avatar / comment list a provider
  /// could not supply, without touching the download links.
  MediaResult copyWith({
    String? author,
    String? authorHandle,
    String? authorAvatar,
    String? authorUrl,
    String? thumbnail,
    String? animatedThumbnail,
    List<String>? slides,
    String? musicTitle,
    String? musicUrl,
    MediaStats? stats,
    List<MediaComment>? comments,
    int? duration,
    List<DownloadOption>? downloads,
  }) =>
      MediaResult(
        platform: platform,
        title: title,
        downloads: downloads ?? this.downloads,
        author: author ?? this.author,
        authorHandle: authorHandle ?? this.authorHandle,
        authorAvatar: authorAvatar ?? this.authorAvatar,
        authorUrl: authorUrl ?? this.authorUrl,
        thumbnail: thumbnail ?? this.thumbnail,
        animatedThumbnail: animatedThumbnail ?? this.animatedThumbnail,
        slides: slides ?? this.slides,
        musicTitle: musicTitle ?? this.musicTitle,
        musicUrl: musicUrl ?? this.musicUrl,
        stats: stats ?? this.stats,
        comments: comments ?? this.comments,
        duration: duration ?? this.duration,
        sourceUrl: sourceUrl,
        provider: provider,
      );

  /// The stream used for the inline video preview, if any.
  DownloadOption? get previewVideo {
    for (final d in downloads) {
      if (d.isVideo) return d;
    }
    return null;
  }

  String get durationLabel {
    final s = duration ?? 0;
    if (s <= 0) return '';
    final h = s ~/ 3600;
    final m = (s % 3600) ~/ 60;
    final sec = s % 60;
    return h > 0
        ? '$h:${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}'
        : '$m:${sec.toString().padLeft(2, '0')}';
  }
}

/// Picks the stream a batch download should take automatically: the best clean
/// (non-watermark) video, else any clean stream, else whatever exists.
DownloadOption bestOption(MediaResult result) {
  final cleanVideo = result.downloads
      .where((d) => d.isVideo && !d.watermark)
      .toList();
  if (cleanVideo.isNotEmpty) return cleanVideo.first;
  final clean = result.downloads.where((d) => !d.watermark).toList();
  if (clean.isNotEmpty) return clean.first;
  return result.downloads.first;
}

/// 598737 -> "598.7K", 108400 -> "108.4K", 1200000 -> "1.2M".
String formatCount(int? n) {
  if (n == null) return '0';
  if (n < 1000) return '$n';
  if (n < 1000000) return '${_one(n / 1000)}K';
  return '${_one(n / 1000000)}M';
}

/// One decimal, but drop a trailing ".0" (2.0 -> "2").
String _one(double v) {
  final s = v.toStringAsFixed(1);
  return s.endsWith('.0') ? s.substring(0, s.length - 2) : s;
}

/// 3288875 -> "3.1 MB".
String formatBytes(int bytes) {
  if (bytes <= 0) return '?';
  const units = ['B', 'KB', 'MB', 'GB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value >= 100 || unit == 0 ? value.toStringAsFixed(0) : value.toStringAsFixed(1)} ${units[unit]}';
}
