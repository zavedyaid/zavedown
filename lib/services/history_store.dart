import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/media.dart';
import 'link_tools.dart';

/// One completed download, persisted so the gallery survives restarts.
class HistoryRecord {
  HistoryRecord({
    required this.title,
    required this.platform,
    required this.path,
    required this.ext,
    required this.bytes,
    required this.savedAt,
    this.thumbnail,
    this.sourceUrl,
    this.quality,
    this.author,
    this.caption,
    this.favorite = false,
  });

  final String title;
  final String platform;
  final String path;
  final String ext;
  final int bytes;
  final DateTime savedAt;
  final String? thumbnail;
  final String? sourceUrl;
  final String? quality;

  /// Nama pembuat postingan (kalau sumbernya menyediakan) — dipakai pencarian
  /// di galeri dan kartu detail.
  final String? author;

  /// Caption asli postingan, ikut disimpan sebagai metadata library.
  final String? caption;

  /// Bintang dari user; favorit selalu tampil di atas saat filter "Favorit".
  final bool favorite;

  HistoryRecord copyWith({
    bool? favorite,
    String? path,
    String? title,
  }) =>
      HistoryRecord(
        title: title ?? this.title,
        platform: platform,
        path: path ?? this.path,
        ext: ext,
        bytes: bytes,
        savedAt: savedAt,
        thumbnail: thumbnail,
        sourceUrl: sourceUrl,
        quality: quality,
        author: author,
        caption: caption,
        favorite: favorite ?? this.favorite,
      );

  String get fileName => path.split('/').last;
  bool get isAudio => ext == 'mp3' || ext == 'm4a';
  bool get isImage =>
      const ['jpg', 'jpeg', 'png', 'webp', 'gif'].contains(ext);
  bool get isVideo => !isAudio && !isImage;

  /// Satu string untuk kotak cari galeri: judul, author, caption, platform.
  String get haystack =>
      '$title ${author ?? ''} ${caption ?? ''} $platform'.toLowerCase();

  String get sizeLabel => formatBytes(bytes);

  Map<String, dynamic> toJson() => {
        'title': title,
        'platform': platform,
        'path': path,
        'ext': ext,
        'bytes': bytes,
        'savedAt': savedAt.toIso8601String(),
        if (thumbnail != null) 'thumbnail': thumbnail,
        if (sourceUrl != null) 'sourceUrl': sourceUrl,
        if (quality != null) 'quality': quality,
        if (author != null) 'author': author,
        if (caption != null) 'caption': caption,
        if (favorite) 'favorite': true,
      };

  factory HistoryRecord.fromJson(Map<String, dynamic> j) => HistoryRecord(
        title: j['title']?.toString() ?? 'Media',
        platform: j['platform']?.toString() ?? 'link',
        path: j['path']?.toString() ?? '',
        ext: j['ext']?.toString() ?? 'mp4',
        bytes: (j['bytes'] as num?)?.toInt() ?? 0,
        savedAt: DateTime.tryParse(j['savedAt']?.toString() ?? '') ?? DateTime.now(),
        thumbnail: j['thumbnail']?.toString(),
        sourceUrl: j['sourceUrl']?.toString(),
        quality: j['quality']?.toString(),
        author: j['author']?.toString(),
        caption: j['caption']?.toString(),
        favorite: j['favorite'] == true,
      );
}

/// Persists the download gallery in SharedPreferences and notifies listeners
/// so the gallery screen updates the moment a download finishes.
class HistoryStore extends ChangeNotifier {
  HistoryStore(this._prefs);

  final SharedPreferences _prefs;
  static const _key = 'download_history';
  static const _cap = 200;

  List<HistoryRecord> _records = [];
  bool _loaded = false;

  List<HistoryRecord> get records {
    _load();
    return List.unmodifiable(_records);
  }

  bool get isEmpty => records.isEmpty;

  void _load() {
    if (_loaded) return;
    _loaded = true;
    final raw = _prefs.getString(_key);
    if (raw == null) return;
    try {
      final list = jsonDecode(raw) as List;
      _records = list
          .whereType<Map>()
          .map((e) => HistoryRecord.fromJson(e.cast<String, dynamic>()))
          .toList();
    } catch (_) {
      _records = [];
    }
  }

  Future<void> add(HistoryRecord record) async {
    _load();
    _records.removeWhere((e) => e.path == record.path);
    _records.insert(0, record);
    if (_records.length > _cap) _records = _records.sublist(0, _cap);
    await _save();
    notifyListeners();
  }

  /// Perbarui path galeri setelah file dipindahkan oleh migrasi penyimpanan.
  Future<void> relocate(String from, String to) async {
    _load();
    final i = _records.indexWhere((e) => e.path == from);
    if (i < 0) return;
    _records[i] = _records[i].copyWith(path: to);
    await _save();
    notifyListeners();
  }

  Future<void> remove(String path) async {
    _load();
    _records.removeWhere((e) => e.path == path);
    await _save();
    notifyListeners();
  }

  /// Ganti nama file di disk dan di galeri. Folder tetap; ekstensi asli
  /// dipertahankan kalau [newName] tidak membawanya. Nama bentrok dibuat unik
  /// (`-2`, `-3`, …) supaya tidak menimpa file lain.
  Future<String?> rename(String path, String newName) async {
    _load();
    final i = _records.indexWhere((e) => e.path == path);
    if (i < 0) return null;
    final record = _records[i];
    final dot = path.lastIndexOf('.');
    final ext = dot > 0 ? path.substring(dot + 1) : record.ext;
    final base = newName.trim().isEmpty ? record.title : newName.trim();
    var candidate = safeFileName(base, ext: ext);
    final dir = File(path).parent.path;
    var target = '$dir/$candidate';
    var n = 1;
    while (target != path && File(target).existsSync()) {
      n++;
      candidate = numberedName(safeFileName(base, ext: ext), n);
      target = '$dir/$candidate';
    }
    try {
      if (await File(path).exists()) {
        final moved = await File(path).rename(target);
        target = moved.path;
      }
    } catch (_) {
      return null;
    }
    _records[i] = record.copyWith(
      path: target,
      title: base,
    );
    await _save();
    notifyListeners();
    return target;
  }

  /// Set bintang favorit secara eksplisit (dipakai restore backup & pilih
  /// banyak di galeri).
  Future<void> setFavorite(String path, bool value) async {
    _load();
    final i = _records.indexWhere((e) => e.path == path);
    if (i < 0 || _records[i].favorite == value) return;
    _records[i] = _records[i].copyWith(favorite: value);
    await _save();
    notifyListeners();
  }

  /// Bintang favorit. Disimpan per path supaya tetap ada walau app ditutup.
  Future<void> toggleFavorite(String path) async {
    _load();
    final i = _records.indexWhere((e) => e.path == path);
    if (i < 0) return;
    _records[i] = _records[i].copyWith(favorite: !_records[i].favorite);
    await _save();
    notifyListeners();
  }

  /// True kalau [url] sudah pernah diunduh — dipakai untuk mencegah unduhan
  /// dobel sebelum masuk antrian.
  bool hasSource(String? url) {
    if (url == null || url.isEmpty) return false;
    final clean = _norm(url);
    return records.any((r) => r.sourceUrl != null && _norm(r.sourceUrl!) == clean);
  }

  static String _norm(String url) {
    var u = url.trim().toLowerCase();
    final q = u.indexOf('?');
    if (q > 0) u = u.substring(0, q);
    if (u.endsWith('/')) u = u.substring(0, u.length - 1);
    return u;
  }

  /// Total byte semua file yang tercatat (yang masih ada di disk).
  (int files, int bytes) get totals {
    var files = 0;
    var bytes = 0;
    for (final r in records) {
      files++;
      bytes += r.bytes;
    }
    return (files, bytes);
  }

  Future<void> clear() async {
    _load();
    _records = [];
    await _save();
    notifyListeners();
  }

  Future<void> _save() =>
      _prefs.setString(_key, jsonEncode(_records.map((e) => e.toJson()).toList()));
}
