import 'package:flutter_test/flutter_test.dart';
import 'package:zavedown/services/lyric_sync.dart';

void main() {
  test('LRC bertimestamp dipakai apa adanya dan diurutkan', () {
    const lrc = '''
[00:12.34] Baris kedua
[00:02.00] Baris pertama
[00:20.5] Baris ketiga
''';
    final out = parseLyrics(lrc);
    expect(out.length, 3);
    expect(out[0].key, 2.0);
    expect(out[0].value, 'Baris pertama');
    expect(out[1].key, closeTo(12.34, 0.001));
    expect(out[2].key, closeTo(20.5, 0.001));
  });

  test('timestamp tanpa teks diabaikan, teks polos dibagi rata', () {
    expect(parseLyrics('[00:01.00]\n[ar:Artis]').isEmpty, isTrue);

    const plain = 'satu\ndua\ntiga\nempat';
    final out = parseLyrics(plain, duration: 8);
    expect(out.length, 4);
    expect(out[0].key, 0.0);
    expect(out[1].key, 2.0);
    expect(out[3].key, 6.0);
  });

  test('tanpa durasi, teks polos memakai 3,5 detik per baris', () {
    final out = parseLyrics('a\nb');
    expect(out[1].key, 3.5);
  });

  test('timestamp kembar di-dedupe, teks terakhir menang', () {
    final out = parseLyrics('[00:05.00] asli\n[00:05.00] terjemahan');
    expect(out.length, 1);
    expect(out.single.value, 'terjemahan');
  });

  test('durasi video menambahkan ekor dan minimum', () {
    expect(lyricDuration(const []), 8);
    final lines = parseLyrics('[00:02.00] a\n[00:06.00] b');
    expect(lyricDuration(lines, tail: 4), 10);
  });

  test('baris terlalu rapat dibuang', () {
    final lines = [
      const MapEntry(0.0, 'a'),
      const MapEntry(0.1, 'b'),
      const MapEntry(1.0, 'c'),
    ];
    final out = smoothLines(lines);
    expect(out.map((e) => e.value).toList(), ['a', 'c']);
  });
}
