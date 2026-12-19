// SPDX-License-Identifier: GPL-3.0-only
// Elga contributors adapted Veyra-NRVideo's DlssFgBackend parameters for
// this provider on 2026-12-02. See THIRD_PARTY_NOTICES.md for provenance.
#define NOMINMAX
#include "provider.h"
#include <wintrust.h>
#include <softpub.h>
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
static void diagnostic(const char* text, unsigned code=0) { videoLog("NVIDIA: %s (0x%X)\n",text,code); }
#ifdef ELGA_WITH_NGX
#include <nvsdk_ngx.h>
#include <nvsdk_ngx_helpers.h>
#endif
#ifdef ELGA_WITH_DLSS
#include <nvsdk_ngx_helpers_dlssg_d3d.h>
#endif
#ifdef ELGA_WITH_NVOF
#include <nvOpticalFlowD3D12.h>
#endif
#ifdef ELGA_WITH_VFX
#include "vfg.h"
#endif

namespace {
#ifdef ELGA_WITH_DLSS
// DLSS SR quality mode for an input/output ratio. The runtime renders at any
// size inside a mode's range; ratios outside every mode are rejected.
bool dlssMode(double ratio,NVSDK_NGX_PerfQuality_Value& mode) {
    if(ratio>1.0) return false;
    if(ratio>=0.62) mode=NVSDK_NGX_PerfQuality_Value_MaxQuality;
    else if(ratio>=0.54) mode=NVSDK_NGX_PerfQuality_Value_Balanced;
    else if(ratio>=0.45) mode=NVSDK_NGX_PerfQuality_Value_MaxPerf;
    else if(ratio>=0.32) mode=NVSDK_NGX_PerfQuality_Value_UltraPerformance;
    else return false;
    return true;
}
#endif
std::wstring runtimeDirectory() {
    HMODULE module{};
    if(!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS|GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
        reinterpret_cast<LPCWSTR>(&runtimeDirectory),&module)) return {};
    wchar_t path[32768]{}; DWORD n=GetModuleFileNameW(module,path,_countof(path));
    if(!n||n>=_countof(path)) return {};
    std::wstring result(path,n); return result.substr(0,result.find_last_of(L"\\/"));
}
bool signedByNvidia(const std::wstring& path) {
    WINTRUST_FILE_INFO file{sizeof(file)}; file.pcwszFilePath=path.c_str();
    WINTRUST_DATA data{sizeof(data)};
    data.dwUIChoice=WTD_UI_NONE; data.fdwRevocationChecks=WTD_REVOKE_NONE;
    data.dwUnionChoice=WTD_CHOICE_FILE; data.pFile=&file; data.dwStateAction=WTD_STATEACTION_VERIFY;
    data.dwProvFlags=WTD_CACHE_ONLY_URL_RETRIEVAL;
    GUID action=WINTRUST_ACTION_GENERIC_VERIFY_V2;
    bool ok=WinVerifyTrust(nullptr,&action,&data)==ERROR_SUCCESS;
    if(ok) {
        auto* provider=WTHelperProvDataFromStateData(data.hWVTStateData);
        auto* signer=provider?WTHelperGetProvSignerFromChain(provider,0,FALSE,0):nullptr;
        wchar_t name[256]{};
        ok=signer && signer->csCertChain && CertGetNameStringW(signer->pasCertChain[0].pCert,CERT_NAME_SIMPLE_DISPLAY_TYPE,0,nullptr,name,_countof(name))>1
            && std::wstring(name).find(L"NVIDIA")!=std::wstring::npos;
    }
    data.dwStateAction=WTD_STATEACTION_CLOSE; WinVerifyTrust(nullptr,&action,&data); return ok;
}
bool nvidiaAdapter(ID3D12Device* device) {
    ComPtr<IDXGIFactory4> factory; ComPtr<IDXGIAdapter> adapter; DXGI_ADAPTER_DESC desc{};
    return SUCCEEDED(CreateDXGIFactory2(0,IID_PPV_ARGS(&factory))) &&
        SUCCEEDED(factory->EnumAdapterByLuid(device->GetAdapterLuid(),IID_PPV_ARGS(&adapter))) &&
        SUCCEEDED(adapter->GetDesc(&desc)) && desc.VendorId==0x10de;
}
#ifdef ELGA_WITH_VFX
// A loaded VFG filter, kept between configurations of a session: creating one
// costs about as much as loading its model.
struct NvidiaCache final : ProviderCache { std::unique_ptr<Vfg> vfg; };
#endif
struct Nvidia final : Provider {
    Gpu& gpu;
    std::unique_ptr<ProviderCache>& cache;
    VideoCaps available{0,ReasonRuntime,ReasonRuntime,0};
    VideoConfig config{};
    std::wstring directory=runtimeDirectory();
    std::vector<HMODULE> modules;
    bool srCreated=false;
#ifdef ELGA_WITH_VFX
    std::unique_ptr<Vfg> vfg;
#endif
#ifdef ELGA_WITH_NGX
    bool ngx=false;
    NVSDK_NGX_Parameter* capabilities=nullptr;
    NVSDK_NGX_Parameter *dlssParams=nullptr, *fgParams=nullptr;
    NVSDK_NGX_Handle *dlss=nullptr, *fg=nullptr;
    // Captured video has no depth: DLSS SR and DLSS-G each take a zero plane at
    // their input size (committed resources start zeroed).
    ComPtr<ID3D12Resource> depth, fgDepth;
#ifdef ELGA_WITH_DLSS
    // Frame generation: the per-frame parameters fixed at creation, the
    // disable-interpolation status buffer and its initial value, and the real
    // frame identifier.
    NVSDK_NGX_DLSSG_Opt_Eval_Params generation{};
    ComPtr<ID3D12Resource> disableInterpolation, disableInitial;
    unsigned long long frameId=0;
#endif
#endif
#ifdef ELGA_WITH_NVOF
    HMODULE ofModule=nullptr;
    NV_OF_D3D12_API_FUNCTION_LIST of{};
    NvOFHandle ofHandle=nullptr;
    NvOFGPUBufferHandle frameBuffers[2]{}, flowBuffer=nullptr, reverseBuffer=nullptr;
    // References to the registered resources. The driver crashes later if one
    // outlives nvOFDestroy, so they are released between unregister and destroy.
    ComPtr<ID3D12Resource> registered[4];
    ComPtr<ID3D12Fence> ofFence;
    uint64_t ofValue=0;
#endif
    Nvidia(Gpu& g,std::unique_ptr<ProviderCache>& c):gpu(g),cache(c) {}
    bool load(const wchar_t* filename) {
        auto path=directory+L"\\"+filename;
        if(directory.empty()||!signedByNvidia(path)) return false;
        HMODULE module=LoadLibraryExW(path.c_str(),nullptr,LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR|LOAD_LIBRARY_SEARCH_SYSTEM32);
        if(!module) return false; modules.push_back(module); return true;
    }
    VideoCaps caps() const override { return available; }
#ifdef ELGA_WITH_NVOF
    bool startFlow(const Motion& motion) {
        ofModule=LoadLibraryExW(L"nvofapi64.dll",nullptr,LOAD_LIBRARY_SEARCH_SYSTEM32);
        auto create=ofModule?reinterpret_cast<decltype(&NvOFAPICreateInstanceD3D12)>(GetProcAddress(ofModule,"NvOFAPICreateInstanceD3D12")):nullptr;
        if(!create || create(NV_OF_API_VERSION,&of)!=NV_OF_SUCCESS || !of.nvCreateOpticalFlowD3D12 ||
           of.nvCreateOpticalFlowD3D12(gpu.device.Get(),&ofHandle)!=NV_OF_SUCCESS) { diagnostic("optical flow unavailable"); return false; }
        if(motion.grid!=4) return false;
        NV_OF_INIT_PARAMS init{};
        D3D12_RESOURCE_DESC d=motion.frames[0]->GetDesc();
        init.width=uint32_t(d.Width); init.height=d.Height; init.outGridSize=NV_OF_OUTPUT_VECTOR_GRID_SIZE_4;
        // Highest-quality flow: measured 15% less text error at 4K for about
        // 2.5 ms more per frame, well inside a 30 or 60 FPS game frame.
        // Both directions: the backward field feeds the forward-backward
        // occlusion check (as in Veyra-NRVideo).
        init.mode=NV_OF_MODE_OPTICALFLOW; init.perfLevel=NV_OF_PERF_LEVEL_SLOW;
        init.inputBufferFormat=NV_OF_BUFFER_FORMAT_ABGR8; init.predDirection=NV_OF_PRED_DIRECTION_BOTH;
        auto status=of.nvOFInit(ofHandle,&init); diagnostic("optical flow initialized",status);
        if(status!=NV_OF_SUCCESS || FAILED(gpu.device->CreateFence(0,D3D12_FENCE_FLAG_NONE,IID_PPV_ARGS(&ofFence)))) return false;
        ID3D12Resource* resources[]={motion.frames[0],motion.frames[1],motion.flow,motion.reverse};
        NvOFGPUBufferHandle* handles[]={&frameBuffers[0],&frameBuffers[1],&flowBuffer,&reverseBuffer};
        for(int i=0;i<4;++i) {
            registered[i]=resources[i];
            NV_OF_REGISTER_RESOURCE_PARAMS_D3D12 r{}; r.resource=resources[i]; r.hOFGpuBuffer=handles[i];
            r.inputFencePoint={ofFence.Get(),ofValue}; r.outputFencePoint={ofFence.Get(),++ofValue};
            if(of.nvOFRegisterResourceD3D12(ofHandle,&r)!=NV_OF_SUCCESS) { *handles[i]=nullptr; return false; }
        }
        return true;
    }
#endif
    // Frame generation runs on the real frame, after super resolution when it runs.
    void generationSize(const VideoConfig& cfg,UINT& w,UINT& h) const {
        bool sr=srCreated && cfg.outputWidth>cfg.width && cfg.outputHeight>cfg.height;
        w=sr?cfg.outputWidth:cfg.width; h=sr?cfg.outputHeight:cfg.height;
    }
    bool start(const VideoConfig& cfg,const Motion& motion) override {
        config=cfg;
        if(!nvidiaAdapter(gpu.device.Get())) { available={0,ReasonAdapter,ReasonAdapter,0}; return true; }
        if(!startNgx(cfg,motion)) return false;
#ifdef ELGA_WITH_VFX
        if((cfg.requested&ELGA_FG) && cfg.generator==GeneratorVFG) startVfg(cfg);
        else cache.reset(); // VFG is not in use: release its model and buffers
#endif
        return true;
    }
#ifdef ELGA_WITH_VFX
    // VFG at the generation size, after super resolution when it runs. Without
    // its runtime in the add-on, frame generation stays Unavailable (runtime).
    void startVfg(const VideoConfig& cfg) {
        if(!Vfg::runtime(directory,signedByNvidia)) { diagnostic("VFG runtime unavailable"); return; }
        available.fgReason=ReasonSDK;
        UINT w=0, h=0; generationSize(cfg,w,h);
        int64_t started=videoNow();
        auto* kept=dynamic_cast<NvidiaCache*>(cache.get());
        bool reused=kept && kept->vfg;
        vfg=reused?std::move(kept->vfg):Vfg::create(gpu);
        if(vfg && !vfg->configure(gpu,w,h,cfg.preset)) vfg.reset();
        videoLog("NVIDIA: VFG %ux%u preset %u %s (%s) in %.1f ms\n",w,h,cfg.preset,vfg?"ready":"failed",reused?"kept":"new",double(videoNow()-started)/10000);
        if(vfg) { available.supported|=ELGA_FG; available.fgReason=ReasonNone; }
    }
#endif
    // DLSS SR, and DLSS-G when it is the generator. False only when feature
    // creation did not complete on the GPU.
    bool startNgx(const VideoConfig& cfg,const Motion& motion) {
#ifdef ELGA_WITH_NGX
        // VFG does not use NGX; only DLSS-G does.
        bool wantSR=(cfg.requested&ELGA_SR)!=0, wantFG=(cfg.requested&ELGA_FG)!=0 && cfg.generator==GeneratorDLSS;
        bool dlssLoaded=false, fgLoaded=false;
        (void)wantSR; (void)wantFG;
#ifdef ELGA_WITH_DLSS
        dlssLoaded=wantSR && load(L"nvngx_dlss.dll");
        fgLoaded=wantFG && load(L"nvngx_dlssg.dll");
#endif
        if(dlssLoaded) available.srReason=ReasonSDK;
        if(fgLoaded) available.fgReason=ReasonSDK;
        if(!dlssLoaded && !fgLoaded) return true;
        const wchar_t* search=directory.c_str();
        NVSDK_NGX_FeatureCommonInfo info{}; info.PathListInfo.Path=&search; info.PathListInfo.Length=1;
        diagnostic("NGX initializing");
        // A registered application ID wins; otherwise the project ID NVIDIA's
        // guide prescribes for custom engines.
        const unsigned long long appId=ELGA_NGX_APP_ID;
        NVSDK_NGX_Result initResult=appId
            ? NVSDK_NGX_D3D12_Init(appId,directory.c_str(),gpu.device.Get(),&info)
            : NVSDK_NGX_D3D12_Init_with_ProjectID(ELGA_NGX_PROJECT_ID,NVSDK_NGX_ENGINE_TYPE_CUSTOM,ELGA_NGX_ENGINE_VERSION,
                directory.c_str(),gpu.device.Get(),&info,NVSDK_NGX_Version_API);
        diagnostic("NGX initialized",initResult);
        ngx=NVSDK_NGX_SUCCEED(initResult);
        if(!ngx || NVSDK_NGX_FAILED(NVSDK_NGX_D3D12_GetCapabilityParameters(&capabilities))) return true;
        int dlssAvailable=0, fgAvailable=0;
        if(dlssLoaded) capabilities->Get(NVSDK_NGX_Parameter_SuperSampling_Available,&dlssAvailable);
#ifdef ELGA_WITH_DLSS
        if(fgLoaded) capabilities->Get(NVSDK_NGX_Parameter_FrameGeneration_Available,&fgAvailable);
#endif
        diagnostic("available: DLSS",dlssAvailable); diagnostic("available: DLSS-G",fgAvailable);
        bool needFlow=(dlssLoaded&&dlssAvailable) || (fgLoaded&&fgAvailable);
#ifdef ELGA_WITH_NVOF
        if(needFlow && !startFlow(motion)) { dlssAvailable=fgAvailable=0; }
#else
        (void)motion; if(needFlow) dlssAvailable=fgAvailable=0;
#endif
        if(!gpu.begin()) return true;
        auto* list=gpu.list.Get();
#ifdef ELGA_WITH_DLSS
        NVSDK_NGX_PerfQuality_Value mode{};
        double ratio=std::max(double(cfg.width)/std::max(cfg.outputWidth,1u),double(cfg.height)/std::max(cfg.outputHeight,1u));
        if(dlssAvailable && !dlssMode(ratio,mode)) { available.srReason=ReasonSize; dlssAvailable=0; diagnostic("DLSS scale unsupported"); }
        if((dlssAvailable||fgAvailable) && !(depth=gpu.texture(cfg.width,cfg.height,DXGI_FORMAT_R32_FLOAT))) dlssAvailable=fgAvailable=0;
        if(dlssAvailable && NVSDK_NGX_SUCCEED(NVSDK_NGX_D3D12_AllocateParameters(&dlssParams))) {
            NVSDK_NGX_DLSS_Create_Params create{};
            create.Feature.InWidth=cfg.width; create.Feature.InHeight=cfg.height;
            create.Feature.InTargetWidth=cfg.outputWidth; create.Feature.InTargetHeight=cfg.outputHeight;
            create.Feature.InPerfQualityValue=mode;
            // Motion vectors are at the input size; captured frames are display-referred.
            create.InFeatureCreateFlags=NVSDK_NGX_DLSS_Feature_Flags_MVLowRes;
            auto result=NGX_D3D12_CREATE_DLSS_EXT(list,1,1,&dlss,dlssParams,&create);
            diagnostic("DLSS quality mode",unsigned(mode)); diagnostic("DLSS feature created",result);
            if(NVSDK_NGX_FAILED(result)) dlss=nullptr;
            srCreated=dlss!=nullptr;
        }
        if(fgAvailable && NVSDK_NGX_SUCCEED(NVSDK_NGX_D3D12_AllocateParameters(&fgParams))) {
            // Generation runs on the real frame after super resolution.
            UINT w=0, h=0; generationSize(cfg,w,h);
            // As Veyra-NRVideo: backbuffer, motion and depth every frame, at the
            // generation size (motion vectors are resampled to it); no HUD-less
            // or UI inputs; full candidate blending (not the Lite mode).
            fgParams->Set(NVSDK_NGX_DLSSG_Parameter_ResourceAlwaysProvided_Flags,
                unsigned(NVSDK_NGX_DLSSG_ResourceFlags_Backbuffer|NVSDK_NGX_DLSSG_ResourceFlags_MVecs|NVSDK_NGX_DLSSG_ResourceFlags_Depth));
            fgParams->Set(NVSDK_NGX_DLSSG_Parameter_ResourceNeverProvided_Flags,
                unsigned(NVSDK_NGX_DLSSG_ResourceFlags_HUDLess|NVSDK_NGX_DLSSG_ResourceFlags_UI|NVSDK_NGX_DLSSG_ResourceFlags_UIAlpha|NVSDK_NGX_DLSSG_ResourceFlags_BidirectionalDistortionField));
            fgParams->Set(NVSDK_NGX_DLSSG_Parameter_LiteCandidateBlendingEnabled,0u);
            NVSDK_NGX_DLSSG_Create_Params create{w,h,DXGI_FORMAT_R8G8B8A8_UNORM,w,h,false};
            auto result=createGenerationInputs(w,h) ? NGX_D3D12_CREATE_DLSSG(list,1,1,&fg,fgParams,&create) : NVSDK_NGX_Result_Fail;
            diagnostic("DLSS-G feature created",result);
            if(NVSDK_NGX_FAILED(result)) fg=nullptr;
        }
#endif
        uint64_t value=gpu.execute();
        if(!value || !gpu.wait(value,10000)) { diagnostic("feature creation did not complete"); return false; }
        if(srCreated) { available.supported|=ELGA_SR; available.srReason=ReasonNone; }
        if(fg) { available.supported|=ELGA_FG; available.fgReason=ReasonNone; }
#else
        (void)cfg; (void)motion;
#endif
        return true;
    }
#ifdef ELGA_WITH_NGX
#ifdef ELGA_WITH_DLSS
    // Generation inputs at the generation size w x h, and the evaluation
    // parameters that stay fixed, as in Veyra-NRVideo: a stationary perspective
    // camera (90 degree field of view, near 0.1, far 1000) with every motion in
    // the vectors and identity for the other transforms.
    bool createGenerationInputs(UINT w,UINT h) {
        fgDepth=w==config.width && h==config.height ? depth : gpu.texture(w,h,DXGI_FORMAT_R32_FLOAT);
        disableInterpolation=gpu.buffer(4,D3D12_HEAP_TYPE_DEFAULT,D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS,D3D12_RESOURCE_STATE_COMMON);
        disableInitial=gpu.word(1);
        auto& o=generation;
        o.multiFrameCount=1; o.multiFrameIndex=1;
        o.cameraNear=0.1f; o.cameraFar=1000.f; o.cameraFOV=1.5707963f; o.cameraAspectRatio=float(w)/float(std::max(h,1u));
        o.cameraUp[1]=1; o.cameraRight[0]=1; o.cameraFwd[2]=1;
        const float x=1.f/o.cameraAspectRatio, z=o.cameraFar/(o.cameraFar-o.cameraNear), zw=-o.cameraNear*z;
        const float identity[4][4]={{1,0,0,0},{0,1,0,0},{0,0,1,0},{0,0,0,1}};
        const float viewToClip[4][4]={{x,0,0,0},{0,1,0,0},{0,0,z,1},{0,0,zw,0}};
        const float clipToView[4][4]={{1/x,0,0,0},{0,1,0,0},{0,0,0,1/zw},{0,0,1,-z/zw}};
        std::memcpy(o.cameraViewToClip,viewToClip,sizeof(viewToClip)); std::memcpy(o.clipToCameraView,clipToView,sizeof(clipToView));
        for(auto* m:{&o.clipToLensClip,&o.clipToPrevClip,&o.prevClipToClip}) std::memcpy(*m,identity,sizeof(identity));
        // Veyra-NRVideo's scale for its current -> previous pixel vectors. Measured
        // on an RTX 5090 (driver 621.24, DLSS-G 310.9.16): with it the generated
        // frames match a zero scale to two decimals, so DLSS-G effectively relies
        // on its own optical flow; a scale of 1 makes it follow these vectors.
        // Chosen deliberately to match Veyra (see docs/VIDEO_ENHANCEMENTS.md).
        o.mvecScale[0]=-1.f/float(w); o.mvecScale[1]=-1.f/float(h);
        o.cameraMotionIncluded=true;
        // Zero is a valid (still) vector; nothing is marked invalid.
        o.motionVectorsInvalidValue=3.402823466e38f;
        o.backbufferSubrectSize=o.outputInterpSubrectSize=o.mvecsSubrectSize=o.depthSubrectSize={w,h};
        return fgDepth && disableInterpolation && disableInitial;
    }
#endif
    void readable(std::initializer_list<ID3D12Resource*> inputs,ID3D12Resource* output,bool begin) {
        for(auto* r:inputs) if(r) gpu.barrier(r,begin?D3D12_RESOURCE_STATE_COMMON:D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE,begin?D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE:D3D12_RESOURCE_STATE_COMMON);
        gpu.barrier(output,begin?D3D12_RESOURCE_STATE_COMMON:D3D12_RESOURCE_STATE_UNORDERED_ACCESS,begin?D3D12_RESOURCE_STATE_UNORDERED_ACCESS:D3D12_RESOURCE_STATE_COMMON);
    }
#endif
    bool needsMotion() const override {
#ifdef ELGA_WITH_NGX
        return dlss!=nullptr;
#else
        return false;
#endif
    }
    bool flow(unsigned current,uint64_t ready,bool reset) override {
#ifdef ELGA_WITH_NVOF
        if(!ofHandle || !flowBuffer || !reverseBuffer || current>1) return false;
        NV_OF_FENCE_POINT wait{gpu.fence.Get(),ready}, signal{ofFence.Get(),++ofValue};
        NV_OF_EXECUTE_INPUT_PARAMS_D3D12 in{}; in.inputFrame=frameBuffers[current]; in.referenceFrame=frameBuffers[current^1u];
        in.disableTemporalHints=reset?NV_OF_TRUE:NV_OF_FALSE; in.numFencePoints=1; in.fencePoint=&wait;
        NV_OF_EXECUTE_OUTPUT_PARAMS_D3D12 out{}; out.outputBuffer=flowBuffer; out.bwdOutputBuffer=reverseBuffer; out.fencePoint=&signal;
        auto status=of.nvOFExecuteD3D12(ofHandle,&in,&out);
        if(status!=NV_OF_SUCCESS) { diagnostic("optical flow failed",status); return false; }
        return SUCCEEDED(gpu.queue->Wait(ofFence.Get(),ofValue));
#else
        (void)current; (void)ready; (void)reset; return false;
#endif
    }
    bool upscale(ID3D12GraphicsCommandList* list,ID3D12Resource* input,ID3D12Resource* motion,bool reset,ID3D12Resource* output) override {
#ifdef ELGA_WITH_NGX
        D3D12_RESOURCE_DESC a=input->GetDesc();
#ifdef ELGA_WITH_DLSS
        if(dlss) {
            readable({input,motion,depth.Get()},output,true);
            NVSDK_NGX_D3D12_DLSS_Eval_Params e{};
            e.Feature.pInColor=input; e.Feature.pInOutput=output; e.pInDepth=depth.Get(); e.pInMotionVectors=motion;
            e.InRenderSubrectDimensions={unsigned(a.Width),a.Height}; e.InReset=reset?1:0;
            e.InMVScaleX=1; e.InMVScaleY=1; e.InPreExposure=1; e.InExposureScale=1;
            auto result=NGX_D3D12_EVALUATE_DLSS_EXT(list,dlss,dlssParams,&e);
            readable({input,motion,depth.Get()},output,false);
            if(NVSDK_NGX_FAILED(result)) diagnostic("DLSS evaluation failed",result);
            return NVSDK_NGX_SUCCEED(result);
        }
#endif
        (void)a; (void)motion; (void)reset;
#else
        (void)list; (void)input; (void)motion; (void)reset; (void)output;
#endif
        return false;
    }
    bool generate(ID3D12GraphicsCommandList* list,ID3D12Resource* frame,ID3D12Resource* motion,bool reset,const Target& target) override {
#ifdef ELGA_WITH_VFX
        // VFG executes and begins gpu.list again itself; list is that same list.
        if(vfg) return vfg->generate(gpu,frame,reset,target);
#endif
#ifdef ELGA_WITH_DLSS
        if(!fg) return false;
        // DLSS-G only records its work here, so it takes the target at once.
        ID3D12Resource* output=target();
        // The status buffer starts every real-frame pair at 1, as in Veyra-NRVideo.
        gpu.barrier(disableInterpolation.Get(),D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_DEST);
        list->CopyBufferRegion(disableInterpolation.Get(),0,disableInitial.Get(),0,4);
        gpu.barrier(disableInterpolation.Get(),D3D12_RESOURCE_STATE_COPY_DEST,D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
        readable({frame,motion,fgDepth.Get()},output,true);
        NVSDK_NGX_D3D12_DLSSG_Eval_Params e{};
        e.pBackbuffer=frame; e.pDepth=fgDepth.Get(); e.pMVecs=motion; e.pOutputInterpFrame=output;
        e.pOutputDisableInterpolation=disableInterpolation.Get();
        NVSDK_NGX_DLSSG_Opt_Eval_Params o=generation; o.reset=reset;
        fgParams->Set(NVSDK_NGX_DLSSG_Parameter_BackbufferFrameID,++frameId);
        auto result=NGX_D3D12_EVALUATE_DLSSG(list,fg,fgParams,&e,&o);
        readable({frame,motion,fgDepth.Get()},output,false);
        gpu.barrier(disableInterpolation.Get(),D3D12_RESOURCE_STATE_UNORDERED_ACCESS,D3D12_RESOURCE_STATE_COMMON);
        if(NVSDK_NGX_FAILED(result)) diagnostic("DLSS-G evaluation failed",result);
        return NVSDK_NGX_SUCCEED(result);
#else
        (void)list; (void)frame; (void)motion; (void)reset; (void)target; return false;
#endif
    }
    ~Nvidia() override {
        diagnostic("provider closing");
        gpu.idle();
#ifdef ELGA_WITH_VFX
        // A working filter waits in the session's cache for the next configuration.
        if(vfg && vfg->healthy()) {
            if(!dynamic_cast<NvidiaCache*>(cache.get())) cache=std::make_unique<NvidiaCache>();
            static_cast<NvidiaCache*>(cache.get())->vfg=std::move(vfg);
        }
        vfg.reset();
#endif
#ifdef ELGA_WITH_NVOF
        if(ofHandle) {
            for(auto handle:{frameBuffers[0],frameBuffers[1],flowBuffer,reverseBuffer}) if(handle) { NV_OF_UNREGISTER_RESOURCE_PARAMS_D3D12 u{handle}; of.nvOFUnregisterResourceD3D12(&u); }
            // The backend has already released its references (see provider.h).
            for(auto& r:registered) r.Reset();
            of.nvOFDestroy(ofHandle);
        }
        if(ofModule) FreeLibrary(ofModule);
#endif
#ifdef ELGA_WITH_NGX
        for(auto* handle:{dlss,fg}) if(handle) NVSDK_NGX_D3D12_ReleaseFeature(handle);
        for(auto* p:{dlssParams,fgParams}) if(p) NVSDK_NGX_D3D12_DestroyParameters(p);
        if(capabilities) NVSDK_NGX_D3D12_DestroyParameters(capabilities);
        if(ngx) NVSDK_NGX_D3D12_Shutdown1(gpu.device.Get());
#endif
        for(auto it=modules.rbegin();it!=modules.rend();++it) FreeLibrary(*it);
        diagnostic("provider closed");
    }
};
}
std::unique_ptr<Provider> makeProvider(Gpu& gpu,std::unique_ptr<ProviderCache>& cache) { return std::make_unique<Nvidia>(gpu,cache); }
