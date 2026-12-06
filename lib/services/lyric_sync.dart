/// Utilitas lirik: parse LRC bertimestamp atau teks polos, dan hitung durasi.
///
/// Video lirik butuh daftar `(detik, baris)`. Lagu dari internet biasanya
/// datang sebagai `.lrc` (`[00:12.34] teks`) tapi user juga sering menempel
/// lirik polos tanpa waktu — itu dibagi rata sepanjang lagu supaya tetap
/// bisa dirender.
library;

/// Satu baris lirik + waktu mulainya (detik).
typedef LyricLine = MapEntry<double, String>;

final RegExp _stamp = RegExp(
  r'^\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]\s*(.*)$',
);

/// Tag metadata LRC (`[ar:Artis]`, `[ti:Judul]`, `[offset:250]`, ...).
/// Bukan lirik — harus dibuang sebelum baris polos dibagi rata.
final RegExp _idTag = RegExp(
  r'^\[(ar|ti|al|au|by|offset|length|re|ve|tool):.*\]$',
  caseSensitive: false,
);

/// Parse teks lirik jadi baris bertimestamp, urut naik, tanpa baris kosong.
///
/// - Kalau ada penanda `[mm:ss.xx]`, waktu dipakai apa adanya (LRC standar;
///   satu baris boleh punya beberapa timestamp, semuanya jadi entri sendiri).
/// - Kalau tidak ada penanda sama sekali, [duration] dipakai membagi rata:
///   baris ke-i mulai di `i * duration / n`. Tanpa [duration] dipakai 3,5
///   detik per baris (tempo balada yang umum).
List<LyricLine> parseLyrics(String text, {double? duration}) {
  final raw = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');

  final timed = <LyricLine>[];
  final plain = <String>[];
  for (final line in raw) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    if (_idTag.hasMatch(trimmed)) continue;
    final m = _stamp.firstMatch(trimmed);
    if (m == null) {
      plain.add(trimmed);
      continue;
    }
    final min = int.parse(m.group(1)!);
    final sec = int.parse(m.group(2)!);
    final frac = m.group(3);
    var ms = (min * 60 + sec).toDouble();
    if (frac != null) {
      // `.5` = 500 ms, `.50` = 500 ms, `.500` = 500 ms.
      final padded = frac.padRight(3, '0').substring(0, 3);
      ms += int.parse(padded) / 1000.0;
    }
    final body = m.group(4)!.trim();
    if (body.isEmpty) continue; // timestamp tanpa teks (mis. penanda offset)
    timed.add(LyricLine(ms.toDouble(), body));
  }

  if (timed.isNotEmpty) {
    timed.sort((a, b) => a.key.compareTo(b.key));
    return _dedupe(timed);
  }

  if (plain.isEmpty) return const [];
  final per = duration != null && duration > 0 ? duration / plain.length : 3.5;
  return [for (var i = 0; i < plain.length; i++) LyricLine(i * per, plain[i])];
}

/// Baris lirik yang sedang berbunyi di detik [pos] (null kalau belum masuk).
///
/// Dipakai preview lagu: begitu audio digeser/di-skip, baris yang tampil ikut
/// baris pada posisi baru, bukan baris pertama lagu.
LyricLine? activeLyricLine(List<LyricLine> lines, double pos) {
  LyricLine? hit;
  for (final line in lines) {
    if (line.key <= pos + 0.05) {
      hit = line;
    } else {
      break;
    }
  }
  return hit;
}

/// Buang entri dengan waktu sama (LRC sering punya terjemahan dobel).
List<LyricLine> _dedupe(List<LyricLine> lines) {
  final out = <LyricLine>[];
  for (final line in lines) {
    if (out.isNotEmpty && (line.key - out.last.key).abs() < 0.001) {
      out[out.length - 1] = line; // teks terakhir menang
    } else {
      out.add(line);
    }
  }
  return out;
}

/// Kebalikan [parseLyrics]: baris bertimestamp -> teks LRC `[mm:ss.xx] teks`.
///
/// Dipakai untuk menulis hasil caption/whisper ke kotak lirik, supaya user
/// masih bisa menggeser satu baris sebelum render.
String formatLrc(List<LyricLine> lines) {
  final b = StringBuffer();
  for (final line in lines) {
    final total = line.key < 0 ? 0.0 : line.key;
    final min = total ~/ 60;
    var sec = ((total - min * 60) * 100).round() / 100;
    var mm = min;
    if (sec >= 60) {
      mm += 1;
      sec -= 60;
    }
    final secText = sec.toStringAsFixed(2).padLeft(5, '0');
    b.writeln('[${mm.toString().padLeft(2, '0')}:$secText] ${line.value}');
  }
  return b.toString().trimRight();
}

/// Lama tayang video: baris terakhir dapat [tail] detik, dibatasi [fallbackMin].
double lyricDuration(
  List<LyricLine> lines, {
  double tail = 4,
  double fallbackMin = 8,
}) {
  if (lines.isEmpty) return fallbackMin;
  final last = lines.last.key + tail;
  return last < fallbackMin ? fallbackMin : last;
}

/// Perkiraan tempo: baris tercepat yang masih masuk akal (detik).
const kMinLineGap = 0.4;

/// Buang baris yang jaraknya terlalu rapat supaya tidak berkedip di video.
List<LyricLine> smoothLines(
  List<LyricLine> lines, {
  double minGap = kMinLineGap,
}) {
  final out = <LyricLine>[];
  for (final line in lines) {
    if (out.isNotEmpty && line.key - out.last.key < minGap) continue;
    out.add(line);
  }
  return out;
}
