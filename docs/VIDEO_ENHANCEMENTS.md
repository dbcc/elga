# Optional video enhancements

Settings > Video enhancements contains independent **DLSS Super Resolution** and
**Frame Generation (2x)** toggles, both off initially, and a **Frame generator**
choice: NVIDIA DLSS Frame Generation (default) or NVIDIA Video Frame Generation
(VFG) at its Low, Medium or High preset. Preferences persist in `elga-video.ini`
beside the executable (`frame_generator=dlss|vfg_low|vfg_medium|vfg_high`). RTX
Video Super Resolution and the Optical Flow SDK's NvOFFRUC interpolation were
removed.

## NVIDIA Video Frame Generation

VFG is the Video Frame Generation filter of the NVIDIA Video Effects SDK 1.3.0
(Maxine), feature `nvvfxvideoframegeneration`. It interpolates from the previous
and current real frame alone, so with VFG the add-on skips optical flow and
motion refinement unless DLSS Super Resolution also runs, and allocates no
frame-generation motion vectors. The presets map to the filter's mode (0 Low,
1 Medium, 2 High; Medium is NVIDIA's default). Only 2x is offered: the pipeline
generates one midpoint per source frame, so the filter's 3x-8x multipliers are
not used. Automatic shot-change detection stays on, so across a cut the filter
repeats the new frame. VFG runs on RTX 40 series and newer GPUs.

- Runtime: four NVIDIA-signed DLLs in the add-on folder, in the SDK's layout:
  `vfx/bin/NVVideoEffects.dll`, `NVCVImage.dll`, `cudart64_12.dll`, and
  `vfx/features/nvvfxvideoframegeneration/bin/nvVFXVideoFrameGeneration.dll`
  (about 200 MB, models included). TensorRT, cuBLAS and the rest of the SDK's
  `bin` folder are not used. `vfx_runtime.cpp` loads the core by full path and
  defines the `NvCVImage` functions the SDK header's inline members call;
  NVIDIA's proxy sources are not used because they change the process-wide DLL
  search path. The core looks the feature up by name and cannot resolve its
  imports from there, so `vfg.cpp` loads the feature first, with `vfx/bin` added
  as a DLL directory for that one call. All four stay loaded for the process.
- Lifetime: the session keeps a loaded filter between configurations (the
  backend's `ProviderCache`), so toggles, refresh-rate changes and resizes reuse
  it; the model reloads only when the generation size or preset changes. It is
  released when VFG is no longer selected, when no effect is requested, and with
  the session.
- Frames: `cuda_bridge.cpp` shares D3D12 buffers with CUDA through the driver API
  (`nvcuda.dll` at run time, `cuda.h` at build time). Per generated frame the
  real frame is copied into a pitched shared buffer, the D3D12 list is executed
  and waited for, the filter runs synchronously on its CUDA stream (time step 0.5,
  previous and current image), and the list is begun again for the copy out. The
  output slot is taken only then (`Provider::Target`), so the CPU wait does not
  hold one. The first frame after a reset only seeds the previous image. The
  filter's first run after a model load is several times slower than the rest,
  so `Vfg::configure` runs it once on the spare images.
- Frames are processed one at a time. CUDA and D3D12 work time-slice the GPU
  instead of running concurrently (measured with VFG and a D3D12 compute load
  on two threads), so overlapping one frame's generation with the next frame's
  super resolution would not shorten either.
- Hardware cases in `nvidia_test.cpp` cover each preset, the 4K 30 FPS override
  with text, a still menu at 1440p and DLSS SR + VFG. No VFG results are recorded
  in this project: the VFX SDK license (section 8.9) forbids disclosing benchmark
  results without NVIDIA's permission. Run the cases locally to compare.
- Not yet verified: the live app on real captures, device loss while the CUDA
  context is in use, and RTX 20/30 behaviour (where VFG must report Unavailable).

Build with `-VfxSdk <VideoFX root>` (the feature installed with
`install_feature.ps1 -features nvvfxvideoframegeneration`, which needs an NGC API
key) and `cuda.h` from a CUDA Toolkit (`CUDA_PATH`, or `-DCUDA_INCLUDE`). With
`-Package`, the four DLLs and the feature's three license PDFs go into the `vfx`
folder. NVIDIA allows redistribution only as part of an application and with
end-user terms at least as protective as its own (sections 1.1.3 and 1.3.3 of
the agreement in `vfx/license`); review them before sharing a package. Without
`-VfxSdk` the add-on reports VFG as Unavailable.

## Validation status

The add-on builds against the DLSS SDK 310.9.16 (NGX core, DLSS SR and DLSS-G)
and the Optical Flow SDK 5.0.7 header (`nvOpticalFlowD3D12.h`; the runtime ships
with the driver). One `NVSDK_NGX_D3D12_Init_with_ProjectID` call on the shared
D3D12 device serves both features. Measured 2026-11-19 on an RTX 5090, driver
621.24, three-second synthetic sequences:

| Case | Original / generated outputs | Mean worker time |
| --- | --- | --- |
| 720p DLSS SR, 60 FPS | 180 / 0 | 3.6 ms |
| 1080p DLSS SR, 60 FPS | 180 / 0 | 5.5 ms |
| 720p 60 to 120, DLSS-G | 178 / 178 | 3.9 ms |
| 1080p 60 to 4K 120, DLSS SR + DLSS-G | 177 / 173-175 | 6.9 ms |
| 4K, 30 FPS override, DLSS-G | 87 / 87-88 | 14-16 ms (22.5 ms with a moving object) |
| Still menu with dithered flat tiles, 1440p 30 / 720p 60, DLSS-G | 88 / 88, 178 / 178 | 13.7 ms, 4.7 ms |

Measured 2026-11-20 with the Veyra-NRVideo motion path. Text cases overlay
high-contrast text and measure its mean absolute error (0-255) in generated
frames against where it really is:

| Case | Veyra-NRVideo settings (current) | Previous elga motion path |
| --- | --- | --- |
| Panning pattern, distance from the temporal midpoint, 720p / 1080p | 0.35 / 0.57 | 0.61 / 0.26 |
| Static text over a slow drift, a brightness pulse, or beside a moving object (720p and 4K) | 0.25-0.38 | 0.25-0.39 |
| Static text over a fast pan, 720p / 4K | 0.74 / 6.86 | 0.42 / 1.20 |
| Scrolling text, 4K, 30 FPS override | 21.55 | 2.26 |
| Scrolling 2-pixel detail, 720p | 7.12 | 22.0 |
| Still menu (flat dithered tiles, a pulsing square) after scrolling and stopping, outside the square | 0.000 | 0.001 |

With Veyra's motion-vector scale (`-1/width`, `-1/height` on current-to-previous
pixel vectors), every case above matched a run with a zero scale to two
decimals, and the old and new vector fields gave identical results: DLSS-G then
effectively relies on its own optical flow. With a scale of 1, DLSS-G follows the
supplied vectors; Veyra's vectors then measured 0.04 / 0.01 at the midpoint, 0.30
/ 0.39 for static text over a fast pan, 2.74 for 4K scrolling text, 26.4 for
720p 2-pixel detail and 0.03 on the still menu. Veyra's settings were chosen
deliberately; the 4K text limits in `nvidia_test.cpp` were relaxed to match and
only guard against further regressions.

A live 4K60 NV12 Switch capture with DLSS-G on a 240 Hz display held about 59
original plus 59 generated FPS with 33 ms added delay, before the refinement,
highest-quality flow and game-rate limit were added. This is a timing-log
observation, not visual or audio-alignment acceptance. The current build in the
live app, DLSS SR in the live app, image quality on real game content (including
reported text glitches whose cause is not yet known), scene cuts, the game-rate
limit with repeated frames from 120/144/240 Hz capture modes, and RTX 20/30
behaviour (where DLSS-G must report Unavailable) remain unverified. Every 4K
frame-generation case runs at 30 FPS; 4K at 60 FPS leaves 16.7 ms per frame,
which the moving-object case (about 17 ms) would exceed, and is untested.

A frame dump of the live Switch home menu (DLSS-G, 30 FPS override, the previous
motion path) showed dark blotches in flat tiles where optical flow returned
arbitrary vectors of 16 px and more. The previous path's fill pass removed them in
a later dump. The Veyra-NRVideo settings have not been checked on the live menu;
the synthetic still-menu cases cover them.

## Build and installation

The normal `build.ps1` remains SDK-free. With CMake and Visual Studio C++ tools:

```powershell
# Build transport and run synthetic tests; installs nothing.
.\build-video.ps1

# Extract the specified official NVIDIA SDKs first.
.\build-video.ps1 -DlssSdk 'C:\SDKs\DLSS_SDK_310.9.16' `
    -OpticalFlowSdk 'C:\SDKs\optical_flow_sdk_5.0.7' -Package -ValidateHardware

# Optionally with NVIDIA Video Frame Generation (see above).
.\build-video.ps1 -DlssSdk 'C:\SDKs\DLSS_SDK_310.9.16' `
    -OpticalFlowSdk 'C:\SDKs\optical_flow_sdk_5.0.7' `
    -VfxSdk 'C:\SDKs\VFXSDK_windows_1.3.0.0\VideoFX' -Package -ValidateHardware
```

`native/video/sdk-versions.json` records targeted versions and official download
links. The DLSS SDK is the public `NVIDIA/DLSS` GitHub repository at tag
`v310.9.16`. Supply these exact versions; changing them requires renewed
acceptance. The package manifest records actual file hashes, not proof that an
arbitrary SDK directory matches the named version.

Packaging creates a fresh `build/video-package-*/enhancements/nvidia` folder
for local use. Its manifest covers the Elga GPL and third-party notices under
`licenses/elga/` as well as the SDK notices and binaries. The add-on links
NVIDIA's NGX library. Keep this package out of public releases until the
terms for distributing the combined binary have been reviewed.
After hardware acceptance, copy its `enhancements` folder beside the executable.
Restart Elga after changing runtime files. NGX is initialized with the project ID
in the CMake cache variable `ELGA_NGX_PROJECT_ID`; `-NgxAppId` supplies an
NVIDIA-registered application ID instead. Never ship `elga-video-test.dll` or the
DLSS SDK's `dev` (watermarked) runtimes.

The add-on contains `elga-video.dll`, `nvngx_dlss.dll`, `nvngx_dlssg.dll`, and
SDK notices. The optical-flow runtime `nvofapi64.dll` is part of the NVIDIA
driver and loads from System32. With `-VfxSdk` it also has the `vfx` folder
described under NVIDIA Video Frame Generation. `-ValidateHardware` runs
`video-nvidia-test.exe` against the packaged production DLL; it takes an optional
case index. It skips the VFG cases for an add-on without VFG, unless
`ELGA_EXPECT_VFG` is set, as `-VfxSdk` does, which makes a missing VFG a failure.

Development switches:

- `ELGA_VIDEO_DIAGNOSTICS=1`: SDK initialization and errors, every
  reconfiguration with its display refresh, and a timing sample every two
  seconds, on stderr. The add-on also reports its worker time with missed frames
  by cause (no input slot, no output slot, superseded output, over the source
  period) every two seconds, and VFG's time in D3D12 work and in the filter
  every 120 frames.
- `ELGA_D3D12_DEBUG=1` (Elga) or `ELGA_VIDEO_D3D12_DEBUG=1` (add-on tests):
  the D3D12 debug layer.
- `ELGA_VIDEO_DUMP=<folder>`: writes eight sets of real, generated and
  motion-magnitude frames as BMPs once frame generation has run for
  `ELGA_VIDEO_DUMP_SKIP` generated frames (default 180). Each set is one real
  frame and the frame generated before it; the sets are not consecutive, since
  every write stalls the worker. About 100 MB per set at 4K.

Missing components show **Unavailable** without disabling the other feature.
Libraries load only from the explicit add-on folder and System32; bundled NVIDIA
DLLs require valid NVIDIA signatures. Worker-side feature creation determines
hardware/driver support: DLSS-G needs an RTX 40 series or newer GPU, DLSS SR an
RTX 20 series or newer. If Windows selected another GPU, select NVIDIA for Elga
in Windows graphics settings and restart.

## Behavior

- DLSS Super Resolution scales to the video viewport, capped at 4K, and bypasses
  native-size or smaller viewports. Its quality mode follows the input/output
  ratio (Quality at 0.62 and above, then Balanced, Performance, Ultra
  Performance down to 0.32); other ratios report Unavailable (size). The render
  preset is the runtime default.
- Per game frame: optical flow, motion-vector refinement, DLSS SR, then DLSS-G on
  the super-resolved frame with motion vectors resampled to its size. A failed
  optical-flow pass pauses both features. The input conversion runs as its own
  command list, with a CPU wait, only when the duplicate check needs its readback
  or optical flow needs it finished; otherwise (VFG without SR, or the 30 FPS
  game rate) it heads the frame's main list.
- Motion vectors follow Veyra-NRVideo's optical-flow path. NVIDIA Optical Flow
  at its highest-quality setting gives one vector per 4x4 block in both
  directions. Refine: each pixel keeps whichever of its own block's vector and
  its eight neighbours' best matches the previous frame over a 3x3 luma patch
  (neighbours pay a 0.004 tie bias), and records that cost and the
  forward-backward disagreement (the backward vector at the previous-frame block
  it lands on should cancel it). Fill: a pixel whose cost exceeds 0.06, or whose
  disagreement exceeds 2 px, takes the vector of the most similar-coloured pixel
  within 64 px along eight directions whose own cost is at most 0.06 and
  disagreement at most 0.5 px (colour distance plus 0.002 per pixel of
  distance). Adapt: nearest-neighbour resampling to the frame-generation size.
  DLSS SR takes the source-size filled vectors. Motion shaders compile once per
  process (about 0.25 s, on the first configuration).
- DLSS-G, as in Veyra-NRVideo: a stationary perspective camera (90 degree field
  of view, near 0.1, far 1000), a zero depth plane, vector scale `-1/width`,
  `-1/height` (with which DLSS-G effectively uses its own flow; see Validation
  status), a monotonic frame identifier, a disable-interpolation status buffer,
  backbuffer, motion and depth declared always provided, HUD-less and UI inputs
  never provided, and full (not Lite) candidate blending.
- DLSS-G generates only the midpoint (2x). Display refresh must support twice the
  established source cadence, with a 0.5 Hz fractional-rate tolerance. After a
  reset (first frame, discontinuity, lost game frame) no generated frame is
  published until the next real frame.
- Exact GPU comparisons recognize stable 2-, 3-, and 4-frame repeat runs over
  one second of moving content. Static scenes retain the established cadence;
  noisy or ambiguous content uses capture cadence. Clean 30 FPS content carried
  in repeated 60 Hz frames can therefore target 60 FPS.
- Games run at 30 or 60 FPS, so the enhancements only ever process game frames.
  Capture modes faster than 60 FPS (72 Hz and up, such as 120, 144 or 240) are
  sampled at 60 FPS by capture timestamp before super resolution and frame
  generation; 59.94 and 60 Hz captures keep automatic cadence detection.
- **Game frame rate: 30 FPS** is a remembered setting in the main Settings menu.
  Enable it for a known 30 FPS game (for example, on Switch 2). The capture
  thread keeps one frame per 1/30 second (`Frame_Limiter` in `src/capture.odin`)
  and drops the rest before upload, with or without the add-on; a frame that
  could not be shown leaves its slot to the HDMI repeat. The add-on gets
  `gameFps=30` and samples on the same grid, so super resolution also runs at
  30 FPS, and frame generation interpolates to 60 FPS without requiring
  identical repeats.
  A 59.94 Hz capture is sampled at 29.97 FPS. Selection uses capture timestamps;
  native 30 FPS input is not halved again. It assumes the game runs at 30 FPS;
  fluctuating game rates or uneven repeats can still cause judder. Off restores
  automatic cadence detection. The setting defaults off. Changing it resets
  video/audio history.
- Interpolation adds two source periods: approximately 33 ms at 60 FPS or 67 ms
  at 30 FPS. Audio gets the same added delay, capped at 250 ms. Slower modes are
  bypassed. This compensates the new video buffer, not an unknown pre-existing
  capture-card audio/video offset.
- Input and output slot pools bound memory and backlog. Capture callbacks never
  wait for inference. Images remain on the GPU; only the four-byte
  duplicate-comparison result is read back.
- Thirty consecutive processing intervals over budget pause super resolution
  first, or frame generation when super resolution is inactive. Toggle off/on to
  retry. SDK errors fall back immediately.
- Configuration generations reject stale results. Repaints reuse cached output;
  they do not count as new frames. Elga's UI is composed afterward, but the
  console's own HUD is baked into video and can show interpolation artifacts.
- Screenshots retain native-source behavior. Turning both effects off releases
  worker GPU resources asynchronously and removes the additional audio delay.
- The NVIDIA App overlay injects a swap-chain proxy (`nvspcap64.dll`) into Elga.
  Any driver-level frame generation applied to Elga would stack on top of
  DLSS-G; leave such features off for Elga.

## ABI and ownership

`native/video/video_api.h` defines x64 ABI version 7; Odin tests check structure
sizes. Elga and the add-on share one `ID3D12Device`. The add-on runs its own
direct queue and worker thread; every resource crossing the boundary is in
`D3D12_RESOURCE_STATE_COMMON` whenever the other side may use it. No keyed
mutexes remain.

- `submit(queue, source, frame)` copies the borrowed BGRA capture frame into a
  free input slot on Elga's render queue and signals the add-on's input fence
  there; the worker queue waits on that fence on the GPU. Elga keeps the source
  frame pinned until its own later work on that queue completes.
- `poll` returns an output only after the worker's GPU work for it has finished.
  It leases at most one output until `release(queue, token)`.
- `release` signals the add-on's release fence on Elga's queue after the frame
  that copied the output into Elga's repaint cache; the output is reused once that
  fence passes. Leased pools survive configuration changes.
- `destroy` joins the worker only at shutdown, after Elga has drained its queue.

Capture itself stays on a D3D11 device because Media Foundation requires one.
It writes three shared BGRA slot textures and signals a shared D3D11 fence; the
render queue waits on that fence before reading a slot. The capture thread never
writes the newest frame or one the renderer has pinned, and reuses a slot only
after the render fence shows the GPU has finished reading it.

Worker status belongs to its configuration generation; obsolete setup cannot
override newer settings. A history counter flushes the UI cache and audio ring
on timestamp/cadence resets even if the requested audio delay stays unchanged.
The retry ticket separates explicit retries from resize/capture reconfiguration.
Polling selects the newest completed frame and never goes backward when an older
GPU job completes late.

## Hardware acceptance before release

Run CONTRIBUTING.md's checks and GPU tests, then `build-video.ps1` with both SDKs.
Test every toggle combination with all available formats and 720p through 4K.
Exercise true 30→60, 60→120, repeated 30-in-60 input, static scenes, cuts, noisy
input, missing runtimes, signature rejection, and independent SDK failures.

Exercise resize/fullscreen, display changes, rapid toggles, screenshots, stalls,
reconnects, format changes, and minimize/restore. Check D3D12 debug-layer output and
VRAM returning after disabling both effects. Measure presentation intervals
and original/generated counts. Use a flash/click source to compare audio timing.
Record GPU, driver, Windows, runtime hashes, input cadence/resolution, processing
time, missed deadlines, and added latency. Claim no 4K throughput until measured.
