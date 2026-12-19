#pragma once
// NVIDIA Video Effects SDK core (NVVideoEffects.dll, NVCVImage.dll), loaded at
// run time from a directory the add-on chooses. Nothing links against the SDK:
// this file also defines the NvCVImage functions that the SDK header's inline
// C++ members call, forwarding them to
// the loaded NVCVImage.dll. NVIDIA's own proxy sources would instead change the
// process-wide DLL search path.
#include <windows.h>
#include <string>
#include "nvVideoEffects.h"
#include "nvCVImage.h"

struct VfxApi {
    decltype(&NvVFX_CreateEffect) createEffect=nullptr;
    decltype(&NvVFX_DestroyEffect) destroyEffect=nullptr;
    decltype(&NvVFX_SetU32) setU32=nullptr;
    decltype(&NvVFX_SetF32) setF32=nullptr;
    decltype(&NvVFX_SetImage) setImage=nullptr;
    decltype(&NvVFX_SetCudaStream) setCudaStream=nullptr;
    decltype(&NvVFX_Load) load=nullptr;
    decltype(&NvVFX_Run) run=nullptr;
    decltype(&NvVFX_CudaStreamCreate) cudaStreamCreate=nullptr;
    decltype(&NvVFX_CudaStreamDestroy) cudaStreamDestroy=nullptr;
    decltype(&NvVFX_CudaStreamSynchronize) cudaStreamSynchronize=nullptr;
    decltype(&NvCVImage_Init) imageInit=nullptr;
    decltype(&NvCV_GetErrorStringFromCode) errorString=nullptr;
};

// Loads NVVideoEffects.dll from directory, with NVCVImage.dll and the CUDA
// runtime beside it; trusted() is asked about each DLL first. Returns nullptr
// when the runtime is missing or untrusted. Call once per process: the DLLs
// stay loaded, since the CUDA runtime is not designed to be unloaded.
const VfxApi* loadVfx(const std::wstring& directory,bool (*trusted)(const std::wstring& path));
