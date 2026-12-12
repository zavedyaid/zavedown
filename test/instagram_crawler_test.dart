import 'package:flutter_test/flutter_test.dart';
import 'package:zavedown/services/providers/instagram.dart';

/// Potongan halaman post Instagram versi crawler: satu video + caption +
/// statistik. Cukup untuk memastikan parser tidak tertukar dengan post
/// "suggested" yang ikut ada di halaman.
const _videoPage = '''
<html><head>
<meta property="og:title" content="Sazporto AI on Instagram: &quot;Pecut CLAUDE&quot;" />
<meta property="og:description" content="1.370 likes, 11 comments - sazporto.ai on December 3, 2026" />
<meta property="og:image" content="https://cdn.example/cover.jpg" />
</head><body>
<script>window.__data = {"suggested":[{"caption":{"text":"post lain"}}],
"taken_at":1796322577,"like_count":1370,"comment_count":11,
"caption":{"pk":"1","text":"Pecut CLAUDE terus bikin animasi"},
"image_versions2":{"candidates":[{"url":"https:\\/\\/cdn.example\\/cover.jpg","width":720}]},
"video_versions":[{"type":101,"url":"https:\\/\\/cdn.example\\/video.mp4","width":720}]}</script>
</body></html>
''';

/// Halaman post foto tanpa video.
const _photoPage = '''
<html><head>
<meta property="og:title" content="User on Instagram: &quot;Foto lucu&quot;" />
<meta property="og:description" content="10 likes, 2 comments - user.name on December 3, 2026" />
<meta property="og:image" content="https://cdn.example/photo.jpg" />
</head><body>
<script>window.__data = {"taken_at":1796322577,"like_count":10,"comment_count":2,
"caption":{"pk":"1","text":"Foto lucu"},
"image_versions2":{"candidates":[
 {"url":"https:\\/\\/cdn.example\\/big.jpg","width":1080},
 {"url":"https:\\/\\/cdn.example\\/small.jpg","width":320}]}}</script>
</body></html>
''';

/// Halaman carousel: 2 slide, tiap slide punya banyak kandidat resolusi untuk
/// media yang SAMA, plus satu blok duplikat di akhir (seperti halaman asli).
const _carouselPage = '''
<html><head>
<meta property="og:title" content="User on Instagram: &quot;dua foto&quot;" />
<meta property="og:image" content="https://cdn.example/cover.jpg" />
</head><body>
<script>window.__data = {"taken_at":1796322577,"like_count":5,"comment_count":0,
"caption":{"pk":"1","text":"dua foto"},
"carousel_media":[
 {"image_versions2":{"candidates":[
  {"url":"https:\\/\\/cdn.example\\/111_a.jpg?stp=dst-jpg_e35_tt6"},
  {"url":"https:\\/\\/cdn.example\\/111_a.jpg?stp=dst-jpg_e35_p1080x1080_tt6"},
  {"url":"https:\\/\\/cdn.example\\/111_a.jpg?stp=c0.240.1440.1440a_dst-jpg_e35_s640x640_tt6"}]}},
 {"image_versions2":{"candidates":[
  {"url":"https:\\/\\/cdn.example\\/222_b.jpg?stp=dst-jpg_e35_tt6"},
  {"url":"https:\\/\\/cdn.example\\/222_b.jpg?stp=dst-jpg_e35_p720x720_tt6"}]}}
],
"image_versions2":{"candidates":[{"url":"https:\\/\\/cdn.example\\/111_a.jpg?stp=dst-jpg_e35_s640x640_tt6"}]}}</script>
</body></html>
''';

void main() {
  test('parseCrawler membaca video, caption, dan statistik', () {
    final media = InstagramProvider.parseCrawler(
        _videoPage, 'https://www.instagram.com/reel/abc/');
    expect(media, isNotNull);
    expect(media!.title, 'Pecut CLAUDE terus bikin animasi');
    expect(media.author, 'sazporto.ai');
    expect(media.authorHandle, '@sazporto.ai');
    expect(media.downloads.single.url, 'https://cdn.example/video.mp4');
    expect(media.downloads.single.isVideo, isTrue);
    expect(media.stats?.likes, 1370);
    expect(media.stats?.comments, 11);
    expect(media.slides, isEmpty);
    expect(media.thumbnail, 'https://cdn.example/cover.jpg');
  });

  test('parseCrawler memilih resolusi terbesar, bukan tiap kandidat', () {
    final media = InstagramProvider.parseCrawler(
        _photoPage, 'https://www.instagram.com/p/xyz/');
    expect(media, isNotNull);
    expect(media!.title, 'Foto lucu');
    expect(media.author, 'user.name');
    // big.jpg dan small.jpg adalah media yang sama di dua resolusi.
    expect(media.downloads.length, 1);
    expect(media.downloads.first.url, 'https://cdn.example/big.jpg');
    expect(media.downloads.first.isImage, isTrue);
    expect(media.slides.length, 1);
  });

  test('parseCrawler: carousel 2 slide jadi 2 media, bukan semua resolusi', () {
    final media = InstagramProvider.parseCrawler(
        _carouselPage, 'https://www.instagram.com/p/xyz/');
    expect(media, isNotNull);
    expect(media!.downloads.length, 2);
    expect(media.downloads[0].label, 'Foto 1');
    expect(media.downloads[1].label, 'Foto 2');
    // Versi asli (tanpa stp crop/pad) yang diambil.
    expect(media.downloads[0].url,
        'https://cdn.example/111_a.jpg?stp=dst-jpg_e35_tt6');
    expect(media.downloads[1].url,
        'https://cdn.example/222_b.jpg?stp=dst-jpg_e35_tt6');
    // Blok duplikat di akhir halaman tidak menambah slide.
    expect(media.slides.length, 2);
  });

  test('parseCrawler menolak halaman tanpa media', () {
    expect(InstagramProvider.parseCrawler('<html></html>', 'https://x/'),
        isNull);
  });
}
