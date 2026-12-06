import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zavedown/core/theme.dart';
import 'package:zavedown/screens/lyric_studio_screen.dart';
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
        {"id": "vscode-cinema", "name": "VS Code Cinema", "description": "Kamera 3D."}
      ],
      "themes": [
        {"id": "vscode-dracula", "name": "Dracula", "bg": "#191a24", "accent": "#ff79c6"}
      ],
      "fx": [
        {"id": "none", "name": "Tanpa efek"},
        {"id": "typing-zoom", "name": "Typing zoom"}
      ]
    },
    {
      "id": "cepat",
      "kind": "lite",
      "label": "Cepat",
      "note": "36 gaya ringan",
      "variants": [
        {"id": "oled-center-glow", "palette": "oled", "layout": "center", "fx": "glow"}
      ],
      "themes": [],
      "fx": []
    }
  ]
}
''';

/// Server tiruan: satu lagu dengan dua bahasa caption.
class _FakeApi extends LyricStyleApi {
  const _FakeApi() : super(base: _base);

  @override
  Future<LyricTrack> fromYoutube(
    String url, {
    String? lang,
    bool transcribe = true,
  }) async => const LyricTrack(
    audio: 'AAAA1111',
    title: 'Lagu Uji',
    duration: 200,
    lines: [MapEntry(1.0, 'baris asli')],
    source: 'caption',
    captionLang: 'en',
    captions: [
      LyricCaption(lang: 'en', manual: true),
      LyricCaption(lang: 'id'),
    ],
  );

  @override
  Future<List<MapEntry<double, String>>> captionLines({
    required String audio,
    required String lang,
  }) async => [MapEntry(1, 'terjemahan $lang')];
}

Widget _app({LyricStyleApi? styleApi}) => MaterialApp(
  theme: ZavTheme.light(),
  home: LyricStudioScreen(
    styleApi: styleApi ?? const LyricStyleApi(base: _base),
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
);

Future<void> _open(WidgetTester tester, {LyricStyleApi? styleApi}) async {
  tester.view.physicalSize = const Size(1080, 9600);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(_app(styleApi: styleApi));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
}

void main() {
  group('opsi Studio Lirik', () {
    testWidgets('sumber lagu bisa pindah ke YouTube', (tester) async {
      await _open(tester);

      expect(find.text('FILE'), findsOneWidget);
      expect(find.text('YOUTUBE'), findsOneWidget);

      await tester.tap(find.text('YOUTUBE'));
      await tester.pump();

      expect(find.text('AMBIL LAGU'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('durasi video 10-60 detik dan detik mulai bisa diatur', (
      tester,
    ) async {
      await _open(tester);

      expect(find.text('3. DURASI VIDEO'), findsOneWidget);
      expect(find.text('Durasi 30 detik'), findsOneWidget);

      final slider = find.byType(Slider);
      expect(slider, findsOneWidget);
      await tester.drag(slider, const Offset(120, 0));
      await tester.pump();
      expect(find.text('Durasi 30 detik'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('fps bisa dipilih 30, 60, atau 120', (tester) async {
      await _open(tester);

      expect(find.text('FPS'), findsOneWidget);
      await tester.tap(find.byType(DropdownButton<int>));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('120').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('120'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('lagu YouTube bisa ganti bahasa lirik', (tester) async {
      await _open(tester, styleApi: const _FakeApi());

      await tester.tap(find.text('YOUTUBE'));
      await tester.pump();
      await tester.enterText(
        find.byType(TextField).first,
        'https://youtu.be/uji',
      );
      await tester.tap(find.text('AMBIL LAGU'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('en · resmi'), findsOneWidget);
      expect(find.text('id'), findsOneWidget);

      await tester.tap(find.text('id'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.textContaining('terjemahan id'), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  });
}
