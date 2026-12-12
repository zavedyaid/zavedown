import '../models/media.dart';
import 'enrich.dart';
import 'platform.dart';
import 'providers/direct.dart';
import 'providers/facebook.dart';
import 'providers/fxtwitter.dart';
import 'providers/instagram.dart';
import 'providers/invidious.dart';
import 'providers/mediafire.dart';
import 'providers/pinterest.dart';
import 'providers/provider.dart';
import 'providers/reddit.dart';
import 'providers/dailymotion.dart';
import 'providers/scrape.dart';
import 'providers/snaptik.dart';
import 'providers/ssstik.dart';
import 'providers/terabox.dart';
import 'providers/tikwm.dart';
import 'providers/youtube.dart';

/// Resolves a link into downloadable media.
///
/// Nothing goes through `api.zavedya.id`: every provider calls the scraped
/// upstream it wraps straight from the phone (siputzx for
/// TikTok/IG/X/Facebook, the Invidious instance for YouTube, the platforms'
/// own endpoints for the rest). The first provider that answers wins, so one
/// source being down never leaves the user without a download.
///
/// After a resolver succeeds, [MediaEnricher] fills in the avatar and the top
/// comments when the source exposes them.
class DownloadEngine {
  DownloadEngine({
    String teraboxCookie = '',
    MediaEnricher enricher = const MediaEnricher(),
  })  : _enricher = enricher,
        _chain = [
          YoutubeProvider(),
          InvidiousProvider(),
          TikwmProvider(),
          // Instagram didahulukan: jalur mirror/crawler-nya cepat, sedangkan
          // ScrapeApi bisa menunggu puluhan detik sebelum menyerah.
          InstagramProvider(),
          ScrapeApiProvider(),
          FxTwitterProvider(),
          FacebookProvider(),
          PinterestProvider(),
          RedditProvider(),
          DailymotionProvider(),
          SnaptikProvider(),
          SsstikProvider(),
          TeraboxProvider(cookie: teraboxCookie),
          MediaFireProvider(),
          DirectMediaProvider(),
        ];

  final List<DownloadProvider> _chain;
  final MediaEnricher _enricher;

  /// Every platform has at least one provider in the chain, so any link is
  /// worth a try.
  static bool supportsKind(PlatformKind kind) => true;

  Future<MediaResult> resolve(String url) async {
    final kind = detectPlatform(url);
    final chain = _chain.where((p) => p.supports(kind)).toList();

    final errors = <String>[];
    for (final provider in chain) {
      try {
        final result = await provider.resolve(url);
        return await _enricher.enrich(result);
      } catch (e) {
        errors.add('${provider.name}: $e');
      }
    }
    throw ResolveError(errors.join('\n'));
  }
}
