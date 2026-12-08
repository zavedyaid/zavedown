import 'package:flutter_test/flutter_test.dart';
import 'package:zavedown/services/am_project.dart';

void main() {
  test('project AM diparse lengkap', () {
    final p = AmProject.fromJson({
      'id': 'abc123def456',
      'title': 'Lugu - 1519',
      'width': 1080,
      'height': 1080,
      'fps': 60,
      'durationMs': 17799,
      'audio': true,
      'layers': [
        {
          'id': 'L1',
          'type': 'shape',
          'name': 'foto.png',
          'startMs': 0,
          'endMs': 9149,
          'shape': 'rect',
          'hasMedia': true,
          'mediaType': 'image/png',
          'effects': ['fade', 'tile'],
        },
        {'id': 'L2', 'type': 'text', 'name': 'judul', 'startMs': 0, 'endMs': 3000, 'text': 'Halo'},
      ],
    });

    expect(p.durationSec, 18);
    expect(p.layers.length, 2);
    expect(p.layers.first.isImage, isTrue);
    expect(p.layers.first.effects, ['fade', 'tile']);
    expect(p.layers.last.text, 'Halo');
    expect(p.audio, isTrue);
  });

  test('layer video/null dikenali', () {
    final l = AmLayer.fromJson({
      'id': 'V1',
      'type': 'shape',
      'name': 'clip.mp4',
      'mediaType': 'video/mp4',
      'hasMedia': true,
    });
    expect(l.isVideo, isTrue);
    expect(l.isImage, isFalse);
    final n = AmLayer.fromJson({'id': 'N1', 'type': 'null', 'name': 'Null'});
    expect(n.isNull, isTrue);
  });

  test('job running/done/error', () {
    expect(const AmJob(state: 'queued', percent: 0).isRunning, isTrue);
    expect(const AmJob(state: 'rendering', percent: 42).isRunning, isTrue);
    expect(const AmJob(state: 'done', percent: 100).isDone, isTrue);
    expect(const AmJob(state: 'error', percent: 30).isError, isTrue);
    expect(const AmJob(state: 'idle', percent: 0).isRunning, isFalse);
  });

  test('URL preview & result membawa id', () {
    const api = AmProjectApi(base: 'https://contoh.test/ampreset');
    expect(api.previewUrl('abc123def456', atMs: 1200),
        'https://contoh.test/ampreset/api/am/preview?id=abc123def456&t=1200&height=720');
    expect(api.resultUrl('abc123def456'),
        'https://contoh.test/ampreset/api/am/result?id=abc123def456&backend=fast');
    expect(api.resultUrl('abc123def456', download: true), endsWith('&download=1'));
    expect(api.resultUrl('abc123def456', backend: 'engine'),
        contains('backend=engine'));
  });
}
