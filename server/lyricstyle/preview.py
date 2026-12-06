import sys, os
sys.path.insert(0, os.path.dirname(__file__))
from styles import catalog, render_frame
out = os.path.join(os.path.dirname(__file__), "previews")
os.makedirs(out, exist_ok=True)
for st in catalog():
    im = render_frame(st, "Do you think I have\nforgotten?", title="about-you", line_no=12)
    im.save(os.path.join(out, st["id"] + ".jpg"), quality=85)
print(len(catalog()))
