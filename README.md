# Xplay

Turn your Mac into a zero-latency, zero-branding gaming screen for a console, using a €30 USB HDMI capture dongle.

![Xplay app icon](Xplay/Assets.xcassets/AppIcon.appiconset/icon_256.png)

![Xplay in windowed mode displaying a console game](screenshot/screenshot-windowed.png)

## What it does

You have a Mac with a great screen — a Studio Display, an iMac, a MacBook Pro. You have a PS5, Xbox, Switch, or any HDMI source. You buy a cheap USB HDMI capture dongle (UGREEN and any MS2109/MS2130-based clone at around €30 on Amazon).

Xplay is a single-window macOS app that shows that dongle's output full-screen, at 1080p60, with no stutter, no menus, no watermark. Plug, launch, `Cmd+F`, play.

It's what you'd build if OBS Studio were stripped down to one job: display a UVC capture device cleanly on a Mac.

## Why not just use OBS?

OBS Studio works — it has a "Fullscreen Projector" feature that does roughly the same thing. But:

- OBS launches a full IDE-like window with scenes, sources, mixer, docks. Even if you never use them, they're there.
- Its preview uses a limited-range YUV conversion that slightly softens the image.
- It boots in a few seconds.

Xplay is 5 Swift files, launches instantly, converts YUV to RGB on the GPU with a BT.709 shader that honours the buffer's range flag, and the entire UI is "the video, full-screen". That's it.

## Features

- **Selectable resolution and frame rate** — every mode the dongle offers, up to what it can actually deliver: an Elgato 4K X exposes 2160p144, 1440p144, 1080p240 and everything below; a **Quality** menu switches live, and the choice is remembered per device. **Auto** takes the device's best (highest resolution, then highest rate). Each mode is locked to the device's own native frame duration, which is what handles the MS2109's 60.00024 Hz clock correctly.
- **Zero-copy YUV rendering** via Metal, BT.709 matrix in a fragment shader (limited or full range, matching what the dongle delivers). Sharper than OBS's default preview.
- **Colour-managed output**: the layer declares BT.709, so CoreAnimation converts to the attached display's profile. Without that a wide-gamut monitor (a BT.2020-profiled ultrawide, say) reads the pixels as its own primaries and dark blues turn violet.
- **OBS-style decoupled render loop**: a dedicated `CVDisplayLink` bound to the target display's vsync, with a PTS-indexed frame queue that picks the frame closest to the upcoming vsync. This is the trick that kills stutter on jittery UVC dongles.
- **Audio passthrough** from the dongle to your default output. Only the dongle's own USB audio interface is ever opened — never the built-in microphone, which would feed back through your speakers.
- **Auto-detection** of UGREEN / MS2109 / MS2130 / generic "capture" / "hdmi" devices, with a manual picker fallback. Only capture hardware is ever enumerated — the built-in camera cannot be picked by accident or auto-selected when the dongle is unplugged.
- **Hot-plug recovery**: unplug the dongle and the window drops back to the waiting state instead of freezing on the last frame; plug it back in and the same device is re-selected automatically. `AVCaptureSession` runtime errors (mediaserverd resets, sleep/wake) rebuild the session the same way.
- **Aspect-ratio-locked window** (16:9) — no black bars when resizing. Released in fullscreen.
- **Ambient edges** for ultrawide screens: a 16:9 console on a 21:9 panel leaves 440 px a side at 3440×1440, and nothing can invent that width. Rather than black, the gap is filled with a blurred, dimmed extension of the picture's own edges, falling off towards the border — geometry untouched, no pixels lost. Four levels, off included. **Fill width** is there too if you would rather crop 17% of the height away instead.
- **Screen effects**: scanlines, CRT (barrel curvature, shadow mask, phosphor bleed, vignette), arcade aperture grille, green phosphor. One extra fragment pass, chosen from the **Display** menu, remembered across launches, and entirely display-side — capture resolution and frame rate are unaffected.
- **Multi-display aware**: `Cmd+Shift+F` sends fullscreen to the other connected display, the display link rebinds to its vsync live.
- **No menubar clutter, no watermark, no branding**.

## Requirements

- macOS 13 or newer (Apple Silicon).
- Xcode 15+ to build from source.
- Any UVC-class USB HDMI capture dongle. Tested with a UGREEN unit (Actions Micro MS2109 chipset, VID `0x1de1` / PID `0xf105`) and an Elgato 4K X (VID `0x0fd9` / PID `0x009c`).

## Build

```bash
git clone https://github.com/<your-user>/Xplay.git
cd Xplay
open Xplay.xcodeproj
# ▶ in Xcode, or Cmd+R
```

Or from the command line:

```bash
xcodebuild -project Xplay.xcodeproj -scheme Xplay -configuration Release build
cp -R ~/Library/Developer/Xcode/DerivedData/Xplay-*/Build/Products/Release/Xplay.app /Applications/
```

On first launch macOS asks for **Camera** access, and — only once it has found an audio interface on your dongle — for **Microphone** access. Both prompts look odd for an HDMI capture app, and they are unavoidable: macOS classifies every video-capture-class device as a camera and every audio-input-class device as a microphone, and a UVC dongle registers as exactly those two. Xplay never opens the built-in camera or the built-in microphone; refuse the microphone and you simply get picture without sound.

The app is ad-hoc signed. On first launch from `/Applications`, macOS Gatekeeper will refuse to open it:

> *"Xplay" can't be opened because it is from an unidentified developer.*

Workaround: right-click `Xplay.app` → **Open** → **Open**. macOS remembers your decision; subsequent launches work directly.

## Keyboard shortcuts

| Shortcut | Action |
|---|---|
| `Cmd+F` | Toggle fullscreen on current display |
| `Cmd+Shift+F` | Fullscreen on the other display (when 2 displays attached) |
| `Cmd+R` | Refresh the device list |
| `Cmd+Q` | Quit |

The **Source** menu lists every detected video capture device and marks the active one. The **Quality** menu lists each resolution the device offers as a submenu of frame rates, marks the active mode, and shows which audio device is feeding the passthrough — including `receiving silence` when the interface is open but nothing is arriving on it.

The **Display** menu holds fullscreen (including per-display), plus three independent, remembered settings:

| Submenu | Options |
|---|---|
| Scaling | `Fit` (keeps geometry) · `Fill width` (crops 17% of the height) |
| Ambient Edges | `Off` · `Subtle` · `Medium` · `Strong` |
| Screen Effect | `None` · `Scanlines` · `CRT` · `Arcade` · `Green phosphor` |

Two things worth knowing about high frame rates:

- A PS5 tops out at 4K120 (HDMI 2.1, in games with a 120 Hz mode). 144 Hz and 240 Hz modes need a PC as the source; asking the dongle for 144 while the console sends 60 just repeats frames.
- The cadence is cleanest when the source rate and the display refresh match — set the monitor to 120 Hz for a 120 fps source. Otherwise the render loop repeats or drops frames to fit vsync, which the `doubled` / `dropped` counters report.

## How it stays smooth

Three things together:

1. **Exact format & frame-duration lock**. The app enumerates the device's `AVCaptureDevice.Format`s, resolves the chosen (or best available) resolution/rate pair, and sets `activeVideoMinFrameDuration = activeVideoMaxFrameDuration = range.minFrameDuration` using the device's own `CMTime` (never a hand-built `CMTime(1,60)`, which the MS2109 rejects because its internal clock is actually 60.00024 Hz). `AVCaptureSession.commitConfiguration()` silently resets that lock to the format default — 30 fps on an Elgato 4K X — so the lock is re-applied after every session reconfiguration.

2. **PTS-indexed frame queue**. The capture delegate pushes each `CVPixelBuffer` + host-clock PTS into a 4-slot queue. The queue never blocks the capture thread.

3. **CVDisplayLink-driven render**. A display link bound to the target `NSScreen`'s `CGDirectDisplayID` fires at exactly vsync. In its callback, the renderer asks the queue for the frame whose PTS is closest to (and not more than half a frame after) the upcoming vsync, and presents it. This decouples capture arrival from display timing, which is exactly how OBS Studio's async source queue (`get_closest_frame` in `libobs/obs-source.c`) handles the same problem — but we sync to vsync instead of a fixed timer, so a 4-slot queue is enough where OBS uses 30.

## Architecture

```
UVC dongle
  │  (capture thread, ~60 fps delivery, jittery)
  ▼
AVCaptureVideoDataOutput delegate
  │  extract CVPixelBuffer + PTS (host clock)
  ▼
FrameQueue.push()  — O(1), non-blocking, 4-slot ring
  │
  │  (independent)
  ▼
CVDisplayLink callback (display thread, target NSScreen vsync)
  │  FrameQueue.pickForHostTime(outputTime.hostTime)
  │  → closest frame with pts ≤ target + halfFrame, evict older
  ▼
CVMetalTextureCache → MTLTexture (zero-copy, YUV biplanar)
  ▼
CAMetalLayer (framebufferOnly, displaySyncEnabled)
  │  fragment shader: YUV→RGB (BT.709 limited) or BGRA passthrough
  ▼
present on drawable
```

Source files under [`Xplay/`](Xplay):

| File | Role |
|---|---|
| `XplayApp.swift` | `@main` App, window setup, command menus, fullscreen helper |
| `ContentView.swift` | Picker / permission / preview state switch |
| `CaptureController.swift` | AVCaptureSession, device discovery, format lock, audio passthrough |
| `FrameQueue.swift` | Thread-safe PTS-indexed 4-slot queue (`OSAllocatedUnfairLock`) |
| `PreviewView.swift` | `CAMetalLayer` + `CVDisplayLink` + embedded shader, display-link rebind on screen change |

## Stats & diagnostics

Launch the app, then watch Console.app filtered on `StreamView:` (the log prefix is historical). Every 30 seconds you get:

```
StreamView: stats pushed=1800 picked=1800 doubled=0 dropped=0
```

- `pushed` — frames the capture thread delivered.
- `picked` — frames the render thread actually displayed.
- `doubled` — same frame picked twice in a row (source fell behind display).
- `dropped` — frames evicted from the queue unused (source faster than display).

At matched rates (60 fps source on a 60 Hz display), both `doubled` and `dropped` should stay near zero.

## Troubleshooting

**Picture but no sound.** Check the **Quality** menu first: it names the audio device feeding the passthrough, and says `receiving silence` when that interface is open but nothing is arriving on it. If it says that, the loss is upstream of the Mac, and on an Elgato the usual cause is the card's own input selector — Elgato Studio → Inspector → Audio → **Audio Input** must be `HDMI audio`, not `Analog audio`. Set to analog, the card faithfully digitises an empty 3.5 mm jack, which measures as a steady −57 dBFS noise floor and survives every replug, console reboot and audio-stack reset.

**Console settings that matter.** Sound → Audio Output → Output Device `HDMI Device`, Audio Format (Priority) `Linear PCM`, Number of Channels `2ch`, HDMI Device Type `TV`. The endpoint on a capture dongle is usually stereo PCM only, with no fallback for bitstream or multichannel.

**macOS asks for Camera and Microphone after every build.** TCC matches an ad-hoc signed app on its code hash, which changes with every compile, so each build looks like a new app. Sign with a real identity and the requirement becomes certificate-based instead — `codesign -d --requirements -` should contain no `cdhash`.

**A capture app killed mid-stream can wedge the camera stack.** `AVCaptureDevice.DiscoverySession` then blocks forever in `CMIO::DAL::PlugInManagement::Initialize`. Restarting the providers clears it: `sudo pkill -f UVCAssistant; sudo pkill -f videodriverkithostextension`. Replugging the dongle does not, since the stall is host-side.

## License

MIT. See [LICENSE](LICENSE).

## Credits

Developed by Chris Lefevre.

The architectural approach (PTS-indexed async frame queue + decoupled render clock) is directly inspired by OBS Studio's `libobs` design — specifically `get_closest_frame` in [`libobs/obs-source.c`](https://github.com/obsproject/obs-studio/blob/master/libobs/obs-source.c) — without linking or vendoring any of its code.
