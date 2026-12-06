import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zavedown/core/theme.dart';
import 'package:zavedown/screens/lyric_studio_screen.dart';
import 'package:zavedown/services/http_client.dart';
import 'package:zavedown/services/lyric_catalog.dart';
import 'package:zavedown/services/lyric_style.dart';

const _base = 'https://contoh.test/lyricstyle';

const _catalogJson = '''
{
  "engines": [
    {
      "id": "kode",
      "kind": "code",
      "label": "Kode",
      "note": "90 gaya tulis kode",
      "variants": [
        {
          "id": "vscode-cinema",
          "name": "VS Code Cinema",
          "description": "Workspace VS Code dengan kamera 3D.",
          "best_for": ["indie pop", "romantic"]
        },
        {
          "id": "git-diff-story",
          "name": "Git Diff / PR Story",
          "description": "Diff review untuk patah hati.",
          "best_for": ["breakup"]
        }
      ],
      "themes": [
        {
          "id": "vscode-dracula",
          "name": "Dracula",
          "bg": "#191a24",
          "accent": "#ff79c6",
          "text": "#f8f8f2"
        },
        {
          "id": "vscode-neon-tokyo",
          "name": "Neon Tokyo",
          "bg": "#070b10",
          "accent": "#38bdf8",
          "text": "#e2e8f0"
        }
      ],
      "fx": [
        {"id": "none", "name": "Tanpa efek"},
        {"id": "typing-zoom", "name": "Typing zoom"}
      ]
    },
    {
      "id": "sinema",
      "kind": "cinema",
      "label": "Sinema 3D",
      "note": "3 preset 3D",
      "variants": [
        {"id": "cinematic", "name": "Cinematic", "description": "Kamera sinematik."},
        {"id": "dark", "name": "Dark", "description": "Suasana gelap."},
        {"id": "bold", "name": "Bold", "description": "Tipografi besar."}
      ],
      "themes": [],
      "fx": []
    },
    {
      "id": "cepat",
      "kind": "lite",
      "label": "Cepat",
      "note": "36 gaya ringan",
      "variants": [
        {"id": "oled-center-none", "palette": "oled", "layout": "center", "fx": "none"},
        {"id": "neon-code-glow", "palette": "neon", "layout": "code", "fx": "glow"}
      ],
      "themes": [],
      "fx": []
    }
  ]
}
''';

LyricCatalogApi _catalogApi(String body, {int status = 200}) => LyricCatalogApi(
  base: _base,
  client: MockClient(
    (req) async => http.Response(
      body,
      status,
      headers: {'content-type': 'application/json; charset=utf-8'},
    ),
  ),
);

void main() {
  group('LyricCatalogApi', () {
    test('memuat engine, variant, tema, dan fx dari katalog', () async {
      late http.Request sent;
      final api = LyricCatalogApi(
        base: _base,
        client: MockClient((req) async {
          sent = req;
          return http.Response(
            _catalogJson,
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );

      final engines = await api.catalog();

      expect(sent.method, 'GET');
      expect(sent.url.toString(), '$_base/api/catalog');
      expect(engines.map((e) => e.id), ['kode', 'sinema', 'cepat']);

      final lytune = engines.first;
      expect(lytune.label, 'Kode');
      expect(lytune.kind, 'code');
      expect(lytune.note, '90 gaya tulis kode');
      expect(lytune.isLytune, isTrue);
      expect(lytune.variants, hasLength(2));
      expect(lytune.variants.first.id, 'vscode-cinema');
      expect(lytune.variants.first.name, 'VS Code Cinema');
      expect(lytune.variants.first.description, contains('VS Code'));
      expect(lytune.variants.first.bestFor, ['indie pop', 'romantic']);

      expect(lytune.themes, hasLength(2));
      final dracula = lytune.themes.first;
      expect(dracula.id, 'vscode-dracula');
      expect(dracula.name, 'Dracula');
      expect(dracula.bg, '#191a24');
      expect(dracula.accent, '#ff79c6');
      expect(dracula.text, '#f8f8f2');

      expect(lytune.fx.map((f) => f.id), ['none', 'typing-zoom']);
      expect(lytune.fx.last.name, 'Typing zoom');

      final enrai = engines[1];
      expect(enrai.isEnrai, isTrue);
      expect(enrai.variants.map((v) => v.id), ['cinematic', 'dark', 'bold']);
      expect(enrai.themes, isEmpty);
      expect(enrai.fx, isEmpty);

      final lite = engines[2];
      expect(lite.isLite, isTrue);
      expect(lite.variants, hasLength(2));
      expect(lite.variants.first.isLite, isTrue);
      expect(lite.variants.first.label, 'OLED · Tengah');
      expect(lite.variants.last.label, 'Neon · Editor');
    });

    test('URL preview memuat folder engine dan nama variant', () {
      const api = LyricCatalogApi(base: _base);

      expect(
        api.previewUrl('kode', 'vscode-cinema'),
        '$_base/previews/kode/vscode-cinema.jpg',
      );
      expect(
        api.previewUrl('enrai', 'cinematic'),
        '$_base/previews/enrai/cinematic.jpg',
      );
      expect(
        api.previewUrl('lite', 'oled-center-none'),
        '$_base/previews/lite/oled-center-none.jpg',
      );
      expect(
        api.previewUrl('lite', 'oled-center-none', v: '1733456789000'),
        '$_base/previews/lite/oled-center-none.jpg?v=1733456789000',
      );
    });

    test(
      'options dari server dipakai (kualitas, fps, segmen, outro)',
      () async {
        final body = jsonEncode({
          'engines': jsonDecode(_catalogJson)['engines'],
          'previews': '1733456789000',
          'options': {
            'quality': [
              {'value': '480', 'label': '480p'},
              {'value': '1440', 'label': '1440p'},
            ],
            'fps': [24, 60],
            'clip': {'min': 5, 'max': 45, 'default': 20, 'cinemaMax': 8},
            'outro': 'ZaveDown 2026',
          },
        });
        final cat = await _catalogApi(body).load();

        expect(cat.engines, hasLength(3));
        expect(cat.previews, '1733456789000');
        expect(cat.options.quality.map((q) => q.value), ['480', '1440']);
        expect(cat.options.quality.last.label, '1440p');
        expect(cat.options.fps, [24, 60]);
        expect(cat.options.clipMin, 5);
        expect(cat.options.clipMax, 45);
        expect(cat.options.safeDefault, 20);
        expect(cat.options.cinemaMax, 8);
        expect(cat.options.outro, 'ZaveDown 2026');
      },
    );

    test('katalog tanpa options memakai nilai bawaan', () async {
      final cat = await _catalogApi(_catalogJson).load();
      expect(cat.options.quality.map((q) => q.value), ['360', '720', '1080']);
      expect(cat.options.fps, [30, 60, 120]);
      expect(cat.options.clipMin, 10);
      expect(cat.options.clipMax, 60);
      expect(cat.options.outro, '© ZaveDown');
      expect(cat.previews, '');
    });

    test('JSON rusak menjadi HttpError', () async {
      final api = _catalogApi('<html>bukan json</html>');

      await expectLater(
        api.catalog(),
        throwsA(
          isA<HttpError>().having(
            (e) => e.message,
            'message',
            contains('JSON'),
          ),
        ),
      );
    });

    test('balasan error server dipakai sebagai pesan', () async {
      final api = _catalogApi('{"error":"tidak ada"}', status: 404);

      await expectLater(
        api.catalog(),
        throwsA(
          isA<HttpError>()
              .having((e) => e.message, 'message', 'tidak ada')
              .having((e) => e.status, 'status', 404),
        ),
      );
    });

    test('katalog tanpa daftar engine ditolak', () async {
      final api = _catalogApi('{"engines":{}}');

      await expectLater(
        api.catalog(),
        throwsA(
          isA<HttpError>().having(
            (e) => e.message,
            'message',
            contains('engine'),
          ),
        ),
      );
    });
  });

  group('LyricStyleApi.render', () {
    test('mengirim engine, variant, theme, dan fx di body', () async {
      late http.Request sent;
      final api = LyricStyleApi(
        base: _base,
        client: MockClient((req) async {
          sent = req;
          return http.Response(
            '{"code":"job-7"}',
            202,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      final job = await api.render(
        engine: 'lytune',
        variant: 'vscode-cinema',
        theme: 'vscode-dracula',
        fx: 'typing-zoom',
        artist: 'ZaveDyaID',
        lines: const [MapEntry(0.0, 'Halo'), MapEntry(3.5, 'Dunia')],
        duration: 30,
        quality: '1080',
        title: 'Lagu Uji',
      );

      expect(job.code, 'job-7');
      expect(sent.method, 'POST');
      expect(sent.url.toString(), '$_base/api/render');

      final body = jsonDecode(sent.body) as Map<String, dynamic>;
      expect(body['engine'], 'lytune');
      expect(body['variant'], 'vscode-cinema');
      expect(body['theme'], 'vscode-dracula');
      expect(body['fx'], 'typing-zoom');
      expect(body['artist'], 'ZaveDyaID');
      expect(body['quality'], '1080');
      expect(body['duration'], 30);
      expect(body['title'], 'Lagu Uji');
      expect(body.containsKey('style'), isFalse);

      final lines = body['lines'] as List;
      expect(lines, hasLength(2));
      expect(lines.first['t'], 0.0);
      expect(lines.first['text'], 'Halo');
      expect(lines.last['t'], 3.5);
    });

    test('render gaya lama tetap mengirim style saja', () async {
      late http.Request sent;
      final api = LyricStyleApi(
        base: _base,
        client: MockClient((req) async {
          sent = req;
          return http.Response('{"code":"job-8"}', 202);
        }),
      );

      await api.render(
        style: 'oled-center-none',
        lines: const [MapEntry(0.0, 'Halo')],
        duration: 10,
      );

      final body = jsonDecode(sent.body) as Map<String, dynamic>;
      expect(body['style'], 'oled-center-none');
      expect(body.containsKey('engine'), isFalse);
      expect(body.containsKey('variant'), isFalse);
      expect(body.containsKey('theme'), isFalse);
      expect(body.containsKey('fx'), isFalse);
    });
  });

  group('pemilih gaya Studio Lirik', () {
    testWidgets('tab engine memilih Lytune, Enrai 3D, dan Cepat', (
      tester,
    ) async {
      final picked = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: ZavTheme.light(),
          home: Scaffold(
            body: LyricEngineTabs(
              engines: const [
                LyricEngine(id: 'kode', label: 'Kode'),
                LyricEngine(id: 'sinema', label: 'Sinema 3D'),
                LyricEngine(id: 'cepat', label: 'Cepat'),
              ],
              selected: 'kode',
              onPick: picked.add,
            ),
          ),
        ),
      );

      expect(find.text('Kode'), findsOneWidget);
      expect(find.text('Sinema 3D'), findsOneWidget);

      await tester.tap(find.text('Cepat'));
      expect(picked, ['cepat']);

      await tester.tap(find.text('Sinema 3D'));
      expect(picked, ['cepat', 'sinema']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('grid variant Lytune menampilkan nama dan bisa dipilih', (
      tester,
    ) async {
      final picked = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: ZavTheme.light(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 320,
                height: 520,
                child: LyricVariantGrid(
                  variants: const [
                    LyricVariant(id: 'vscode-cinema', name: 'VS Code Cinema'),
                    LyricVariant(
                      id: 'git-diff-story',
                      name: 'Git Diff / PR Story',
                    ),
                  ],
                  selected: 'vscode-cinema',
                  previewUrl: (id) => 'about:blank',
                  onPick: picked.add,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('VS Code Cinema'), findsOneWidget);
      expect(find.text('Git Diff / PR Story'), findsOneWidget);
      await tester.tap(find.text('Git Diff / PR Story'));
      expect(picked, ['git-diff-story']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('chip tema dan efek memilih id yang benar', (tester) async {
      final themes = <String>[];
      final fx = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: ZavTheme.light(),
          home: Scaffold(
            body: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LyricThemeChips(
                  themes: const [
                    LyricTheme(
                      id: 'vscode-dracula',
                      name: 'Dracula',
                      bg: '#191a24',
                      accent: '#ff79c6',
                    ),
                    LyricTheme(
                      id: 'vscode-neon-tokyo',
                      name: 'Neon Tokyo',
                      bg: '#070b10',
                      accent: '#38bdf8',
                    ),
                  ],
                  selected: 'vscode-dracula',
                  onPick: themes.add,
                ),
                LyricFxChips(
                  fx: const [
                    LyricFx(id: 'none', name: 'Tanpa efek'),
                    LyricFx(id: 'typing-zoom', name: 'Typing zoom'),
                  ],
                  selected: 'none',
                  onPick: fx.add,
                ),
              ],
            ),
          ),
        ),
      );

      await tester.tap(find.text('Neon Tokyo'));
      expect(themes, ['vscode-neon-tokyo']);
      await tester.tap(find.text('Typing zoom'));
      expect(fx, ['typing-zoom']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('kartu preset Enrai menampilkan tiga pilihan', (tester) async {
      final picked = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: ZavTheme.light(),
          home: Scaffold(
            body: LyricPresetCards(
              presets: const [
                LyricVariant(
                  id: 'cinematic',
                  name: 'Cinematic',
                  description: 'Kamera sinematik.',
                ),
                LyricVariant(
                  id: 'dark',
                  name: 'Dark',
                  description: 'Suasana gelap.',
                ),
                LyricVariant(
                  id: 'bold',
                  name: 'Bold',
                  description: 'Tipografi besar.',
                ),
              ],
              selected: 'cinematic',
              onPick: picked.add,
            ),
          ),
        ),
      );

      expect(find.text('Cinematic'), findsOneWidget);
      expect(find.text('Dark'), findsOneWidget);
      expect(find.text('Bold'), findsOneWidget);
      await tester.tap(find.text('Bold'));
      expect(picked, ['bold']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('layar Studio Lirik memuat katalog dan bisa pindah engine', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1080, 4200);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ZavTheme.light(),
          home: LyricStudioScreen(
            catalogApi: LyricCatalogApi(
              base: _base,
              client: MockClient(
                (req) async => http.Response(
                  _catalogJson,
                  200,
                  headers: {'content-type': 'application/json; charset=utf-8'},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('4. GAYA'), findsOneWidget);
      expect(find.text('Kode'), findsOneWidget);
      expect(find.text('Sinema 3D'), findsOneWidget);
      expect(find.text('Cepat'), findsOneWidget);
      expect(find.text('VS Code Cinema'), findsOneWidget);
      expect(find.text('Dracula'), findsOneWidget);
      expect(find.text('Tanpa efek'), findsOneWidget);

      await tester.tap(find.text('Cepat'));
      await tester.pump();
      expect(find.text('OLED · Tengah'), findsOneWidget);

      await tester.tap(find.text('Sinema 3D'));
      await tester.pump();
      expect(find.text('Cinematic'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
