#pragma once
#include <stdint.h>

// Versioned x64 C ABI. No STL, SDK types, exceptions, or allocated strings cross
// this boundary. All entry points except worker internals run on the UI thread.
//
// The application and the add-on share one ID3D12Device. The add-on owns its own
// command queue; every resource that crosses the boundary is in
// D3D12_RESOURCE_STATE_COMMON whenever the other side may touch it.
struct ID3D12Device;
struct ID3D12CommandQueue;
struct ID3D12Resource;
// ELGA_SR: DLSS Super Resolution, with optical-flow motion vectors computed by
// the add-on. ELGA_FG: frame generation by the configured generator.
enum : uint32_t { ELGA_VIDEO_ABI = 7, ELGA_SR = 1, ELGA_FG = 2 };
// GeneratorDLSS: DLSS Frame Generation, which also takes the optical-flow motion
// vectors. GeneratorVFG: NVIDIA Video Effects SDK Video Frame Generation, which
// needs only the two frames; preset is its mode (0 Low, 1 Medium, 2 High).
enum VideoGenerator : uint32_t { GeneratorDLSS, GeneratorVFG };
enum VideoState : uint32_t { VideoOff, VideoStarting, VideoActive, VideoNotNeeded, VideoUnavailable, VideoPaused };
enum VideoReason : uint32_t { ReasonNone, ReasonRuntime, ReasonAdapter, ReasonSDK, ReasonDisplay, ReasonSize, ReasonLate, ReasonReset, ReasonDevice };
struct VideoConfig {
    uint32_t width, height, outputWidth, outputHeight;
    uint32_t requested, generation, fpsNum, fpsDen;
    double refreshHz;
    uint32_t gameFps, retry; // 0 = automatic cadence; 30 = manual 30 FPS sampling
    uint32_t generator, preset; // VideoGenerator and its preset
};
struct VideoFrame {
    uint64_t sequence;
    int64_t timestamp; // Media Foundation 100 ns units
    int64_t arrival;   // monotonic 100 ns units (QueryPerformanceCounter)
    uint32_t generation, flipped;
};
struct VideoOutput {
    // Borrowed, complete and in COMMON state; valid until release(token).
    // R8G8B8A8_UNORM at the configured output size.
    ID3D12Resource* texture;
    uint64_t token, sequence;
    int64_t deadline;
    uint32_t generation, generated, flipped, reserved;
};
struct VideoStatus {
    uint32_t srState, srReason, fgState, fgReason;
    uint64_t missed, submitted, produced;
    double processingMs, sourceHz;
    int64_t delay; // additional audio delay, 100 ns units
    int64_t nextDeadline;
    uint64_t history; // changes when queued video/audio history must be discarded
};
struct VideoCaps { uint32_t supported, srReason, fgReason, reserved; };
struct VideoAPI {
    uint32_t version, size;
    void (__cdecl* query)(ID3D12Device*, VideoCaps*);
    void* (__cdecl* create)(ID3D12Device*, void* notifyWindow, uint32_t notifyMessage);
    void (__cdecl* configure)(void*, const VideoConfig*); // asynchronous reset
    // Nonblocking. Executes a copy of source (B8G8R8A8_UNORM, configured input
    // size, COMMON) on queue, after the caller's earlier work on that queue.
    // The caller keeps source unchanged until its later work on queue completes.
    uint32_t (__cdecl* submit)(void*, ID3D12CommandQueue* queue, ID3D12Resource* source, const VideoFrame*);
    uint32_t (__cdecl* poll)(void*, int64_t now, VideoOutput*, VideoStatus*); // nonblocking
    // Returns the output once the caller's work already submitted to queue,
    // including any read of the output texture, has completed on the GPU.
    void (__cdecl* release)(void*, ID3D12CommandQueue* queue, uint64_t token);
    void (__cdecl* destroy)(void*); // joins worker; shutdown only
};
using GetVideoAPI = uint32_t (__cdecl*)(uint32_t version, uint32_t size, VideoAPI*);
