#pragma once
// D3D12 buffers shared with CUDA, for generators that run on CUDA (NVIDIA Video
// Effects SDK Video Frame Generation). The CUDA driver API comes from the
// driver's nvcuda.dll at run time; cuda.h supplies only declarations, so the
// add-on links no CUDA library and needs no CUDA runtime of its own.
//
// Images travel as pitched linear buffers: D3D12 copies a texture into the
// buffer (placed footprint, 256-byte aligned rows), CUDA reads and writes the
// same memory through a mapped device pointer, and D3D12 copies it back. The
// caller orders the two sides itself (the D3D12 work completes before CUDA
// touches the buffer, and the CUDA stream is synchronized before D3D12 reads).
#include "provider.h"
#include <cuda.h>

// cuda.h maps several entry points to versioned exports (cuMemFree ->
// cuMemFree_v2); expanding the macro before stringizing names the export that
// the declaration describes.
#define ELGA_CUDA_NAME(x) #x
#define ELGA_CUDA_EXPORT(x) ELGA_CUDA_NAME(x)

struct CudaApi {
    HMODULE module=nullptr;
    decltype(&cuInit) init=nullptr;
    decltype(&cuDeviceGetCount) deviceGetCount=nullptr;
    decltype(&cuDeviceGet) deviceGet=nullptr;
    decltype(&cuDeviceGetLuid) deviceGetLuid=nullptr;
    decltype(&cuDevicePrimaryCtxRetain) primaryCtxRetain=nullptr;
    decltype(&cuDevicePrimaryCtxRelease) primaryCtxRelease=nullptr;
    decltype(&cuCtxPushCurrent) ctxPushCurrent=nullptr;
    decltype(&cuCtxPopCurrent) ctxPopCurrent=nullptr;
    decltype(&cuImportExternalMemory) importExternalMemory=nullptr;
    decltype(&cuExternalMemoryGetMappedBuffer) externalMemoryGetMappedBuffer=nullptr;
    decltype(&cuDestroyExternalMemory) destroyExternalMemory=nullptr;
    decltype(&cuMemFree) memFree=nullptr;
    bool load();
    ~CudaApi();
};

// The CUDA device behind a D3D12 adapter and its primary context, which the
// CUDA runtime (and so the VFX SDK) also uses on this device.
struct CudaBridge {
    CudaApi cu;
    CUdevice device=0;
    CUcontext context=nullptr;
    bool init(ID3D12Device* d3d);
    ~CudaBridge();
    // Makes the primary context current on this thread for the scope's lifetime.
    struct Scope {
        CudaBridge& bridge; bool active=false;
        explicit Scope(CudaBridge& b);
        ~Scope();
    };
};

// One image in a shared buffer, laid out as a D3D12 placed footprint of a
// texture with the given size and format.
struct SharedImage {
    ComPtr<ID3D12Resource> buffer;
    CUexternalMemory memory=nullptr;
    CUdeviceptr pointer=0;
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT footprint{};
    // The bridge's context must be current.
    bool create(CudaBridge& bridge,Gpu& gpu,UINT w,UINT h,DXGI_FORMAT format);
    void release(CudaBridge& bridge);
    UINT pitch() const { return footprint.Footprint.RowPitch; }
    // Record the copies on gpu.list. The texture is COMMON before and after.
    void fromTexture(Gpu& gpu,ID3D12Resource* texture) { copy(gpu,texture,true); }
    void toTexture(Gpu& gpu,ID3D12Resource* texture) { copy(gpu,texture,false); }
private:
    void copy(Gpu& gpu,ID3D12Resource* texture,bool intoBuffer);
};
