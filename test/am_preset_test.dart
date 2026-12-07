import 'package:flutter_test/flutter_test.dart';
import 'package:zavedown/services/am_preset.dart';

void main() {
  test('katalog dari server diparse lengkap', () {
    final catalog = AmPresetCatalog.fromJson({
      'presets': [
        {'id': 'vhs', 'name': 'VHS', 'tag': 'Retro', 'note': 'grain'},
        {'id': 'glitch', 'name': 'Glitch', 'tag': 'Distorsi', 'note': 'rgb'},
      ],
      'intensities': [
        {'value': 0.6, 'label': 'Lembut'},
        {'value': 1, 'label': 'Normal'},
      ],
      'maxSeconds': 90,
    });

    expect(catalog.presets.length, 2);
    expect(catalog.presets.first.id, 'vhs');
    expect(catalog.intensities.length, 2);
    expect(catalog.intensities.first.value, 0.6);
    expect(catalog.maxSeconds, 90);
    expect(catalog.isEmpty, isFalse);
  });

  test('katalog rusak jatuh ke daftar kosong, bukan crash', () {
    final catalog = AmPresetCatalog.fromJson({
      'presets': [
        {'id': ''},
        {'name': 'tanpa id'},
      ],
    });
    expect(catalog.presets, isEmpty);
    expect(catalog.isEmpty, isTrue);
  });

  test('katalog cadangan punya id unik dan jumlah 8', () {
    final ids = AmPresetCatalog.fallback.presets.map((p) => p.id).toList();
    expect(ids.length, 8);
    expect(ids.toSet().length, ids.length);
    expect(AmPresetCatalog.fallback.intensities.length, 3);
  });

  test('job state dihitung benar', () {
    expect(const AmPresetJob(state: 'queued', percent: 0).isRunning, isTrue);
    expect(const AmPresetJob(state: 'rendering', percent: 40).isRunning, isTrue);
    expect(const AmPresetJob(state: 'done', percent: 100).isDone, isTrue);
    expect(const AmPresetJob(state: 'error', percent: 12).isError, isTrue);
    expect(const AmPresetJob(state: 'idle', percent: 0).isRunning, isFalse);
  });

  test('resultUrl membawa kode + preset', () {
    const api = AmPreset(base: 'https://contoh.test/ampreset');
    expect(
      api.resultUrl('ABC123', 'vhs'),
      'https://contoh.test/ampreset/api/result?code=ABC123&preset=vhs',
    );
    expect(
      api.resultUrl('ABC123', 'vhs', download: true),
      endsWith('&download=1'),
    );
  });
}
