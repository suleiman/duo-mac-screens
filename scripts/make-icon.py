"""Draws Foldside's app icon — the foldable opened flat, its off-white screen showing a remote
desktop (wallpaper, a menu bar, a window with the three traffic-light buttons and a dock), with the
family's blue connection dot — and writes the full iOS icon set into the asset catalogue. An empty
monitor glyph read as abstract "two cards"; an actual desktop on the screen says "view another
computer" at a glance. It keeps the family's charcoal gradient, off-white body and blue accent.

Every size iOS asks for is emitted as its own file (not one 1024 for Xcode to downscale), so the
Home Screen and Spotlight get a real @3x (180 px) icon on the iPhone Duo's 3× screens — a single
1024 "any appearance" icon left some devices with no Home Screen rendition and a blank tile.
  python scripts/make-icon.py   (needs Pillow)"""
import json
import pathlib
from PIL import Image, ImageDraw

S, K = 1024, 4                       # master size, supersampling
W = S * K
ICONSET = pathlib.Path(__file__).resolve().parent.parent / "Foldside/Resources/Assets.xcassets/AppIcon.appiconset"

# Family palette (matches scripts/make-icon.py in the other custom apps).
TOP, BOTTOM = (46, 47, 54), (24, 25, 30)   # charcoal gradient, top to bottom
INK = (243, 244, 247)                       # off-white body/bezel
BLUE = (79, 134, 247)                       # accent dot

img = Image.new("RGB", (W, W))
d = ImageDraw.Draw(img)
for y in range(W):
    t = y / (W - 1)
    d.line([(0, y), (W, y)], fill=tuple(int(TOP[i] + (BOTTOM[i] - TOP[i]) * t) for i in range(3)))

# The foldable, opened flat and held in landscape: one off-white body (the two halves now read as a
# single surface with only a faint crease at the hinge) whose screen shows a remote desktop. The
# off-white border reads as the bezel.
BODY = (0.150, 0.245, 0.850, 0.655)                                   # outer rect, fractions of W
RADIUS = 0.050                                                        # body corner radius
INSET = 0.024                                                         # bezel thickness
d.rounded_rectangle([c * W for c in BODY], radius=RADIUS * W, fill=INK)

sx0, sy0 = (BODY[0] + INSET) * W, (BODY[1] + INSET) * W               # screen glass, inside the bezel
sx1, sy1 = (BODY[2] - INSET) * W, (BODY[3] - INSET) * W

# The desktop is drawn opaque on its own layer, then pasted through a rounded mask so it stops at the
# screen's rounded corners.
desk = Image.new("RGBA", (W, W), (0, 0, 0, 0))
dd = ImageDraw.Draw(desk)

# Wallpaper: a blue desktop gradient, lighter at the top.
WTOP, WBOT = (150, 182, 250), (60, 104, 206)
for y in range(int(sy0), int(sy1)):
    t = (y - sy0) / (sy1 - sy0)
    dd.line([(sx0, y), (sx1, y)], fill=tuple(int(WTOP[i] + (WBOT[i] - WTOP[i]) * t) for i in range(3)) + (255,))

# A faint fold crease down the hinge, behind the window — a whisper of the foldable, not a seam that
# splits the picture into two cards.
dd.line((0.500 * W, sy0, 0.500 * W, sy1), fill=(52, 92, 188, 255), width=max(1, int(0.0022 * W)))

# Menu bar across the top.
dd.rectangle((sx0, sy0, sx1, sy0 + 0.028 * W), fill=(246, 247, 251, 255))

# A desktop window with the three traffic-light buttons and a few lines of content.
wx0, wy0, wx1, wy1 = 0.300 * W, 0.360 * W, 0.600 * W, 0.560 * W
dd.rounded_rectangle((wx0, wy0, wx1, wy1), radius=0.016 * W, fill=(250, 250, 252, 255))
dd.line((wx0, wy0 + 0.034 * W, wx1, wy0 + 0.034 * W), fill=(224, 225, 231, 255), width=max(1, int(0.002 * W)))
for i, col in enumerate([(255, 95, 87), (254, 188, 46), (40, 200, 64)]):
    tcx, tcy, tr = wx0 + 0.022 * W + i * 0.024 * W, wy0 + 0.017 * W, 0.008 * W
    dd.ellipse((tcx - tr, tcy - tr, tcx + tr, tcy + tr), fill=col + (255,))
for j in range(3):
    ly = wy0 + 0.056 * W + j * 0.028 * W
    dd.rounded_rectangle((wx0 + 0.022 * W, ly, wx0 + (0.022 + 0.20 - j * 0.03) * W, ly + 0.010 * W),
                         radius=0.005 * W, fill=(222, 224, 231, 255))

# Dock along the bottom, with a row of app tiles.
dkx0, dkx1 = 0.360 * W, 0.640 * W
dky1, dkh = sy1 - 0.016 * W, 0.044 * W
dd.rounded_rectangle((dkx0, dky1 - dkh, dkx1, dky1), radius=0.016 * W, fill=(236, 240, 250, 255))
tiles = [(79, 134, 247), (52, 199, 89), (255, 149, 10), (255, 69, 58)]
tile, gap = 0.028 * W, 0.010 * W
startx = (dkx0 + dkx1) / 2 - (len(tiles) * tile + (len(tiles) - 1) * gap) / 2
ty0 = dky1 - dkh / 2 - tile / 2
for i, col in enumerate(tiles):
    tx = startx + i * (tile + gap)
    dd.rounded_rectangle((tx, ty0, tx + tile, ty0 + tile), radius=0.006 * W, fill=col + (255,))

mask = Image.new("L", (W, W), 0)
ImageDraw.Draw(mask).rounded_rectangle((sx0, sy0, sx1, sy1), radius=(RADIUS - INSET) * W, fill=255)
img.paste(desk, (0, 0), mask)

# The blue dot — the live connection, floating in the lower right like the family's accent.
cx, cy, r = 0.795 * W, 0.775 * W, 0.058 * W
d.ellipse((cx - r, cy - r, cx + r, cy + r), fill=BLUE)

# Every rendition iOS asks for, as (idiom, point size, scale). The marketing 1024 keeps the name
# AppIcon.png; the rest are named by their pixel size and shared between entries of equal size.
SPECS = [
    ("iphone", 20, 2), ("iphone", 20, 3),
    ("iphone", 29, 2), ("iphone", 29, 3),
    ("iphone", 40, 2), ("iphone", 40, 3),
    ("iphone", 60, 2), ("iphone", 60, 3),
    ("ipad", 20, 1), ("ipad", 20, 2),
    ("ipad", 29, 1), ("ipad", 29, 2),
    ("ipad", 40, 1), ("ipad", 40, 2),
    ("ipad", 76, 2),
    ("ipad", 83.5, 2),
    ("ios-marketing", 1024, 1),
]

def filename(px):
    return "AppIcon.png" if px == 1024 else f"icon-{px}.png"

# Render each distinct pixel size once from the supersampled master.
for px in sorted({int(round(size * scale)) for _, size, scale in SPECS}):
    img.resize((px, px), Image.LANCZOS).save(ICONSET / filename(px))

images = []
for idiom, size, scale in SPECS:
    px = int(round(size * scale))
    label = f"{size:g}x{size:g}"
    images.append({"filename": filename(px), "idiom": idiom, "scale": f"{scale}x", "size": label})
(ICONSET / "Contents.json").write_text(
    json.dumps({"images": images, "info": {"author": "xcode", "version": 1}}, indent=2) + "\n")

print("wrote", len({filename(int(round(s * sc))) for _, s, sc in SPECS}), "icons +", ICONSET / "Contents.json")
