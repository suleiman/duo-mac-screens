"""Draws Foldside's app icon — the folding duo screens as a white mark cradling a mini computer
screen, with a blue dot — and writes the full iOS icon set into the asset catalogue. Shares the
family look of the other custom apps: the same charcoal gradient, off-white imagery and blue accent
dot as InkBoard.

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
INK = (243, 244, 247)                       # off-white imagery
BLUE = (79, 134, 247)                       # accent dot

img = Image.new("RGB", (W, W))
d = ImageDraw.Draw(img)
for y in range(W):
    t = y / (W - 1)
    d.line([(0, y), (W, y)], fill=tuple(int(TOP[i] + (BOTTOM[i] - TOP[i]) * t) for i in range(3)))
bg = img.copy()                       # the bare gradient, for cutting negative-space imagery back out

def panel(cx_frac, top_frac, bottom_frac, half_w_frac, tilt):
    """One screen: a rounded rectangle, drawn on its own layer and tilted about its inner-bottom
    corner so the pair opens like a held foldable. tilt is degrees (left panel +, right panel -)."""
    cx, top, bottom, half = cx_frac * W, top_frac * W, bottom_frac * W, half_w_frac * W
    layer = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    ld = ImageDraw.Draw(layer)
    ld.rounded_rectangle((cx - half, top, cx + half, bottom), radius=0.05 * W, fill=INK + (255,))
    pivot = (cx + (half if tilt > 0 else -half), bottom)   # the fold edge, at the bottom
    layer = layer.rotate(tilt, resample=Image.BICUBIC, center=pivot)
    img.paste(INK, (0, 0), layer)

# Two panels opening from a central hinge at the bottom, like a foldable held up.
panel(0.395, 0.225, 0.715, 0.140, tilt=6)    # left screen
panel(0.605, 0.225, 0.715, 0.140, tilt=-6)   # right screen

# A mini computer screen cradled in the interior: a monitor's glass and stand, cut from the
# off-white so the charcoal shows through (the family's negative-space imagery). The surrounding
# white reads as the bezel; the neck and base make it unmistakably a desktop screen, not a window.
screen = Image.new("L", (W, W), 0)
sd = ImageDraw.Draw(screen)
sd.rounded_rectangle((0.362 * W, 0.392 * W, 0.638 * W, 0.566 * W), radius=0.024 * W, fill=255)  # glass
sd.rectangle((0.483 * W, 0.566 * W, 0.517 * W, 0.606 * W), fill=255)                             # neck
sd.rounded_rectangle((0.430 * W, 0.606 * W, 0.570 * W, 0.632 * W), radius=0.012 * W, fill=255)   # base
img.paste(bg, (0, 0), screen)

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
