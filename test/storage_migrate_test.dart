import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zavedown/services/storage.dart';

/// Unduhan lama masih menumpuk di akar `Download/ZaveDown`. Migrasi harus
/// memindahkannya ke subfolder jenis tanpa menyentuh folder, file tersembunyi,
/// atau nama yang sudah terpakai di tujuan.
void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('zavedown-migrate-');
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  File make(String rel, [String body = 'x']) {
    final f = File('${tmp.path}/$rel');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(body);
    return f;
  }

  test('file akar pindah ke subfolder sesuai ekstensi', () {
    make('foto.jpg');
    make('klip.mp4');
    make('lagu.mp3');
    make('arsip.zip');

    final moves = PublicStorage.migrateRoot(tmp);
    expect(moves.length, 4);

    expect(File('${tmp.path}/image/foto.jpg').existsSync(), isTrue);
    expect(File('${tmp.path}/video/klip.mp4').existsSync(), isTrue);
    expect(File('${tmp.path}/audio/lagu.mp3').existsSync(), isTrue);
    expect(File('${tmp.path}/files/arsip.zip').existsSync(), isTrue);
    expect(File('${tmp.path}/foto.jpg').existsSync(), isFalse);

    final byName = {for (final m in moves) m.from.split('/').last: m.to};
    expect(byName['foto.jpg'], '${tmp.path}/image/foto.jpg');
  });

  test('nama yang sudah ada di tujuan diberi akhiran -2', () {
    make('image/foto.jpg', 'lama');
    make('foto.jpg', 'baru');

    final moves = PublicStorage.migrateRoot(tmp);
    expect(moves.single.to, '${tmp.path}/image/foto-2.jpg');
    expect(File('${tmp.path}/image/foto.jpg').readAsStringSync(), 'lama');
    expect(File('${tmp.path}/image/foto-2.jpg').readAsStringSync(), 'baru');
  });

  test('tanpa ekstensi masuk files apa adanya', () {
    make('catatan');
    final moves = PublicStorage.migrateRoot(tmp);
    expect(moves.single.to, '${tmp.path}/files/catatan');
  });

  test('folder dan file tersembunyi tidak disentuh', () {
    make('image/foto.jpg');
    make('.nomedia');
    Directory('${tmp.path}/lain').createSync();

    final moves = PublicStorage.migrateRoot(tmp);
    expect(moves, isEmpty);
    expect(File('${tmp.path}/image/foto.jpg').existsSync(), isTrue);
    expect(File('${tmp.path}/.nomedia').existsSync(), isTrue);
    expect(Directory('${tmp.path}/lain').existsSync(), isTrue);
  });

  test('akar yang tidak ada menghasilkan daftar kosong', () {
    final missing = Directory('${tmp.path}/tidak-ada');
    expect(PublicStorage.migrateRoot(missing), isEmpty);
  });

  group('migrateLegacyRoots', () {
    Directory legacy(String name) => Directory('${tmp.path}/$name/ZaveDown');

    File makeIn(Directory dir, String rel, [String body = 'x']) {
      final f = File('${dir.path}/$rel');
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(body);
      return f;
    }

    test('media lama pindah ke Download/ZaveDown per jenis, folder lama hilang',
        () {
      final downloadRoot = Directory('${tmp.path}/Download/ZaveDown')
        ..createSync(recursive: true);
      final pictures = legacy('Pictures');
      final movies = legacy('Movies');
      final music = legacy('Music');
      makeIn(movies, 'video/klip.mp4');
      makeIn(pictures, 'image/foto.jpg');
      makeIn(pictures, 'foto-lain.png');
      makeIn(music, 'audio/lagu.mp3');

      final moves = PublicStorage.migrateLegacyRoots(downloadRoot, [
        pictures,
        movies,
        music,
      ]);
      expect(moves.length, 4);
      expect(File('${downloadRoot.path}/video/klip.mp4').existsSync(), isTrue);
      expect(File('${downloadRoot.path}/image/foto.jpg').existsSync(), isTrue);
      expect(File('${downloadRoot.path}/image/foto-lain.png').existsSync(), isTrue);
      expect(File('${downloadRoot.path}/audio/lagu.mp3').existsSync(), isTrue);
      expect(movies.existsSync(), isFalse);
      expect(pictures.existsSync(), isFalse);
      expect(music.existsSync(), isFalse);
    });

    test('nama bentrok tidak menimpa file di tujuan', () {
      final downloadRoot = Directory('${tmp.path}/Download/ZaveDown')
        ..createSync(recursive: true);
      makeIn(Directory('${downloadRoot.path}/video'), 'klip.mp4', 'baru');
      final movies = legacy('Movies');
      makeIn(movies, 'video/klip.mp4', 'lama');

      final moves =
          PublicStorage.migrateLegacyRoots(downloadRoot, [movies]);
      expect(moves.single.to, '${downloadRoot.path}/video/klip-2.mp4');
      expect(File('${downloadRoot.path}/video/klip.mp4').readAsStringSync(), 'baru');
      expect(File('${downloadRoot.path}/video/klip-2.mp4').readAsStringSync(), 'lama');
    });

    test('file tersembunyi dibiarkan dan folder lama tidak dihapus', () {
      final downloadRoot = Directory('${tmp.path}/Download/ZaveDown')
        ..createSync(recursive: true);
      final movies = legacy('Movies');
      makeIn(movies, '.nomedia');

      final moves = PublicStorage.migrateLegacyRoots(downloadRoot, [movies]);
      expect(moves, isEmpty);
      expect(File('${movies.path}/.nomedia').existsSync(), isTrue);
    });

    test('folder lama yang tidak ada dilewati', () {
      final downloadRoot = Directory('${tmp.path}/Download/ZaveDown')
        ..createSync(recursive: true);
      final moves = PublicStorage.migrateLegacyRoots(downloadRoot, [
        Directory('${tmp.path}/Movies/ZaveDown'),
      ]);
      expect(moves, isEmpty);
    });
  });
}
