# Foldside

A Remote Desktop (RDP) client built for **iPhone Duo**. It also works on any iPhone or iPad.
It connects straight to a Windows PC on port 3389 using the open-source
[FreeRDP 3](https://github.com/FreeRDP/FreeRDP) engine, with no relay server and no account.

## Built to iPhone Duo's displays

| Screen | Diagonal | Pixels | Density | Points (@3×) |
|---|---|---|---|---|
| Inner (open) | 7.6″ (7.58″ as a rectangle) | 1878 × 2670 | 430 ppi | 626 × 890 |
| Cover (closed) | 5.4″ (5.36″ as a rectangle) | 1398 × 2034 | 460 ppi | 466 × 678 |

Source: [Apple Tech Specs](https://support.apple.com/en-us/148588). The point sizes assume 3×
scale. Each half of the inner panel is about the size of the cover screen, which puts the hinge
across the middle of the long side. That is inferred from the geometry, not documented by Apple.
Everything is encoded in `Foldside/App/Models/DuoSpec.swift`.

| How you hold it | What Foldside does |
|---|---|
| Closed (cover, 466 × 678 pt) | Full-screen desktop, sized to the cover screen |
| Open like a book (890 × 626 pt landscape) | Full-screen desktop up to native 2670 × 1878 px (Retina) |
| Open, turned to portrait, half-closed (626 × 890 pt) | **Laptop layout by default**: desktop above the fold, trackpad and keys below, split exactly at the hinge |
| iPad | Treated as a tablet with no hinge; full screen by default |

## What it does

**Made for folding**
- **Resizes Windows to fit whichever screen you're using.** Folding or unfolding
  sends the new size over RDP's Display Control channel, so the Windows desktop
  reflows instead of letterboxing.
- **Laptop layout.** The desktop sits on the top half and a trackpad, click buttons
  and PC keys fill the bottom half. Hold the open phone half-folded and it works like a
  tiny laptop.
- **Remembers your layout** for each posture (folded or unfolded) and orientation.
  Pick Laptop once for "unfolded, landscape" and it comes back every time. iOS has no
  public hinge-angle API, so this is how half-folded use is handled.

**Touch input**
- **Touch mode:** tap to click, long-press to right-click, drag to drag.
- **Trackpad mode:** an on-screen cursor with acceleration; hold then slide to drag.
- Two-finger tap right-clicks. Two-finger drag scrolls with natural direction.
  Pinch zooms up to 6×. Three-finger drag pans. Three-finger tap toggles the keyboard.
- **Key strip** above the keyboard: Esc, Tab, sticky Ctrl/Alt/Shift/Win (tap once
  for the next key, tap again to lock), arrows with auto-repeat, Del/Home/End/PgUp/PgDn, and F1–F12.
- **Hardware keyboards** send real scancodes, so every shortcut works. Key repeat
  is handled in the app. ⌘ maps to the Windows key, or to Ctrl if you set it.
- **Bluetooth mouse or trackpad:** hover moves the pointer, buttons and scroll wheel work,
  and the iOS pointer is hidden so only the Windows cursor shows.

**Connection**
- NLA/CredSSP, TLS, and RD Gateway.
- Trust-on-first-use certificate check showing the fingerprint, with a loud warning if the
  certificate later changes.
- Passwords stored in the Keychain (this device only).
- The GFX pipeline with hardware H.264 (AVC420/AVC444 via VideoToolbox) or
  RemoteFX/progressive, and Metal rendering that uploads only the changed rectangles.
- When the app returns from the background it reconnects, and it pauses screen updates while
  in the background.
- A library of saved computers with live thumbnails.

## Project layout

```
Foldside/Bridge/RDPBridge.{h,c}   C facade over FreeRDP: session thread, frames, input, resize
Foldside/App/RDP/                 Swift session wrapper, scancode tables
Foldside/App/Desktop/             Metal renderer, gesture/keyboard view, key strip
Foldside/App/Session/             Session screen, control dock, laptop trackpad deck
Foldside/App/Library/             Computer list, editor, settings, setup guide
scripts/build-deps-ios.sh         Builds OpenSSL + FreeRDP static libs for iOS → Vendor/
scripts/test-bridge-linux.sh      Integration test of the bridge against FreeRDP's sample server
.github/workflows/build.yml       CI: bridge test + unsigned .ipa
project.yml                       XcodeGen spec (the .xcodeproj is generated)
```

## Building

### Option A: no Mac needed (GitHub Actions, then sideload from Windows)

1. Push this repo to GitHub (it can be private). The **Build** workflow runs on
   every push. The first run takes about 15 minutes; later runs reuse the cached dependencies.
2. Download `Foldside-unsigned.ipa` from the repo's **Releases → Foldside (latest build)**.
   Every push to `main` updates it.
3. On your Windows PC, install [Sideloadly](https://sideloadly.io). Plug in the iPhone,
   drag in `Foldside-unsigned.ipa` and sign in with your Apple ID.
   - With a free Apple ID the app must be re-signed every 7 days. With a paid Apple
     Developer account ($99/year) the signature lasts a year.
4. On the iPhone, open Settings › General › VPN & Device Management and trust your
   developer profile. Then go to Settings › Privacy & Security and turn on **Developer Mode**.

### Option B: on a Mac with Xcode 16+

```bash
brew install cmake ninja xcodegen
```

```bash
scripts/build-deps-ios.sh
```

```bash
xcodegen generate && open Foldside.xcodeproj
```

In Xcode, pick your team under Signing & Capabilities, change the bundle ID if needed,
then run it on your phone. For the Apple-silicon Simulator, build the dependencies with
`PLATFORM=SIMULATORARM64 scripts/build-deps-ios.sh`.

### Testing the RDP core on Linux

```bash
scripts/test-bridge-linux.sh
```

This builds FreeRDP and its sample server, then drives `RDPBridge.c` through a complete
session: TLS, the certificate callback, frames, mouse, wheel, Unicode and scancode
keys, Ctrl+Alt+Del, resize, suppress-output and disconnect. It runs under
AddressSanitizer and UBSan.

## Setting up the Windows PC

1. You need Windows **Pro, Enterprise or Education**. Windows Home can't host RDP.
2. Open Settings › System › Remote Desktop and turn it **On**. Leave NLA on.
3. Note the PC name shown on that page, or get its IPv4 address from `ipconfig`.
4. Sign in with your Microsoft account email and password (not your PIN), or with a local
   account's user name.

Away from home, use a VPN such as Tailscale or WireGuard, or an RD Gateway. Don't
forward port 3389 to the internet.

## Known limits (v1)

- No sound, clipboard sync, or drive redirection yet. The FreeRDP channels exist and
  are switched off in `build-deps-ios.sh` to keep the first build small.
- H.264 (AVC420 and AVC444) is decoded in hardware by VideoToolbox and is on by default.
  FreeRDP can't check for the decoder at runtime in a static build, so each computer has an
  **H.264 video** switch in its settings. Turn it off to fall back to RemoteFX/progressive.
- iOS doesn't expose the hinge angle, so Foldside can't tell "open flat" from
  "half-closed". It infers folded or unfolded from the screen size, defaults to the
  sensible layout, and remembers your choice for each posture and orientation.

## License

The app code is yours. FreeRDP is Apache-2.0 and OpenSSL is Apache-2.0. Keep their
notices if you distribute builds.
