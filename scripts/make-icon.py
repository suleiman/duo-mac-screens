"""Builds Foldside's app icon from the artwork in scripts/icon-source.png — the folded phone opened
like a tiny laptop, its screen filled with a remote PC desktop, on the family's charcoal background —
and writes the full iOS icon set into the asset catalogue.

Every size iOS asks for is emitted as its own file (not one 1024 for Xcode to downscale), so the
Home Screen and Spotlight get a real @3x (180 px) icon on the iPhone Duo's 3× screens — a single
1024 "any appearance" icon left some devices with no Home Screen rendition and a blank tile.

The source stays in the repo so the icon is reproducible; drop a new square image there and rerun.
  python scripts/make-icon.py   (needs Pillow)"""
import json
import pathlib
from PIL import Image

HERE = pathlib.Path(__file__).resolve().parent
SOURCE = HERE / "icon-source.png"
ICONSET = HERE.parent / "Foldside/Resources/Assets.xcassets/AppIcon.appiconset"

# Load the artwork, flatten to opaque RGB (iOS icons must carry no alpha) and centre-crop to a square
# so every rendition stays undistorted.
src = Image.open(SOURCE).convert("RGB")
side = min(src.size)
left, top = (src.width - side) // 2, (src.height - side) // 2
master = src.crop((left, top, left + side, top + side))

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

# Render each distinct pixel size once from the square master.
for px in sorted({int(round(size * scale)) for _, size, scale in SPECS}):
    master.resize((px, px), Image.LANCZOS).save(ICONSET / filename(px))

images = []
for idiom, size, scale in SPECS:
    px = int(round(size * scale))
    label = f"{size:g}x{size:g}"
    images.append({"filename": filename(px), "idiom": idiom, "scale": f"{scale}x", "size": label})
(ICONSET / "Contents.json").write_text(
    json.dumps({"images": images, "info": {"author": "xcode", "version": 1}}, indent=2) + "\n")

print("wrote", len({filename(int(round(s * sc))) for _, s, sc in SPECS}), "icons +", ICONSET / "Contents.json")
