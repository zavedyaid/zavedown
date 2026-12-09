import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../core/theme.dart';
import '../core/ui.dart';
import '../services/poster.dart';
import '../services/storage.dart';
import '../services/video_picker.dart';
import '../widgets/poster.dart';

/// Poster lagu gaya Auralys — 4 kartu pemutar musik 3D di sekeliling fotomu.
///
/// Semua dikerjakan di HP (tanpa server): foto dipilih dari galeri, judul +
/// artis dicari ke iTunes/Deezer buat dapet cover, lalu poster digambar sebagai
/// widget Flutter dan ditangkap jadi PNG. Ukuran poster IKUT RASIO fotonya —
/// foto 9:16 jadi poster 1080x1920, 1:1 jadi 1080x1080, 4:5 jadi 1080x1350,
/// dan seterusnya.
class PosterScreen extends StatefulWidget {
  const PosterScreen({super.key});

  @override
  State<PosterScreen> createState() => _PosterScreenState();
}

class _PosterScreenState extends State<PosterScreen> {
  static const _slots = 4;
  static const _search = MusicSearch();

  final _shotKey = GlobalKey();
  final _controllers = List.generate(_slots, (_) => TextEditingController());

  Uint8List? _photo;
  String _photoName = '';
  PosterCanvas? _canvas;

  List<PosterTrack> _tracks = const [];
  bool _busy = false;
  String _busyLabel = '';
  String? _error;
  bool _saving = false;

  // Karakter (potongan orang) + urutan tumpuk kartu terhadapnya.
  Uint8List? _character;
  bool _useCharacter = true;

  /// false = kartu lagu di belakang karakter (default), true = di depan.
  bool _cardsOnTop = false;
  bool _cutting = false;

  // Atur posisi kartu: X, Y, Z (zoom) + kemiringan per sumbu.
  List<PosterAdjust> _adjusts = List<PosterAdjust>.filled(4, const PosterAdjust());
  int _selected = 0;

  @override
  void dispose() {
    for (final c in _controllers) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _pick() async {
    setState(() => _error = null);
    try {
      final picked = await const VideoPicker().pickImage();
      if (picked == null) return;
      final bytes = await File(picked.path).readAsBytes();
      if (bytes.isEmpty) {
        setState(() => _error = 'Fotonya kosong / tidak bisa dibaca.');
        return;
      }
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      final w = frame.image.width;
      final h = frame.image.height;
      frame.image.dispose();
      codec.dispose();
      if (!mounted) return;
      setState(() {
        _photo = bytes;
        _photoName = picked.name;
        _canvas = PosterCanvas.forRatio(w / h);
        _tracks = const [];
        _character = null;
        _adjusts = List<PosterAdjust>.filled(4, const PosterAdjust());
      });
      _cutout(picked.path);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  /// Potong orang dari foto (ML Kit di Android) supaya kartu bisa di belakang
  /// karakternya. Kalau gagal (tidak ada orang / device tak mendukung), poster
  /// tetap jalan tanpa karakter.
  Future<void> _cutout(String path) async {
    setState(() => _cutting = true);
    String? cut;
    try {
      cut = await const VideoPicker().cutout(path);
    } catch (_) {
      cut = null;
    }
    Uint8List? bytes;
    if (cut != null) {
      try {
        bytes = await File(cut).readAsBytes();
      } catch (_) {
        bytes = null;
      }
    }
    if (!mounted) return;
    setState(() {
      _character = bytes != null && bytes.isNotEmpty ? bytes : null;
      _useCharacter = _character != null;
      _cutting = false;
    });
  }

  Future<void> _build() async {
    final photo = _photo;
    final canvas = _canvas;
    if (photo == null || canvas == null || _busy) return;

    final queries = [
      for (final c in _controllers)
        if (c.text.trim().isNotEmpty) c.text.trim(),
    ];
    if (queries.isEmpty) {
      setState(() => _error = 'Isi minimal satu judul lagu.');
      return;
    }

    setState(() {
      _busy = true;
      _busyLabel = 'Cari cover di iTunes/Deezer…';
      _error = null;
    });
    try {
      final resolved = await Future.wait(queries.map(_search.resolve));
      if (!mounted) return;
      setState(() {
        _tracks = resolved;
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

  Future<Uint8List> _capture() async {
    final boundary =
        _shotKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) throw StateError('Preview poster belum siap');
    final image = await boundary.toImage(pixelRatio: 1);
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw StateError('Gagal bikin PNG');
      return data.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }

  Future<File> _target(String name) async {
    // Video -> Download/ZaveDown/video, gambar -> .../image.
    final dir = await PublicStorage.saveDir(SaveKind.ofPath(name));
    return File('${dir.path}/$name');
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final png = await _capture();
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final file = await _target('auralys-$stamp.png');
      await file.writeAsBytes(png, flush: true);
      await PublicStorage.scanMedia(file.path);
      if (!mounted) return;
      zavToast(context, 'Poster disimpan: ${file.path}');
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _share() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final png = await _capture();
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final tmp = await getTemporaryDirectory();
      final file = File('${tmp.path}/auralys-$stamp.png');
      await file.writeAsBytes(png, flush: true);
      await Share.shareXFiles([XFile(file.path)]);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    final sub = dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg;
    final canvas = _canvas;
    final photo = _photo;
    final ready = _tracks.isNotEmpty && photo != null && canvas != null;

    return Scaffold(
      body: DotBackground(
        child: SafeArea(
          child: Column(
            children: [
              NeoHeader(
                title: 'Poster Lagu',
                actions: [
                  IconSquare(
                    icon: Icons.close,
                    onTap: () => Navigator.of(context).pop(),
                  ),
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
                          Text('1 · PILIH FOTO',
                              style: TextStyle(
                                  fontFamily: 'Anton',
                                  fontSize: 15,
                                  letterSpacing: 0.5,
                                  color: line)),
                          const SizedBox(height: 10),
                          if (photo != null && canvas != null) ...[
                            Row(
                              children: [
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(4),
                                  child: SizedBox(
                                    width: 74,
                                    height: 74,
                                    child: Image.memory(photo,
                                        fit: BoxFit.cover,
                                        gaplessPlayback: true),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        _photoName.isEmpty
                                            ? 'Foto'
                                            : _photoName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                            fontFamily: 'DMMono',
                                            fontSize: 11,
                                            color: line),
                                      ),
                                      const SizedBox(height: 3),
                                      Text(
                                        '${canvas.width}×${canvas.height} · '
                                        'rasio ${canvas.label}',
                                        style: TextStyle(
                                            fontFamily: 'DMMono',
                                            fontSize: 10,
                                            color: sub),
                                      ),
                                      const SizedBox(height: 3),
                                      Text(
                                        'Poster ikut rasio fotonya',
                                        style: TextStyle(
                                            fontFamily: 'DMMono',
                                            fontSize: 9.5,
                                            color: sub),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                          ],
                          NeoButton(
                            label: photo == null ? 'Pilih foto' : 'Ganti foto',
                            icon: Icons.image_outlined,
                            filled: photo == null,
                            small: photo != null,
                            expand: true,
                            onTap: _pick,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    NeoCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('2 · LAGU (MAKS 4)',
                              style: TextStyle(
                                  fontFamily: 'Anton',
                                  fontSize: 15,
                                  letterSpacing: 0.5,
                                  color: line)),
                          const SizedBox(height: 4),
                          Text(
                            'Tulis bebas: "judul artis" atau "artis judul". '
                            'Cover dicari otomatis.',
                            style: TextStyle(
                                fontFamily: 'DMMono',
                                fontSize: 10,
                                height: 1.5,
                                color: sub),
                          ),
                          const SizedBox(height: 10),
                          for (var i = 0; i < _slots; i++) ...[
                            _SongField(
                              index: i + 1,
                              controller: _controllers[i],
                              line: line,
                              sub: sub,
                            ),
                            if (i < _slots - 1) const SizedBox(height: 8),
                          ],
                          const SizedBox(height: 12),
                          NeoButton(
                            label: _busy ? _busyLabel : 'Buat poster',
                            icon: _busy ? null : Icons.auto_awesome,
                            filled: true,
                            expand: true,
                            busy: _busy,
                            onTap: photo == null ? null : _build,
                          ),
                          if (photo == null) ...[
                            const SizedBox(height: 8),
                            Text('Pilih foto dulu.',
                                style: TextStyle(
                                    fontFamily: 'DMMono',
                                    fontSize: 10,
                                    color: sub)),
                          ],
                        ],
                      ),
                    ),
                    if (ready) ...[
                      const SizedBox(height: 18),
                      Text('HASIL',
                          style: TextStyle(
                              fontFamily: 'Anton',
                              fontSize: 15,
                              letterSpacing: 0.5,
                              color: line)),
                      const SizedBox(height: 10),
                      _Preview(
                        shotKey: _shotKey,
                        canvas: canvas,
                        photo: photo,
                        tracks: _tracks,
                        character: _useCharacter ? _character : null,
                        adjusts: _adjusts,
                        cardsOnTop: _cardsOnTop,
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: NeoButton(
                              label: 'Simpan',
                              icon: Icons.download,
                              small: true,
                              expand: true,
                              busy: _saving,
                              onTap: _saving ? null : _save,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: NeoButton(
                              label: 'Share',
                              icon: Icons.share,
                              small: true,
                              filled: true,
                              expand: true,
                              onTap: _saving ? null : _share,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'PNG ${canvas.width}×${canvas.height} — rasio '
                        '${canvas.label}, sama dengan fotonya.',
                        style: TextStyle(
                            fontFamily: 'DMMono',
                            fontSize: 9.5,
                            height: 1.5,
                            color: sub),
                      ),
                      const SizedBox(height: 18),
                      _arrangeSection(line, sub),
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 12),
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
            ],
          ),
        ),
      ),
    );
  }
  /// Panel atur kartu: pilih kartu, lalu geser di sumbu X/Y/Z dan miringkan.
  Widget _arrangeSection(Color line, Color sub) {
    final adj = _adjusts[_selected];
    void set(PosterAdjust next) {
      final list = [..._adjusts];
      list[_selected] = next;
      setState(() => _adjusts = list);
    }

    Widget slider(
      String label,
      double value,
      double min,
      double max,
      ValueChanged<double> onChanged,
    ) =>
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(label,
                      style: TextStyle(
                          fontFamily: 'DMMono', fontSize: 10, color: sub)),
                  const Spacer(),
                  Text(value.toStringAsFixed(2),
                      style: TextStyle(
                          fontFamily: 'DMMono', fontSize: 10, color: line)),
                ],
              ),
              SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 3,
                  thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                  overlayShape: SliderComponentShape.noOverlay,
                ),
                child: Slider(
                  value: value.clamp(min, max),
                  min: min,
                  max: max,
                  activeColor: ZavColors.accent,
                  inactiveColor: sub.withValues(alpha: 0.3),
                  onChanged: onChanged,
                ),
              ),
            ],
          ),
        );

    Widget toggle(String label, bool value, ValueChanged<bool> onChanged) => Row(
          children: [
            Expanded(
              child: Text(label,
                  style: TextStyle(
                      fontFamily: 'DMMono', fontSize: 10.5, color: line)),
            ),
            Switch(
              value: value,
              activeThumbColor: ZavColors.accent,
              onChanged: onChanged,
            ),
          ],
        );

    return NeoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('3 · ATUR KARTU',
              style: TextStyle(
                  fontFamily: 'Anton',
                  fontSize: 15,
                  letterSpacing: 0.5,
                  color: line)),
          const SizedBox(height: 4),
          Text(
            'Pilih kartu, lalu geser di sumbu X / Y / Z (zoom) dan miringkan. '
            'Default kartu lagu di belakang karakter; aktifkan "Kartu lagu di '
            'depan karakter" kalau mau kartunya menimpa badan.',
            style: TextStyle(
                fontFamily: 'DMMono', fontSize: 10, height: 1.5, color: sub),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              for (var i = 0; i < 4; i++) ...[
                Expanded(
                  child: NeoButton(
                    label: '${i + 1}',
                    small: true,
                    filled: _selected == i,
                    expand: true,
                    onTap: () => setState(() => _selected = i),
                  ),
                ),
                if (i < 3) const SizedBox(width: 6),
              ],
            ],
          ),
          const SizedBox(height: 10),
          if (_character != null) ...[
            toggle('Pakai karakter', _useCharacter,
                (v) => setState(() => _useCharacter = v)),
            toggle('Kartu lagu di depan karakter', _cardsOnTop,
                (v) => setState(() => _cardsOnTop = v)),
          ] else if (_cutting)
            Text('Memotong karakter dari foto…',
                style: TextStyle(
                    fontFamily: 'DMMono', fontSize: 10, color: sub))
          else
            Text(
              'Karakter tidak terdeteksi — kartu tetap bisa diatur posisinya.',
              style: TextStyle(
                  fontFamily: 'DMMono', fontSize: 10, height: 1.5, color: sub),
            ),
          const SizedBox(height: 8),
          slider('Geser X', adj.dx, -0.4, 0.4, (v) => set(adj.copyWith(dx: v))),
          slider('Geser Y', adj.dy, -0.4, 0.4, (v) => set(adj.copyWith(dy: v))),
          slider('Zoom Z', adj.dz, -0.45, 0.9, (v) => set(adj.copyWith(dz: v))),
          slider('Miring kiri-kanan', adj.rotY, -50, 50,
              (v) => set(adj.copyWith(rotY: v))),
          slider('Naik-turun', adj.rotX, -35, 35,
              (v) => set(adj.copyWith(rotX: v))),
          slider('Putar', adj.rotZ, -40, 40,
              (v) => set(adj.copyWith(rotZ: v))),
          const SizedBox(height: 4),
          Row(
            children: [
              Expanded(
                child: NeoButton(
                  label: 'Reset kartu ${_selected + 1}',
                  small: true,
                  expand: true,
                  onTap: () => set(const PosterAdjust()),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: NeoButton(
                  label: 'Reset semua',
                  small: true,
                  expand: true,
                  onTap: () => setState(() =>
                      _adjusts = List<PosterAdjust>.filled(4, const PosterAdjust())),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Preview extends StatelessWidget {
  const _Preview({
    required this.shotKey,
    required this.canvas,
    required this.photo,
    required this.tracks,
    this.character,
    this.adjusts = const [],
    this.cardsOnTop = false,
  });

  final GlobalKey shotKey;
  final PosterCanvas canvas;
  final Uint8List photo;
  final List<PosterTrack> tracks;
  final Uint8List? character;
  final List<PosterAdjust> adjusts;
  final bool cardsOnTop;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 460),
        child: AspectRatio(
          aspectRatio: canvas.aspect,
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border.all(
                  color: Theme.of(context).brightness == Brightness.dark
                      ? ZavColors.darkInk
                      : ZavColors.ink,
                  width: 2),
            ),
            child: FittedBox(
              fit: BoxFit.contain,
              child: RepaintBoundary(
                key: shotKey,
                child: PosterComposer(
                  photo: photo,
                  tracks: tracks,
                  canvas: canvas,
                  character: character,
                  cardsOnTop: cardsOnTop,
                  adjusts: adjusts.isEmpty
                      ? const [
                          PosterAdjust(),
                          PosterAdjust(),
                          PosterAdjust(),
                          PosterAdjust()
                        ]
                      : adjusts,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SongField extends StatelessWidget {
  const _SongField({
    required this.index,
    required this.controller,
    required this.line,
    required this.sub,
  });

  final int index;
  final TextEditingController controller;
  final Color line;
  final Color sub;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(
          width: 20,
          child: Text('$index',
              style: TextStyle(
                  fontFamily: 'DMMono', fontSize: 11, color: sub)),
        ),
        Expanded(
          child: TextField(
            controller: controller,
            textInputAction: TextInputAction.next,
            style: TextStyle(fontFamily: 'DMMono', fontSize: 12, color: line),
            decoration: InputDecoration(
              isDense: true,
              hintText: index == 1 ? 'mis. blank space taylor swift' : 'lagu $index',
              hintStyle: TextStyle(
                  fontFamily: 'DMMono', fontSize: 11, color: sub.withValues(alpha: 0.6)),
              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(3),
                borderSide: BorderSide(color: sub.withValues(alpha: 0.4), width: 1.5),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(3),
                borderSide: BorderSide(color: line, width: 1.5),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
