import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:zavedown/services/fgsi_lyric_style.dart';

void main() {
  test('builds a FGSI task from the documented nested response', () {
    final task = FgsiTask.fromJson(
      jsonDecode('''
      {"ok":true,"task":{"id":"tsk_abc","status":"queued","pollUrl":"/tasks/tsk_abc"}}
    ''') as Map<String, dynamic>,
    );
    expect(task.id, 'tsk_abc');
    expect(task.status, 'queued');
    expect(task.pollUrl, '/tasks/tsk_abc');
  });

  test('reads download URL when task completes', () {
    final task = FgsiTask.fromJson(
      jsonDecode('''
      {"ok":true,"task":{"id":"tsk_abc","status":"done","downloadUrl":"/files/tsk_abc/video.mp4"}}
    ''') as Map<String, dynamic>,
    );
    expect(task.status, 'done');
    expect(task.downloadUrl, '/files/tsk_abc/video.mp4');
  });
}
