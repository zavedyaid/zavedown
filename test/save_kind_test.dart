import 'package:flutter_test/flutter_test.dart';
import 'package:zavedown/services/storage.dart';

/// Hasil unduhan dipisah per jenis ke subfolder `image`, `video`, `audio`, dan
/// `files` di dalam Download/ZaveDown. Pemetaan ekstensi -> folder harus stabil
/// karena dipakai di semua jalur simpan (unduhan, render, poster, slideshow).
void main() {
  test('ekstensi gambar masuk folder image', () {
    for (final ext in ['jpg', 'jpeg', 'JPG', 'png', 'webp', 'gif']) {
      expect(SaveKind.ofExt(ext), SaveKind.image, reason: ext);
    }
  });

  test('ekstensi audio masuk folder audio', () {
    for (final ext in ['mp3', 'm4a', 'aac', 'opus', 'wav', 'flac']) {
      expect(SaveKind.ofExt(ext), SaveKind.audio, reason: ext);
    }
  });

  test('ekstensi video masuk folder video', () {
    for (final ext in ['mp4', 'mkv', 'webm', 'mov', 'm4v']) {
      expect(SaveKind.ofExt(ext), SaveKind.video, reason: ext);
    }
  });

  test('sisanya (zip/apk/pdf) masuk folder files', () {
    for (final ext in ['zip', 'apk', 'pdf', 'srt', '']) {
      expect(SaveKind.ofExt(ext), SaveKind.files, reason: ext);
    }
  });

  test('ofPath membaca ekstensi dari nama file', () {
    expect(SaveKind.ofPath('pinterest-kucing-2.jpg'), SaveKind.image);
    expect(SaveKind.ofPath('hd-1700000000000.mp4'), SaveKind.video);
    expect(SaveKind.ofPath('/storage/emulated/0/Download/ZaveDown/video/a.mp4'),
        SaveKind.video);
    expect(SaveKind.ofPath('lagu.mp3'), SaveKind.audio);
    expect(SaveKind.ofPath('foto-slides.zip'), SaveKind.files);
    // Nama tanpa ekstensi jangan dianggap file gambar.
    expect(SaveKind.ofPath('catatan'), SaveKind.files);
    expect(SaveKind.ofPath('nama.berakhir.titik.'), SaveKind.files);
  });

  test('nama folder di disk sesuai yang dipilih', () {
    expect(SaveKind.image.folder, 'image');
    expect(SaveKind.video.folder, 'video');
    expect(SaveKind.audio.folder, 'audio');
    expect(SaveKind.files.folder, 'files');
  });
}
