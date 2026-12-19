#include "vfx_runtime.h"

namespace {
VfxApi api;
decltype(&NvCVImage_InitView) initView=nullptr;
decltype(&NvCVImage_Alloc) alloc=nullptr;
decltype(&NvCVImage_Dealloc) dealloc=nullptr;
decltype(&NvCVImage_Transfer) transfer=nullptr;
decltype(&NvCVImage_TransferRect) transferRect=nullptr;

template<class F> bool resolve(HMODULE module,const char* name,F& f) {
    f=reinterpret_cast<F>(GetProcAddress(module,name)); return f!=nullptr;
}
HMODULE loadTrusted(const std::wstring& path,bool (*trusted)(const std::wstring&)) {
    return trusted(path)?LoadLibraryExW(path.c_str(),nullptr,LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR|LOAD_LIBRARY_SEARCH_SYSTEM32):nullptr;
}
}

const VfxApi* loadVfx(const std::wstring& directory,bool (*trusted)(const std::wstring&)) {
    // The core imports cudart64_12.dll and NVCVImage.dll from its own folder.
    if(!trusted(directory+L"\\cudart64_12.dll")) return nullptr;
    HMODULE core=loadTrusted(directory+L"\\NVVideoEffects.dll",trusted);
    HMODULE image=core?loadTrusted(directory+L"\\NVCVImage.dll",trusted):nullptr;
    bool ok=image && resolve(core,"NvVFX_CreateEffect",api.createEffect) && resolve(core,"NvVFX_DestroyEffect",api.destroyEffect) &&
        resolve(core,"NvVFX_SetU32",api.setU32) && resolve(core,"NvVFX_SetF32",api.setF32) &&
        resolve(core,"NvVFX_SetImage",api.setImage) && resolve(core,"NvVFX_SetCudaStream",api.setCudaStream) &&
        resolve(core,"NvVFX_Load",api.load) && resolve(core,"NvVFX_Run",api.run) &&
        resolve(core,"NvVFX_CudaStreamCreate",api.cudaStreamCreate) && resolve(core,"NvVFX_CudaStreamDestroy",api.cudaStreamDestroy) &&
        resolve(core,"NvVFX_CudaStreamSynchronize",api.cudaStreamSynchronize) &&
        resolve(image,"NvCVImage_Init",api.imageInit) && resolve(image,"NvCV_GetErrorStringFromCode",api.errorString) &&
        resolve(image,"NvCVImage_InitView",initView) && resolve(image,"NvCVImage_Alloc",alloc) &&
        resolve(image,"NvCVImage_Dealloc",dealloc) && resolve(image,"NvCVImage_Transfer",transfer) &&
        resolve(image,"NvCVImage_TransferRect",transferRect);
    return ok?&api:nullptr;
}

// Called by NvCVImage's inline members in nvCVImage.h; the linker needs all
// five even though only the constructor and destructor run here.
void NvCV_API NvCVImage_InitView(NvCVImage* subImg,NvCVImage* fullImg,int x,int y,unsigned width,unsigned height) {
    if(initView) initView(subImg,fullImg,x,y,width,height);
}
NvCV_Status NvCV_API NvCVImage_Transfer(const NvCVImage* src,NvCVImage* dst,float scale,struct CUstream_st* stream,NvCVImage* tmp) {
    return transfer?transfer(src,dst,scale,stream,tmp):NVCV_ERR_LIBRARY;
}
NvCV_Status NvCV_API NvCVImage_TransferRect(const NvCVImage* src,const NvCVRect2i* srcRect,NvCVImage* dst,
    const NvCVPoint2i* dstPt,float scale,struct CUstream_st* stream,NvCVImage* tmp) {
    return transferRect?transferRect(src,srcRect,dst,dstPt,scale,stream,tmp):NVCV_ERR_LIBRARY;
}
NvCV_Status NvCV_API NvCVImage_Alloc(NvCVImage* im,unsigned width,unsigned height,NvCVImage_PixelFormat format,
    NvCVImage_ComponentType type,unsigned layout,unsigned memSpace,unsigned alignment) {
    return alloc?alloc(im,width,height,format,type,layout,memSpace,alignment):NVCV_ERR_LIBRARY;
}
void NvCV_API NvCVImage_Dealloc(NvCVImage* im) { if(dealloc) dealloc(im); }
