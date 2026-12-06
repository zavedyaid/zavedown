import 'package:flutter/services.dart';

/// One picked video: a real file in the app cache, ready to be streamed to the
/// render service.
class PickedVideo {
  const PickedVideo({required this.path, required this.name, required this.size});

  final String path;
  final String name;
  final int size;
}

/// Native video picker (ACTION_GET_CONTENT via a method channel).
///
/// `file_picker` could not be used: its Android plugin still compiles against
/// API 34 while flutter_plugin_android_lifecycle requires 36, so a Gradle 9 /
/// AGP 9 build refuses it. This channel needs no dependency and no permission:
/// the system picker hands back a content:// URI which MainActivity copies into
/// the app cache, so the upload can stream a normal file path.
class VideoPicker {
  const VideoPicker();

  static const _channel = MethodChannel('id.zavedya.zavedown/picker');

  /// Returns null when the user backs out of the picker.
  Future<PickedVideo?> pick() async {
    final result = await _channel.invokeMapMethod<String, dynamic>('pickVideo');
    if (result == null) return null;
    final path = result['path']?.toString();
    if (path == null || path.isEmpty) return null;
    return PickedVideo(
      path: path,
      name: result['name']?.toString() ?? 'video.mp4',
      size: (result['size'] as num?)?.toInt() ?? 0,
    );
  }

  /// Audio dari penyimpanan (mp3/m4a/wav/flac) untuk Studio Lirik.
  Future<PickedVideo?> pickAudio() async {
    final result = await _channel.invokeMapMethod<String, dynamic>('pickAudio');
    if (result == null) return null;
    final path = result['path']?.toString();
    if (path == null || path.isEmpty) return null;
    return PickedVideo(
      path: path,
      name: result['name']?.toString() ?? 'audio.mp3',
      size: (result['size'] as num?)?.toInt() ?? 0,
    );
  }

  /// Foto dari galeri (dipakai poster Auralys & HD foto).
  Future<PickedVideo?> pickImage() async {
    final result = await _channel.invokeMapMethod<String, dynamic>('pickImage');
    if (result == null) return null;
    final path = result['path']?.toString();
    if (path == null || path.isEmpty) return null;
    return PickedVideo(
      path: path,
      name: result['name']?.toString() ?? 'image.jpg',
      size: (result['size'] as num?)?.toInt() ?? 0,
    );
  }

  /// Potong orang dari foto (PNG transparan) — null kalau tidak ada orang.
  Future<String?> cutout(String path) async {
    try {
      return await _channel.invokeMethod<String>('cutout', {'path': path});
    } catch (_) {
      return null;
    }
  }
}
