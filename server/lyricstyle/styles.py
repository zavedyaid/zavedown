"""Katalog style video lirik (buatan sendiri, PIL). Tiap style = palet + layout + efek."""
from PIL import Image, ImageDraw, ImageFont, ImageFilter

FONT_MONO = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"
FONT_MONO_B = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf"
FONT_SANS_B = "/root/.fonts/Poppins-Bold.ttf"
FONT_SANS_M = "/root/.fonts/Poppins-Medium.ttf"

PALETTES = {
    "oled":   {"bg": (0, 0, 0),       "fg": (235, 240, 255), "acc": (120, 200, 255), "dim": (110, 120, 140)},
    "neon":   {"bg": (8, 6, 20),      "fg": (255, 255, 255), "acc": (255, 60, 190),  "dim": (90, 60, 120)},
    "cream":  {"bg": (246, 239, 226), "fg": (32, 28, 24),    "acc": (196, 90, 50),   "dim": (160, 150, 135)},
    "forest": {"bg": (12, 24, 18),    "fg": (226, 240, 220), "acc": (120, 220, 140), "dim": (60, 90, 70)},
    "sunset": {"bg": (30, 10, 20),    "fg": (255, 236, 220), "acc": (255, 150, 60),  "dim": (120, 70, 80)},
    "mono":   {"bg": (18, 18, 18),    "fg": (240, 240, 240), "acc": (255, 214, 0), "dim": (110, 110, 110)},
}

LAYOUTS = ["center", "code", "tag"]   # center = lirik besar tengah; code = gutter nomor baris; tag = judul pojok
EFFECTS = ["none", "glow"]

def catalog():
    out = []
    for pal in PALETTES:
        for lay in LAYOUTS:
            for fx in EFFECTS:
                out.append({"id": f"{pal}-{lay}-{fx}", "palette": pal, "layout": lay, "fx": fx})
    return out

def _font(path, size):
    return ImageFont.truetype(path, size)

def fit_font(path, text, max_w, start, minimum=28, spacing=12):
    """Kecilkan font sampai baris terpanjang muat di max_w (tidak pernah terpotong)."""
    size = start
    while size > minimum:
        f = _font(path, size)
        probe = ImageDraw.Draw(Image.new("RGB", (1, 1)))
        w = max(probe.textbbox((0, 0), ln, font=f)[2] for ln in text.split("\n"))
        if w <= max_w:
            return f
        size -= 2
    return _font(path, minimum)

def render_frame(style, text, title="", W=720, H=1280, line_no=1):
    """Satu frame still. Mengembalikan PIL Image RGB."""
    p = PALETTES[style["palette"]]
    img = Image.new("RGB", (W, H), p["bg"])
    d = ImageDraw.Draw(img)
    lay = style["layout"]
    if lay == "code":
        d.rectangle([0, 0, W, 96], fill=tuple(min(255, c + 14) for c in p["bg"]))
        d.text((32, 30), title or "lirik.ts", font=_font(FONT_MONO, 30), fill=p["dim"])
        for i in range(3):
            y = 260 + i * 62
            d.text((30, y), f"{line_no + i:>2}", font=_font(FONT_MONO, 34), fill=p["dim"])
        body_font = fit_font(FONT_MONO_B, text, W - 160, 52, minimum=24)
        d.text((120, 380), "const lirik = `", font=_font(FONT_MONO, 34), fill=p["acc"])
        d.text((120, 470), text, font=body_font, fill=p["fg"])
        d.text((120, 580), "`;", font=_font(FONT_MONO, 34), fill=p["acc"])
    elif lay == "tag":
        d.text((48, 60), (title or "LIRIK").upper(), font=_font(FONT_SANS_M, 30), fill=p["acc"])
        d.rectangle([48, 110, 120, 116], fill=p["acc"])
        f = fit_font(FONT_SANS_B, text, W - 96, 74)
        d.multiline_text((48, H // 2 - 80), text, font=f, fill=p["fg"], spacing=14)
    else:  # center
        f = fit_font(FONT_SANS_B, text, W - 80, 84)
        bbox = d.multiline_textbbox((0, 0), text, font=f, spacing=12, align="center")
        tw = bbox[2] - bbox[0]; th = bbox[3] - bbox[1]
        d.multiline_text(((W - tw) // 2, (H - th) // 2), text, font=f, fill=p["fg"], spacing=12, align="center")
        d.text((W // 2 - 60, H - 120), title or "", font=_font(FONT_SANS_M, 28), fill=p["dim"])
    if style["fx"] == "glow":
        glow = img.filter(ImageFilter.GaussianBlur(10))
        img = Image.blend(img, Image.composite(glow, img, glow.convert("L")), 0.6)
    return img
