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
import subprocess
import sys
import tempfile
import time
import wave

import numpy as np
from faster_whisper import WhisperModel

FFMPEG = os.environ.get("FFMPEG", "ffmpeg")
MODEL = os.environ.get("WHISPER_MODEL", "small")
CACHE = os.environ.get("WHISPER_CACHE", "/root/.cache/huggingface/hub")
MAX_SECONDS = float(os.environ.get("WHISPER_MAX_SECONDS", "300"))
MAX_CHARS = 42
PAUSE = 0.75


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
        if cur is None:
            cur = {"t": w["t"], "text": w["w"].strip()}
        else:
            cur["text"] = join(cur["text"], w["w"])
        nxt = words[i + 1] if i + 1 < len(words) else None
        gap = (nxt["t"] - w["t"]) if nxt else 99.0
        text = cur["text"].strip()
        if (nxt is None or gap > PAUSE or len(text) > MAX_CHARS
                or (len(text) > 16 and text[-1] in ".,!?")):
            if text:
                lines.append({"t": round(cur["t"], 2), "text": text})
            cur = None
    return lines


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
    segments, info = model.transcribe(
        audio,
        language=lang,
        beam_size=1,
        vad_filter=True,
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
        lines = [{"t": float(s.start), "text": str(s.text or "").strip()} for s in segments if str(s.text or "").strip()]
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
