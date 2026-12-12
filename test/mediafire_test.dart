import 'package:flutter_test/flutter_test.dart';

import 'package:zavedown/services/platform.dart';
import 'package:zavedown/services/providers/direct.dart';
import 'package:zavedown/services/providers/mediafire.dart';

/// Potongan halaman MediaFire: tombol unduh berisi URL perantara (bukan link
/// akhir), dan link CDN baru muncul di halaman perantara itu.
const _filePage = '''
<div class="download_link" id="download_link">
<a class="input popsok" aria-label="Download file" href="//www.mediafire.com/file/abc123/File.zip/file?dkey=0ph5&amp;r=481"
target="_download481"
onclick="setTimeout(() => {if (typeof window.InfMediafireMobileFunc === 'function') window.InfMediafireMobileFunc();}, 1000)"
 id="downloadButton" rel="nofollow">
Download in a new tab (23.76MB)
</a>
</div>
''';

const _stepPage = '''
<a href="https://download2263.mediafire.com/tokenABC/abc123/File.zip">klik</a>
''';

void main() {
  test('mediafire: link file dikenali sebagai platform', () {
    expect(detectPlatform('https://www.mediafire.com/file/abc/File.zip/file'),
        PlatformKind.mediafire);
    expect(detectPlatform('https://download2263.mediafire.com/x/y/File.zip'),
        PlatformKind.mediafire);
    expect(platformLabel(PlatformKind.mediafire), 'mediafire');
  });

  test('mediafire: href tombol unduh + link CDN dari halaman perantara', () {
    expect(MediaFireProvider.downloadHref(_filePage),
        'https://www.mediafire.com/file/abc123/File.zip/file?dkey=0ph5&r=481');
    expect(MediaFireProvider.directLink(_stepPage),
        'https://download2263.mediafire.com/tokenABC/abc123/File.zip');
    expect(MediaFireProvider.directLink(_filePage), isNull);
    expect(
        MediaFireProvider.isDirect(
            'https://download2263.mediafire.com/x/y/File.zip'),
        isTrue);
    expect(MediaFireProvider.isDirect('https://www.mediafire.com/file/a/b'),
        isFalse);
  });

  test('mediafire: halaman tanpa tombol unduh -> null', () {
    expect(MediaFireProvider.downloadHref('<html>file removed</html>'), isNull);
  });

  test('direct: link file .zip jadi opsi File, bukan Video', () async {
    final media = await DirectMediaProvider().resolve('https://x.example/a.zip');
    expect(media.platform, 'file');
    expect(media.downloads.single.label, 'File · ZIP');
    expect(media.downloads.single.isVideo, isFalse);
    expect(media.downloads.single.isFile, isTrue);
  });
}
