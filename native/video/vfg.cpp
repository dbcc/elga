#include "vfg.h"
#include "nvVFXVideoFrameGeneration.h"
#include <algorithm>
#include <mutex>

namespace {
const VfxApi* api=nullptr;
void note(const char* what,const char* detail="") { videoLog("VFG: %s %s\n",what,detail); }
bool ok(NvCV_Status status,const char* what) {
    if(status!=NVCV_SUCCESS) note(what,api->errorString(status));
    return status==NVCV_SUCCESS;
}
}

bool Vfg::runtime(const std::wstring& directory,bool (*trusted)(const std::wstring&)) {
    static std::once_flag once;
    std::call_once(once,[&] {
        std::wstring bin=directory+L"\\vfx\\bin";
        std::wstring feature=directory+L"\\vfx\\features\\nvvfxvideoframegeneration\\bin\\nvVFXVideoFrameGeneration.dll";
        const VfxApi* loaded=loadVfx(bin,trusted);
        if(!loaded || !trusted(feature)) { note("runtime missing or unsigned"); return; }
        // The core looks the feature up by name but cannot resolve its imports
        // (NVCVImage.dll, cudart64_12.dll in vfx\bin) from there; loading it here
        // first, with vfx\bin as an extra directory, lets the core use this
        // module. AddDllDirectory is process-wide: until RemoveDllDirectory, any
        // load that asks for user directories also searches vfx\bin.
        DLL_DIRECTORY_COOKIE cookie=AddDllDirectory(bin.c_str());
        HMODULE module=cookie?LoadLibraryExW(feature.c_str(),nullptr,
            LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR|LOAD_LIBRARY_SEARCH_USER_DIRS|LOAD_LIBRARY_SEARCH_SYSTEM32):nullptr;
        if(cookie) RemoveDllDirectory(cookie);
        // Kept loaded for the rest of the process, like the core.
        if(module) api=loaded; else note("feature did not load");
    });
    return api!=nullptr;
}

std::unique_ptr<Vfg> Vfg::create(Gpu& gpu) {
    if(!api) return nullptr;
    std::unique_ptr<Vfg> v(new Vfg);
    if(!v->bridge.init(gpu.device.Get())) { note("no CUDA device on this adapter"); return nullptr; }
    CudaBridge::Scope scope(v->bridge);
    if(!scope.active) return nullptr;
    if(!ok(api->createEffect(NVVFX_FX_VIDEO_FRAME_GENERATION,&v->effect),"create effect")) { v->effect=nullptr; return nullptr; }
    if(!ok(api->cudaStreamCreate(&v->stream),"create stream")) { v->stream=nullptr; return nullptr; }
    // Automatic shot-change detection stays on (the SDK default): across a cut
    // the filter repeats the new frame instead of blending two scenes.
    return ok(api->setCudaStream(v->effect,NVVFX_CUDA_STREAM,v->stream),"stream")?std::move(v):nullptr;
}

bool Vfg::configure(Gpu& gpu,UINT w,UINT h,uint32_t preset) {
    preset=std::min<uint32_t>(preset,NVVFXVIDEOFRAMEGENERATION_MODE_HIGH);
    if(loaded && w==width && h==height && preset==mode) return true;
    CudaBridge::Scope scope(bridge);
    if(!scope.active) return false;
    loaded=false;
    if(w!=width || h!=height) {
        width=height=0;
        for(unsigned i=0;i<3;++i) {
            auto& image=images[i];
            image.release(bridge);
            if(!image.create(bridge,gpu,w,h,DXGI_FORMAT_R8G8B8A8_UNORM) ||
               !ok(api->imageInit(&views[i],w,h,int(image.pitch()),reinterpret_cast<void*>(image.pointer),NVCV_RGBA,NVCV_U8,NVCV_CHUNKY,NVCV_GPU),"image"))
                return false;
        }
        width=w; height=h;
    }
    // Load selects the model for the mode and size, so both are set first.
    loaded=ok(api->setU32(effect,NVVFX_INPUT_WIDTH,w),"width") && ok(api->setU32(effect,NVVFX_INPUT_HEIGHT,h),"height") &&
        ok(api->setU32(effect,NVVFXVIDEOFRAMEGENERATION_MODE,preset),"mode") && ok(api->load(effect),"load") &&
        ok(api->setImage(effect,NVVFX_OUTPUT_IMAGE,&views[result]),"output") &&
        // Time-step mode: each run makes the frame at NVVFXVIDEOFRAMEGENERATION_TIMESTEP.
        ok(api->setU32(effect,NVVFXVIDEOFRAMEGENERATION_FRAME_MULTIPLIER,0),"multiplier") &&
        // The first run after a load takes about three times as long as the
        // rest. Spend it here, during configuration, not on a live frame.
        ok(api->setImage(effect,NVVFX_INPUT_IMAGE_0,&views[0]),"warm-up") && ok(api->setImage(effect,NVVFX_INPUT_IMAGE_1,&views[1]),"warm-up") &&
        ok(api->setF32(effect,NVVFXVIDEOFRAMEGENERATION_TIMESTEP,0.5f),"warm-up") &&
        ok(api->run(effect,0),"warm-up") && ok(api->cudaStreamSynchronize(stream),"warm-up");
    mode=preset;
    return loaded;
}

bool Vfg::generate(Gpu& gpu,ID3D12Resource* frame,bool reset,const Provider::Target& output) {
    unsigned current=previous^1u;
    images[current].fromTexture(gpu,frame);
    // A reset only seeds the previous image; the copy runs with the caller's list.
    if(reset) { previous=current; return true; }
    // The filter reads both images on CUDA: finish the D3D12 work first.
    int64_t started=videoNow();
    uint64_t value=gpu.execute();
    bool copied=value && gpu.wait(value);
    int64_t waited=videoNow();
    bool ran=false;
    if(copied) {
        CudaBridge::Scope scope(bridge);
        ran=scope.active && ok(api->setImage(effect,NVVFX_INPUT_IMAGE_0,&views[previous]),"previous") &&
            ok(api->setImage(effect,NVVFX_INPUT_IMAGE_1,&views[current]),"current") &&
            // A frame-multiplier change resets the time step, so set it every run.
            ok(api->setF32(effect,NVVFXVIDEOFRAMEGENERATION_TIMESTEP,0.5f),"time step") &&
            ok(api->run(effect,0),"run") && ok(api->cudaStreamSynchronize(stream),"synchronize");
    }
    if(videoDiagnostics()) {
        timing.d3d12+=waited-started; timing.cuda+=videoNow()-waited;
        if(++timing.frames==120) {
            videoLog("VFG: per frame %.2f ms D3D12 work and wait, %.2f ms filter\n",
                double(timing.d3d12)/timing.frames/10000,double(timing.cuda)/timing.frames/10000);
            timing={};
        }
    }
    // The caller records into the list after this, whatever happened here.
    if(!gpu.begin() || !copied) return false;
    previous=current;
    if(!ran) { failed=true; return false; }
    images[result].toTexture(gpu,output());
    return true;
}

Vfg::~Vfg() {
    CudaBridge::Scope scope(bridge);
    if(effect) api->destroyEffect(effect);
    if(stream) api->cudaStreamDestroy(stream);
    for(auto& image:images) image.release(bridge);
}
