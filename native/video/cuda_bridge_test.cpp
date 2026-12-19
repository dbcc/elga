// Round trip through a D3D12 buffer shared with CUDA: D3D12 copies a texture in,
// CUDA reads it and overwrites it, D3D12 copies it back out. Runs on the default
// adapter; skips (exit 0) only when that adapter is not an NVIDIA GPU.
#define NOMINMAX
#include "test_d3d12.h"
#include "cuda_bridge.h"
#include <cstdio>
#include <vector>
#define REQUIRE(x) do { if(!(x)) { std::fprintf(stderr,"line %d: %s\n",__LINE__,#x); std::exit(1); } } while(0)

int main() {
    TestGpu t; t.init();
    ComPtr<IDXGIFactory4> factory; ComPtr<IDXGIAdapter> adapter; DXGI_ADAPTER_DESC desc{};
    REQUIRE(SUCCEEDED(CreateDXGIFactory2(0,IID_PPV_ARGS(&factory))) &&
        SUCCEEDED(factory->EnumAdapterByLuid(t.device->GetAdapterLuid(),IID_PPV_ARGS(&adapter))) && SUCCEEDED(adapter->GetDesc(&desc)));
    if(desc.VendorId!=0x10de) { std::printf("default adapter is not NVIDIA; skipped\n"); return 0; }
    CudaBridge bridge; REQUIRE(bridge.init(t.device.Get()));
    Gpu gpu; REQUIRE(gpu.init(t.device.Get()));
    // Calls only this test makes, from the bridge's nvcuda.dll.
    auto memcpyDtoH=reinterpret_cast<decltype(&cuMemcpyDtoH)>(GetProcAddress(bridge.cu.module,ELGA_CUDA_EXPORT(cuMemcpyDtoH)));
    auto memsetD32=reinterpret_cast<decltype(&cuMemsetD32)>(GetProcAddress(bridge.cu.module,ELGA_CUDA_EXPORT(cuMemsetD32)));
    auto ctxSynchronize=reinterpret_cast<decltype(&cuCtxSynchronize)>(GetProcAddress(bridge.cu.module,ELGA_CUDA_EXPORT(cuCtxSynchronize)));
    REQUIRE(memcpyDtoH && memsetD32 && ctxSynchronize);
    // An odd width checks that rows follow the 256-byte footprint pitch.
    const UINT w=67, h=19;
    std::vector<uint32_t> pixels(size_t(w)*h);
    for(UINT i=0;i<w*h;++i) pixels[i]=0xff000000u|(i*2654435761u>>8);
    auto source=t.texture(w,h,DXGI_FORMAT_R8G8B8A8_UNORM); t.upload(source.Get(),pixels.data());
    auto result=t.texture(w,h,DXGI_FORMAT_R8G8B8A8_UNORM);
    SharedImage image;
    {
        CudaBridge::Scope scope(bridge); REQUIRE(scope.active);
        REQUIRE(image.create(bridge,gpu,w,h,DXGI_FORMAT_R8G8B8A8_UNORM));
        REQUIRE(image.pitch()>=w*4 && image.pitch()%256==0);
    }
    REQUIRE(gpu.begin()); image.fromTexture(gpu,source.Get());
    uint64_t value=gpu.execute(); REQUIRE(value && gpu.wait(value,10000));
    {
        CudaBridge::Scope scope(bridge); REQUIRE(scope.active);
        std::vector<uint32_t> row(w);
        for(UINT y=0;y<h;++y) {
            REQUIRE(memcpyDtoH(row.data(),image.pointer+CUdeviceptr(y)*image.pitch(),w*4)==CUDA_SUCCESS);
            for(UINT x=0;x<w;++x) REQUIRE(row[x]==pixels[size_t(y)*w+x]);
        }
        // The footprint's last row is not padded to the pitch.
        size_t words=(size_t(image.pitch())*(h-1)+w*4)/4;
        REQUIRE(memsetD32(image.pointer,0xff2040c0u,words)==CUDA_SUCCESS);
        REQUIRE(ctxSynchronize()==CUDA_SUCCESS);
    }
    REQUIRE(gpu.begin()); image.toTexture(gpu,result.Get());
    value=gpu.execute(); REQUIRE(value && gpu.wait(value,10000));
    auto read=t.read(result.Get());
    for(size_t i=0;i<read.size();i+=4) REQUIRE(read[i]==0xc0 && read[i+1]==0x40 && read[i+2]==0x20 && read[i+3]==0xff);
    { CudaBridge::Scope scope(bridge); image.release(bridge); }
    std::printf("D3D12/CUDA shared buffer round trip: %ux%u, pitch %u\n",w,h,image.pitch());
    return 0;
}
