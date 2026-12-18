"""Draws Foldside's app icon — the device opened flat, its off-white screen filled edge to edge with
a remote PC desktop (one continuous wallpaper, an app window and a full-width taskbar), with the
family's blue connection dot — and writes the full iOS icon set into the asset catalogue. The screen
is a single desktop with no seam down the middle, so it reads as "viewing another computer" at a
glance rather than as two blank cards. It keeps the family's charcoal gradient, off-white body and
blue accent.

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

# The device, opened flat and held in landscape: one off-white body whose screen is filled by a
# remote PC desktop. The off-white border reads as the bezel.
BODY = (0.150, 0.245, 0.850, 0.655)                                   # outer rect, fractions of W
RADIUS = 0.050                                                        # body corner radius
INSET = 0.020                                                         # bezel thickness (thin, so the screen dominates)
d.rounded_rectangle([c * W for c in BODY], radius=RADIUS * W, fill=INK)

sx0, sy0 = (BODY[0] + INSET) * W, (BODY[1] + INSET) * W               # screen glass, inside the bezel
sx1, sy1 = (BODY[2] - INSET) * W, (BODY[3] - INSET) * W
sw, sh = sx1 - sx0, sy1 - sy0                                         # screen size, for screen-relative placement

# The desktop is drawn opaque on its own layer, then pasted through a rounded mask so it stops at the
# screen's rounded corners.
desk = Image.new("RGBA", (W, W), (0, 0, 0, 0))
dd = ImageDraw.Draw(desk)

# Wallpaper: a blue desktop gradient, lighter at the top — one continuous surface from edge to edge,
# with no crease down the middle, so the screen reads as a single desktop and not two cards.
WTOP, WBOT = (150, 182, 250), (58, 102, 204)
for y in range(int(sy0), int(sy1)):
    t = (y - sy0) / sh
    dd.line([(sx0, y), (sx1, y)], fill=tuple(int(WTOP[i] + (WBOT[i] - WTOP[i]) * t) for i in range(3)) + (255,))

# A desktop app window: a title bar with three window buttons, a left sidebar and a few lines of
# content — the one clear "a program is open on that computer" cue that survives down to small sizes.
wx0, wy0 = sx0 + 0.20 * sw, sy0 + 0.14 * sh
wx1, wy1 = sx0 + 0.80 * sw, sy0 + 0.70 * sh
bar = 0.11 * (wy1 - wy0)                                              # title-bar height
dd.rounded_rectangle((wx0, wy0, wx1, wy1), radius=0.03 * sw, fill=(251, 251, 253, 255))
dd.line((wx0, wy0 + bar, wx1, wy0 + bar), fill=(223, 225, 232, 255), width=max(1, int(0.003 * sw)))
for i, col in enumerate([(255, 95, 87), (254, 188, 46), (40, 200, 64)]):
    tcx, tcy, tr = wx0 + 0.035 * sw + i * 0.040 * sw, wy0 + bar / 2, 0.014 * sw
    dd.ellipse((tcx - tr, tcy - tr, tcx + tr, tcy + tr), fill=col + (255,))
sbx = wx0 + 0.16 * (wx1 - wx0)                                        # left sidebar edge
dd.rectangle((wx0, wy0 + bar, sbx, wy1), fill=(238, 240, 246, 255))
for k in range(3):
    ry = wy0 + bar + 0.10 * (wy1 - wy0) + k * 0.085 * (wy1 - wy0)
    dd.rounded_rectangle((wx0 + 0.035 * sw, ry, sbx - 0.020 * sw, ry + 0.028 * (wy1 - wy0)),
                         radius=0.006 * sw, fill=(214, 218, 228, 255))
for j in range(4):                                                    # content lines in the main pane
    ly = wy0 + bar + 0.12 * (wy1 - wy0) + j * 0.14 * (wy1 - wy0)
    dd.rounded_rectangle((sbx + 0.035 * sw, ly, wx1 - (0.05 + j * 0.05) * sw, ly + 0.030 * (wy1 - wy0)),
                         radius=0.008 * sw, fill=(220, 223, 231, 255))

# Taskbar across the full width of the screen: a dark bar with a blue start button, a row of app
# buttons and a clock. Spanning the whole width reinforces that this is one screen, not two cards.
tbh = 0.13 * sh
tby0 = sy1 - tbh
dd.rectangle((sx0, tby0, sx1, sy1), fill=(26, 30, 40, 240))
oy = tby0 + tbh / 2
orb = tbh * 0.26
ocx = sx0 + 0.045 * sw + orb
dd.ellipse((ocx - orb, oy - orb, ocx + orb, oy + orb), fill=BLUE + (255,))
apps = [(226, 230, 238), (118, 162, 250), (120, 206, 140), (240, 170, 90)]
aw = tbh * 0.44
ax = ocx + orb + 0.045 * sw
for col in apps:
    dd.rounded_rectangle((ax, oy - aw / 2, ax + aw, oy + aw / 2), radius=0.006 * sw, fill=col + (255,))
    ax += aw + 0.025 * sw
for c in range(2):                                                    # a two-line "clock" at the right
    cly = oy - 0.018 * sh + c * 0.030 * sh
    dd.rounded_rectangle((sx1 - 0.12 * sw, cly, sx1 - 0.05 * sw, cly + 0.012 * sh),
                         radius=0.004 * sw, fill=(206, 212, 224, 255))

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
