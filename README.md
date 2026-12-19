# Elga Camera

Elga Camera is an unofficial, native Windows viewer for the Elgato 4K X capture
card. On its native-format path, video stays on the GPU from capture to
presentation. The base viewer builds as a single standalone executable, with no
installer and no separate DLLs. Optional NVIDIA video enhancements come as a
separate add-on.

> Elga Camera is in pre-release. The viewer has been tested on Windows with
> an Elgato 4K X. There is no packaged release yet.

## Features

- **Up to 3840x2160 at 144 FPS**, when the card and host system expose it.
- **Six source formats:** NV12, P010, and YUY2 go straight to the GPU. I420
  and MJPEG are converted to NV12, and RGB24 is expanded to 32-bit RGB, by
  Windows Media Foundation.
- **Faithful color.** The app describes the card's native YUV encoding to the
  D3D11 video processor. Picture adjustments happen on the device only when
  you select them.
- **Sensible automatic mode selection:** at 4K, Auto prefers the highest rate
  up to 60 FPS, so a 60 Hz HDMI source isn't padded out with duplicate
  120/144 FPS frames.
- **Low-latency audio monitoring** with software volume, mute, and a
  choice of Windows output device.
- **4K X device settings** for input EDID mode, internal profiles, HDMI color
  range, HDR tone mapping, picture controls, HDMI or analog audio, and
  line-in gain. View the current input signal, firmware, USB speed and serial.
- **Optional NVIDIA video enhancements:** DLSS Super Resolution and 2x DLSS
  Frame Generation, each toggled on its own, with matching audio delay. These
  need a separately built add-on. See
  [video enhancements](docs/VIDEO_ENHANCEMENTS.md).
- **Native-resolution PNG screenshots**, saved in the background.
- **Capture health panel** with measured FPS, drops, errors, and recent stalls.
- **Nintendo Switch 2 wake button** for an ESPHome wake device on the local
  network (optional).
- **Custom title bar**, borderless fullscreen, always-on-top, position pinning,
  16:9 window resizing, and crisp per-monitor DPI scaling.
- **Remembered window placement**, with safe fallback when a monitor has been
  disconnected.

## Requirements

- Windows 10 or 11, x64.
- An Elgato 4K X with its Windows driver installed.
- Optional for **writing an internal EDID profile** only, Elgato 4K Capture
  Utility in its standard Program Files location. The other controls and
  profile export work without Elgato applications installed.
- To build: [Odin](https://odin-lang.org/), Visual Studio C++ Build Tools, and a
  Windows SDK. The Odin revision used for the current build is recorded in
  [`ODIN_VERSION`](ODIN_VERSION). Odin changes quickly, so use that revision
  when reproducing a build.
- Optional, for video enhancements: a supported NVIDIA GPU, plus CMake and the
  NVIDIA SDKs listed in [`native/video/sdk-versions.json`](native/video/sdk-versions.json)
  to build the add-on.

## Building

From PowerShell:

```powershell
.\build.ps1                         # optimized release build
.\build.ps1 -Configuration Debug    # debug build with symbols
```

The script uses `odin.exe` from `PATH`, or `C:\Program Files\Odin\odin.exe` if
it isn't on `PATH`. The build writes `build\elga-camera.exe` and copies
`LICENSE`, `THIRD_PARTY_NOTICES.md` and a `licenses` folder next to it.

Dear ImGui is vendored under `vendor/`. Miniaudio, libcurl, and stb_image_write
come from Odin's own `vendor:` collection and are statically linked.

`build.ps1` never needs the NVIDIA SDKs. The optional enhancement add-on, a C++
D3D12 worker in `native/video/`, is built separately with `build-video.ps1`.
Run it with no arguments to build and test just the SDK-free transport. To
stage the add-on for local use, pass the SDK paths together with `-Package`,
then copy the resulting `enhancements` folder next to `elga-camera.exe`. See
[`docs/VIDEO_ENHANCEMENTS.md`](docs/VIDEO_ENHANCEMENTS.md) for the exact
commands, the add-on's contents, and its validation status.

## Using the app

### Title bar

| Location | Control |
| --- | --- |
| Left | **Fullscreen**, **Audio** (mute / volume / output), **Settings** |
| Middle | Capture status: resolution and displayed FPS, or a connecting or unavailable state |
| Right | **Switch wake**, then minimize, maximize, and close |

Drag the empty parts of the bar to move the window. Window resizing keeps the
video area at 16:9, with the bar's height added above it. In fullscreen, the
bar is hidden. Hold the pointer at the top edge for two seconds to reveal it.
The bar and its menus appear over the video, keeping the picture the same size
and in the same position. An open menu stays visible when you switch to
fullscreen. The bar stays visible while you drag a slider.

### Keyboard

| Key | Action |
| --- | --- |
| `F` or `F11` | Toggle fullscreen |
| `Esc` | Dismiss Settings or the volume control |
| `F8` | Save a screenshot |
| `P` | Show or hide the FPS value in the title bar (shown by default) |
| `Alt+F4` | Close |

### Audio

- **Left-click** the audio button to mute or unmute. Mute lasts only for the
  current session.
- **Hover** over it for about 300 ms to see the volume percentage and mute
  status. Drag the 0–100% slider to adjust the volume and unmute playback.
  Elga saves the volume when you release the slider.
- **Right-click** it to pick a Windows output device, or the Windows default.

The app finds the card's audio input by name. It looks for a capture endpoint
named "Elgato 4K X", or failing that, any endpoint whose name contains "4K X".
If none is found, video still works but audio is unavailable.

### Settings menu

Click the three dots in the title bar to open **Settings**. Pages open in
the same menu. Use **Back** to return to the previous page. Click outside
the menu or press `Esc` to close it.

#### Capture

- **Device settings** opens the [4K X controls](#device-settings) and reads
  the card while video continues playing.
- **Resolution** offers **Auto** and the native 16:9 resolutions available
  for the selected format. Auto picks the largest resolution. At 4K it prefers
  the highest rate up to 60 FPS, or the lowest advertised rate if all rates
  exceed 60 FPS. Selecting a resolution explicitly, including 3840x2160, uses
  that resolution's highest rate.
- **Color format** lets you choose **Auto** for the best GPU-native format or
  a format the card offers (NV12, P010, YUY2, I420, RGB24 or MJPEG).

#### Viewer

- **Game frame rate: 30 FPS** is for 30 FPS games carried in a 60 FPS signal,
  including many Switch 2 games. Elga uses capture timestamps to keep one
  frame per 1/30 second and drops the HDMI repeat before upload. This works
  with or without the enhancement add-on. Super resolution and frame
  generation then work from 30 FPS. A 60 FPS game is also limited to 30 FPS
  while this is on. When it's off, the enhancements treat the game as 60 FPS
  and limit faster capture modes (120, 144 or 240 FPS) to 60 FPS first.
  **Capture health** counts the frames removed. The setting starts off and
  Elga saves your choice.
- **Video enhancements** has two options. Both start off and Elga saves your
  choices.
  - **DLSS Super Resolution** upscales the video to the window size, up to 4K.
    It needs an RTX 20 series or newer GPU.
  - **Frame Generation (2x)** generates an in-between frame for every captured
    one. It needs an RTX 40 series or newer GPU. It adds about 33 ms of latency
    at 60 FPS, or 67 ms at 30 FPS, and delays the audio to match. Your display
    must support twice the source frame rate. **Frame generator** chooses NVIDIA
    DLSS Frame Generation (the default) or NVIDIA Video Frame Generation (VFG)
    at its Low, Medium or High preset. VFG interpolates from the frames alone,
    without optical flow. High is the slowest. VFG needs an add-on built with
    the NVIDIA Video Effects SDK and otherwise shows as Unavailable.

  An enabled option shows its state beside it (On, Starting, Not needed,
  Unavailable or Paused). Hover over it for the reason, such as a missing
  add-on, an unsupported GPU or an old driver.
- **Audio output** lets you choose the Windows default or a specific playback
  device. Right-click the title bar's audio button to open this page directly.
- **Window options** groups three controls.
  - **Pin window position** locks the top-left corner for this session.
  - **Always on top** is saved with the window layout.
  - **Show frame rate** (`P`) toggles the FPS value in the title bar.

#### Tools

- **Save screenshot** (`F8`) saves the current frame at native resolution,
  without the title bar, as
  `Pictures\Elga\Elga-YYYYMMDD-HHMMSS-mmmZ-NNN.png` (UTC time). Elga follows
  redirected Pictures folders such as OneDrive. If Pictures isn't available,
  screenshots go to a `Screenshots` folder next to the executable. Only one
  screenshot is saved at a time.
- **Capture health** shows capture and displayed FPS, time since the last
  frame, frames dropped by the viewer, conversion and capture errors, recovery
  requests, and the five most recent stalls of 500 ms or longer. Counts cover
  the current session. Frame loss inside the driver and HDMI signal status
  aren't measured. While an enhancement is on, the panel also shows the
  enhanced output rate, processing time, added delay, and missed deadlines.
- **Reconnect capture** reopens the video device with the current resolution
  and format choices. The driver shutdown runs in the background, so the window
  stays responsive.

### Device settings

Open **Settings → Device settings** to check the HDMI signal from the last
read. Choose **Refresh** after changing the source or using another app.
Click a section heading to expand or collapse it. Elga never saves hardware
preferences in its INI files or reapplies them at startup.

| Section | Controls and information |
| --- | --- |
| **Video** | Set **HDMI color range** to **Auto** to follow the source, **Expand** to convert limited (16–235) to full (0–255), or **Shrink** to convert full to limited. **HDR tone mapping** converts an HDR input to SDR on the card for capture. |
| **Audio input** | Choose HDMI or the 3.5 mm analog jack, then **Save input to card**. With analog selected, adjust **Line-in gain** and click **Save gain**. **Default (128)** stages unity gain. |
| **Picture** | Release a slider to set brightness, contrast, hue or saturation. **Reset** restores that control's driver default. |
| **EDID** | Choose **Input EDID mode**. **Merged** combines card and display capabilities. **Display** follows the monitor. **Internal** uses the [profile stored on the card](#internal-edid). |
| **Device information** | Check the capture format, firmware version, serial number and USB speed. |

Audio selection and gain persist on the card. These controls are enabled on
4K X revisions with a verified CS42L51 codec. The title bar volume and mute
still control only what you hear on the PC.

#### Internal EDID

Open **Settings → Device settings → EDID**.

1. Under **Internal EDID**, click **Save copy...** to back up the card's
   current profile as a `.bin` file.
2. Set **Input EDID mode** to **Internal**. Wait for capture to reconnect.
3. Click **Change...** and pick an installed preset or a custom `.bin` file.
   Elga looks for presets in Studio's local cache and 4K Capture Utility.
   The [Switch 2 VRR preset](https://help.elgato.com/hc/en-us/articles/52725376012945-Nintendo-Switch-2-freezes-with-VRR-when-using-Elgato-4K-S-4K-X-or-4K-Pro)
   appears when cached locally. It omits 4K HDR.
4. Review the selection and click **Apply EDID** to replace the card's
   internal profile. Keep USB connected while it saves.

EDID changes briefly interrupt HDMI. A profile your display cannot handle may
leave it blank. Select **Merged** to return to automatic negotiation. If a
write cannot be confirmed, check **Refresh** before trying again. Firmware
updates remain in Elgato's software.

### Switch 2 wake (optional)

The power button on the right of the title bar talks to an
[ESPHome](https://esphome.io/) device on the local network. That device must:

- be reachable at `switch2-waker.local`,
- have the ESPHome `web_server` component enabled, and
- expose a button entity named `Wake Switch 2`.

The app checks the button every 5 seconds. The command is enabled only while
the button is reachable. Pressing it sends
`POST /button/Wake%20Switch%202/press` in the background, so video never
stalls. Without such a device, the button stays disabled and the rest of the
app is unaffected.

### Saved settings

All three files are written next to the executable, so the app stays portable.

| File | Contents |
| --- | --- |
| `elga-camera.ini` | Audio volume |
| `elga-window.ini` | Normal window size, position, monitor, and always-on-top |
| `elga-video.ini` | Video enhancement choices |

On first launch, Elga fits the video and the scaled title bar within the
desktop work area, leaving room for the taskbar.
Closing the app while it's maximized, minimized, or fullscreen still saves the
normal window placement. If the saved monitor is no longer connected, the
window opens on an available display.

## How it works

**Capture.** Media Foundation's source reader opens the 4K X in the selected
16:9 mode, and unused streams are deselected so unread samples don't pile up.
A capture control thread stays asleep unless capture must stop, recover, or
service a device request. Recovery waits for Media Foundation's flush callback.
On shutdown, outstanding callbacks are detached before capture resources are
released.

**Video path.** NV12, P010, and YUY2 frames go from GPU to GPU. I420 and MJPEG
are converted to NV12, and RGB24 to 32-bit RGB, by a Windows transform. Results
stay on the GPU when the transform supports DXGI surfaces. Otherwise the app
falls back to a CPU upload that uses a read-only lock and the buffer's real row
pitch. Media Foundation needs a D3D11 device, so capture keeps one: its video
processor converts YUV frames to RGB using an explicit D3D11.1 color space and
writes them into one of three textures shared with the D3D12 renderer, then
signals a shared fence. The renderer waits for that fence on the GPU, and a
pass-through shader presents the frame through a double-buffered flip-model
D3D12 swap chain. The native GPU path has no CPU frame download, CPU color
conversion, or CPU-to-GPU upload.

**Color range.** In its 4K144 NV12 mode, the 4K X labels its output as full
range even though the sample values are video range. The viewer ignores that
label and tells the video processor the real encoding, which avoids washed-out
blacks. The **HDMI color range** setting changes the card's input conversion,
not this decoding.

**Responsiveness.** Capture writes a shared texture that is neither the newest
frame nor one the renderer is still reading; only if all three are busy is the
incoming frame dropped, before any buffer work is done. The window thread never
waits on the GPU to draw: it retries a frame whose back buffer is still in use. Repaints reuse the last
complete frame, so the controls keep working when HDMI stalls. Paints are
combined so that queued input is handled first, and a timer retries busy
presentations even when no new frame arrives. During a resize, only the latest
size is applied. While the window is minimized, capture-sized textures are
released and the swap chain shrinks to 1x1.

**Graphics device loss.** If a driver update, crash, or GPU reset removes the
D3D12 render device or the D3D11 capture device, the viewer stops drawing,
shuts capture down in the background, and rebuilds the devices, swap chain, video pipeline, title bar, and
enhancement session. Capture then resumes with the same choices. Attempts are
retried every 1–5 seconds, and the Microsoft Basic Render Driver is refused for
the first ten attempts so a restarting driver doesn't leave the app on CPU
rendering. Until recovery, the taskbar title and the window show that the
graphics device is being restored.

**UI.** Dear ImGui draws the title bar through its D3D12 backend. It is skipped
entirely while the bar is hidden in fullscreen, except to show screenshot
messages. Screenshots copy the frame back from the GPU only when you ask for
one, and they don't block the window: a worker thread encodes the PNG.

**Audio.** Miniaudio runs WASAPI in low-latency full-duplex mode, capturing the
card's audio input and playing it on the selected output. Volume is applied as
linear gain in the real-time callback. When frame generation adds video delay,
a preallocated ring buffer in the same callback delays audio by the same
amount, up to 250 ms.

**Video enhancements.** The optional add-on shares the D3D12 device and runs on
its own queue and worker thread with bounded slot pools, synchronized by fences;
frames stay on the GPU. Capture callbacks
never wait for it. If the add-on is missing or fails, the viewer falls back to
the normal path. See [`docs/VIDEO_ENHANCEMENTS.md`](docs/VIDEO_ENHANCEMENTS.md).

**Memory.** Per-frame allocations come from a fixed 64 KiB arena that is reset
after every frame. Window callbacks free their temporary allocations when they
return.

**Device settings.** Requests use the same capture worker and the same live Media
Foundation source as video. Before enabling writes, the worker finds the
matching KS extension node, checks property support, confirms protocol
version 4, and reads the current mode. Writes are never retried automatically.
The worker pauses sample requests during writes and checks the result with
a separate read. Only EDID mode and profile writes require capture to reopen.
The optional profile writer verifies the SDK handle against the active card's
serial and current EDID before programming. See
[`docs/EDID_PROTOCOL.md`](docs/EDID_PROTOCOL.md) for the transport details and
test fixtures.

## Hardware verification

On the development system, the 4K X negotiated 3840x2160 NV12 at 144.001 FPS.
The viewer captured and presented about 144 frames per second and completed
twelve consecutive fullscreen transitions without crashing. NV12, P010, and
YUY2 were also tested at native 720p, 1080p, 1440p, and 2160p.

On 2026-09-11, the EDID transport was checked on a connected 4K X (PID `009B`).
Protocol identification, changes to Merged, Display, and Internal, separate
readback, capture recovery, minimize and restore, and refresh all passed, and
the original Merged mode was restored afterwards. Physical unplug and replug
testing is still pending.

On 2026-10-17, HDMI color range control was checked on the same card while
capturing 3840x2160 NV12 at 60 FPS. Three runs each changed Auto to Expand,
Shrink, and back to Auto, confirmed every change with a separate read, and
recorded no capture source errors. The original Auto setting was restored.

Also on 2026-10-17, the device-loss stress build simulated three graphics
device losses while capturing 3840x2160 NV12 at 60 FPS. Each rebuild succeeded
on its first attempt, and capture resumed in the same mode. A real driver reset
hasn't been tested yet.

On 2026-12-19, read-only device checks on PID `009B` verified the HDMI
no-signal state, USB speed, serial, firmware, internal EDID, tone mapping,
audio route, gain and all four picture values during 4K60 capture. New
writes and active HDMI signal reporting have only been tested with fixtures.

**EDID troubleshooting:** close other capture apps, connect the 4K X directly to
the PC, make sure a display is attached to the card's HDMI output, reopen the
viewer, and choose **Device settings → Refresh**. EDID writes stay disabled whenever the
protocol or the current mode can't be verified.

## Repository layout

```text
src/             Application source, tests, and local Windows API bindings
native/video/    Optional C++ NVIDIA video enhancement backend (CMake)
vendor/          Vendored Dear ImGui Odin bindings and static library
scripts/         ImGui library rebuild and release path checks
docs/            EDID protocol, video enhancements, release checklist, reviews
.github/         Issue and pull request templates
build.ps1        Release and debug build script for the viewer
build-video.ps1  Build, test, and package script for the enhancement add-on
```

## Contributing and releases

[`CONTRIBUTING.md`](CONTRIBUTING.md) lists the setup, the required local checks
(`odin check`, `odin test`, the stress-define build, the optional GPU tests, and
a release build), and what to report from hardware testing. There's no hosted
CI, so these checks are run locally. Please use the GitHub issue templates so
the capture mode and system details are included.

Releases are prepared by hand using [`docs/RELEASING.md`](docs/RELEASING.md).
User-visible changes are tracked in [`CHANGELOG.md`](CHANGELOG.md).

## License

Elga Camera, including the optional video add-on source, is free software
under the [GNU General Public License, version 3 only](LICENSE)
(`GPL-3.0-only`). It comes without warranty.

Third-party components retain their [own licenses](THIRD_PARTY_NOTICES.md).
The NVIDIA SDKs and runtimes are supplied separately. Keep locally built
NVIDIA packages out of public releases pending a review of the applicable
distribution terms. See the [release checklist](docs/RELEASING.md).

Elgato is a trademark of its respective owner. This project is not affiliated
with or endorsed by Elgato.
