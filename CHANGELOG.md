# Changelog

Notable changes to Elga Camera are documented here. The project follows
[Semantic Versioning](https://semver.org/) once versioned releases begin.

## Unreleased

### Licensing and distribution

- Elga Camera and the video add-on source are licensed under GPL-3.0-only.
  Builds include the GPL and third-party notices, including the MIT notices
  for Dear ImGui and its Odin bindings.
- Rebuilt the Windows ImGui library without user paths. Release builds now
  use relative Odin source paths and include the linked curl library notices.
- Local application settings, captures, diagnostic images and development
  tool settings are excluded from Git.

### Added

- **Settings → Device settings** groups the existing EDID mode and HDMI
  range controls with HDR tone mapping, hardware picture controls, HDMI or
  analog audio and line-in gain on supported 4K X revisions. Refresh reads
  the signal, firmware, serial and USB speed while capture continues.
- **Internal EDID** can back up the card's profile, validate custom files and
  apply local presets. Programming uses the installed 4K Capture Utility SDK
  after matching the active card and requires explicit confirmation.
- **Game frame rate: 30 FPS** moved from Video enhancements to the main
  Settings menu and now limits the captured video itself: it keeps one capture
  frame per 1/30 second by timestamp and drops the HDMI repeat before upload,
  with or without the enhancement add-on. A frame that cannot be shown leaves
  its slot to the repeat. Capture health counts the removed frames. A
  `display_30_fps=1` setting from a development build turns it on.
- **Frame generator** choice under Video enhancements: NVIDIA DLSS Frame
  Generation, or NVIDIA Video Frame Generation (VFG) from the Video Effects SDK
  1.3.0 at its Low, Medium or High preset. The add-on ABI is now 7. VFG skips
  optical flow unless DLSS Super Resolution needs it, and reaches CUDA through
  D3D12 buffers shared with it. `build-video.ps1 -VfxSdk` builds it in and, with
  `-Package`, adds its four runtime DLLs and license terms in a `vfx` folder.
  The loaded filter is kept between configurations and reloads its model only
  when the size or preset changes. Hardware cases cover each preset; the live
  app is not yet tested with it.
- Generated frames are written straight into their output slot instead of being
  copied there, for both generators. Picking a generator while frame generation
  is off no longer restarts super resolution.
- VFG runs its model once right after loading it, so the slow first run no
  longer lands on a live frame. Frames that need neither the duplicate check nor
  optical flow skip one CPU wait. `ELGA_VIDEO_DIAGNOSTICS` reports missed frames
  by cause and VFG's time per stage.

### Fixed

- Fullscreen keeps the video stationary as the bar and menus open. An open
  menu survives the switch to fullscreen, and the bar can hide even when the
  HDMI feed stalls. Escape dismisses the menu without leaving a blank panel.
- New and restored windows fit the video and scaled title bar above the
  taskbar, including at 150% on a 1080p display. Fullscreen follows monitor
  resolution and scaling changes.
- Interrupted picture slider drags and edits rejected during capture
  recovery revert to the last value read from the card.
- Video no longer freezes for good, with the capture settings locked, when an
  EDID or color range request and a source error arrive together. The capture
  thread now waits only while it has no queued work.
- A capture thread that stops on its own no longer leaves a queued EDID request
  or a pending source refresh behind, which kept the capture settings and
  Reconnect disabled until restart. Reconnect is also available while a
  failing source keeps retrying.
- A capture configuration that has worked is no longer rolled back to an older
  format or resolution when it later fails.
- Treat a Media Foundation error or end-of-stream report like a failed read
  instead of reading again at once.
- A mouse release is delivered even if the fullscreen title bar hides during
  the click, so the next click works and the window releases mouse capture.
- Open menus are no longer treated as part of the title-bar drag area.
- Moving between monitors with different scaling no longer shrinks the menus a
  little each time.
- Pinning the window while fullscreen or maximized pins its restored position.
- Leaving fullscreen after its monitor was disconnected places the window on a
  connected one.
- Closing the app releases audio and the capture card before waiting for a
  Switch wake beacon request to cancel.
- The wake beacon status can no longer mix a health check's result with a wake
  request's, which showed the wrong reason for an unavailable beacon. Only the
  health check updates it, and a failed wake request triggers one at once.
- Audio no longer dips briefly on window resizes, format changes, or minimize
  when no audio delay is in use.
- Settings files saved with a UTF-8 byte order mark are read instead of reset.
- `build-video.ps1 -Package` no longer skips NVIDIA runtimes when an SDK is
  kept under a folder named `dev` or `debug`, and no longer overwrites a
  license or notice file with a different one of the same name.

- Recover from a lost graphics device, such as a driver update, crash, or GPU
  reset, instead of freezing until restart. Capture stops in the background,
  every GPU object is rebuilt, and capture resumes with the same format and
  resolution. Failed attempts retry every 1–5 seconds, and the taskbar title
  shows the state meanwhile. Verified with a simulated loss on hardware; a real
  driver reset still needs testing.
- Clear an unhandled EDID result when capture restarts, so a reconnect at the
  wrong moment can no longer leave the capture settings disabled.
- Retry a read-only EDID query when the card returns a malformed reply, as it
  has shortly after streaming started.
- Preserve manual 30 FPS playback timing and audio delay across short capture
  gaps; replacement HDMI repeats retain their game-frame presentation slot.
- Prevent stale enhancement status and queued frames after reconfiguration or
  timestamp resets; flush audio history even when its delay length is unchanged.
- Preserve frame-generation audio delay when only super resolution pauses, and
  keep failed effects paused through resize until explicitly retried.
- Present completed enhancement frames without starving playback behind a newer
  GPU job; release capture ownership before drawing enhanced video.

### Changed

- The volume popup shows the percentage and mute status above the slider.
  Volume, gain and picture adjustments share the same slider design. Menus,
  tooltips and screenshot notifications use the same dark theme.
- Settings now groups controls under **Capture**, **Viewer** and **Tools**.
  Click a page to open it in place and use **Back** to return. Click outside
  the menu or press Escape to close it. **Window options** groups pinning,
  always on top and the frame rate display. **Audio output** is also available
  by right-clicking the audio button.
- **Device settings** has collapsible sections for **Video**, **Audio input**,
  **Picture**, **EDID** and **Device information**. The **EDID** section groups
  input mode and internal profile controls.
- **Video enhancements** shows each effect's state alongside its control and
  lists the frame generators on the same page. Automatic resolution and color
  format show the selected values.
- The viewer now renders with Direct3D 12: swap chain, video pass, Dear ImGui
  and screenshots. Capture keeps a D3D11 device for Media Foundation and hands
  frames over through three shared textures and a shared fence instead of a
  keyed mutex, so capture no longer drops a frame just because the previous one
  has not been presented yet. Set `ELGA_D3D12_DEBUG=1` to enable the D3D12
  debug layer.
- Video enhancements are DLSS only: DLSS Super Resolution and DLSS Frame
  Generation (RTX 40 series or newer) replace RTX Video Super Resolution and the
  Optical Flow SDK's NvOFFRUC interpolation. Generation runs after super
  resolution on the upscaled frame. The add-on ships only `nvngx_dlss.dll` and
  `nvngx_dlssg.dll` beside `elga-video.dll`.
- Motion vectors and DLSS Frame Generation parameters follow Veyra-NRVideo
  (GPL-3.0): optical flow in both directions, per-pixel choice among
  neighbouring block vectors with a forward-backward check, a fill for pixels
  without a match, a stationary perspective camera and Veyra's vector scale.
  With that scale DLSS-G effectively relies on its own optical flow: in
  synthetic tests fine 720p detail came through with 68% less error and a still
  menu stayed exact, while 4K text over or in motion got much worse (6.9 over a
  fast pan, 21.5 scrolling, against 1.2 and 2.3 before). Optical flow now costs
  about 5 ms more per 4K frame.
- A failed display-refresh read no longer restarts video enhancements (a
  precaution; not tied to a reproduced fault).
- The enhancement add-on shares Elga's D3D12 device and runs on its own queue;
  the add-on ABI is now version 6, so the application and add-on update together.
  `build-video.ps1` takes `-DlssSdk` (public DLSS SDK 310.9.16) and
  `-OpticalFlowSdk` (header only).
- Video enhancements only process game frames: **Game frame rate: 30 FPS** now
  limits the video to 30 FPS before super resolution as well as frame
  generation, and capture modes faster than 60 FPS are limited to 60 FPS first,
  so a 240 Hz capture mode is never interpolated frame by frame.
- Skip the unused HDMI repeat's color conversion when the 30 FPS override is active.
- Reduce duplicate-comparison atomic contention and omit unused history textures.
  SR-only processing uses three output textures instead of eight.
- Keep frame-generation sessions through window-size changes, skip unnecessary
  super-resolution initialization, and remove the presentation timer when frame
  generation is off.

### Added

- `ELGA_VIDEO_DUMP=<folder>` writes sets of real, generated and
  motion-vector frames from an active frame-generation session, for diagnosing
  interpolation artifacts.
- Settings > HDMI color range reads and changes the card's Auto, Expand, or
  Shrink input conversion over the same 4K X extension unit as the EDID mode.
  Changes are confirmed by a separate read and never reconnect capture.
- Remembered "Game frame rate: 30 FPS" override for frame generation of 30 FPS
  console games carried in 60 FPS capture streams, including nonidentical repeats.
- Optional, independent DLSS Super Resolution and DLSS Frame Generation settings
  saved in `elga-video.ini`. The base viewer remains SDK-free and falls back when
  the NVIDIA add-on is absent or unsupported.
- Optional C++ D3D12 processing worker, bounded fence-synchronized slot pools, exact
  repeated-frame cadence detection, timed presentation, and matching audio delay.
  Synthetic transport and real NVIDIA inference tests pass on RTX 5090; live
  capture quality and audio/video timing acceptance remain pending.

- Settings > Input EDID mode reads and changes Merged, Display, or Internal
  directly through the selected 4K X Media Foundation/KS source. Writes require
  protocol validation and matching readback, then recover capture asynchronously.
- Restores normal window size, position, monitor, DPI-scaled placement, and
  always-on-top from `elga-window.ini`.
- F8/Settings screenshot command saves native-resolution PNGs in Pictures/Elga,
  with asynchronous GPU readback, background encoding, and save feedback.
- Settings reconnect command reopens video capture without restarting the app;
  driver shutdown runs in a background worker.
- Capture-health panel reports measured FPS, viewer drops, errors, recovery
  requests, and bounded recent capture/presentation stall history.
- Native Windows viewer for the Elgato 4K X.
- GPU-native NV12, P010, and YUY2 capture paths.
- I420, RGB24, and MJPEG compatibility paths.
- Low-latency HDMI audio monitoring.
- Persistent 0–100% software volume control in a hover flyout on the audio
  button. Changing the volume automatically clears mute.
- Custom title bar and borderless fullscreen controls.
- Online-aware Nintendo Switch 2 wake control using Odin's libcurl bindings.

### Performance

- Capture redraws coalesce behind input so incoming frames do not monopolize
  the window message queue while dragging. Busy presentations return promptly,
  and resize bursts recreate buffers only for the latest requested size.
- Software 2D capture buffers use read-only locks and their actual pitch,
  avoiding unnecessary packed copies and copy-back on unlock.
- Busy capture frames are dropped before COM buffer queries and software-buffer
  merging; redundant audio output selection no longer restarts WASAPI.
- Unused Media Foundation streams are deselected to prevent unread sample queues.
- Direct D3D11 presentation with a double-buffered flip-model swap chain.
- Capture resources are released while minimized.
- Frame-local allocations use a fixed arena.

### Fixed

- Fullscreen controls and menus now overlay the video. Showing or hiding them
  keeps the picture size and position fixed. In windowed mode the title bar
  retains its own space above the 16:9 video.
- Window callbacks reclaim temporary settings-path allocations, including
  nested callbacks during resizing and other synchronous window operations.
- Focus changes stay bounded while the overlay is hidden or minimized, and
  returning to the app clears stale held input.
- Busy frame retries no longer depend on another captured frame arriving;
  occluded presentations do not count toward displayed FPS.
- Deferred minimize cleanup protects resources while presentation is active.
- Mouse clicks retain their event coordinates, including quick clicks between
  captured frames. Hover and wake updates run even under continuous painting.
- Valid padded software frames no longer require padding after the final row.
- GPU mutex timeouts no longer count as successful acquisitions; failed uploads
  release ownership for retry, and UI repaints reuse the last completed frame.
- Capture callbacks have reference-counted lifetimes and detach before shutdown;
  recovery waits for asynchronous flush completion and can be cancelled.
- Enable thread protection for the capture device shared with Media Foundation.
- Auto startup resolves the actual device modes instead of assuming 4K NV12.
- Padded GPU surfaces copy only the image area; software uploads reject invalid
  sizes and strides and always unlock successfully locked buffers.
- Top/bottom window resizing follows height, and held shortcuts toggle only once.
- Audio callbacks clear any output tail when input has fewer samples.
- Title-bar hover and input remain responsive when capture frames stop.
- Switch wake success and failure feedback returns to idle after two seconds.
- Concurrent app instances use separate temporary volume-settings files.

### Changed

- Internal cleanup: shared helpers for HRESULT checks, COM release, settings
  files, INI parsing, and device-name matching; capture selection is one
  `Capture_Config` value; the capture thread's EDID and recovery paths are
  split into small procedures. Unused title-bar icons were removed.
- Internal cleanup: window chrome and sizing moved out of `main.odin` into
  `window.odin`, and debug stress harnesses into `stress.odin`. EDID state
  shared with the capture thread is one documented `EDID_Channel`. Video
  enhancement preferences reuse the shared settings and INI helpers; the
  enhancement state receives its audio stream explicitly instead of through
  the global app. The frame-rate toggle uses the same deferred UI action as
  every other menu item.
- If the enhancement worker cannot start, a disabled effect now shows Off
  instead of Paused.
- The recorded Odin revision is now `dev-2026-10-nightly:84bc3fc`.
- Dear ImGui updated from 1.92.8 to 1.92.9b. The vendored bindings were
  regenerated and the static library rebuilt from source; build provenance and
  local binding changes are recorded in `THIRD_PARTY_NOTICES.md`, which now
  credits the correct odin-imgui project. Startup and a unit test verify that
  the bindings match the library's version and struct layout.
- Switch wake tooltips share one wording table for health and request errors.
- The EDID menu reports the extension as unavailable, instead of
  "verification failed: none", when the capture source cannot be opened.
- Simplified the title bar to fullscreen, audio, and Settings on the left,
  with Switch wake beside the window commands on the right. Capture format,
  resolution, position pinning, and always-on-top are in Settings; capture
  status fits the available width without covering the controls.
