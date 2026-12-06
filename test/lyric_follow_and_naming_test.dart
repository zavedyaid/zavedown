import 'package:flutter_test/flutter_test.dart';
import 'package:zavedown/services/lyric_style.dart';
import 'package:zavedown/services/lyric_sync.dart';

/// Preview lagu & penamaan hasil render:
/// - baris lirik yang tampil harus ikut posisi audio setelah digeser,
/// - nama file hasil render harus sama dengan judul video.
void main() {
  final lines = parseLyrics(
    '[00:25.01] He deals the cards as a meditation\n'
    '[00:30.69] And those he plays never suspect\n'
    '[00:35.51] He does not play for the money he wins',
  );

  test('lirik mengikuti posisi audio setelah digeser', () {
    expect(activeLyricLine(lines, 0)?.value, isNull);
    expect(
      activeLyricLine(lines, 25.01)?.value,
      'He deals the cards as a meditation',
    );
    expect(
      activeLyricLine(lines, 31)?.value,
      'And those he plays never suspect',
    );
    expect(
      activeLyricLine(lines, 60)?.value,
      'He does not play for the money he wins',
    );
  });

  test('geser sebelum baris pertama tidak menampilkan baris lain', () {
    expect(activeLyricLine(lines, 5), isNull);
    expect(activeLyricLine(const [], 30), isNull);
  });

  test('nama file sama dengan judul', () {
    expect(lyricFileName('Shape of My Heart'), 'Shape of My Heart.mp4');
    expect(lyricFileName('Sempurna'), 'Sempurna.mp4');
  });

  test('judul panjang dipotong 40 karakter, sama seperti judul di video', () {
    expect(
      lyricFileName('Sting - Shape of My Heart (Official Music Video)'),
      'Sting - Shape of My Heart (Official Musi.mp4',
    );
  });

  test('karakter terlarang dibuang, judul kosong jadi lirik.mp4', () {
    expect(lyricFileName('a/b:c?d'), 'a b c d.mp4');
    expect(lyricFileName('   '), 'lirik.mp4');
    expect(lyricFileName(''), 'lirik.mp4');
  });

  test('caption terjemahan diberi label jelas', () {
    const native = LyricCaption(lang: 'en', base: 'en', manual: false);
    const translated = LyricCaption(
      lang: 'en-nP7-2PuUl7o',
      base: 'en',
      manual: true,
      translated: true,
    );
    expect(native.label, 'en · otomatis');
    expect(translated.label, 'en · terjemahan');
    // Caption berbahasa beda dari bahasa asli juga ditandai terjemahan.
    const foreign = LyricCaption(lang: 'en', base: 'en', original: false);
    expect(foreign.label, 'en · terjemahan');
  });
}
