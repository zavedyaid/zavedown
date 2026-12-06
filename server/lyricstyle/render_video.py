"""Renderer video lirik: frame PIL -> ffmpeg pipe (+ audio opsional).
lines: [{"t": detik, "text": "..."}], tiap baris tampil sampai baris berikutnya (atau end)."""
import subprocess, sys, os, time
sys.path.insert(0, os.path.dirname(__file__))
from styles import render_frame, catalog

FFMPEG = os.environ.get("FFMPEG", "ffmpeg")

def line_at(lines, t):
    cur = None
    for ln in lines:
        if ln["t"] <= t: cur = ln
        else: break
    return cur

def render(lines, style_id, out_path, duration, fps=30, W=720, H=1280, audio=None, title="lirik", start=0.0):
    style = next(s for s in catalog() if s["id"] == style_id)
    cmd = [FFMPEG, "-y", "-loglevel", "error",
           "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{W}x{H}", "-r", str(fps), "-i", "-"]
    if audio:
        # start = detik awal lagu yang dipakai; potong audio sepanjang video.
        if start and start > 0:
            cmd += ["-ss", f"{start:.3f}"]
        cmd += ["-i", audio, "-map", "0:v", "-map", "1:a", "-c:a", "aac", "-b:a", "128k", "-shortest"]
    cmd += ["-c:v", "libx264", "-preset", "veryfast", "-crf", "24", "-pix_fmt", "yuv420p", "-movflags", "+faststart", out_path]
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE)
    n = int(duration * fps)
    cache = {}
    step = max(1, n // 20)   # ~20 laporan progres untuk server
    for i in range(n):
        t = i / fps
        ln = line_at(lines, t)
        key = ln["text"] if ln else ""
        if key not in cache:
            cache.clear()
            cache[key] = render_frame(style, ln["text"] if ln else " ", title=title, W=W, H=H, line_no=(lines.index(ln) + 1) if ln else 1).tobytes()
        p.stdin.write(cache[key])
        if i % step == 0:
            sys.stderr.write(f"progress {i}/{n}\n")
            sys.stderr.flush()
    p.stdin.close(); p.wait()
    return p.returncode
