import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zavedown/core/theme.dart';
import 'package:zavedown/screens/lyric_studio_screen.dart';
import 'package:zavedown/services/lyric_style.dart';

void main() {
  testWidgets('grid style menampilkan semua style dan bisa dipilih', (tester) async {
    final picked = <String>[];
    final styles = [
      const LyricStyle(id: 'oled-center-none', palette: 'oled', layout: 'center', fx: 'none'),
      const LyricStyle(id: 'neon-code-glow', palette: 'neon', layout: 'code', fx: 'glow'),
      const LyricStyle(id: 'cream-tag-glow', palette: 'cream', layout: 'tag', fx: 'glow'),
      const LyricStyle(id: 'forest-center-none', palette: 'forest', layout: 'center', fx: 'none'),
    ];

    await tester.pumpWidget(
      MaterialApp(
        theme: ZavTheme.light(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: LyricStyleGrid(
              styles: styles,
              selected: 'neon-code-glow',
              // Thumbnail tidak diambil dari jaringan di test.
              previewUrl: (id) => 'about:blank',
              onPick: picked.add,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // Semua label style ada, tidak ada overflow/layout error.
    expect(find.text('OLED · Tengah'), findsOneWidget);
    expect(find.text('Neon · Editor'), findsOneWidget);
    expect(find.text('Krem · Judul'), findsOneWidget);
    expect(find.text('Hutan · Tengah'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Krem · Judul'));
    expect(picked, ['cream-tag-glow']);
  });

  testWidgets('grid kosong tidak melempar error', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ZavTheme.light(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: LyricStyleGrid(
              styles: const [],
              selected: null,
              previewUrl: (id) => 'about:blank',
              onPick: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  test('label style Indonesia dipetakan dari id', () {
    expect(
      const LyricStyle(id: 'x', palette: 'oled', layout: 'center', fx: 'glow').paletteLabel,
      'OLED',
    );
    expect(
      const LyricStyle(id: 'x', palette: 'sunset', layout: 'tag', fx: 'none').fxLabel,
      'Polos',
    );
  });
}
