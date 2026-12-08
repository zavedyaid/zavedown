import 'dart:io';

import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../core/ui.dart';
import '../services/history_store.dart';
import '../services/storage.dart';

/// "Kirim ke PC": HP menyalakan server HTTP kecil di Wi-Fi yang sama, PC
/// tinggal buka alamat yang tampil lalu unduh file dari folder ZaveDown.
/// Tanpa kabel, tanpa cloud, tanpa akun.
class SendToPcScreen extends StatefulWidget {
  const SendToPcScreen({super.key, required this.history});
  final HistoryStore history;

  @override
  State<SendToPcScreen> createState() => _SendToPcScreenState();
}

class _SendToPcScreenState extends State<SendToPcScreen> {
  HttpServer? _server;
  String? _url;
  String? _error;
  Directory? _dir;
  bool _busy = false;

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  Future<Directory?> _targetDir() async {
    // Akar Download/ZaveDown; isinya dipisah per jenis (image/video/audio/
    // files), jadi daftar file dibaca rekursif di [_files].
    final dir = await PublicStorage.saveRoot(prompt: false);
    if (!await dir.exists()) return null;
    return dir;
  }

  /// Path relatif terhadap folder akar, mis. `image/foto.jpg`.
  String _rel(File f) {
    final root = _dir?.path ?? '';
    if (root.isEmpty) return f.uri.pathSegments.last;
    final path = f.path;
    return path.startsWith('$root/') ? path.substring(root.length + 1) : f.uri.pathSegments.last;
  }

  Future<void> _start() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final dir = await _targetDir();
      if (dir == null) throw 'Belum ada folder unduhan / file.';
      final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      server.listen(_handle);
      final ip = await _lanIp();
      if (!mounted) {
        await server.close(force: true);
        return;
      }
      setState(() {
        _server = server;
        _dir = dir;
        _url = 'http://$ip:${server.port}/';
        _busy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _busy = false;
      });
    }
  }

  Future<void> _stop() async {
    final server = _server;
    _server = null;
    _url = null;
    if (server != null) {
      try {
        await server.close(force: true);
      } catch (_) {}
    }
    if (mounted) setState(() {});
  }

  Future<String> _lanIp() async {
    try {
      final list = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      for (final ni in list) {
        for (final a in ni.addresses) {
          if (a.address.startsWith('169.254')) continue;
          return a.address;
        }
      }
    } catch (_) {}
    return '127.0.0.1';
  }

  List<File> _files() {
    final dir = _dir;
    if (dir == null) return const [];
    try {
      final list = dir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => !f.path.endsWith('.part'))
          .toList();
      list.sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
      return list;
    } catch (_) {
      return const [];
    }
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      final path = req.uri.path;
      if (path == '/' || path.isEmpty) {
        final files = _files();
        final rows = StringBuffer();
        for (final f in files) {
          final rel = _rel(f);
          final size = _sizeOf(f);
          rows.writeln(
              '<li><a href="/f/${Uri.encodeComponent(rel)}">${_esc(rel)}</a>'
              '<span>${_size(size)}</span></li>');
        }
        final html = '''<!doctype html><html lang="id"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>ZaveDown · Kirim ke PC</title>
<style>
body{margin:0;background:#f6f4ef;color:#0d0d0d;font-family:ui-monospace,Menlo,monospace}
main{max-width:760px;margin:0 auto;padding:24px}
h1{font-family:Impact,'Arial Black',sans-serif;letter-spacing:1px;margin:0 0 4px}
p{font-size:12px;color:#5b5b60}
ul{list-style:none;padding:0;margin:16px 0 0}
li{display:flex;justify-content:space-between;gap:12px;padding:12px;margin-bottom:8px;
background:#fff;border:2px solid #111;box-shadow:4px 4px 0 #111}
li a{color:#0d0d0d;font-weight:700;text-decoration:none;word-break:break-all}
li span{color:#5b5b60;white-space:nowrap;font-size:12px}
.badge{display:inline-block;background:#f02719;color:#fff;padding:2px 8px;
font-size:10px;letter-spacing:1px}
</style></head><body><main>
<span class="badge">ZAVEDOWN</span>
<h1>KIRIM KE PC</h1>
<p>${files.length} file dari HP. Klik nama file untuk mengunduh.</p>
<ul>$rows</ul>
<p style="margin-top:20px">Jaringan sama (Wi-Fi), tanpa internet.</p>
</main></body></html>''';
        req.response
          ..headers.contentType = ContentType.html
          ..write(html);
        await req.response.close();
        return;
      }
      if (path.startsWith('/f/')) {
        final rel = Uri.decodeComponent(path.substring(3));
        if (_dir == null) {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        // Nama boleh berisi satu subfolder (`image/foto.jpg`), tapi tidak boleh
        // keluar dari folder akar: tanpa cek ini `/f/..%2F..%2Fdata%2F...`
        // bisa membaca file di luar Download/ZaveDown.
        final parts = rel.split('/');
        final ok = parts.isNotEmpty &&
            parts.every((p) =>
                p.isNotEmpty && p != '.' && p != '..' && !p.startsWith('.') && !p.contains('\\'));
        File? file;
        if (ok) {
          for (final f in _files()) {
            if (_rel(f) == rel) {
              file = f;
              break;
            }
          }
        }
        if (file == null || !file.existsSync()) {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        final stat = await file.stat();
        final safeName =
            parts.last.replaceAll(RegExp(r'["\\\r\n]'), '_');
        req.response.headers
          ..contentType = ContentType.binary
          ..contentLength = stat.size
          ..set('content-disposition', 'attachment; filename="$safeName"');
        await req.response.addStream(file.openRead());
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    } catch (_) {
      try {
        await req.response.close();
      } catch (_) {}
    }
  }

  /// File bisa terhapus antara listSync() dan pembacaan ukuran; jangan sampai
  /// layar crash hanya karena itu.
  static int _sizeOf(File f) {
    try {
      return f.lengthSync();
    } catch (_) {
      return 0;
    }
  }

  static String _size(int bytes) {
    if (bytes >= 1048576) return '${(bytes / 1048576).toStringAsFixed(1)} MB';
    return '${(bytes / 1024).toStringAsFixed(0)} KB';
  }

  static String _esc(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    final sub = dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg;
    final files = _files();
    return Scaffold(
      body: DotBackground(
        child: SafeArea(
          child: Column(
            children: [
              NeoHeader(
                title: 'Kirim ke PC',
                actions: [
                  IconSquare(icon: Icons.close, onTap: () => Navigator.of(context).pop()),
                ],
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 18, 16, 40),
                  children: [
                    NeoCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('SATU WI-FI, TANPA KABEL',
                              style: TextStyle(
                                  fontFamily: 'Anton',
                                  fontSize: 15,
                                  letterSpacing: 0.5,
                                  color: line)),
                          const SizedBox(height: 8),
                          Text(
                            'HP ini jadi server kecil. Buka alamat di bawah dari '
                            'browser PC / HP lain yang tersambung ke Wi-Fi yang '
                            'sama, lalu klik file untuk mengunduh.',
                            style: TextStyle(
                                fontFamily: 'DMMono',
                                fontSize: 10.5,
                                height: 1.55,
                                color: sub),
                          ),
                          const SizedBox(height: 12),
                          if (_url != null) ...[
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: ZavColors.accent.withValues(alpha: 0.08),
                                border: Border.all(color: ZavColors.accent, width: 2),
                              ),
                              child: SelectableText(_url!,
                                  style: TextStyle(
                                      fontFamily: 'DMMono',
                                      fontSize: 14,
                                      fontWeight: FontWeight.w500,
                                      color: line)),
                            ),
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                Expanded(
                                  child: NeoButton(
                                    label: 'Salin alamat',
                                    icon: Icons.copy,
                                    small: true,
                                    filled: true,
                                    expand: true,
                                    onTap: () => zavCopy(context, _url!),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: NeoButton(
                                    label: 'Stop',
                                    icon: Icons.stop,
                                    small: true,
                                    expand: true,
                                    onTap: _stop,
                                  ),
                                ),
                              ],
                            ),
                          ] else
                            NeoButton(
                              label: _busy ? 'Menyalakan…' : 'Nyalakan server',
                              icon: Icons.wifi_tethering,
                              filled: true,
                              expand: true,
                              busy: _busy,
                              onTap: _busy ? null : _start,
                            ),
                          if (_error != null) ...[
                            const SizedBox(height: 10),
                            Text(_error!,
                                style: const TextStyle(
                                    fontFamily: 'DMMono',
                                    fontSize: 10,
                                    height: 1.5,
                                    color: ZavColors.accent)),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    NeoCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('${files.length} FILE SIAP DIKIRIM',
                              style: TextStyle(
                                  fontFamily: 'DMMono',
                                  fontSize: 10,
                                  letterSpacing: 0.6,
                                  fontWeight: FontWeight.w500,
                                  color: sub)),
                          const SizedBox(height: 8),
                          if (files.isEmpty)
                            Text('Belum ada file di folder unduhan.',
                                style: TextStyle(
                                    fontFamily: 'DMMono', fontSize: 10.5, color: sub))
                          else
                            for (final f in files.take(12))
                              Padding(
                                padding: const EdgeInsets.symmetric(vertical: 3),
                                child: Row(
                                  children: [
                                    const Icon(Icons.insert_drive_file_outlined,
                                        size: 14, color: ZavColors.accent),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(f.uri.pathSegments.last,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                              fontFamily: 'DMMono',
                                              fontSize: 10.5,
                                              color: line)),
                                    ),
                                    Text(_size(_sizeOf(f)),
                                        style: TextStyle(
                                            fontFamily: 'DMMono',
                                            fontSize: 9.5,
                                            color: sub)),
                                  ],
                                ),
                              ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
