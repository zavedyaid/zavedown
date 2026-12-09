import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

/// Subfolder pemisah di dalam folder unduhan, supaya `Download/ZaveDown`
/// tidak menumpuk video, foto, dan audio dalam satu tempat.
///
/// `image` PNG/JPG/WEBP, `video` MP4/MKV/WEBM, `audio` MP3/M4A/OPUS, dan
/// `files` untuk sisanya (ZIP, APK, dokumen).
enum SaveKind {
  image('image'),
  video('video'),
  audio('audio'),
  files('files');

  const SaveKind(this.folder);

  /// Nama folder yang dipakai di disk.
  final String folder;

  static const _images = {
    'jpg', 'jpeg', 'png', 'webp', 'gif', 'bmp', 'heic', 'heif', 'avif',
  };
  static const _audio = {'mp3', 'm4a', 'aac', 'opus', 'ogg', 'oga', 'wav', 'flac'};
  static const _video = {'mp4', 'mkv', 'webm', 'mov', 'avi', 'm4v', '3gp'};

  /// Tebak folder dari ekstensi (boleh pakai titik di depan).
  static SaveKind ofExt(String ext) {
    final e = ext.toLowerCase().replaceAll('.', '');
    if (_images.contains(e)) return SaveKind.image;
    if (_audio.contains(e)) return SaveKind.audio;
    if (_video.contains(e)) return SaveKind.video;
    return SaveKind.files;
  }

  /// Tebak folder dari nama/path file.
  static SaveKind ofPath(String path) {
    final name = path.split('/').last;
    final dot = name.lastIndexOf('.');
    if (dot <= 0 || dot == name.length - 1) return SaveKind.files;
    return ofExt(name.substring(dot + 1));
  }
}


/// Satu pemindahan file oleh [PublicStorage.migrateRoot].
class LegacyMove {
  const LegacyMove({required this.from, required this.to});

  final String from;
  final String to;
}

/// Status izin simpan menurut Android.
class StoragePermission {
  const StoragePermission({
    required this.granted,
    required this.viaSettings,
    required this.sdk,
  });

  final bool granted;

  /// Android 11+ tidak punya dialog runtime — izin cuma bisa lewat Settings.
  final bool viaSettings;

  final int sdk;
}

/// Folder simpan publik: `/storage/emulated/0/Download/ZaveDown`.
///
/// Android 11+ butuh izin "akses semua file" (MANAGE_EXTERNAL_STORAGE); Android
/// 10 ke bawah cukup WRITE_EXTERNAL_STORAGE. Permintaannya dikerjakan di
/// MainActivity: kalau izin belum ada, layar Settings dibuka dan method ini
/// mengembalikan null — pemanggil jatuh ke folder app-private supaya unduhan
/// tidak pernah gagal total.
class PublicStorage {
  const PublicStorage._();

  static const _channel = MethodChannel('id.zavedya.zavedown/storage');

  /// True setelah Android membuka layar izin; UI bisa menampilkan petunjuk.
  static bool permissionAsked = false;

  /// Hasil cek terakhir (null = belum pernah dicek).
  static bool? _granted;

  static bool get granted => _granted ?? false;

  /// Cek izin tanpa memunculkan apa pun. Dipakai saat app baru dibuka.
  static Future<StoragePermission> status() async {
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>('storageStatus');
      final granted = res?['granted'] == true;
      _granted = granted;
      return StoragePermission(
        granted: granted,
        viaSettings: res?['viaSettings'] == true,
        sdk: (res?['sdk'] as num?)?.toInt() ?? 0,
      );
    } on MissingPluginException {
      // Test / desktop: tidak ada izin yang perlu diminta.
      return const StoragePermission(granted: true, viaSettings: false, sdk: 0);
    } catch (_) {
      return StoragePermission(granted: _granted ?? false, viaSettings: true, sdk: 0);
    }
  }

  /// Minta izin: dialog sistem di Android 6–10, layar Settings di Android 11+.
  /// Android 11+ tidak menunggu jawaban (user harus kembali sendiri), jadi
  /// pemanggil mengecek ulang lewat [status] saat app resume.
  static Future<StoragePermission> request() async {
    try {
      await _channel.invokeMethod('requestPermissions');
    } on MissingPluginException {
      // abaikan
    } catch (_) {
      // abaikan
    }
    return status();
  }

  /// [prompt] = boleh membuka layar izin kalau belum diizinkan. Unduhan
  /// memakai prompt hanya sekali (supaya tidak menusuk tiap file); tombol di
  /// Pengaturan selalu prompt.
  ///
  /// [kind] = nama subfolder jenis file (`image`/`video`/`audio`/`files`);
  /// native memilih folder publik sesuai jenis — image ke Pictures, video ke
  /// Movies, audio ke Music (folder yang dipindai Galeri), files ke Download.
  static Future<Directory?> downloadsDir({
    bool prompt = false,
    String? kind,
  }) async {
    try {
      final path = await _channel.invokeMethod<String>('downloadsDir', {
        'prompt': prompt,
        if (kind != null) 'kind': kind,
      });
      if (path == null || path.isEmpty) return null;
      final dir = Directory(path);
      if (!await dir.exists()) await dir.create(recursive: true);
      _granted = true;
      return dir;
    } on PlatformException catch (e) {
      if (e.code == 'permission') permissionAsked = true;
      _granted = false;
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Folder akar simpan: `Download/ZaveDown` (publik) atau
  /// `.../ZaveDown` di folder privat app kalau izin belum aktif.
  static Future<Directory> saveRoot({bool prompt = false}) async {
    final public = await downloadsDir(prompt: prompt);
    if (public != null) return public;
    return _privateRoot();
  }

  /// Folder akhir untuk satu jenis file: `Pictures/ZaveDown/image`,
  /// `Movies/ZaveDown/video`, `Music/ZaveDown/audio`, atau
  /// `Download/ZaveDown/files` — media ditaruh di folder yang dipindai
  /// Galeri, bukan di Download. Folder dibuat kalau belum ada.
  static Future<Directory> saveDir(SaveKind kind, {bool prompt = false}) async {
    final root =
        await downloadsDir(prompt: prompt, kind: kind.folder) ??
        await _privateRoot();
    final dir = Directory('${root.path}/${kind.folder}');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// Cadangan folder privat app (`Android/data/.../files/ZaveDown`).
  static Future<Directory> _privateRoot() async {
    Directory? dir;
    try {
      dir = await getExternalStorageDirectory();
    } catch (_) {
      dir = null;
    }
    dir ??= await getApplicationDocumentsDirectory();
    return Directory('${dir.path}/ZaveDown');
  }

  /// Pindahkan sekali jalan semua file yang masih nongol di akar [root]
  /// (hasil unduhan sebelum fitur subfolder) ke subfoldernya sesuai ekstensi
  /// (`image`, `video`, `audio`, `files`). Folder dan file tersembunyi tidak
  /// disentuh; nama bentrok diberi akhiran `-2`, `-3`, … Tanpa pembacaan
  /// Flutter/Android, jadi bisa diuji unit.
  static List<LegacyMove> migrateRoot(Directory root) {
    final moves = <LegacyMove>[];
    List<FileSystemEntity> entries;
    try {
      entries = root.listSync();
    } catch (_) {
      return moves;
    }
    for (final e in entries) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.last;
      if (name.startsWith('.')) continue;
      final kind = SaveKind.ofPath(name);
      final dir = Directory('${root.path}/${kind.folder}');
      try {
        if (!dir.existsSync()) dir.createSync(recursive: true);
        var target = '${dir.path}/$name';
        var n = 1;
        final dot = name.lastIndexOf('.');
        final stem = dot > 0 ? name.substring(0, dot) : name;
        final ext = dot > 0 ? name.substring(dot) : '';
        while (File(target).existsSync()) {
          n++;
          target = '${dir.path}/$stem-$n$ext';
        }
        final moved = e.renameSync(target);
        moves.add(LegacyMove(from: e.path, to: moved.path));
      } catch (_) {
        // Satu file yang gagal tidak menghentikan sisanya.
      }
    }
    return moves;
  }

  static Future<void> openSettings() async {
    try {
      await _channel.invokeMethod('openAllFilesSettings');
    } catch (_) {
      // platform tanpa Settings (test/desktop): tidak ada yang bisa dibuka
    }
  }

  /// Minta Android mengindeks sebuah file ke MediaStore (Galeri/Files).
  /// Wajib dipanggil setelah menulis file ke folder publik, kalau tidak
  /// Galeri tidak akan menampilkan file yang baru dibuat.
  static Future<void> scanMedia(String path) async {
    try {
      await _channel.invokeMethod('scanMedia', {'path': path});
    } catch (_) {
      // scan gagal bukan bencana: file tetap ada, tinggal muncul beda waktu.
    }
  }
}
