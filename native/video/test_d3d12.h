#pragma once
// Synchronous D3D12 helpers for the add-on's tests and developer tools. Every
// helper waits for its own GPU work. With ELGA_VIDEO_D3D12_DEBUG set, the
// debug layer runs and any error message it records fails the process.
#include "provider.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
struct TestGpu {
    ComPtr<ID3D12Device> device;
    ComPtr<ID3D12CommandQueue> queue;
    ComPtr<ID3D12CommandAllocator> allocator;
    ComPtr<ID3D12GraphicsCommandList> list;
    ComPtr<ID3D12Fence> fence;
    ComPtr<ID3D12InfoQueue> info;
    std::vector<ComPtr<ID3D12Resource>> pending;
    uint64_t value=0;
    HANDLE event=nullptr;
    static void fail(const char* what) { std::fprintf(stderr,"D3D12 test helper: %s\n",what); std::exit(1); }
    void init(IDXGIAdapter* adapter=nullptr) {
        if(GetEnvironmentVariableW(L"ELGA_VIDEO_D3D12_DEBUG",nullptr,0)) {
            ComPtr<ID3D12Debug> debug;
            if(FAILED(D3D12GetDebugInterface(IID_PPV_ARGS(&debug)))) fail("debug layer unavailable");
            debug->EnableDebugLayer();
        }
        if(FAILED(D3D12CreateDevice(adapter,D3D_FEATURE_LEVEL_11_0,IID_PPV_ARGS(&device)))) fail("device");
        device.As(&info);
        D3D12_COMMAND_QUEUE_DESC qd{D3D12_COMMAND_LIST_TYPE_DIRECT};
        if(FAILED(device->CreateCommandQueue(&qd,IID_PPV_ARGS(&queue))) ||
           FAILED(device->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT,IID_PPV_ARGS(&allocator))) ||
           FAILED(device->CreateCommandList(0,D3D12_COMMAND_LIST_TYPE_DIRECT,allocator.Get(),nullptr,IID_PPV_ARGS(&list))) ||
           FAILED(list->Close()) || FAILED(device->CreateFence(0,D3D12_FENCE_FLAG_NONE,IID_PPV_ARGS(&fence)))) fail("queue");
        event=CreateEventW(nullptr,FALSE,FALSE,nullptr);
    }
    // Fails on any debug-layer error or corruption message so far.
    void check() {
        if(!info) return;
        bool bad=false;
        for(UINT64 i=0,n=info->GetNumStoredMessages();i<n;++i) {
            SIZE_T size=0; info->GetMessage(i,nullptr,&size);
            std::vector<char> storage(size); auto* m=reinterpret_cast<D3D12_MESSAGE*>(storage.data());
            if(FAILED(info->GetMessage(i,m,&size))) continue;
            if(m->Severity<=D3D12_MESSAGE_SEVERITY_ERROR) { std::fprintf(stderr,"D3D12 debug layer: %s\n",m->pDescription); bad=true; }
        }
        info->ClearStoredMessages();
        if(bad) std::exit(1);
    }
    void begin() { if(FAILED(allocator->Reset()) || FAILED(list->Reset(allocator.Get(),nullptr))) fail("begin"); }
    void finish() {
        if(FAILED(list->Close())) fail("close");
        ID3D12CommandList* lists[]={list.Get()}; queue->ExecuteCommandLists(1,lists);
        if(FAILED(queue->Signal(fence.Get(),++value)) || FAILED(fence->SetEventOnCompletion(value,event)) ||
           WaitForSingleObject(event,10000)!=WAIT_OBJECT_0) fail("wait");
        if(FAILED(device->GetDeviceRemovedReason())) fail("device removed");
        pending.clear(); check();
    }
    void barrier(ID3D12Resource* r,D3D12_RESOURCE_STATES a,D3D12_RESOURCE_STATES b) {
        D3D12_RESOURCE_BARRIER x{}; x.Type=D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
        x.Transition={r,D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES,a,b}; list->ResourceBarrier(1,&x);
    }
    ComPtr<ID3D12Resource> texture(UINT w,UINT h,DXGI_FORMAT format,D3D12_RESOURCE_FLAGS flags=D3D12_RESOURCE_FLAG_NONE) {
        D3D12_HEAP_PROPERTIES hp{D3D12_HEAP_TYPE_DEFAULT};
        D3D12_RESOURCE_DESC d{}; d.Dimension=D3D12_RESOURCE_DIMENSION_TEXTURE2D; d.Width=w; d.Height=h;
        d.DepthOrArraySize=1; d.MipLevels=1; d.Format=format; d.SampleDesc.Count=1; d.Flags=flags;
        ComPtr<ID3D12Resource> r;
        if(FAILED(device->CreateCommittedResource(&hp,D3D12_HEAP_FLAG_NONE,&d,D3D12_RESOURCE_STATE_COMMON,nullptr,IID_PPV_ARGS(&r)))) fail("texture");
        return r;
    }
    ComPtr<ID3D12Resource> buffer(UINT64 size,D3D12_HEAP_TYPE type,D3D12_RESOURCE_STATES state) {
        D3D12_HEAP_PROPERTIES hp{type};
        D3D12_RESOURCE_DESC d{}; d.Dimension=D3D12_RESOURCE_DIMENSION_BUFFER; d.Width=size; d.Height=1; d.DepthOrArraySize=1;
        d.MipLevels=1; d.SampleDesc.Count=1; d.Layout=D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
        ComPtr<ID3D12Resource> r;
        if(FAILED(device->CreateCommittedResource(&hp,D3D12_HEAP_FLAG_NONE,&d,state,nullptr,IID_PPV_ARGS(&r)))) fail("buffer");
        return r;
    }
    // Replaces the whole texture with tightly packed 4-byte pixels.
    void upload(ID3D12Resource* dst,const void* pixels) {
        D3D12_RESOURCE_DESC d=dst->GetDesc(); D3D12_PLACED_SUBRESOURCE_FOOTPRINT fp{}; UINT rows=0; UINT64 rowSize=0,total=0;
        device->GetCopyableFootprints(&d,0,1,0,&fp,&rows,&rowSize,&total);
        auto up=buffer(total,D3D12_HEAP_TYPE_UPLOAD,D3D12_RESOURCE_STATE_GENERIC_READ);
        uint8_t* p=nullptr; if(FAILED(up->Map(0,nullptr,reinterpret_cast<void**>(&p)))) fail("map");
        for(UINT y=0;y<rows;++y) std::memcpy(p+fp.Offset+size_t(y)*fp.Footprint.RowPitch,static_cast<const uint8_t*>(pixels)+size_t(y)*d.Width*4,size_t(d.Width)*4);
        up->Unmap(0,nullptr);
        begin(); barrier(dst,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_DEST);
        D3D12_TEXTURE_COPY_LOCATION s{up.Get(),D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT}; s.PlacedFootprint=fp;
        D3D12_TEXTURE_COPY_LOCATION t{dst,D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX}; t.SubresourceIndex=0;
        list->CopyTextureRegion(&t,0,0,0,&s,nullptr);
        barrier(dst,D3D12_RESOURCE_STATE_COPY_DEST,D3D12_RESOURCE_STATE_COMMON);
        pending.push_back(up); finish();
    }
    // Copies a region of src to (x, y) of dst, the origin by default.
    void copyRegion(ID3D12Resource* dst,ID3D12Resource* src,const D3D12_BOX& box,UINT x=0,UINT y=0) {
        begin(); barrier(src,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_SOURCE); barrier(dst,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_DEST);
        D3D12_TEXTURE_COPY_LOCATION s{src,D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX}, t{dst,D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX};
        list->CopyTextureRegion(&t,x,y,0,&s,&box);
        barrier(src,D3D12_RESOURCE_STATE_COPY_SOURCE,D3D12_RESOURCE_STATE_COMMON); barrier(dst,D3D12_RESOURCE_STATE_COPY_DEST,D3D12_RESOURCE_STATE_COMMON);
        finish();
    }
    // Tightly packed 4-byte pixels of a COMMON texture.
    std::vector<uint8_t> read(ID3D12Resource* src) {
        D3D12_RESOURCE_DESC d=src->GetDesc(); D3D12_PLACED_SUBRESOURCE_FOOTPRINT fp{}; UINT rows=0; UINT64 rowSize=0,total=0;
        device->GetCopyableFootprints(&d,0,1,0,&fp,&rows,&rowSize,&total);
        auto rb=buffer(total,D3D12_HEAP_TYPE_READBACK,D3D12_RESOURCE_STATE_COPY_DEST);
        begin(); barrier(src,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_SOURCE);
        D3D12_TEXTURE_COPY_LOCATION t{rb.Get(),D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT}; t.PlacedFootprint=fp;
        D3D12_TEXTURE_COPY_LOCATION s{src,D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX};
        list->CopyTextureRegion(&t,0,0,0,&s,nullptr);
        barrier(src,D3D12_RESOURCE_STATE_COPY_SOURCE,D3D12_RESOURCE_STATE_COMMON); finish();
        std::vector<uint8_t> out(size_t(d.Width)*d.Height*4); uint8_t* p=nullptr;
        if(FAILED(rb->Map(0,nullptr,reinterpret_cast<void**>(&p)))) fail("map readback");
        for(UINT y=0;y<rows;++y) std::memcpy(out.data()+size_t(y)*d.Width*4,p+fp.Offset+size_t(y)*fp.Footprint.RowPitch,size_t(d.Width)*4);
        rb->Unmap(0,nullptr); return out;
    }
};
