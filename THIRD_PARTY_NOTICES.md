# Third-party notices

Elga Camera and its video add-on source are licensed under the
[GNU General Public License, version 3 only](LICENSE) (GPL-3.0-only).
Third-party components retain the terms described below.

## Optional NVIDIA video enhancements

The base executable does not bundle NVIDIA SDKs or NVIDIA runtime DLLs. The
optional backend targets the NVIDIA DLSS SDK 310.9.16 (DLSS Super Resolution and
DLSS Frame Generation) and the Optical Flow SDK 5.0.7 (header
only; the optical-flow runtime ships with the NVIDIA driver). Obtain those SDKs
from NVIDIA under their accompanying terms; the DLSS SDK's `LICENSE.txt` governs
redistribution of `nvngx_dlss.dll` and `nvngx_dlssg.dll`. An add-on package
must include applicable NVIDIA licenses/notices and permitted dependencies.
Packaging copies SDK notices and records SHA-256 hashes; it does not download
SDKs or grant redistribution rights. The GPL grant for Elga excludes
separately obtained SDKs and runtimes. Treat NVIDIA packages as local builds
pending a compatibility review. See `docs/VIDEO_ENHANCEMENTS.md` for details.

Optionally, the backend also targets the NVIDIA Video Effects SDK 1.3.0 with its
Video Frame Generation feature. A package built with it carries
`NVVideoEffects.dll`, `NVCVImage.dll`, `cudart64_12.dll` and
`nvVFXVideoFrameGeneration.dll` under the NVIDIA Software License Agreement, the
Product-Specific Terms for NVIDIA AI Products and the NVIDIA Open Model License,
copied into its `vfx/license` folder. Those terms allow redistribution only as
part of an application, with end-user terms at least as protective, and forbid
publishing benchmark results without NVIDIA's permission. `cuda.h` from the CUDA
Toolkit is used at build time only.

## Veyra-NRVideo

On 2026-12-02, Elga contributors adapted the following code by Likely7 and
the [Veyra-NRVideo contributors](https://github.com/Likely7/Veyra-NRVideo/tree/9c0c5352e78e2c6577495545ce81af4cd69588be)
for Elga's D3D12 backend under [GPL version 3](LICENSE).

- `native/video/backend.cpp` adapts the motion-vector shaders and constants
  from `shaders/FlowRefine.hlsl`, `shaders/FlowFill.hlsl` and `shaders/FlowAdapt.hlsl`.
- `native/video/provider_nvidia.cpp` adapts the DLSS Frame Generation
  parameters from `src/ngx/DlssFgBackend.cpp`.

The [upstream license](https://github.com/Likely7/Veyra-NRVideo/blob/9c0c5352e78e2c6577495545ce81af4cd69588be/LICENSE)
and the modified code are provided without warranty.

## odin-imgui and Dear ImGui

The repository vendors generated Odin bindings and a Windows static library
from [odin-imgui](https://gitlab.com/L-4/odin-imgui) by Trevin Sorenson. The
library includes [Dear ImGui](https://github.com/ocornut/imgui) by Omar Cornut.
The [bindings license](vendor/odin-imgui/LICENSE) and
[Dear ImGui license](vendor/odin-imgui/LICENSE.imgui.txt) share the MIT
terms reproduced here for binary distributions.

```text
Copyright (c) 2024 Trevin Sorenson
Copyright (c) 2014-2026 Omar Cornut

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

The vendored copy is odin-imgui commit `a116eb1` with `imgui_version` set to
`v1.92.9b-docking`. Its C bindings come from the dear_bindings release
`DearBindings_v0.21_ImGui_v1.92.9b-docking`.
[`scripts/rebuild-imgui.py`](scripts/rebuild-imgui.py) uses the default
Windows backends from `build.py` and pins the upstream source revisions.
The checked-in library was rebuilt with MSVC 19.52.37032 (toolset 14.52)
with local compilation paths and object debug records removed.
Two local changes differ from upstream: `gen_odin.py` uses dear_bindings'
evaluated value for enum expressions that start with C's `~`, and
`imgui_impl_wgpu` reads `CmdLists.Size` in place of the removed
`CmdListsCount`. The `wasm/` objects were not rebuilt and remain at Dear ImGui
1.92.8; this Windows viewer does not use them. The `imgui_impl_webgl` binding
already failed to compile upstream and is unchanged.

## miniaudio

Audio capture and playback use [miniaudio](https://miniaud.io/) through Odin's
vendor package. Miniaudio is available under its public-domain dedication or
the MIT No Attribution license, at the recipient's option.

## Odin and libcurl

The Windows viewer build includes Odin's license in `licenses/Odin.txt`.
Odin's Windows curl package links Brotli, nghttp2, zlib and Zstandard.
The build copies their licenses and curl's from the installed toolchain
to `licenses/curl/`.

Nintendo Switch 2 wake requests use [libcurl](https://curl.se/libcurl/)
through Odin's vendor package. Libcurl is distributed under the following
license:

Copyright (c) 1996 - 2025, Daniel Stenberg, daniel@haxx.se, and many
contributors, see the THANKS file.

All rights reserved.

Permission to use, copy, modify, and distribute this software for any purpose
with or without fee is hereby granted, provided that the above copyright
notice and this permission notice appear in all copies.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT OF THIRD PARTY RIGHTS. IN
NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE
OR OTHER DEALINGS IN THE SOFTWARE.

Except as contained in this notice, the name of a copyright holder shall not
be used in advertising or otherwise to promote the sale, use or other dealings
in this Software without prior written authorization of the copyright holder.

## stb_image_write

PNG screenshots use [stb_image_write](https://github.com/nothings/stb)
through Odin's vendor package, under its MIT license:

Copyright (c) 2017 Sean Barrett

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.

## Platform APIs

Media Foundation, Direct3D 11 and 12, DXGI, WASAPI, and Win32 are Windows platform
APIs supplied by Microsoft and are not vendored in this repository.

Third-party names and trademarks belong to their respective owners.
