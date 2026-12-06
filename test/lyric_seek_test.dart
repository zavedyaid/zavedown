import 'package:flutter_test/flutter_test.dart';
import 'package:zavedown/screens/lyric_studio_screen.dart';

/// Preview lagu di Studio Lirik: tombol ±10 detik dan slider harus berhenti
/// tepat di 0 dan di durasi lagu, tidak pernah negatif atau lewat akhir.
void main() {
  test('skip +10 detik jalan di tengah lagu', () {
    expect(lyricSeekTarget(5, 10, 30), 15);
    expect(lyricSeekTarget(12.5, 10, 200), 22.5);
  });

  test('skip -10 detik tidak pernah negatif', () {
    expect(lyricSeekTarget(25, -10, 200), 15);
    expect(lyricSeekTarget(4, -10, 200), 0);
    expect(lyricSeekTarget(0, -10, 200), 0);
  });

  test('skip +10 detik berhenti di durasi lagu', () {
    expect(lyricSeekTarget(25, 10, 30), 30);
    expect(lyricSeekTarget(30, 10, 30), 30);
  });

  test('durasi belum diketahui: tidak di-clamp ke atas, tetap >= 0', () {
    expect(lyricSeekTarget(3, 10, 0), 13);
    expect(lyricSeekTarget(3, -10, 0), 0);
  });

  test('lewat total dikembalikan tepat di total, bukan dibulatkan turun', () {
    expect(lyricSeekTarget(59.6, 10, 60.4), 60.4);
  });
}
