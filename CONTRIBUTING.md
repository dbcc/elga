# Contributing

Thanks for helping improve Elga Camera. Changes should keep the native capture
path small, predictable, and free of CPU frame copies whenever Windows exposes
a GPU surface.

## Development setup

You need Windows 10 or 11 x64, Visual Studio C++ Build Tools with a Windows SDK,
and Odin. The compiler revision used for the current build is recorded in
[`ODIN_VERSION`](ODIN_VERSION).

Clone the repository with normal Git settings; the Dear ImGui Odin bindings and
Windows static library are vendored, so there are no submodules to initialize.

Build from PowerShell:

```powershell
.\build.ps1 -Configuration Debug
```

## Required local checks

Run these before opening a pull request:

```powershell
odin check src -vet -strict-style
odin test src -vet -strict-style -out:build/elga-tests.exe
odin check src -vet -define:ELGA_FULLSCREEN_STRESS=true -define:ELGA_FORMAT_STRESS=true -define:ELGA_DEVICE_LOSS_STRESS=true
.\build.ps1 -Configuration Release
.\scripts\check-release-paths.ps1
```

The path check scans the Windows ImGui library and release executable for
embedded profile and checkout paths. To rebuild the library from its pinned
sources, run `python scripts/rebuild-imgui.py` in an x64 MSVC developer prompt
with Python 3.10+, Git and `llvm-objcopy` on PATH. The script downloads the
dependencies into `build/` on first use and checks the archive's symbols
before replacing it. Run the viewer and GPU checks again after rebuilding.

The stress defines compile the fullscreen, capture-format, and device-loss
harnesses. Built with `-define:ELGA_DEVICE_LOSS_STRESS=true`, the viewer
simulates three graphics device losses, rebuilds after each, and exits; its
stderr shows each recovery. To exercise a real loss on hardware, press
`Win+Ctrl+Shift+B` while capturing, which restarts the graphics driver.
On a machine with a D3D12 GPU that also offers D3D11 video processing, also run
the synthetic pixel tests (set `ELGA_D3D12_DEBUG=1` to fail them on D3D12
debug-layer errors):

```powershell
odin test src -vet -strict-style -define:ELGA_GPU_TESTS=true -out:build/elga-gpu-tests.exe
```

These check all six presentation formats through software buffers and padded
DXGI surfaces, shared slots and fences between the D3D11 capture device and the
D3D12 renderer, the ImGui backend across device rebuilds, and GPU readback. They do not require a
capture card and do not test device negotiation or Windows decoding transforms.

If you have an Elgato 4K X, also exercise the affected formats and resolutions
on hardware. Include the tested Windows version, GPU, driver, USB connection,
format, resolution, and frame rate in the pull request.

## Pull requests

- Keep changes focused and explain user-visible behavior.
- Preserve cleanup for every COM interface, handle, thread, and GPU resource.
- Do not add per-frame heap allocations or CPU frame conversions to native GPU
  paths.
- Keep capture callbacks non-blocking except for required GPU synchronization.
- Update the README and changelog when behavior, controls, requirements, or
  supported formats change.
- Avoid editing `vendor/` unless updating the complete vendored dependency and
  its license information.

## Reports without the hardware

Code, documentation, build-system, and static-analysis contributions do not
require a capture card. Clearly state when a change has only been build-tested
and still needs hardware verification.
