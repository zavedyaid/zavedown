#!/usr/bin/env python3
"""Deteksi lirik dari audio (faster-whisper) -> baris bertimestamp.

Dipakai server lewat `POST /lyricstyle/api/transcribe`. Sengaja tidak memakai
PyAV bawaan faster-whisper (versi `av` di box ini tidak punya argumen
`metadata_errors`), jadi audio didecode sendiri dengan ffmpeg -> WAV 16 kHz
mono -> numpy float32.

Pemakaian:
  python3 transcribe.py <audio> [mulai_detik] [durasi_detik] [bahasa]
Keluaran (stdout, JSON):
  {"language":"en","seconds":12.3,"lines":[{"t":0.0,"text":"..."}]}
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import wave

import numpy as np
from faster_whisper import WhisperModel

try:  # faster-whisper >= 1.1
    from faster_whisper import BatchedInferencePipeline
except Exception:  # noqa: BLE001 - versi lama: tetap jalan tanpa batch
    BatchedInferencePipeline = None

FFMPEG = os.environ.get("FFMPEG", "ffmpeg")
MODEL = os.environ.get("WHISPER_MODEL", "small")
CACHE = os.environ.get("WHISPER_CACHE", "/root/.cache/huggingface/hub")
MAX_SECONDS = float(os.environ.get("WHISPER_MAX_SECONDS", "300"))
MAX_CHARS = 42
MIN_CHARS = 12
PAUSE = 1.1


def scrub(text: str) -> str:
    """Buang penanda musik `[Music]`, `♪`, dan spasi ganda."""
    t = re.sub(r"\[[^\]]*\]", " ", text)
    t = re.sub(r"[♪♫]", " ", t)
    return re.sub(r"\s+", " ", t).strip()


def decode(path: str, start: float, duration: float | None):
    tmp = tempfile.NamedTemporaryFile(suffix=".wav", delete=False).name
    cmd = [FFMPEG, "-v", "error", "-y"]
    if start > 0:
        cmd += ["-ss", str(start)]
    cmd += ["-i", path]
    if duration:
        cmd += ["-t", str(duration)]
    cmd += ["-vn", "-ac", "1", "-ar", "16000", "-f", "wav", tmp]
    subprocess.run(cmd, check=True)
    w = wave.open(tmp)
    frames = w.getnframes()
    sr = w.getframerate()
    audio = np.frombuffer(w.readframes(frames), dtype=np.int16).astype(np.float32) / 32768.0
    w.close()
    os.unlink(tmp)
    return audio, sr


def join(prev: str, word: str) -> str:
    """Gabung kata tanpa menghilangkan spasi (segmen whisper kadang tanpa spasi)."""
    if not prev:
        return word
    if word[:1] in " ,.!?:;'\"-":
        return prev + word
    if prev.endswith((" ", "-", "'")):
        return prev + word
    return prev + " " + word


def group(words):
    """Kata bertimestamp -> baris pendek seperti caption: jeda / panjang / tanda baca."""
    lines = []
    cur = None
    for i, w in enumerate(words):
        if cur is not None:
            cand = scrub(join(cur["text"], w["w"]))
            if len(cand) > MAX_CHARS:  # jangan sampai baris kelebihan 42 karakter
                text = scrub(cur["text"])
                if text:
                    lines.append({"t": round(cur["t"], 2), "text": text})
                cur = {"t": w["t"], "text": w["w"].strip()}
            else:
                cur["text"] = join(cur["text"], w["w"])
        else:
            cur = {"t": w["t"], "text": w["w"].strip()}
        nxt = words[i + 1] if i + 1 < len(words) else None
        gap = (nxt["t"] - w["t"]) if nxt else 99.0
        text = scrub(cur["text"])
        if nxt is None or gap > PAUSE or (len(text) > 16 and text[-1] in ".,!?"):
            if text and (not lines or lines[-1]["text"] != text):
                lines.append({"t": round(cur["t"], 2), "text": text})
            cur = None
    # rapikan: nyanyian sering memecah baris jadi "We're" + "no strangers to love";
    # potongan pendek digabung ke baris berikutnya selama jedanya dekat.
    merged = []
    i = 0
    while i < len(lines):
        ln = dict(lines[i])
        while (len(ln["text"]) < MIN_CHARS and i + 1 < len(lines)
               and lines[i + 1]["t"] - ln["t"] < 3.0
               and len(ln["text"]) + 1 + len(lines[i + 1]["text"]) <= MAX_CHARS):
            i += 1
            ln["text"] = (ln["text"] + " " + lines[i]["text"]).strip()
        if not merged or merged[-1]["text"] != ln["text"]:
            merged.append(ln)
        i += 1
    return merged


def main():
    if len(sys.argv) < 2:
        print(json.dumps({"error": "pakai: transcribe.py <audio> [mulai] [durasi] [bahasa]"}))
        return 2
    if sys.argv[1] == "--detect":
        path = sys.argv[2]
        if not os.path.exists(path):
            print(json.dumps({"error": "audio tidak ada"}))
            return 2
        audio, sr = decode(path, 0, 30)
        model = WhisperModel("tiny", device="cpu", compute_type="int8", download_root=CACHE)
        try:
            lang, prob, _ = model.detect_language(audio)
        except Exception as exc:  # noqa: BLE001 - versi lama balikin 2 nilai
            print(json.dumps({"error": str(exc)}))
            return 2
        print(json.dumps({"language": lang, "probability": round(float(prob), 3)}))
        return 0
    path = sys.argv[1]
    start = float(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[2] else 0.0
    duration = float(sys.argv[3]) if len(sys.argv) > 3 and sys.argv[3] else None
    lang = sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] not in ("", "auto") else None
    if not os.path.exists(path):
        print(json.dumps({"error": "audio tidak ada"}))
        return 2
    t0 = time.time()
    audio, sr = decode(path, start, duration)
    if len(audio) > MAX_SECONDS * sr:
        audio = audio[: int(MAX_SECONDS * sr)]
    if len(audio) < sr * 0.2:
        print(json.dumps({"error": "audio terlalu pendek"}))
        return 2
    model = WhisperModel(MODEL, device="cpu", compute_type="int8", download_root=CACHE)
    # Bahasa: deteksi sendiri kalau klien tidak menentukan. Whisper rutin salah
    # menebak lagu Indonesia sebagai "jw"/"su", dan kalau itu diteruskan hasilnya
    # jadi halusinasi bahasa Inggris — jadi tebakan regional dipetakan ke "id".
    if not lang:
        try:
            guess, _prob, _rest = model.detect_language(audio[: sr * 30])
            guess = str(guess or "").lower()
            lang = "id" if guess in ("jw", "su") else (guess or None)
        except Exception:  # noqa: BLE001 - deteksi opsional
            lang = None
    # vad_filter WAJIB mati: silero VAD menganggap suara nyanyi sebagai bukan
    # ucapan, jadi 30 detik lagu menghasilkan 0 baris tanpa error apa pun.
    # `no_speech_threshold` juga jangan dipakai sebagai filter: segmen bernyanyi
    # tetap dilaporkan dengan no_speech_prob ~0.9, jadi memfilternya = kosong.
    # BatchedInferencePipeline beberapa jendela 28 detik sekaligus
    # (~1.8x lebih cepat di CPU). Pipeline ini butuh daftar clip sendiri karena
    # VAD dimatikan; jendela dibuat <=28 detik supaya tidak terpotong di 30s.
    # Hasil dua jalur tetap identik bentuknya, jadi `group()` tidak berubah.
    segments = None
    info = None
    if BatchedInferencePipeline is not None and os.environ.get("WHISPER_BATCH", "1") != "0":
        try:
            dur = len(audio) / sr
            clips = [{"start": i * 28.0, "end": min(dur, (i + 1) * 28.0)} for i in range(int(dur // 28) + 1) if i * 28.0 < dur]
            pipe = BatchedInferencePipeline(model)
            segments, info = pipe.transcribe(
                audio,
                language=lang,
                beam_size=1,
                vad_filter=False,
                condition_on_previous_text=False,
                word_timestamps=True,
                batch_size=int(os.environ.get("WHISPER_BATCH_SIZE", "8")),
                clip_timestamps=clips,
            )
        except Exception:  # noqa: BLE001 - versi faster-whisper lama / clip kosong
            segments, info = None, None
    if segments is None:
        segments, info = model.transcribe(
            audio,
            language=lang,
            beam_size=1,
            vad_filter=False,
            condition_on_previous_text=False,
            word_timestamps=True,
        )
    words = []
    for seg in segments:
        for w in (seg.words or []):
            text = str(w.word or "")
            if not text.strip():
                continue
            words.append({"t": float(w.start), "w": text})
    if not words:
        lines = []
        for s in segments:
            text = scrub(str(s.text or ""))
            if text:
                lines.append({"t": float(s.start), "text": text})
    else:
        lines = group(words)
    print(json.dumps({
        "language": getattr(info, "language", None),
        "seconds": round(time.time() - t0, 1),
        "lines": lines,
    }, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
