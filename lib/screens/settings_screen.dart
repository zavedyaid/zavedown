import 'dart:io';

import 'package:flutter/material.dart';

import '../core/anim.dart';
import '../core/theme.dart';
import '../core/ui.dart';
import '../models/media.dart';
import '../services/config.dart';
import '../services/history_store.dart';
import '../services/storage.dart';
import '../services/updater.dart';
import 'send_to_pc_screen.dart';
import 'system_check_screen.dart';
import 'update_screen.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.config,
    required this.history,
    required this.themeMode,
    required this.onThemeMode,
  });
  final AppConfig config;
  final HistoryStore history;
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeMode;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  String _version = '…';
  bool _checking = false;
  late final TextEditingController _tbCookie;
  int _seconds = 2;

  @override
  void initState() {
    super.initState();
    _tbCookie = TextEditingController(text: widget.config.teraboxCookie);
    _seconds = widget.config.slideSeconds;
    _loadVersion();
  }

  @override
  void dispose() {
    _tbCookie.dispose();
    super.dispose();
  }

  Future<void> _loadVersion() async {
    final v = await Updater.installedVersionName();
    final code = await Updater.installedVersionCode();
    if (mounted) setState(() => _version = 'v$v ($code)');
  }

  Future<void> _checkUpdate() async {
    setState(() => _checking = true);
    await checkAndPromptUpdate(context, widget.config, manual: true);
    if (mounted) setState(() => _checking = false);
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      body: DotBackground(
        child: SafeArea(
          child: Column(
            children: [
              NeoHeader(
                title: 'Pengaturan',
                actions: [
                  IconSquare(icon: Icons.close, onTap: () => Navigator.of(context).pop()),
                ],
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 20, 16, 40),
                  children: [
                    _sectionTitle('TAMPILAN', dark),
                    NeoCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('Tema aplikasi',
                              style: TextStyle(
                                  fontFamily: 'DMMono',
                                  fontSize: 11,
                                  fontWeight: FontWeight.w500)),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              for (final entry in const [
                                (ThemeMode.system, 'Sistem'),
                                (ThemeMode.light, 'Terang'),
                                (ThemeMode.dark, 'Gelap'),
                              ]) ...[
                                Expanded(
                                  child: _modeChip(entry.$1, entry.$2),
                                ),
                                if (entry.$1 != ThemeMode.dark) const SizedBox(width: 8),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 24),
                    _sectionTitle('ENGINE', dark),
                    NeoCard(
                      child: Text(
                        'ZaveDown resolusi link langsung di HP — nggak lewat '
                        'server Zavedya. TikTok / IG / X / Facebook ambil dari '
                        'API scrape, YouTube dari Invidious, dan tiap platform '
                        'punya jalur cadangan kalau sumber pertamanya down.',
                        style: TextStyle(
                            fontFamily: 'DMMono',
                            fontSize: 11.5,
                            height: 1.5,
                            color: dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg),
                      ),
                    ),
                    const SizedBox(height: 24),
                    _sectionTitle('UNDUHAN', dark),
                    NeoCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const Expanded(
                                child: Text('Deteksi link di clipboard',
                                    style: TextStyle(
                                        fontFamily: 'DMMono',
                                        fontSize: 11,
                                        fontWeight: FontWeight.w500)),
                              ),
                              Switch(
                                value: widget.config.autoClipboard,
                                activeTrackColor: ZavColors.accent,
                                onChanged: (v) async {
                                  await widget.config.setAutoClipboard(v);
                                  if (mounted) setState(() {});
                                },
                              ),
                            ],
                          ),
                          const Text(
                            'Kalau mati, app tidak membaca clipboard saat dibuka.',
                            style: TextStyle(fontFamily: 'DMMono', fontSize: 9.5, height: 1.5),
                          ),
                          const Divider(height: 22),
                          const Text('Kualitas default di layar hasil',
                              style: TextStyle(
                                  fontFamily: 'DMMono',
                                  fontSize: 11,
                                  fontWeight: FontWeight.w500)),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final (value, label) in const [
                                ('auto', 'Otomatis'),
                                ('best', 'Terbaik'),
                                ('hd', 'HD'),
                                ('sd', 'SD'),
                                ('audio', 'Audio'),
                              ])
                                _optionChip(
                                  label,
                                  widget.config.defaultQuality == value,
                                  () async {
                                    await widget.config.setDefaultQuality(value);
                                    if (mounted) setState(() {});
                                  },
                                ),
                            ],
                          ),
                          const Divider(height: 22),
                          const Text('Unduhan sekaligus',
                              style: TextStyle(
                                  fontFamily: 'DMMono',
                                  fontSize: 11,
                                  fontWeight: FontWeight.w500)),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              for (final n in const [1, 2, 3]) ...[
                                Expanded(
                                  child: _optionChip(
                                    '$n',
                                    widget.config.maxParallel == n,
                                    () async {
                                      await widget.config.setMaxParallel(n);
                                      if (mounted) setState(() {});
                                    },
                                  ),
                                ),
                                if (n != 3) const SizedBox(width: 8),
                              ],
                            ],
                          ),
                          const SizedBox(height: 6),
                          const Text(
                            'Lebih dari 1 membuat antrian jalan bersamaan; '
                            'default 1 supaya kuota tidak habis sekaligus.',
                            style: TextStyle(fontFamily: 'DMMono', fontSize: 9.5, height: 1.5),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 24),
                    _sectionTitle('PENYIMPANAN', dark),
                    NeoCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Hasil unduhan disimpan di folder publik '
                            'Download/ZaveDown (bukan Android/data), dipisah '
                            'per jenis: image, video, audio, files. Jadi '
                            'kelihatan di pengelola file dan tetap ada walau '
                            'app di-uninstall.',
                            style: TextStyle(
                                fontFamily: 'DMMono',
                                fontSize: 11.5,
                                height: 1.5,
                                color: dark
                                    ? const Color(0xFFB4B4B8)
                                    : ZavColors.mutedFg),
                          ),
                          const SizedBox(height: 10),
                          NeoButton(
                            label: 'Izinkan akses file',
                            icon: Icons.folder_open,
                            small: true,
                            expand: true,
                            onTap: () async {
                              final dir = await PublicStorage.downloadsDir(prompt: true);
                              if (!context.mounted) return;
                              if (dir != null) {
                                zavToast(context, 'Siap: ${dir.path}');
                              } else {
                                await PublicStorage.openSettings();
                                if (context.mounted) {
                                  zavToast(context,
                                      'Aktifkan "Akses semua file" untuk ZaveDown');
                                }
                              }
                            },
                          ),
                          const Divider(height: 24),
                          ListenableBuilder(
                            listenable: widget.history,
                            builder: (context, _) {
                              final records = widget.history.records;
                              final (files, bytes) = widget.history.totals;
                              final exists = records
                                  .where((r) => File(r.path).existsSync())
                                  .length;
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Pemakaian: $files file · ${formatBytes(bytes)}'
                                    '${exists < files ? ' · $exists masih ada di HP' : ''}',
                                    style: TextStyle(
                                        fontFamily: 'DMMono',
                                        fontSize: 10.5,
                                        height: 1.5,
                                        color: dark
                                            ? const Color(0xFFB4B4B8)
                                            : ZavColors.mutedFg),
                                  ),
                                  const SizedBox(height: 8),
                                  NeoButton(
                                    label: 'Hapus semua file galeri',
                                    icon: Icons.delete_sweep_outlined,
                                    small: true,
                                    expand: true,
                                    onTap: records.isEmpty
                                        ? null
                                        : () async {
                                            final ok = await _confirmDeleteAll();
                                            if (ok != true) return;
                                            for (final r in records) {
                                              try {
                                                final f = File(r.path);
                                                if (await f.exists()) {
                                                  await f.delete();
                                                }
                                              } catch (_) {}
                                            }
                                            await widget.history.clear();
                                            if (context.mounted) {
                                              zavToast(context,
                                                  'Semua file galeri dihapus');
                                            }
                                          },
                                  ),
                                ],
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 24),
                    _sectionTitle('ALAT', dark),
                    NeoCard(
                      padding: const EdgeInsets.all(6),
                      child: Column(
                        children: [
                          ListTile(
                            leading: const Icon(Icons.health_and_safety_outlined,
                                color: ZavColors.accent),
                            title: const Text('Cek sistem',
                                style: TextStyle(fontSize: 13.5)),
                            subtitle: const Text(
                                'Tes mirror, pencarian, Invidious, resolver, izin',
                                style: TextStyle(
                                    fontFamily: 'DMMono', fontSize: 9.5)),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: () => Navigator.of(context).push(
                              zavRoute(const SystemCheckScreen()),
                            ),
                          ),
                          const Divider(height: 1),
                          ListTile(
                            leading: const Icon(Icons.computer,
                                color: ZavColors.accent),
                            title: const Text('Kirim ke PC',
                                style: TextStyle(fontSize: 13.5)),
                            subtitle: const Text(
                                'Server Wi-Fi kecil + alamat untuk browser PC',
                                style: TextStyle(
                                    fontFamily: 'DMMono', fontSize: 9.5)),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: () => Navigator.of(context).push(
                              zavRoute(
                                  SendToPcScreen(history: widget.history)),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 24),
                    _sectionTitle('DATA', dark),
                    NeoCard(
                      padding: const EdgeInsets.all(6),
                      child: Column(
                        children: [
                          ListTile(
                            leading: const Icon(Icons.history, color: ZavColors.accent),
                            title: const Text('Hapus riwayat link',
                                style: TextStyle(fontSize: 13.5)),
                            onTap: () async {
                              await widget.config.clearHistory();
                              if (context.mounted) zavToast(context, 'Riwayat link dihapus');
                            },
                          ),
                          const Divider(height: 1),
                          ListTile(
                            leading: const Icon(Icons.search_off, color: ZavColors.accent),
                            title: const Text('Hapus riwayat pencarian',
                                style: TextStyle(fontSize: 13.5)),
                            onTap: () async {
                              await widget.config.clearSearches();
                              if (context.mounted) {
                                zavToast(context, 'Riwayat pencarian dihapus');
                              }
                            },
                          ),
                          const Divider(height: 1),
                          ListTile(
                            leading: const Icon(Icons.restart_alt, color: ZavColors.accent),
                            title: const Text('Reset pengaturan',
                                style: TextStyle(fontSize: 13.5)),
                            subtitle: const Text(
                                'Tema, kualitas, unduhan paralel, clipboard, durasi slide',
                                style: TextStyle(
                                    fontFamily: 'DMMono', fontSize: 9.5)),
                            onTap: () async {
                              widget.onThemeMode(ThemeMode.system);
                              await widget.config.setDefaultQuality('auto');
                              await widget.config.setMaxParallel(1);
                              await widget.config.setAutoClipboard(true);
                              await widget.config.setSlideSeconds(2);
                              if (!context.mounted) return;
                              setState(() => _seconds = 2);
                              zavToast(context, 'Pengaturan dikembalikan ke default');
                            },
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 24),
                    _sectionTitle('TERABOX', dark),
                    NeoCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('Cookie akun (ndus)',
                              style: TextStyle(
                                  fontFamily: 'DMMono',
                                  fontSize: 11,
                                  fontWeight: FontWeight.w500)),
                          const SizedBox(height: 6),
                          Text(
                            'TeraBox nolak download tanpa login. Salin cookie '
                            '"ndus" dari browser (sudah login di terabox.com), '
                            'tempel di sini — cuma disimpan di HP kamu.',
                            style: TextStyle(
                                fontFamily: 'DMMono',
                                fontSize: 10,
                                height: 1.5,
                                color: dark
                                    ? const Color(0xFFB4B4B8)
                                    : ZavColors.mutedFg),
                          ),
                          const SizedBox(height: 10),
                          TextField(
                            controller: _tbCookie,
                            maxLines: 2,
                            minLines: 1,
                            style: const TextStyle(fontFamily: 'DMMono', fontSize: 11),
                            decoration: const InputDecoration(
                              hintText: 'ndus=xxxxxxxx',
                            ),
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              NeoButton(
                                label: 'Simpan cookie',
                                small: true,
                                icon: Icons.save_outlined,
                                onTap: () async {
                                  await widget.config.setTeraboxCookie(_tbCookie.text);
                                  if (context.mounted) {
                                    zavToast(context, 'Cookie TeraBox disimpan');
                                  }
                                },
                              ),
                              const SizedBox(width: 8),
                              NeoButton(
                                label: 'Hapus',
                                small: true,
                                icon: Icons.delete_outline,
                                onTap: () async {
                                  _tbCookie.clear();
                                  await widget.config.setTeraboxCookie('');
                                  if (context.mounted) {
                                    zavToast(context, 'Cookie TeraBox dihapus');
                                  }
                                },
                              ),
                            ],
                          ),
                          const Divider(height: 26),
                          const Text('Durasi per foto (slide → video)',
                              style: TextStyle(
                                  fontFamily: 'DMMono',
                                  fontSize: 11,
                                  fontWeight: FontWeight.w500)),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              for (final s in const [1, 2, 3, 5]) ...[
                                Expanded(
                                  child: GestureDetector(
                                    onTap: () async {
                                      setState(() => _seconds = s);
                                      await widget.config.setSlideSeconds(s);
                                    },
                                    behavior: HitTestBehavior.opaque,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(vertical: 10),
                                      alignment: Alignment.center,
                                      decoration: BoxDecoration(
                                        color: _seconds == s
                                            ? ZavColors.accent
                                            : Colors.transparent,
                                        border: Border.all(
                                          color: dark ? ZavColors.darkInk : ZavColors.ink,
                                          width: 2,
                                        ),
                                      ),
                                      child: Text('${s}s',
                                          style: TextStyle(
                                              fontFamily: 'DMMono',
                                              fontSize: 11.5,
                                              fontWeight: FontWeight.w500,
                                              color: _seconds == s
                                                  ? Colors.white
                                                  : (dark
                                                      ? ZavColors.darkInk
                                                      : ZavColors.ink))),
                                    ),
                                  ),
                                ),
                                if (s != 5) const SizedBox(width: 8),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 24),
                    _sectionTitle('UPDATE', dark),
                    NeoCard(
                      padding: const EdgeInsets.all(6),
                      child: Column(
                        children: [
                          ListTile(
                            leading: const Icon(Icons.system_update_alt, color: ZavColors.accent),
                            title: const Text('Versi terpasang',
                                style: TextStyle(fontSize: 13.5)),
                            trailing: Text(_version,
                                style: const TextStyle(fontFamily: 'DMMono', fontSize: 12)),
                          ),
                          const Divider(height: 1),
                          ListTile(
                            leading: const Icon(Icons.refresh, color: ZavColors.accent),
                            title: const Text('Periksa update',
                                style: TextStyle(fontSize: 13.5)),
                            trailing: _checking
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : const Icon(Icons.chevron_right),
                            onTap: _checking ? null : _checkUpdate,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 24),
                    _sectionTitle('TENTANG', dark),
                    NeoCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('ZAVEDOWN',
                              style: TextStyle(
                                  fontFamily: 'Anton',
                                  fontSize: 18,
                                  letterSpacing: 0.5,
                                  color: dark ? ZavColors.darkInk : ZavColors.ink)),
                          const SizedBox(height: 6),
                          const Text(
                            'Downloader serbaguna — satu API untuk semua '
                            'platform. Tanpa login, tanpa iklan yang nutupin.',
                            style: TextStyle(fontFamily: 'DMMono', fontSize: 11, height: 1.5),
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

  Future<bool?> _confirmDeleteAll() => showDialog<bool>(
        context: context,
        builder: (_) => AlertDialog(
          backgroundColor: Theme.of(context).brightness == Brightness.dark
              ? ZavColors.darkCard
              : ZavColors.card,
          shape: const RoundedRectangleBorder(
            borderRadius: BorderRadius.zero,
            side: BorderSide(color: ZavColors.ink, width: 2),
          ),
          title: const Text('Hapus semua file?',
              style: TextStyle(fontFamily: 'Anton', letterSpacing: 0.5)),
          content: const Text(
              'Semua file di galeri ikut dihapus dari penyimpanan.',
              style: TextStyle(fontFamily: 'DMMono', fontSize: 12, height: 1.5)),
          actions: [
            NeoButton(
                label: 'Batal',
                small: true,
                onTap: () => Navigator.of(context).pop(false)),
            NeoButton(
                label: 'Hapus',
                filled: true,
                small: true,
                onTap: () => Navigator.of(context).pop(true)),
          ],
        ),
      );

  Widget _optionChip(String label, bool selected, VoidCallback onTap) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? ZavColors.accent : Colors.transparent,
          border: Border.all(color: line, width: 1.5),
        ),
        child: Text(label.toUpperCase(),
            textAlign: TextAlign.center,
            style: TextStyle(
                fontFamily: 'DMMono',
                fontSize: 10,
                fontWeight: FontWeight.w500,
                color: selected ? Colors.white : line)),
      ),
    );
  }

  Widget _modeChip(ThemeMode mode, String label) {
    final selected = widget.themeMode == mode;
    return GestureDetector(
      onTap: () {
        widget.onThemeMode(mode);
        setState(() {});
      },
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? ZavColors.accent : Colors.transparent,
          border: Border.all(
            color: Theme.of(context).brightness == Brightness.dark
                ? ZavColors.darkInk
                : ZavColors.ink,
            width: 2,
          ),
        ),
        child: Text(
          label.toUpperCase(),
          style: TextStyle(
            fontFamily: 'DMMono',
            fontSize: 11.5,
            fontWeight: FontWeight.w500,
            letterSpacing: 0.4,
            color: selected
                ? Colors.white
                : (Theme.of(context).brightness == Brightness.dark
                    ? ZavColors.darkInk
                    : ZavColors.ink),
          ),
        ),
      ),
    );
  }

  Widget _sectionTitle(String text, bool dark) => Padding(
        padding: const EdgeInsets.only(bottom: 10, left: 2),
        child: Text(text,
            style: TextStyle(
                fontFamily: 'Anton',
                fontSize: 15,
                letterSpacing: 0.6,
                color: dark ? ZavColors.darkInk : ZavColors.ink)),
      );
}
