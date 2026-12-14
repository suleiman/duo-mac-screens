"""Draws Foldside's app icon — the folding duo screens as a white mark with a blue dot — at
1024 px, full bleed for iOS, into the asset catalogue. Shares the family look of the other
custom apps: the same charcoal gradient, off-white imagery and blue accent dot as InkBoard.
  python scripts/make-icon.py   (needs Pillow)"""
import pathlib
from PIL import Image, ImageDraw

S, K = 1024, 4                       # final size, supersampling
W = S * K
OUT = pathlib.Path(__file__).resolve().parent.parent / "Foldside/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png"

# Family palette (matches scripts/make-icon.py in the other custom apps).
TOP, BOTTOM = (46, 47, 54), (24, 25, 30)   # charcoal gradient, top to bottom
INK = (243, 244, 247)                       # off-white imagery
BLUE = (79, 134, 247)                       # accent dot

img = Image.new("RGB", (W, W))
d = ImageDraw.Draw(img)
for y in range(W):
    t = y / (W - 1)
    d.line([(0, y), (W, y)], fill=tuple(int(TOP[i] + (BOTTOM[i] - TOP[i]) * t) for i in range(3)))

def panel(cx_frac, top_frac, bottom_frac, half_w_frac, tilt):
    """One screen: a rounded rectangle, drawn on its own layer and tilted about its inner-bottom
    corner so the pair opens like a held foldable. tilt is degrees (left panel +, right panel -)."""
    cx, top, bottom, half = cx_frac * W, top_frac * W, bottom_frac * W, half_w_frac * W
    pad = int(0.18 * W)
    layer = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    ld = ImageDraw.Draw(layer)
    ld.rounded_rectangle((cx - half, top, cx + half, bottom), radius=0.05 * W, fill=INK + (255,))
    pivot = (cx + (half if tilt > 0 else -half), bottom)   # the fold edge, at the bottom
    layer = layer.rotate(tilt, resample=Image.BICUBIC, center=pivot)
    img.paste(INK, (0, 0), layer)

# Two panels opening from a central hinge at the bottom, like a foldable held up.
panel(0.395, 0.225, 0.715, 0.140, tilt=6)    # left screen
panel(0.605, 0.225, 0.715, 0.140, tilt=-6)   # right screen

# The blue dot — the live connection, floating in the lower right like the family's accent.
cx, cy, r = 0.795 * W, 0.775 * W, 0.058 * W
d.ellipse((cx - r, cy - r, cx + r, cy + r), fill=BLUE)

img = img.resize((S, S), Image.LANCZOS)
img.save(OUT)
print("wrote", OUT)
