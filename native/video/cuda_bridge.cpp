#include "cuda_bridge.h"
#include <cstring>

#define ELGA_CUDA_LOAD(field,function) (field=reinterpret_cast<decltype(field)>(GetProcAddress(module,ELGA_CUDA_EXPORT(function))))

bool CudaApi::load() {
    module=LoadLibraryExW(L"nvcuda.dll",nullptr,LOAD_LIBRARY_SEARCH_SYSTEM32);
    if(!module) return false;
    return ELGA_CUDA_LOAD(init,cuInit) && ELGA_CUDA_LOAD(deviceGetCount,cuDeviceGetCount) && ELGA_CUDA_LOAD(deviceGet,cuDeviceGet) &&
        ELGA_CUDA_LOAD(deviceGetLuid,cuDeviceGetLuid) && ELGA_CUDA_LOAD(primaryCtxRetain,cuDevicePrimaryCtxRetain) &&
        ELGA_CUDA_LOAD(primaryCtxRelease,cuDevicePrimaryCtxRelease) && ELGA_CUDA_LOAD(ctxPushCurrent,cuCtxPushCurrent) &&
        ELGA_CUDA_LOAD(ctxPopCurrent,cuCtxPopCurrent) && ELGA_CUDA_LOAD(importExternalMemory,cuImportExternalMemory) &&
        ELGA_CUDA_LOAD(externalMemoryGetMappedBuffer,cuExternalMemoryGetMappedBuffer) &&
        ELGA_CUDA_LOAD(destroyExternalMemory,cuDestroyExternalMemory) && ELGA_CUDA_LOAD(memFree,cuMemFree);
}
CudaApi::~CudaApi() { if(module) FreeLibrary(module); }

bool CudaBridge::init(ID3D12Device* d3d) {
    if(!d3d || !cu.load() || cu.init(0)!=CUDA_SUCCESS) return false;
    int count=0;
    if(cu.deviceGetCount(&count)!=CUDA_SUCCESS) return false;
    LUID luid=d3d->GetAdapterLuid();
    for(int i=0;i<count;++i) {
        CUdevice candidate=0; char id[8]{}; unsigned mask=0;
        if(cu.deviceGet(&candidate,i)!=CUDA_SUCCESS || cu.deviceGetLuid(id,&mask,candidate)!=CUDA_SUCCESS) continue;
        // Node 0 of the adapter; linked multi-node adapters are not used.
        if(std::memcmp(id,&luid,sizeof(luid))!=0 || !(mask&1u)) continue;
        if(cu.primaryCtxRetain(&context,candidate)!=CUDA_SUCCESS) return false;
        device=candidate; return true;
    }
    return false;
}
CudaBridge::~CudaBridge() { if(context) cu.primaryCtxRelease(device); }
CudaBridge::Scope::Scope(CudaBridge& b):bridge(b) { active=b.context && b.cu.ctxPushCurrent(b.context)==CUDA_SUCCESS; }
CudaBridge::Scope::~Scope() { CUcontext popped=nullptr; if(active) bridge.cu.ctxPopCurrent(&popped); }

bool SharedImage::create(CudaBridge& bridge,Gpu& gpu,UINT w,UINT h,DXGI_FORMAT format) {
    D3D12_RESOURCE_DESC texture{}; texture.Dimension=D3D12_RESOURCE_DIMENSION_TEXTURE2D; texture.Width=w; texture.Height=h;
    texture.DepthOrArraySize=1; texture.MipLevels=1; texture.Format=format; texture.SampleDesc.Count=1;
    UINT rows=0; UINT64 rowSize=0, total=0;
    gpu.device->GetCopyableFootprints(&texture,0,1,0,&footprint,&rows,&rowSize,&total);
    buffer=gpu.buffer(total,D3D12_HEAP_TYPE_DEFAULT,D3D12_RESOURCE_FLAG_NONE,D3D12_RESOURCE_STATE_COMMON,D3D12_HEAP_FLAG_SHARED);
    HANDLE handle=nullptr;
    if(!buffer || FAILED(gpu.device->CreateSharedHandle(buffer.Get(),nullptr,GENERIC_ALL,nullptr,&handle))) return false;
    // A dedicated import takes the size of the whole allocation, not the buffer.
    D3D12_RESOURCE_DESC desc=buffer->GetDesc();
    CUDA_EXTERNAL_MEMORY_HANDLE_DESC import{};
    import.type=CU_EXTERNAL_MEMORY_HANDLE_TYPE_D3D12_RESOURCE; import.handle.win32.handle=handle;
    import.size=gpu.device->GetResourceAllocationInfo(0,1,&desc).SizeInBytes; import.flags=CUDA_EXTERNAL_MEMORY_DEDICATED;
    bool imported=bridge.cu.importExternalMemory(&memory,&import)==CUDA_SUCCESS;
    // The import holds its own reference; the NT handle is ours to close.
    CloseHandle(handle);
    if(!imported) { memory=nullptr; return false; }
    CUDA_EXTERNAL_MEMORY_BUFFER_DESC mapped{}; mapped.size=total;
    return bridge.cu.externalMemoryGetMappedBuffer(&pointer,memory,&mapped)==CUDA_SUCCESS;
}
void SharedImage::release(CudaBridge& bridge) {
    if(pointer) bridge.cu.memFree(pointer);
    if(memory) bridge.cu.destroyExternalMemory(memory);
    pointer=0; memory=nullptr; buffer.Reset();
}
void SharedImage::copy(Gpu& gpu,ID3D12Resource* texture,bool intoBuffer) {
    D3D12_TEXTURE_COPY_LOCATION linear{buffer.Get(),D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT}; linear.PlacedFootprint=footprint;
    D3D12_TEXTURE_COPY_LOCATION image{texture,D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX}; image.SubresourceIndex=0;
    ID3D12Resource* source=intoBuffer?texture:buffer.Get();
    ID3D12Resource* destination=intoBuffer?buffer.Get():texture;
    gpu.barrier(source,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_SOURCE);
    gpu.barrier(destination,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_DEST);
    if(intoBuffer) gpu.list->CopyTextureRegion(&linear,0,0,0,&image,nullptr);
    else gpu.list->CopyTextureRegion(&image,0,0,0,&linear,nullptr);
    gpu.barrier(destination,D3D12_RESOURCE_STATE_COPY_DEST,D3D12_RESOURCE_STATE_COMMON);
    gpu.barrier(source,D3D12_RESOURCE_STATE_COPY_SOURCE,D3D12_RESOURCE_STATE_COMMON);
}
