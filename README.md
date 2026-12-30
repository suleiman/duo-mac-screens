# Foldside

A remote-screen app built for **iPhone Duo** that also works on any iPhone or iPad.
It mirrors your Windows PC's **live console session**: the same desktop you see on the PC's
monitor, which stays signed in and usable while you control it from the phone. It speaks
the GameStream protocol (the one Moonlight uses) to [Sunshine](https://github.com/LizardByte/Sunshine)
on the PC, through [moonlight-common-c](https://github.com/moonlight-stream/moonlight-common-c),
with hardware H.264/HEVC decoding. No relay server and no account. Each saved computer can
instead speak **Apple Screen Sharing** (VNC) — useful for a Mac's login window or a second user
on the console, where Moonlight's input can't reach. See [Apple Screen Sharing](#apple-screen-sharing-vnc).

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
| Closed (cover, 466 × 678 pt) | The back of a closed laptop lid; the session keeps running, and opening the phone goes straight back to the laptop |
| Open like a book (890 × 626 pt landscape) | Full-screen desktop up to native 2670 × 1878 px (Retina) |
| Open, turned to portrait, half-closed (626 × 890 pt) | **Laptop layout by default**: the PC's screen in the lid above the fold, a full keyboard and trackpad below, split exactly at the hinge |
| iPad | Treated as a tablet with no hinge; full screen by default |

## Install over the air

Every push to `main` also produces a signed build and an install page at
https://suleiman.github.io/duo-mac-screens/ — open it in Safari on the iPhone and tap
**Install on this iPhone**. No cable or PC needed. This needs three repository secrets:

| Secret | What it is |
|---|---|
| `IOS_CERT_P12_BASE64` | development certificate and private key as a .p12, base64 |
| `IOS_CERT_PASSWORD` | the .p12's password |
| `IOS_PROFILE_BASE64` | development provisioning profile for the app that lists the device, base64 |

`scripts/sign-ota.sh` signs the app with them and writes `Foldside.ipa`, `manifest.plist` and
`index.html`; the `pages` job publishes them. Without the secrets those steps are skipped and
only the unsigned .ipa is built. Only devices listed in the profile can install the build.

## Tap to focus a window

Turn on **Focus window** in the session dock, then tap a window: Foldside zooms so that window
fills the screen and darkens the rest; tap outside it to see the whole desktop. It follows the
window if it moves or resizes. The video doesn't say where windows are, so a small read-only
helper on the PC answers that (`pc-helper/foldside_helper.py`, port 48500). Install it once from
an elevated PowerShell on the PC:

    powershell -ExecutionPolicy Bypass -File pc-helper\install.ps1

It runs at logon for your user, listens only on the PC's Tailscale address, and the firewall rule
only admits Tailscale addresses (100.64.0.0/10).

## Send files from the PC to the phone

The same helper adds **Send to > Foldside (iPhone)** to Explorer's right-click menu. Files you send
wait in an outbox on the PC; while Foldside is connected it downloads them into the Files app
(On My iPhone > Foldside) and the PC's copy is deleted. Folders arrive as .zip files.

## Save the PC's screen to Photos

⋯ → **Save screenshot** grabs whatever's on the PC's screen right now, at full resolution, and
saves it to the phone's Photos — handy for keeping an error dialog or a chart. Foldside asks only
to *add* to Photos, never to read your library; if you decline, it offers the share sheet instead
so the picture can still go wherever you want. Nothing is needed on the PC.

## Sound

The PC's sound plays on the phone by default, with the PC's speakers muted while you're
connected. Pick **The PC** or **Both** under Sound when editing a computer. Audio is Opus, decoded
by iOS itself (no extra libraries), and kept within about 40 ms of the picture.

## One-tap connect

Open `foldside://connect?host=my-pc.tailnet.ts.net` (or `foldside://connect/<id>`) and Foldside
launches straight into that saved PC instead of the computer list. Each PC also shows up in
Shortcuts and Spotlight as a **Connect to <name>** action, so an automation ("when I get home,
connect to my PC") or a Home Screen shortcut can reconnect in one tap. Long-press a computer's
card for **Copy connect link** to grab the link and drop it onto the Home Screen through Shortcuts.
Or skip the setup: long-press the Foldside icon on the Home Screen for **Connect to <name>** on
your four most recently used computers, which follows the list as you add, rename, delete and
connect.

## Wake a sleeping PC

Put the PC's MAC address in a computer's **Advanced** settings (find it on the PC with `getmac`)
and Foldside can power it on. Connecting does it in one tap: if the first attempt can't reach the
PC, Foldside sends a Wake-on-LAN magic packet (a UDP broadcast on the current network plus a
unicast to the saved host) on its own and keeps retrying every few seconds behind a
"Waking <name>…" card until the PC answers. After 90 seconds without an answer the "Couldn't
connect" card appears, with a line saying the wake signal was sent and may not have arrived;
**Cancel** stops the wait at any time. The same happens for one-tap connect links and the
**Connect to <name>** Shortcut and the app icon's long-press menu, so a "when I get home"
automation works on a sleeping PC. Pairing
problems, a connect you cancel and computers with no MAC address behave as before, and
**Wake before connecting** in Settings → Connection (on by default) turns it off.

**Wake this PC** — on the "Couldn't connect" card and in each card's long-press menu — sends the
same packet by hand, and so does the **Wake** button that appears on a card shown as Offline. Waking is reliable on the same network as the PC; over Tailscale or the
internet it's best-effort, since a subnet router (or Tailscale's own wake) has to forward the
packet, and may not reach a PC that's away. Nothing is needed on the PC.

## Apple Screen Sharing (VNC)

Each saved computer speaks either **Moonlight** (the default) or **Apple Screen Sharing** — pick
it under **Protocol** when you add or edit a computer. The toggle appears wherever this build and
OS support both backends; the capability check lives in one place (`RemoteCapability`) so the UI
and the session layer always agree. Moonlight streams a Mac or PC's live console with hardware
video. Screen Sharing (VNC/RFB over Tailscale) reaches what Moonlight's injected input can't: a
Mac sitting at the **login window**, or a different user on the physical console after fast user
switching.

Screen Sharing signs in with a **macOS account name and password** using Apple's Diffie-Hellman
authentication (RFB security type 30). The credentials are kept only in the iPhone's Keychain —
never in the saved library, prefs, logs, crash reports or analytics. Turn the feature on first on
the Mac: System Settings ▸ General ▸ Sharing ▸ Screen Sharing. The same input, pinch-zoom, laptop
layout, trackpad and on-screen keyboard all work (Direct touch is Moonlight only); the Win key
maps to the Mac's **Command** and Alt to **Option**. Moonlight behaves exactly as before.

**Limits.** Screen Sharing shares the physical console (and reaches the login window). It can't
start the separate *log in as yourself* virtual session that Apple's own Screen Sharing app
offers — that is an undocumented, Apple-only extension, so no third-party VNC client (Foldside
included) can trigger it, and we share the console screen instead. There's no audio over Screen
Sharing: the RFB protocol carries none. A Mac set up only for the legacy VNC password (rather than
an account) isn't supported — use an account name and password; Foldside shows a clear error
otherwise.

## What it does

**Made for folding**
- **Laptop layout.** The PC's screen sits in a lid on the top half; a full Windows laptop
  keyboard and a trackpad between palm rests fill the bottom half, split exactly at the hinge.
  Hold the open phone half-folded and it works like a tiny laptop. It is the default whenever
  a phone is held in portrait.
- **On-screen keyboard.** Sized like the iPhone keyboard (15 keys across): number row, letters,
  Shift, Ctrl, Fn, Win, Alt and half-height arrows, with a suggestion bar on top between a mint Esc
  key and a volume knob (slide to turn, tap to mute). Fn gives F1–F12 on the number row,
  Home/End/PgUp/PgDn on the arrows and Delete on Backspace. Real key-down/key-up events with
  multi-touch and auto-repeat; Ctrl, Alt, Shift and Win are sticky (tap once, twice to lock).
- **Autocorrect.** A mistyped tapped word is fixed when a space or punctuation follows, using which
  keys were actually touched plus iOS's dictionary; the bar then offers the original to undo it.
  The bar suggests words while typing. Toggle under ⋯ → Autocorrect.
- **Swipe typing.** Slide across the letters and lift to type a word (iOS's English dictionary,
  ranked by how well the path matches). A space goes in before the next word, Backspace right
  after removes the whole word, and the suggestion bar offers other guesses.
  Hold a letter to repeat it; swiping is off while Ctrl, Alt, Win or Fn is latched.
- **Dictate.** Tap the mic at the end of the suggestion bar and speak: the bar shows what is being
  heard, and each phrase is typed into the PC as Unicode text when you pause, so nothing has to be
  erased when the recogniser changes its mind. Tap the mic again, press a key, or stay quiet for a
  few seconds to stop. Recognition runs on the phone and nothing is sent anywhere; it follows the
  phone's language, and says so when that language has no on-device recognition instead of using
  a server. iOS asks for the microphone and Speech Recognition the first time. The PC's sound
  carries on in headphones and pauses on the phone's own speaker while listening, so it isn't
  typed back. In full-screen layout it's under ⋯ → Send ▸ **Dictate**.
- **Key sounds.** A mechanical click and thock on every key, synthesized in the app (no sound
  files); deeper with stabilizer rattle on the space bar. Plays even with the silent switch on;
  turn it off under ⋯ → Key sounds.
- **Haptics.** A light tap under every keypress, a softer one on release, a firmer one when a
  sticky modifier latches or locks, and a crisp detent as the volume knob passes each step — so
  the keyboard feels physical in a quiet room or on a call, where sounds are off. On by default,
  independent of the silent switch and of Key sounds; turn it off under ⋯ → Haptics.
- **Looks.** Charcoal (default), Graphite, Silver or Retro, from the session's ⋯ menu (Laptop look).
- **Closed lid on the cover screen.** Close the phone during a session and the cover screen
  shows the back of the laptop's lid with a glowing emblem, the computer's name and the
  connection state. Foldside tells the two screens apart by their panel sizes.
- **Full-screen on both Duo screens.** iPhone Duo runs iOS 27; iOS letterboxes apps built
  with an older SDK. CI selects an Xcode that ships the iOS 27 SDK and builds against it, so the
  app fills both panels natively. On an older runner that hasn't got that SDK yet, the build
  falls back to stamping iOS 27.3 into the binary (see `STAMP_SDK_VERSION` in the workflow).
- **Refits on fold/unfold.** The stream keeps its size (Sunshine scales the PC's screen to
  it; the PC's own resolution never changes), and Foldside refits it to the cover or inner
  screen. Pinch to zoom up to 6×.
- **Remembers your layout** for each posture (folded or unfolded) and orientation.

**Touch input**
- **Touch mode:** tap to click, long-press to right-click, drag to drag.
- **Trackpad mode:** slide to move the PC's pointer, with acceleration; hold then slide to drag.
- **Direct touch mode:** your fingers reach Windows as real touches, as if the phone were the PC's
  touchscreen: flick a page with one finger, pinch a photo or a map inside the PC's app, and get
  Windows' touch keyboard and touch-sized menus. One and two fingers go to the PC, so Foldside's
  own pinch-zoom is off in this mode (Fit to screen in the dock still resets it); three fingers
  stay with Foldside. The dock's input button steps through Touch → Trackpad → Direct touch, and
  it can be a computer's starting mode. It needs Moonlight to a recent Sunshine on Windows, which
  reports touch support; other computers don't show the mode and start in Touch.
- In Touch and Trackpad modes, two-finger tap right-clicks and two-finger drag scrolls (natural
  direction, high-resolution wheel). In every mode, three-finger drag pans when zoomed and
  three-finger tap toggles the keyboard.
- **Key strip** above the keyboard: Esc, Tab, a Paste key that types the iPhone's clipboard into
  the PC, sticky Ctrl/Alt/Shift/Win, arrows with auto-repeat, Del/Home/End/PgUp/PgDn and F1–F12.
  Typed text is sent as Unicode.
- **My shortcuts.** Save your own key combinations — a name, any of Ctrl / Alt / Shift / Win and
  one key — and send them with one tap: they get their own section at the top of ⋯ → Send, and
  the first six sit at the start of the key strip, ahead of Esc. Add, rename, reorder and delete
  them under Settings → My shortcuts, or mid-session from ⋯ → Send ▸ **Edit shortcuts…**.
  Close window (Alt+F4), Clipboard history (Win+V), Reopen tab (Ctrl+Shift+T), Rename (F2) and
  Emoji (Win+.) are offered as suggestions. They're shared by all your computers.
- **Paste from iPhone.** Copy on the phone, then paste the text into the PC a character at a time
  as Unicode — nothing to install on the PC. It's on the key strip and under ⋯ → Send, and a
  hardware ⌘V triggers it (unless ⌘ is set to send Ctrl, where ⌘V is a plain Ctrl+V).
- **Get the PC's clipboard.** ⋯ → Send ▸ **Get PC clipboard** pulls the PC's clipboard text onto
  the iPhone's pasteboard on demand (text only, nothing syncs in the background), with a note
  confirming what arrived — or saying so when it's empty or not text. It uses the Foldside helper
  on the PC, like Focus window.
- **Hardware keyboards** send real keys (translated to Windows virtual-key codes), so
  shortcuts work. ⌘ maps to the Windows key, or to Ctrl if you set it.
- **Laptop trackpad** (under the keyboard), like a laptop touchpad: one finger moves the pointer,
  tap clicks, tap-then-slide or hold-then-slide drags. Two fingers scroll, with momentum when
  flicked; two-finger tap right-clicks; pinch zooms (Ctrl + wheel). Three-finger tap middle-clicks;
  three-finger swipe up opens Task View, down shows the desktop, sideways switches to the previous app.
- **Large pointer:** Foldside draws its own pointer over the picture (the PC's pointer shrinks
  with the stream). ⋯ → Pointer size: Off, Large or Extra large.
- **Bluetooth mouse or trackpad:** hover moves the pointer; buttons and the wheel work.

**Connection**
- Sunshine's HTTP/HTTPS API (serverinfo, applist, launch, resume, cancel) on ports 47989/47984.
- One-time **PIN pairing**. The phone's client certificate is created on first use and kept in
  the Keychain; the PC's certificate is pinned when you pair.
- **Live status on each card.** The computer list shows whether each one is **Ready**, **In use**
  (a session is already running, which Foldside rejoins), **Not paired** or **Offline**, so you
  know before tapping. It checks when the list appears, on pull-to-refresh, when the app comes
  back to the foreground and every 30 seconds while the list is on screen — never during a
  session or in the background. The check is one unauthenticated request per computer
  (Sunshine's serverinfo, or a bare TCP connect for Screen Sharing) capped at 3 seconds; tapping
  a card connects as before whatever the status says. An offline computer with a MAC address
  saved gets a **Wake** button on its card.
- Streams Sunshine's **Desktop** app, so you mirror the console session instead of starting a new one.
  If a session is already running, Foldside rejoins it.
- H.264 or HEVC decoded by VideoToolbox, drawn with Metal straight from the decoder's
  IOSurface-backed frames.
- **Adapts to slow networks.** If the stream stays poor for 5 seconds, or dies on a struggling
  network, Foldside reconnects at 60% of the bitrate (down to 3 Mbps) and starts from that rate
  next time; after a session that runs smoothly for 3 minutes, the next one tries 30% higher,
  up to the connection's setting. Saving the connection's settings starts fresh.
- **Reconnects after a network drop.** When a connection dies unexpectedly — switching between
  Wi-Fi and cellular, a Tailscale re-handshake, a brief tunnel blip — Foldside rejoins the same
  desktop on its own, with a few tries over about a minute behind a "Reconnecting…" overlay,
  before falling back to the "Couldn't connect" card. A pairing problem or a disconnect you asked
  for is never retried. Turn it off, or change how long it keeps trying, under Settings.
- **Eases off to save battery.** With **Low Power streaming** on (Settings → Connection, on by
  default), when the phone enters Low Power Mode or the battery drops below your threshold,
  Foldside steps the live stream down — lower bitrate and 30 fps — with a brief "Easing off to
  save battery" note, then restores full quality once it's charging or the battery recovers. It
  composes with the slow-network adapter (the lower cap wins) and uses hysteresis so hovering at
  the threshold doesn't flip the quality back and forth.
- When the app goes to the background the stream stops (the Desktop app keeps running on the
  PC) and resumes when you come back.
- A **connection log** (Details on any error) shows each step, for diagnosing problems on the phone.
- A **stream stats overlay** (⋯ → View → Stream stats, off by default) shows received/decoded fps,
  average decode time, round-trip latency, bitrate and dropped frames in a small panel, refreshed
  about once a second — the numbers to tell whether a stutter is the network, the PC or decoding.

## Project layout

```
ThirdParty/moonlight-common-c/    GameStream client core (vendored; see VENDORED.md)
Foldside/Bridge/MLStream.{h,c}    C glue: stream start/stop, VideoToolbox decoder, log
Foldside/Bridge/MLCrypto.{h,c}    OpenSSL crypto: GameStream pairing + Apple Screen Sharing DH auth
Foldside/App/Stream/              Sunshine HTTP/pairing client, stream session, key tables
Foldside/App/Stream/RemoteSession.swift  Backend-agnostic session interface (Moonlight + VNC)
Foldside/App/Stream/VNC/          Apple Screen Sharing backend (RFB client, Apple auth, keymap)
Foldside/App/Desktop/             Metal renderer, gesture/keyboard view, key strip
Foldside/App/Session/             Session screen, control dock, laptop lid, keyboard and trackpad
Foldside/App/Library/             Computer list, editor, pairing, settings, setup guide
scripts/build-deps-ios.sh         Builds OpenSSL static libs for iOS → Vendor/
scripts/test-core-linux.sh        Builds moonlight-common-c and runs the crypto unit test
scripts/make-icon.py              Builds the app icon at every iOS size from scripts/icon-source.png (the folded phone as a laptop showing a remote PC desktop)
.github/workflows/build.yml       CI: Linux checks + unsigned .ipa
project.yml                       XcodeGen spec (the .xcodeproj is generated)
```

## Building

### Option A: no Mac needed (GitHub Actions, then sideload from Windows)

1. Push this repo to GitHub (it can be private). The **Build** workflow runs on
   every push. The first run takes about 10 minutes; later runs reuse the cached OpenSSL build.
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
brew install xcodegen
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

### Checks on Linux

```bash
scripts/test-core-linux.sh
```

This builds the vendored moonlight-common-c with its own CMake (warnings are errors) and runs
the crypto unit test (client certificate, PKCS#12, AES-ECB, RSA signatures, and the Apple
Screen Sharing Diffie-Hellman handshake) under AddressSanitizer and UBSan.

The Swift logic tests (protocol abstraction, host migration, capability check and the VNC input
mapping) live in `FoldsideTests` and run on a Mac with `xcodebuild -scheme Foldside test` or
Xcode's Test action; the Build workflow builds only the app, so it doesn't run them.

## Setting up the Windows PC

1. Install [Sunshine](https://github.com/LizardByte/Sunshine/releases). It works on any edition
   of Windows (Home included) and doesn't sign anyone out.
2. Open `https://localhost:47990` on the PC and create a Sunshine user name and password.
3. Leave the **Desktop** application in Sunshine's Applications list.
4. The installer adds firewall rules. If a connection fails, allow TCP 47984, 47989, 48010 and
   UDP 47998–48000 and 48010.

### Pairing the phone

1. In Foldside tap **+**, enter the PC's Tailscale name or IP address (for example
   `my-pc.tailnet.ts.net` or `100.x.y.z`) and tap **Pair with Sunshine…**. A 4-digit PIN appears.
2. In Sunshine's web page (`https://localhost:47990` on the PC, or `https://<host>:47990` from
   another device), open **PIN**, type the PIN and a name for the phone, and press **Send**.
3. Foldside shows **Paired**. Save, then tap the PC to connect.

Away from home, use Tailscale (or another VPN) on both devices. Don't forward Sunshine's ports
to the internet.

## Known limits

- Stereo sound only (no surround).
- Clipboard is text-only and pulled on tap, never synced in the background. You can paste the
  iPhone's text into the PC any time (⋯ → Send, the key strip, or a hardware ⌘V); bringing the
  PC's clipboard back (⋯ → Send ▸ Get PC clipboard) needs the Foldside helper running on the PC,
  like Focus window. Files only go from the PC to the phone (through the helper).
- Ctrl+Alt+Del can't reach Windows' secure desktop through Sunshine.
- Apple Screen Sharing shares the Mac's physical console and login window; it can't open Apple's
  separate "log in as yourself" virtual session (an undocumented, Apple-only feature), and has no
  audio. See [Apple Screen Sharing](#apple-screen-sharing-vnc).
- iOS doesn't expose the hinge angle, so Foldside can't tell "open flat" from
  "half-closed". It infers folded or unfolded from the screen size, defaults to the
  sensible layout, and remembers your choice for each posture and orientation.

## License

moonlight-common-c (vendored in `ThirdParty/`) is GPLv3, so builds that include it are GPLv3 as
a whole. OpenSSL is Apache-2.0. Keep their notices if you share builds.
