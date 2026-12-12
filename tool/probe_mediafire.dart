// Probe MediaFire lewat engine app (jalur HP langsung).
// jalan: /opt/flutter/bin/dart run tool/probe_mediafire.dart <link>
import 'dart:io';

import 'package:zavedown/services/engine.dart';

Future<void> main(List<String> args) async {
  final url = args.isEmpty
      ? 'https://www.mediafire.com/file/whvqvrdiy9j9yx4/Dru.Bo.2026.720p_sample.mkv/file'
      : args.first;
  final sw = Stopwatch()..start();
  try {
    final media = await DownloadEngine().resolve(url);
    sw.stop();
    print('OK ${sw.elapsedMilliseconds} ms  provider=${media.provider} '
        'platform=${media.platform}');
    print('title: ${media.title}');
    for (final d in media.downloads) {
      print('  ${d.label}  ${d.format}  ${d.size ?? '-'}  isFile=${d.isFile}');
      print('  ${d.url}');
    }
  } catch (e) {
    sw.stop();
    print('FAIL ${sw.elapsedMilliseconds} ms');
    print(e);
  }
  exit(0);
}
