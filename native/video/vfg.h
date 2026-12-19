#pragma once
// NVIDIA Video Effects SDK Video Frame Generation as the add-on's 2x generator.
//
// The runtime lives in the add-on folder in the SDK's own layout:
//   vfx\bin\NVVideoEffects.dll, NVCVImage.dll, cudart64_12.dll
//   vfx\features\nvvfxvideoframegeneration\bin\nvVFXVideoFrameGeneration.dll
// Frames reach CUDA through D3D12 buffers shared with it (cuda_bridge.h).
#include "cuda_bridge.h"
#include "vfx_runtime.h"
#include <memory>
#include <string>

struct Vfg {
    // Loads the runtime from directory\vfx once per process. trusted() is asked
    // about each DLL first. False when the runtime is missing or untrusted.
    static bool runtime(const std::wstring& directory,bool (*trusted)(const std::wstring&));
    // The filter on gpu's adapter, without a model yet. Returns nullptr on failure.
    static std::unique_ptr<Vfg> create(Gpu& gpu);
    // Prepares for w x h frames (R8G8B8A8) at preset (0 Low, 1 Medium, 2 High).
    // The model is reloaded, and the images recreated, only when these change.
    bool configure(Gpu& gpu,UINT w,UINT h,uint32_t preset);
    // Records frame (COMMON, R8G8B8A8) as the newest real frame. Unless reset,
    // also writes the frame halfway between the previous real frame and this
    // one into output(), which is asked for only once that frame is ready: it
    // executes and waits for gpu.list, runs the filter on CUDA, and begins the
    // list again, which is open on every return. The caller passes reset for
    // the first frame and after any false return.
    bool generate(Gpu& gpu,ID3D12Resource* frame,bool reset,const Provider::Target& output);
    // False once the filter has failed to run; such a filter is not reused.
    bool healthy() const { return !failed; }
    ~Vfg();
private:
    Vfg()=default;
    // images[0] and images[1] alternate as the previous and current real frame;
    // images[result] receives the generated one. views are the filter's
    // descriptions of the same memory and own none of it.
    static constexpr unsigned result=2;
    CudaBridge bridge;
    SharedImage images[3];
    NvCVImage views[3];
    NvVFX_Handle effect=nullptr;
    CUstream stream=nullptr;
    UINT width=0, height=0;
    uint32_t mode=0;
    bool loaded=false, failed=false;
    unsigned previous=0;
    // ELGA_VIDEO_DIAGNOSTICS: time per stage, logged every 120 frames.
    struct { int64_t d3d12=0, cuda=0; unsigned frames=0; } timing;
};
