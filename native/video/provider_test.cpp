// Deliberately synthetic provider, linked ONLY into elga-video-test.dll.
// It never ships in the NVIDIA add-on and does not claim to perform inference.
#include "provider.h"
#include <cstdlib>
#include <cstring>
struct TestProvider final : Provider {
    Gpu& gpu;
    VideoConfig config{};
    // A constant-color image at the output size, the synthetic "upscale".
    ComPtr<ID3D12Resource> color;
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT footprint{};
    explicit TestProvider(Gpu& g):gpu(g) {}
    VideoCaps caps() const override { return {3,0,0,0}; }
    bool start(const VideoConfig& c,const Motion&) override {
        config=c;
        wchar_t enteredName[128]{}, releaseName[128]{};
        if(GetEnvironmentVariableW(L"ELGA_TEST_START_ENTERED",enteredName,128) && GetEnvironmentVariableW(L"ELGA_TEST_START_RELEASE",releaseName,128)) {
            HANDLE entered=OpenEventW(EVENT_MODIFY_STATE,FALSE,enteredName);
            HANDLE release=OpenEventW(SYNCHRONIZE,FALSE,releaseName);
            if(entered) { SetEvent(entered); CloseHandle(entered); }
            if(release) { WaitForSingleObject(release,5000); CloseHandle(release); }
        }
        return true;
    }
    // Exercises the backend's motion-vector expansion without real optical flow.
    // Like DLSS SR, upscaling takes motion vectors, so frame generation without
    // it (GeneratorVFG) runs with no optical flow and a single command list.
    bool needsMotion() const override { return (config.requested&ELGA_SR)!=0; }
    bool flow(unsigned,uint64_t,bool) override { return !GetEnvironmentVariableW(L"ELGA_TEST_FAIL_FLOW",nullptr,0); }
    bool upscale(ID3D12GraphicsCommandList* list,ID3D12Resource*,ID3D12Resource*,bool,ID3D12Resource* to) override {
        if(GetEnvironmentVariableW(L"ELGA_TEST_FAIL_SR",nullptr,0)) return false;
        if(GetEnvironmentVariableW(L"ELGA_TEST_SLOW_SR",nullptr,0)) Sleep(20);
        D3D12_RESOURCE_DESC d=to->GetDesc();
        if(!color) {
            UINT rows=0; UINT64 rowSize=0,total=0;
            gpu.device->GetCopyableFootprints(&d,0,1,0,&footprint,&rows,&rowSize,&total);
            D3D12_HEAP_PROPERTIES hp{D3D12_HEAP_TYPE_UPLOAD};
            D3D12_RESOURCE_DESC bd{}; bd.Dimension=D3D12_RESOURCE_DIMENSION_BUFFER; bd.Width=total; bd.Height=1; bd.DepthOrArraySize=1;
            bd.MipLevels=1; bd.SampleDesc.Count=1; bd.Layout=D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
            uint8_t* p=nullptr;
            if(FAILED(gpu.device->CreateCommittedResource(&hp,D3D12_HEAP_FLAG_NONE,&bd,D3D12_RESOURCE_STATE_GENERIC_READ,nullptr,IID_PPV_ARGS(&color))) ||
               FAILED(color->Map(0,nullptr,reinterpret_cast<void**>(&p)))) { color.Reset(); return false; }
            const uint8_t rgba[4]={64,128,191,255};
            for(UINT y=0;y<rows;++y) for(UINT x=0;x<d.Width;++x) std::memcpy(p+footprint.Offset+size_t(y)*footprint.Footprint.RowPitch+x*4,rgba,4);
            color->Unmap(0,nullptr);
        }
        gpu.barrier(to,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_DEST);
        D3D12_TEXTURE_COPY_LOCATION s{color.Get(),D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT}; s.PlacedFootprint=footprint;
        D3D12_TEXTURE_COPY_LOCATION t{to,D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX}; t.SubresourceIndex=0;
        list->CopyTextureRegion(&t,0,0,0,&s,nullptr);
        gpu.barrier(to,D3D12_RESOURCE_STATE_COPY_DEST,D3D12_RESOURCE_STATE_COMMON);
        return true;
    }
    bool generate(ID3D12GraphicsCommandList* list,ID3D12Resource* from,ID3D12Resource*,bool,const Target& target) override {
        if(GetEnvironmentVariableW(L"ELGA_TEST_FAIL_FG",nullptr,0)) return false;
        // Like VFG, a GeneratorVFG configuration finishes the list recorded so
        // far and begins it again before recording its own work.
        if(config.generator==GeneratorVFG) {
            uint64_t value=gpu.execute();
            if(!value || !gpu.wait(value) || !gpu.begin()) return false;
        }
        ID3D12Resource* to=target();
        gpu.barrier(from,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_SOURCE);
        gpu.barrier(to,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_DEST);
        list->CopyResource(to,from);
        gpu.barrier(from,D3D12_RESOURCE_STATE_COPY_SOURCE,D3D12_RESOURCE_STATE_COMMON);
        gpu.barrier(to,D3D12_RESOURCE_STATE_COPY_DEST,D3D12_RESOURCE_STATE_COMMON);
        return true;
    }
};
std::unique_ptr<Provider> makeProvider(Gpu& gpu,std::unique_ptr<ProviderCache>&) {return std::make_unique<TestProvider>(gpu);}
