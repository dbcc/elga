#pragma once
#include "video_api.h"
#include <d3d12.h>
#include <dxgi1_6.h>
#include <wrl/client.h>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <functional>
#include <memory>

using Microsoft::WRL::ComPtr;

// ELGA_VIDEO_DIAGNOSTICS: add-on diagnostics on stderr, read once per process.
inline bool videoDiagnostics() {
    static const bool enabled=GetEnvironmentVariableW(L"ELGA_VIDEO_DIAGNOSTICS",nullptr,0)!=0;
    return enabled;
}
inline void videoLog(const char* format,...) {
    if(!videoDiagnostics()) return;
    va_list args; va_start(args,format); std::vfprintf(stderr,format,args); va_end(args);
    std::fflush(stderr);
}

// The add-on's own direct queue on the application's device. Only the worker
// thread records; the fence may be read from any thread. Every frame waits for
// its own GPU work, so the allocator is always idle when begin() resets it.
struct Gpu {
    ComPtr<ID3D12Device> device;
    ComPtr<ID3D12CommandQueue> queue;
    ComPtr<ID3D12CommandAllocator> allocator;
    ComPtr<ID3D12GraphicsCommandList> list;
    ComPtr<ID3D12Fence> fence;
    uint64_t value=0;
    HANDLE event=nullptr;
    bool init(ID3D12Device* d) {
        device=d;
        D3D12_COMMAND_QUEUE_DESC qd{D3D12_COMMAND_LIST_TYPE_DIRECT};
        if(FAILED(device->CreateCommandQueue(&qd,IID_PPV_ARGS(&queue))) ||
           FAILED(device->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT,IID_PPV_ARGS(&allocator))) ||
           FAILED(device->CreateCommandList(0,D3D12_COMMAND_LIST_TYPE_DIRECT,allocator.Get(),nullptr,IID_PPV_ARGS(&list))) ||
           FAILED(list->Close()) || FAILED(device->CreateFence(0,D3D12_FENCE_FLAG_NONE,IID_PPV_ARGS(&fence)))) return false;
        event=CreateEventW(nullptr,FALSE,FALSE,nullptr);
        return event!=nullptr;
    }
    ~Gpu() { idle(); if(event) CloseHandle(event); }
    bool begin() { return SUCCEEDED(allocator->Reset()) && SUCCEEDED(list->Reset(allocator.Get(),nullptr)); }
    // Closes and executes the list; returns the fence value that marks its completion, 0 on failure.
    uint64_t execute() {
        if(FAILED(list->Close())) return 0;
        ID3D12CommandList* lists[]={list.Get()}; queue->ExecuteCommandLists(1,lists);
        return SUCCEEDED(queue->Signal(fence.Get(),++value)) ? value : 0;
    }
    // A removed device reports UINT64_MAX, which is never a successful wait.
    bool wait(uint64_t target,DWORD ms=1000) {
        if(!fence) return false;
        uint64_t completed=fence->GetCompletedValue();
        if(completed==UINT64_MAX) return false;
        if(completed>=target) return true;
        if(FAILED(fence->SetEventOnCompletion(target,event)) || WaitForSingleObject(event,ms)!=WAIT_OBJECT_0) return false;
        return fence->GetCompletedValue()!=UINT64_MAX;
    }
    bool idle(DWORD ms=2000) { return !queue || wait(value,ms); }
    void barrier(ID3D12Resource* r,D3D12_RESOURCE_STATES before,D3D12_RESOURCE_STATES after) {
        if(before==after) return;
        D3D12_RESOURCE_BARRIER b{}; b.Type=D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
        b.Transition.pResource=r; b.Transition.Subresource=D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
        b.Transition.StateBefore=before; b.Transition.StateAfter=after; list->ResourceBarrier(1,&b);
    }
    ComPtr<ID3D12Resource> texture(UINT w,UINT h,DXGI_FORMAT format,D3D12_RESOURCE_FLAGS flags=D3D12_RESOURCE_FLAG_NONE) {
        D3D12_HEAP_PROPERTIES heap{D3D12_HEAP_TYPE_DEFAULT};
        D3D12_RESOURCE_DESC d{}; d.Dimension=D3D12_RESOURCE_DIMENSION_TEXTURE2D; d.Width=w; d.Height=h;
        d.DepthOrArraySize=1; d.MipLevels=1; d.Format=format; d.SampleDesc.Count=1; d.Flags=flags;
        ComPtr<ID3D12Resource> r;
        if(FAILED(device->CreateCommittedResource(&heap,D3D12_HEAP_FLAG_NONE,&d,D3D12_RESOURCE_STATE_COMMON,nullptr,IID_PPV_ARGS(&r)))) return nullptr;
        return r;
    }
    ComPtr<ID3D12Resource> buffer(UINT64 size,D3D12_HEAP_TYPE type,D3D12_RESOURCE_FLAGS flags,D3D12_RESOURCE_STATES state,D3D12_HEAP_FLAGS heapFlags=D3D12_HEAP_FLAG_NONE) {
        D3D12_HEAP_PROPERTIES heap{type};
        D3D12_RESOURCE_DESC d{}; d.Dimension=D3D12_RESOURCE_DIMENSION_BUFFER; d.Width=size; d.Height=1; d.DepthOrArraySize=1;
        d.MipLevels=1; d.SampleDesc.Count=1; d.Layout=D3D12_TEXTURE_LAYOUT_ROW_MAJOR; d.Flags=flags;
        ComPtr<ID3D12Resource> r;
        if(FAILED(device->CreateCommittedResource(&heap,heapFlags,&d,state,nullptr,IID_PPV_ARGS(&r)))) return nullptr;
        return r;
    }
    // An upload buffer holding one 32-bit value.
    ComPtr<ID3D12Resource> word(uint32_t contents) {
        auto r=buffer(4,D3D12_HEAP_TYPE_UPLOAD,D3D12_RESOURCE_FLAG_NONE,D3D12_RESOURCE_STATE_GENERIC_READ);
        void* mapped=nullptr;
        if(!r || FAILED(r->Map(0,nullptr,&mapped))) return nullptr;
        std::memcpy(mapped,&contents,4); r->Unmap(0,nullptr);
        return r;
    }
};

// Motion-vector inputs shared by the backend and a provider. frames[] are the
// worker's B8G8R8A8 source-size ping-pong frames; flow receives optical flow
// (R16G16_SINT, S10.5 pixels, one vector per grid x grid block) from current to
// previous, which the backend expands into per-pixel motion vectors.
// reverse receives the backward field (previous to current) in the same format.
struct Motion { ID3D12Resource* frames[2]; ID3D12Resource* flow; ID3D12Resource* reverse; UINT grid; };

// All resources are in COMMON when passed and must be in COMMON when the
// recorded work ends. Commands go to the Gpu given to makeProvider. The
// backend releases its Motion resources before destroying the provider, which
// may hold the last references (NVIDIA's optical flow requires that order).
struct Provider {
    virtual ~Provider() = default;
    virtual VideoCaps caps() const = 0;
    virtual bool start(const VideoConfig&, const Motion&) = 0;
    // Whether upscale() consumes motion vectors. generate() does exactly when
    // the configured generator is GeneratorDLSS; when neither does, the backend
    // skips optical flow and refinement.
    virtual bool needsMotion() const = 0;
    // Optical flow from frames[current] to frames[1-current], started once the
    // Gpu fence reaches ready. Queues a GPU wait for the result on the Gpu queue.
    virtual bool flow(unsigned current, uint64_t ready, bool reset) = 0;
    virtual bool upscale(ID3D12GraphicsCommandList*, ID3D12Resource* input, ID3D12Resource* motion, bool reset, ID3D12Resource* output) = 0;
    // Generates the frame halfway between the previous frame passed here and frame.
    // output() names the texture to write (COMMON); call it once, just before
    // recording the write, so the caller can pick its output slot as late as
    // possible. After a reset a generator that writes nothing need not call it.
    // A generator that runs outside D3D12 may execute and wait for the list
    // recorded so far (Gpu::execute, Gpu::wait) and begin it again; the
    // caller records its later work into the same list either way.
    using Target = std::function<ID3D12Resource*()>;
    virtual bool generate(ID3D12GraphicsCommandList*, ID3D12Resource* frame, ID3D12Resource* motion, bool reset, const Target& output) = 0;
};
// What a provider keeps between the configurations of one session, such as a
// loaded model; the provider decides what goes in. The backend drops it when
// no effect is requested and when the session ends, before its Gpu.
struct ProviderCache { virtual ~ProviderCache() = default; };
std::unique_ptr<Provider> makeProvider(Gpu&, std::unique_ptr<ProviderCache>& cache);
int64_t videoNow();
