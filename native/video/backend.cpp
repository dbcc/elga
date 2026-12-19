// SPDX-License-Identifier: GPL-3.0-only
// Elga contributors adapted Veyra-NRVideo's FlowRefine, FlowFill and
// FlowAdapt shaders for this D3D12 backend on 2026-12-02.
// See THIRD_PARTY_NOTICES.md for the original sources and revision.
#define NOMINMAX
#include "provider.h"
#include "timing.h"
#include <d3dcompiler.h>
#include <array>
#include <cmath>
#include <cwchar>
#include <string>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <thread>
#include <vector>
#include <new>

int64_t videoNow() {
    LARGE_INTEGER q{}, f{}; QueryPerformanceCounter(&q); QueryPerformanceFrequency(&f);
    return q.QuadPart / f.QuadPart * elga::second + q.QuadPart % f.QuadPart * elga::second / f.QuadPart;
}
namespace {
constexpr size_t inputs = 3, outputs = 8;
// One optical-flow vector per 4x4 block in each direction, refined per pixel in
// the Refine shader (Veyra-NRVideo's grid).
constexpr UINT flowGrid = 4;
struct Input {
    ComPtr<ID3D12Resource> texture;
    ComPtr<ID3D12CommandAllocator> allocator;
    ComPtr<ID3D12GraphicsCommandList> list;
    uint32_t state=0; // 0 free, 1 copy submitted, 2 worker
    VideoFrame frame{};
    uint64_t copied=0;   // input fence value of the caller-queue copy
    uint64_t consumed=0; // worker fence value after its last read
};
struct Output {
    ComPtr<ID3D12Resource> texture;
    uint32_t state=5; // 0 free, 1 queued, 2 leased, 3 being written, 5 unused pool entry
    VideoOutput frame{};
    uint64_t released=0; // release fence value after the caller's last read
};
struct Work {
    VideoConfig config{};
    VideoStatus status{}; // Protected by Session::mutex; belongs to this generation.
    int64_t presentedDeadline=INT64_MIN;
    std::array<Input,inputs> in;
    std::array<Output,outputs> out;
    // Last fence values that may still touch these resources. Written under
    // Session::mutex while the work is reachable; final once it is retired.
    uint64_t lastInput=0, lastRelease=0, lastWorker=0;
    // status.missed by cause, for ELGA_VIDEO_DIAGNOSTICS. Under Session::mutex.
    struct { uint64_t input=0, output=0, superseded=0, late=0; } misses;
};

const char* graphicsShader=R"(
    cbuffer Constants:register(b0) { uint4 k; };
    struct V { float4 p:SV_Position; float2 uv:TEXCOORD0; };
    V VS(uint id:SV_VertexID) { V v; v.uv=float2((id<<1)&2,id&2); v.p=float4(v.uv*float2(2,-2)+float2(-1,1),0,1); return v; }
    Texture2D<float4> src:register(t0); Texture2D<float4> other:register(t1); SamplerState samp:register(s0);
    float4 PS(V v):SV_Target { float2 uv=v.uv; if(k.x) uv.y=1-uv.y; return float4(src.Sample(samp,uv).rgb,1); }
    RWByteAddressBuffer different:register(u0);
    groupshared uint changed;
    [numthreads(16,16,1)] void Compare(uint3 p:SV_DispatchThreadID,uint lane:SV_GroupIndex) {
        if(lane==0) changed=0;
        GroupMemoryBarrierWithGroupSync();
        uint w,h; src.GetDimensions(w,h);
        if(p.x<w && p.y<h && any(src.Load(int3(p.xy,0)).rgb!=other.Load(int3(p.xy,0)).rgb)) InterlockedOr(changed,1);
        GroupMemoryBarrierWithGroupSync();
        if(lane==0 && changed!=0) { uint old; different.InterlockedOr(0,1,old); }
    }
)";
// Frame-generation motion, following Veyra-NRVideo's optical-flow path
// (https://github.com/Likely7/Veyra-NRVideo: FlowRefine, FlowFill, FlowAdapt).
// Optical flow gives one current -> previous vector per grid x grid block, plus
// the backward (previous -> current) field.
// Refine: each pixel takes the vector of the 3x3 neighbouring blocks whose 3x3
// luma patch best matches the previous frame, so motion edges follow the
// picture instead of the grid. Neighbouring blocks pay a small tie bias. The
// chosen vector is then checked forward-backward: the previous-frame block it
// lands on must flow back to this pixel. Background a moving object has just
// uncovered has no vector that does.
// Fill: a pixel whose best match still fails (cost above a threshold) or whose
// vector fails the forward-backward check has no correspondence in the previous
// frame. It takes the vector of the most similar-coloured confident pixel nearby;
// uncovered background resembles the background beside it.
// Adapt: nearest-neighbour resampling to the frame-generation size, in its pixels.
const char* motionShader=R"(
    cbuffer Constants:register(b0) { uint4 k; }; // Refine: grid size, 1 when there is no previous frame
    // Veyra-NRVideo's tuning: the neighbouring-block tie bias, the patch cost
    // above which a pixel has no match, the forward-backward disagreement (in
    // pixels) above which a vector is replaced and up to which it is lent, and
    // the colour distance added per pixel of search distance.
    static const float tieBias=0.004, matchThreshold=0.06, consistencyThreshold=2.0, sourceThreshold=0.5, distanceWeight=0.002;
    float luma(float3 c) { return dot(c,float3(0.2126,0.7152,0.0722)); }

    Texture2D<int2> raw:register(t0); Texture2D<float4> previousColour:register(t1);
    Texture2D<float4> currentColour:register(t2); Texture2D<int2> reverse:register(t3);
    RWTexture2D<float4> refined:register(u0); // xy vector, z best cost, w forward-backward disagreement
    [numthreads(16,16,1)] void Refine(uint3 id:SV_DispatchThreadID) {
        uint flowW,flowH,gridW,gridH; refined.GetDimensions(flowW,flowH); raw.GetDimensions(gridW,gridH);
        if(id.x>=flowW || id.y>=flowH) return;
        int2 p=int2(id.xy);
        if(k.y) { refined[p]=0; return; }
        int2 limit=int2(flowW-1,flowH-1), cell=p/int(k.x), cellLimit=int2(gridW-1,gridH-1);
        float current[9];
        [unroll] for(int j=0;j<9;++j) current[j]=luma(currentColour[clamp(p+int2(j%3-1,j/3-1),int2(0,0),limit)].rgb);
        // Neighbouring blocks often carry the same vector: a repeated target
        // reuses the patch cost already measured for it.
        int2 targets[9]; float costs[9];
        float bestCost=1e9; float2 best=0;
        [unroll] for(int c=0;c<9;++c) {
            float2 v=float2(raw[clamp(cell+int2(c%3-1,c/3-1),int2(0,0),cellLimit)])/32.0;
            int2 q=p+int2(round(v));
            int seen=-1;
            [unroll] for(int e=0;e<c;++e) if(seen<0 && all(targets[e]==q)) seen=e;
            float cost=0;
            if(seen>=0) cost=costs[seen];
            else {
                [unroll] for(int j=0;j<9;++j) cost+=abs(current[j]-luma(previousColour[clamp(q+int2(j%3-1,j/3-1),int2(0,0),limit)].rgb));
                cost/=9;
            }
            targets[c]=q; costs[c]=cost;
            if(c!=4) cost+=tieBias;
            if(cost<bestCost) { bestCost=cost; best=v; }
        }
        // The previous-frame block this vector lands on should flow back here.
        int2 back=clamp(int2(floor((float2(p)+0.5+best)/float(k.x))),int2(0,0),cellLimit);
        refined[p]=float4(best,bestCost,length(best+float2(reverse[back])/32.0));
    }

    static const int2 directions[8]={int2(1,0),int2(-1,0),int2(0,1),int2(0,-1),int2(1,1),int2(-1,1),int2(1,-1),int2(-1,-1)};
    static const int radii[9]={2,4,8,12,16,24,32,48,64};
    Texture2D<float4> refinedIn:register(t0); Texture2D<float4> colour:register(t1);
    RWTexture2D<float2> filled:register(u0);
    bool reliable(float4 r,float disagreement) { return r.z<=matchThreshold && r.w<=disagreement; }
    [numthreads(16,16,1)] void Fill(uint3 id:SV_DispatchThreadID) {
        uint flowW,flowH; filled.GetDimensions(flowW,flowH);
        if(id.x>=flowW || id.y>=flowH) return;
        int2 p=int2(id.xy);
        float4 own=refinedIn[p];
        if(reliable(own,consistencyThreshold)) { filled[p]=own.xy; return; }
        float3 c=colour[p].rgb;
        float bestScore=1e9; float2 v=own.xy;
        [loop] for(int r=0;r<9;++r) {
            [unroll] for(int d=0;d<8;++d) {
                int2 q=p+directions[d]*radii[r];
                if(any(q<0) || q.x>=int(flowW) || q.y>=int(flowH)) continue;
                float4 candidate=refinedIn[q];
                if(!reliable(candidate,sourceThreshold)) continue;
                float score=dot(abs(colour[q].rgb-c),float3(1,1,1))+distanceWeight*radii[r];
                if(score<bestScore) { bestScore=score; v=candidate.xy; }
            }
            // Every farther candidate scores at least its distance term, so none
            // can beat this one any more.
            if(r<8 && bestScore<=distanceWeight*radii[r+1]) break;
        }
        filled[p]=v;
    }

    Texture2D<float2> sourceFlow:register(t0); RWTexture2D<float2> adapted:register(u0);
    [numthreads(16,16,1)] void Adapt(uint3 id:SV_DispatchThreadID) {
        uint sourceW,sourceH,outW,outH; sourceFlow.GetDimensions(sourceW,sourceH); adapted.GetDimensions(outW,outH);
        if(id.x>=outW || id.y>=outH) return;
        float2 scale=float2(outW,outH)/float2(sourceW,sourceH);
        uint2 at=min(uint2((float2(id.xy)+0.5)/scale),uint2(sourceW-1,sourceH-1));
        adapted[id.xy]=sourceFlow[at]*scale;
    }
)";

// Development aid: ELGA_VIDEO_DUMP=<folder> writes a few consecutive frames of an
// active frame-generation session as top-down 32-bit BMPs: real (after super
// resolution), generated, and motion magnitude. Off unless the variable is set.
struct FrameDump {
    std::wstring folder;
    unsigned seen=0, written=0, skip=180;
    static constexpr unsigned limit=8;
    FrameDump() {
        wchar_t path[MAX_PATH]{}; DWORD n=GetEnvironmentVariableW(L"ELGA_VIDEO_DUMP",path,MAX_PATH);
        if(n && n<MAX_PATH) folder=path;
        // ELGA_VIDEO_DUMP_SKIP: generated frames to pass over first (default 180).
        wchar_t text[16]{}; n=GetEnvironmentVariableW(L"ELGA_VIDEO_DUMP_SKIP",text,16);
        if(n && n<16) skip=unsigned(wcstoul(text,nullptr,10));
    }
    bool due() { return !folder.empty() && written<limit && ++seen>skip; }
    // Reads a COMMON texture back and writes it. motion: R16G16_FLOAT shown as magnitude.
    bool write(Gpu& gpu,ID3D12Resource* texture,const wchar_t* name,bool motion=false) {
        D3D12_RESOURCE_DESC d=texture->GetDesc();
        D3D12_PLACED_SUBRESOURCE_FOOTPRINT fp{}; UINT rows=0; UINT64 rowBytes=0,total=0;
        gpu.device->GetCopyableFootprints(&d,0,1,0,&fp,&rows,&rowBytes,&total);
        D3D12_HEAP_PROPERTIES hp{D3D12_HEAP_TYPE_READBACK};
        D3D12_RESOURCE_DESC bd{}; bd.Dimension=D3D12_RESOURCE_DIMENSION_BUFFER; bd.Width=total; bd.Height=1;
        bd.DepthOrArraySize=1; bd.MipLevels=1; bd.SampleDesc.Count=1; bd.Layout=D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
        ComPtr<ID3D12Resource> buffer;
        if(FAILED(gpu.device->CreateCommittedResource(&hp,D3D12_HEAP_FLAG_NONE,&bd,D3D12_RESOURCE_STATE_COPY_DEST,nullptr,IID_PPV_ARGS(&buffer))) || !gpu.begin()) return false;
        gpu.barrier(texture,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_SOURCE);
        D3D12_TEXTURE_COPY_LOCATION dst{buffer.Get(),D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT}; dst.PlacedFootprint=fp;
        D3D12_TEXTURE_COPY_LOCATION src{texture,D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX};
        gpu.list->CopyTextureRegion(&dst,0,0,0,&src,nullptr);
        gpu.barrier(texture,D3D12_RESOURCE_STATE_COPY_SOURCE,D3D12_RESOURCE_STATE_COMMON);
        uint64_t value=gpu.execute();
        if(!value || !gpu.wait(value,5000)) return false;
        uint8_t* mapped=nullptr; D3D12_RANGE range{0,SIZE_T(total)};
        if(FAILED(buffer->Map(0,&range,reinterpret_cast<void**>(&mapped)))) return false;
        UINT w=UINT(d.Width), h=d.Height;
        std::vector<uint8_t> pixels(size_t(w)*h*4);
        for(UINT y=0;y<h;++y) {
            const uint8_t* row=mapped+fp.Offset+size_t(y)*fp.Footprint.RowPitch;
            for(UINT x=0;x<w;++x) {
                uint8_t* out=&pixels[(size_t(y)*w+x)*4];
                if(motion) {
                    const uint16_t* v=reinterpret_cast<const uint16_t*>(row)+x*2;
                    auto half=[](uint16_t b) { uint32_t s=(b>>15)&1, e=(b>>10)&31, m=b&1023; float f=e?std::ldexp(float(m|1024),int(e)-25):std::ldexp(float(m),-24); return s?-f:f; };
                    float magnitude=std::sqrt(half(v[0])*half(v[0])+half(v[1])*half(v[1]));
                    uint8_t g=uint8_t(std::min(255.f,magnitude*16.f));
                    out[0]=out[1]=out[2]=g;
                } else if(d.Format==DXGI_FORMAT_R8G8B8A8_UNORM) { out[0]=row[x*4+2]; out[1]=row[x*4+1]; out[2]=row[x*4]; }
                else { out[0]=row[x*4]; out[1]=row[x*4+1]; out[2]=row[x*4+2]; }
                out[3]=255;
            }
        }
        D3D12_RANGE none{0,0}; buffer->Unmap(0,&none);
        BITMAPFILEHEADER file{}; BITMAPINFOHEADER info{};
        info.biSize=sizeof(info); info.biWidth=LONG(w); info.biHeight=-LONG(h); info.biPlanes=1; info.biBitCount=32; info.biCompression=BI_RGB;
        file.bfType=0x4D42; file.bfOffBits=sizeof(file)+sizeof(info); file.bfSize=DWORD(file.bfOffBits+pixels.size());
        wchar_t path[MAX_PATH]; swprintf_s(path,L"%s\\%02u_%s.bmp",folder.c_str(),written,name);
        HANDLE f=CreateFileW(path,GENERIC_WRITE,0,nullptr,CREATE_ALWAYS,FILE_ATTRIBUTE_NORMAL,nullptr);
        if(f==INVALID_HANDLE_VALUE) return false;
        DWORD done=0; bool ok=WriteFile(f,&file,sizeof(file),&done,nullptr) && WriteFile(f,&info,sizeof(info),&done,nullptr) && WriteFile(f,pixels.data(),DWORD(pixels.size()),&done,nullptr);
        CloseHandle(f); return ok;
    }
};

struct Graphics {
    Gpu& gpu;
    ComPtr<ID3D12RootSignature> root;
    ComPtr<ID3D12PipelineState> blitBgra, blitRgba, compare, refine, fill, adapt;
    ComPtr<ID3D12DescriptorHeap> heap, rtvHeap;
    UINT heapStep=0, rtvStep=0, heapNext=0, rtvNext=0;
    // flow/reverse: block optical flow in both directions. refined: Refine's
    // output. motion: per-pixel source-size vectors (DLSS SR). fgMotion: the same
    // at the frame-generation size, or motion itself when the sizes match.
    ComPtr<ID3D12Resource> frames[2], flow, reverse, refined, motion, fgMotion, real, generated, difference, readback, zero;
    UINT width=0, height=0;
    // Each pass takes a descriptor table of four SRVs, then one UAV.
    static constexpr UINT srvCount=4, tableSize=srvCount+1;
    explicit Graphics(Gpu& g):gpu(g) {}
    // Compiled once per process: every reconfiguration builds a new Graphics,
    // and compiling the motion shaders took long enough to drop frames there.
    static bool compile(const char* code,const char* entry,const char* profile,ComPtr<ID3DBlob>& blob) {
        static std::mutex lock;
        static std::vector<std::pair<std::string,ComPtr<ID3DBlob>>> cache;
        std::string key=std::string(entry)+"|"+profile+"|"+std::to_string(reinterpret_cast<uintptr_t>(code));
        std::lock_guard<std::mutex> guard(lock);
        for(auto& [name,compiled]:cache) if(name==key) { blob=compiled; return true; }
        int64_t started=videoNow();
        if(FAILED(D3DCompile(code,strlen(code),nullptr,nullptr,nullptr,entry,profile,D3DCOMPILE_OPTIMIZATION_LEVEL3,0,&blob,nullptr))) return false;
        videoLog("Video shader %s compiled in %.1f ms\n",entry,double(videoNow()-started)/10000);
        cache.emplace_back(key,blob);
        return true;
    }
    bool rootSignature() {
        D3D12_DESCRIPTOR_RANGE srv{D3D12_DESCRIPTOR_RANGE_TYPE_SRV,srvCount,0,0,0};
        D3D12_DESCRIPTOR_RANGE uav{D3D12_DESCRIPTOR_RANGE_TYPE_UAV,1,0,0,0};
        D3D12_ROOT_PARAMETER params[3]{};
        params[0].ParameterType=D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE; params[0].DescriptorTable={1,&srv};
        params[1].ParameterType=D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE; params[1].DescriptorTable={1,&uav};
        params[2].ParameterType=D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS; params[2].Constants={0,0,4};
        for(auto& p:params) p.ShaderVisibility=D3D12_SHADER_VISIBILITY_ALL;
        D3D12_STATIC_SAMPLER_DESC sampler{}; sampler.Filter=D3D12_FILTER_MIN_MAG_MIP_LINEAR;
        sampler.AddressU=sampler.AddressV=sampler.AddressW=D3D12_TEXTURE_ADDRESS_MODE_CLAMP;
        sampler.MaxLOD=D3D12_FLOAT32_MAX; sampler.ShaderVisibility=D3D12_SHADER_VISIBILITY_ALL;
        D3D12_ROOT_SIGNATURE_DESC desc{3,params,1,&sampler,D3D12_ROOT_SIGNATURE_FLAG_NONE};
        ComPtr<ID3DBlob> blob,error;
        return SUCCEEDED(D3D12SerializeRootSignature(&desc,D3D_ROOT_SIGNATURE_VERSION_1,&blob,&error)) &&
            SUCCEEDED(gpu.device->CreateRootSignature(0,blob->GetBufferPointer(),blob->GetBufferSize(),IID_PPV_ARGS(&root)));
    }
    bool graphicsPipeline(ID3DBlob* vs,ID3DBlob* ps,DXGI_FORMAT format,ComPtr<ID3D12PipelineState>& pso) {
        D3D12_GRAPHICS_PIPELINE_STATE_DESC d{}; d.pRootSignature=root.Get();
        d.VS={vs->GetBufferPointer(),vs->GetBufferSize()}; d.PS={ps->GetBufferPointer(),ps->GetBufferSize()};
        d.BlendState.RenderTarget[0].RenderTargetWriteMask=D3D12_COLOR_WRITE_ENABLE_ALL; d.SampleMask=UINT_MAX;
        d.RasterizerState.FillMode=D3D12_FILL_MODE_SOLID; d.RasterizerState.CullMode=D3D12_CULL_MODE_NONE; d.RasterizerState.DepthClipEnable=TRUE;
        d.PrimitiveTopologyType=D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE; d.NumRenderTargets=1; d.RTVFormats[0]=format; d.SampleDesc.Count=1;
        return SUCCEEDED(gpu.device->CreateGraphicsPipelineState(&d,IID_PPV_ARGS(&pso)));
    }
    bool computePipeline(ID3DBlob* cs,ComPtr<ID3D12PipelineState>& pso) {
        D3D12_COMPUTE_PIPELINE_STATE_DESC d{}; d.pRootSignature=root.Get(); d.CS={cs->GetBufferPointer(),cs->GetBufferSize()};
        return SUCCEEDED(gpu.device->CreateComputePipelineState(&d,IID_PPV_ARGS(&pso)));
    }
    // Source-size resources, created before the provider starts so it can
    // register the optical-flow frames.
    bool init(UINT w,UINT h) {
        width=w; height=h;
        ComPtr<ID3DBlob> vs,ps,cmp,ref,fil,ada;
        if(!compile(graphicsShader,"VS","vs_5_0",vs) || !compile(graphicsShader,"PS","ps_5_0",ps) ||
           !compile(graphicsShader,"Compare","cs_5_0",cmp) || !compile(motionShader,"Refine","cs_5_0",ref) ||
           !compile(motionShader,"Fill","cs_5_0",fil) || !compile(motionShader,"Adapt","cs_5_0",ada) ||
           !rootSignature() || !graphicsPipeline(vs.Get(),ps.Get(),DXGI_FORMAT_B8G8R8A8_UNORM,blitBgra) ||
           !graphicsPipeline(vs.Get(),ps.Get(),DXGI_FORMAT_R8G8B8A8_UNORM,blitRgba) ||
           !computePipeline(cmp.Get(),compare) || !computePipeline(ref.Get(),refine) ||
           !computePipeline(fil.Get(),fill) || !computePipeline(ada.Get(),adapt)) return false;
        D3D12_DESCRIPTOR_HEAP_DESC hd{D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV,32,D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE};
        D3D12_DESCRIPTOR_HEAP_DESC rd{D3D12_DESCRIPTOR_HEAP_TYPE_RTV,8};
        if(FAILED(gpu.device->CreateDescriptorHeap(&hd,IID_PPV_ARGS(&heap))) || FAILED(gpu.device->CreateDescriptorHeap(&rd,IID_PPV_ARGS(&rtvHeap)))) return false;
        heapStep=gpu.device->GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
        rtvStep=gpu.device->GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_RTV);
        for(auto& f:frames) if(!(f=gpu.texture(w,h,DXGI_FORMAT_B8G8R8A8_UNORM,D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET))) return false;
        UINT gridW=(w+flowGrid-1)/flowGrid, gridH=(h+flowGrid-1)/flowGrid;
        flow=gpu.texture(gridW,gridH,DXGI_FORMAT_R16G16_SINT);
        reverse=gpu.texture(gridW,gridH,DXGI_FORMAT_R16G16_SINT);
        motion=gpu.texture(w,h,DXGI_FORMAT_R16G16_FLOAT,D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS);
        refined=gpu.texture(w,h,DXGI_FORMAT_R16G16B16A16_FLOAT,D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS);
        difference=gpu.buffer(4,D3D12_HEAP_TYPE_DEFAULT,D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS,D3D12_RESOURCE_STATE_COMMON);
        readback=gpu.buffer(4,D3D12_HEAP_TYPE_READBACK,D3D12_RESOURCE_FLAG_NONE,D3D12_RESOURCE_STATE_COPY_DEST);
        zero=gpu.word(0);
        return flow && reverse && motion && refined && difference && readback && zero;
    }
    // Output-size frames: the real frame after super resolution, and a scratch
    // target for generation that has no output slot (a reset, or none free).
    // fgUsesMotion: the generator takes motion vectors (DLSS-G, not VFG).
    bool resize(UINT w,UINT h,bool fg,bool fgUsesMotion) {
        real=gpu.texture(w,h,DXGI_FORMAT_R8G8B8A8_UNORM,D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET|D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS);
        if(fg) generated=gpu.texture(w,h,DXGI_FORMAT_R8G8B8A8_UNORM,D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS);
        // Frame generation takes motion vectors at its own size.
        fgMotion=fg && fgUsesMotion && (w!=width || h!=height) ? gpu.texture(w,h,DXGI_FORMAT_R16G16_FLOAT,D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS) : motion;
        return real && (!fg || generated) && fgMotion;
    }
    Motion motionInputs() { return {{frames[0].Get(),frames[1].Get()},flow.Get(),reverse.Get(),flowGrid}; }
    // One compute pass over the output texture: up to four distinct SRVs, one UAV.
    void dispatch(ID3D12PipelineState* pso,std::initializer_list<ID3D12Resource*> sources,ID3D12Resource* output,std::array<UINT,4> constants={}) {
        auto* list=gpu.list.Get();
        D3D12_RESOURCE_DESC d=output->GetDesc();
        UINT srv=heapNext, uav=heapNext+srvCount; heapNext+=tableSize;
        UINT index=srv;
        for(auto* r:sources) gpu.device->CreateShaderResourceView(r,nullptr,slot(index++));
        gpu.device->CreateUnorderedAccessView(output,nullptr,nullptr,slot(uav));
        for(auto* r:sources) gpu.barrier(r,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE);
        gpu.barrier(output,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
        bind(true);
        list->SetPipelineState(pso);
        list->SetComputeRootDescriptorTable(0,table(srv)); list->SetComputeRootDescriptorTable(1,table(uav));
        list->SetComputeRoot32BitConstants(2,4,constants.data(),0);
        list->Dispatch((UINT(d.Width)+15)/16,(d.Height+15)/16,1);
        for(auto* r:sources) gpu.barrier(r,D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE,D3D12_RESOURCE_STATE_COMMON);
        gpu.barrier(output,D3D12_RESOURCE_STATE_UNORDERED_ACCESS,D3D12_RESOURCE_STATE_COMMON);
    }
    // Every list is waited for before the next begins, so descriptors restart.
    bool begin() { heapNext=rtvNext=0; return gpu.begin(); }
    D3D12_GPU_DESCRIPTOR_HANDLE table(UINT first) {
        D3D12_GPU_DESCRIPTOR_HANDLE h=heap->GetGPUDescriptorHandleForHeapStart(); h.ptr+=UINT64(first)*heapStep; return h;
    }
    D3D12_CPU_DESCRIPTOR_HANDLE slot(UINT index) {
        D3D12_CPU_DESCRIPTOR_HANDLE h=heap->GetCPUDescriptorHandleForHeapStart(); h.ptr+=SIZE_T(index)*heapStep; return h;
    }
    void bind(bool compute) {
        ID3D12DescriptorHeap* heaps[]={heap.Get()}; gpu.list->SetDescriptorHeaps(1,heaps);
        if(compute) gpu.list->SetComputeRootSignature(root.Get()); else gpu.list->SetGraphicsRootSignature(root.Get());
    }
    void blit(ID3D12Resource* from,ID3D12Resource* to,bool flipped) {
        auto* list=gpu.list.Get();
        D3D12_RESOURCE_DESC d=to->GetDesc();
        UINT srv=heapNext; heapNext+=tableSize;
        gpu.device->CreateShaderResourceView(from,nullptr,slot(srv));
        gpu.device->CreateShaderResourceView(from,nullptr,slot(srv+1));
        D3D12_CPU_DESCRIPTOR_HANDLE rtv=rtvHeap->GetCPUDescriptorHandleForHeapStart(); rtv.ptr+=SIZE_T(rtvNext++)*rtvStep;
        gpu.device->CreateRenderTargetView(to,nullptr,rtv);
        gpu.barrier(from,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE);
        gpu.barrier(to,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_RENDER_TARGET);
        bind(false);
        list->SetPipelineState(d.Format==DXGI_FORMAT_B8G8R8A8_UNORM?blitBgra.Get():blitRgba.Get());
        list->SetGraphicsRootDescriptorTable(0,table(srv));
        UINT constants[4]={flipped?1u:0u,0,0,0}; list->SetGraphicsRoot32BitConstants(2,4,constants,0);
        D3D12_VIEWPORT vp{0,0,float(d.Width),float(d.Height),0,1}; D3D12_RECT scissor{0,0,LONG(d.Width),LONG(d.Height)};
        list->RSSetViewports(1,&vp); list->RSSetScissorRects(1,&scissor);
        list->OMSetRenderTargets(1,&rtv,FALSE,nullptr);
        list->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST); list->DrawInstanced(3,1,0,0);
        gpu.barrier(from,D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE,D3D12_RESOURCE_STATE_COMMON);
        gpu.barrier(to,D3D12_RESOURCE_STATE_RENDER_TARGET,D3D12_RESOURCE_STATE_COMMON);
    }
    // Sets the readback word to nonzero when any pixel of a and b differs.
    void same(ID3D12Resource* a,ID3D12Resource* b) {
        auto* list=gpu.list.Get();
        UINT srv=heapNext, uav=heapNext+srvCount; heapNext+=tableSize;
        gpu.device->CreateShaderResourceView(a,nullptr,slot(srv));
        gpu.device->CreateShaderResourceView(b,nullptr,slot(srv+1));
        D3D12_UNORDERED_ACCESS_VIEW_DESC ud{}; ud.Format=DXGI_FORMAT_R32_TYPELESS; ud.ViewDimension=D3D12_UAV_DIMENSION_BUFFER;
        ud.Buffer.NumElements=1; ud.Buffer.Flags=D3D12_BUFFER_UAV_FLAG_RAW;
        gpu.device->CreateUnorderedAccessView(difference.Get(),nullptr,&ud,slot(uav));
        gpu.barrier(difference.Get(),D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_DEST);
        list->CopyBufferRegion(difference.Get(),0,zero.Get(),0,4);
        gpu.barrier(difference.Get(),D3D12_RESOURCE_STATE_COPY_DEST,D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
        for(auto* r:{a,b}) gpu.barrier(r,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE);
        bind(true);
        list->SetPipelineState(compare.Get());
        list->SetComputeRootDescriptorTable(0,table(srv)); list->SetComputeRootDescriptorTable(1,table(uav));
        list->Dispatch((width+15)/16,(height+15)/16,1);
        for(auto* r:{a,b}) gpu.barrier(r,D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE,D3D12_RESOURCE_STATE_COMMON);
        gpu.barrier(difference.Get(),D3D12_RESOURCE_STATE_UNORDERED_ACCESS,D3D12_RESOURCE_STATE_COPY_SOURCE);
        list->CopyBufferRegion(readback.Get(),0,difference.Get(),0,4);
        gpu.barrier(difference.Get(),D3D12_RESOURCE_STATE_COPY_SOURCE,D3D12_RESOURCE_STATE_COMMON);
    }
    bool equal() {
        void* mapped=nullptr; D3D12_RANGE range{0,4};
        if(FAILED(readback->Map(0,&range,&mapped))) return false;
        uint32_t value=0; std::memcpy(&value,mapped,4); D3D12_RANGE none{0,0}; readback->Unmap(0,&none);
        return value==0;
    }
    // current and previous are the B8G8R8A8 source frames the flow was computed
    // from. Writes motion, and fgMotion when frame generation runs at another size.
    void refineMotion(ID3D12Resource* current,ID3D12Resource* previous,bool empty) {
        // Without a previous frame Refine writes zero motion.
        dispatch(refine.Get(),{flow.Get(),previous,current,reverse.Get()},refined.Get(),{flowGrid,empty?1u:0u});
        dispatch(fill.Get(),{refined.Get(),current},motion.Get());
        if(fgMotion!=motion) dispatch(adapt.Get(),{motion.Get()},fgMotion.Get());
    }
    void copy(ID3D12Resource* to,ID3D12Resource* from) {
        gpu.barrier(from,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_SOURCE);
        gpu.barrier(to,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_DEST);
        gpu.list->CopyResource(to,from);
        gpu.barrier(from,D3D12_RESOURCE_STATE_COPY_SOURCE,D3D12_RESOURCE_STATE_COMMON);
        gpu.barrier(to,D3D12_RESOURCE_STATE_COPY_DEST,D3D12_RESOURCE_STATE_COMMON);
    }
};
struct Session;
struct Retire { Session* session; void operator()(Work*) const; };
struct Session {
    Gpu gpu;
    // Signaled on the caller's queue after submit's copy and after release.
    ComPtr<ID3D12Fence> inputFence, releaseFence;
    uint64_t inputValue=0, releaseValue=0; // UI thread
    HWND window{}; UINT message{};
    std::mutex mutex;
    std::condition_variable wake;
    bool stop=false, changed=false;
    VideoConfig desired{};
    VideoStatus idleStatus{};
    uint32_t paused=0, srPauseReason=ReasonNone, fgPauseReason=ReasonNone;
    // Unreachable work whose resources may still be used by queued GPU work.
    // Declared before the owners below, which retire into it.
    std::mutex graveMutex;
    std::vector<Work*> graveyard;
    std::shared_ptr<Work> work;
    // Leased outputs survive configure until the UI explicitly releases them.
    std::shared_ptr<Work> leaseWork;
    uint64_t leaseToken=0, nextToken=1;
    std::thread thread;
    // Worker thread only.
    std::unique_ptr<ProviderCache> providerCache;
    std::shared_ptr<Work> makeWork() { return std::shared_ptr<Work>(new Work,Retire{this}); }
    bool finished(const Work* w) {
        return inputFence->GetCompletedValue()>=w->lastInput && releaseFence->GetCompletedValue()>=w->lastRelease &&
            gpu.fence->GetCompletedValue()>=w->lastWorker;
    }
    void sweep() {
        std::lock_guard<std::mutex> lock(graveMutex);
        for(size_t i=0;i<graveyard.size();) {
            if(finished(graveyard[i])) { delete graveyard[i]; graveyard[i]=graveyard.back(); graveyard.pop_back(); }
            else ++i;
        }
    }
    void notify() { if(window) PostMessageW(window,message,0,0); }
    void run();
    // Caller holds mutex. Failures persist through resize/reconfigure until an
    // explicit settings retry, independently for each feature.
    void pause(const std::shared_ptr<Work>& w,uint32_t feature,uint32_t reason) {
        if(feature==ELGA_SR) { w->status.srState=VideoPaused; w->status.srReason=reason; }
        else { w->status.fgState=VideoPaused; w->status.fgReason=reason; }
        if(desired.retry==w->config.retry && (desired.requested&feature)) {
            paused|=feature;
            if(feature==ELGA_SR) srPauseReason=reason; else fgPauseReason=reason;
        }
    }
    // Drops queued outputs; leased outputs remain valid.
    void discardQueued(const std::shared_ptr<Work>& w) {
        std::lock_guard<std::mutex> lock(mutex);
        ++w->status.history;
        w->presentedDeadline=INT64_MIN;
        for(auto& o:w->out) if(o.state==1) o.state=0;
    }
    Output* acquire(const std::shared_ptr<Work>& w) {
        std::lock_guard<std::mutex> lock(mutex);
        if(changed || stop || work!=w) return nullptr;
        uint64_t released=releaseFence->GetCompletedValue();
        for(auto& o:w->out) if(o.state==0 && released>=o.released) { o.state=3; return &o; }
        ++w->status.missed; ++w->misses.output; return nullptr;
    }
    void publish(const std::shared_ptr<Work>& w,Output* o,const VideoFrame& frame,int64_t deadline,bool generated) {
        { std::lock_guard<std::mutex> lock(mutex);
          if(changed || stop || work!=w) { o->state=0; return; }
          o->frame={o->texture.Get(),nextToken++,frame.sequence,deadline,frame.generation,uint32_t(generated),0,0};
          o->state=1; ++w->status.produced; }
        notify();
    }
};
void Retire::operator()(Work* w) const {
    std::lock_guard<std::mutex> lock(session->graveMutex);
    session->graveyard.push_back(w);
}
void Session::run() {
    CoInitializeEx(nullptr,COINIT_MULTITHREADED);
    std::shared_ptr<Work> w;
    std::unique_ptr<Graphics> g;
    std::unique_ptr<Provider> p;
    elga::Cadence cadence; elga::FixedCadence fixedCadence; elga::Timeline timeline;
    FrameDump dump;
    bool havePrevious=false, fgSeeded=false;
    unsigned current=0;
    int64_t previousTime=0, lastReport=0; unsigned late=0;
    for(;;) {
        sweep();
        VideoConfig config{}; bool reconfigure=false; Input* in=nullptr;
        { std::unique_lock<std::mutex> lock(mutex);
          wake.wait(lock,[&] { if(stop||changed) return true; if(work) for(auto& i:work->in) if(i.state==1) return true; return false; });
          if(stop) break;
          if(changed) { config=desired; changed=false; reconfigure=true; work.reset(); }
          else if(w) { for(auto& i:w->in) if(i.state==1 && (!in || i.frame.sequence<in->frame.sequence)) in=&i; if(in) in->state=2; }
        }
        if(reconfigure) {
            gpu.idle(); g.reset(); p.reset(); w.reset(); havePrevious=fgSeeded=false; current=0; late=0; timeline.reset();
            VideoConfig activeConfig=config;
            bool upscaleNeeded=config.outputWidth>config.width && config.outputHeight>config.height;
            { std::lock_guard<std::mutex> lock(mutex);
              if(changed || desired.generation!=config.generation) continue;
              activeConfig.requested&=~paused;
            }
            if(!upscaleNeeded) activeConfig.requested&=~ELGA_SR;
            if(!config.requested || !config.width || !config.height) { providerCache.reset(); notify(); continue; }
            auto next=makeWork(); next->config=config;
            g=std::make_unique<Graphics>(gpu);
            bool ok=activeConfig.requested && g->init(config.width,config.height);
            VideoCaps caps{};
            if(ok) { p=makeProvider(gpu,providerCache); ok=p->start(activeConfig,g->motionInputs()); caps=p->caps(); }
            bool sr=ok && (activeConfig.requested&caps.supported&ELGA_SR) && upscaleNeeded;
            bool fgCreated=ok && (activeConfig.requested&caps.supported&ELGA_FG);
            UINT ow=sr?config.outputWidth:config.width, oh=sr?config.outputHeight:config.height;
            bool any=ok && (sr || fgCreated);
            if(any) {
                ok=g->resize(ow,oh,fgCreated,config.generator==GeneratorDLSS);
                for(auto& i:next->in) {
                    ok=ok && (i.texture=gpu.texture(config.width,config.height,DXGI_FORMAT_B8G8R8A8_UNORM)) &&
                        SUCCEEDED(gpu.device->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT,IID_PPV_ARGS(&i.allocator))) &&
                        SUCCEEDED(gpu.device->CreateCommandList(0,D3D12_COMMAND_LIST_TYPE_DIRECT,i.allocator.Get(),nullptr,IID_PPV_ARGS(&i.list))) &&
                        SUCCEEDED(i.list->Close());
                }
                size_t count=(activeConfig.requested&ELGA_FG)?outputs:inputs;
                for(size_t index=0;index<count;++index) {
                    auto& o=next->out[index];
                    // Frame generation writes into output slots (DLSS-G as a UAV).
                    ok=ok && (o.texture=gpu.texture(ow,oh,DXGI_FORMAT_R8G8B8A8_UNORM,fgCreated?D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS:D3D12_RESOURCE_FLAG_NONE));
                    o.state=0;
                }
            }
            cadence.reset(config.fpsNum?elga::second*config.fpsDen/config.fpsNum:elga::second/60);
            fixedCadence.reset(cadence.nominal,elga::gameRatePeriod(config.gameFps,cadence.nominal));
            { std::lock_guard<std::mutex> lock(mutex);
              if(changed || desired.generation!=config.generation) continue;
              auto& status=next->status;
              status.history=1;
              auto set=[&](uint32_t bit,uint32_t& state,uint32_t& reason,uint32_t unavailable) {
                  state=!(config.requested&bit)?VideoOff: (paused&bit)?VideoPaused: !(caps.supported&bit)?VideoUnavailable: !ok?VideoPaused:VideoActive;
                  reason=(paused&bit)?(bit==ELGA_SR?srPauseReason:fgPauseReason):state==VideoUnavailable?unavailable:state==VideoPaused?ReasonDevice:ReasonNone;
              };
              set(ELGA_SR,status.srState,status.srReason,caps.srReason);
              set(ELGA_FG,status.fgState,status.fgReason,caps.fgReason);
              if((config.requested&ELGA_SR) && !(paused&ELGA_SR) && !upscaleNeeded) {
                  status.srState=VideoNotNeeded; status.srReason=ReasonSize;
              }
              if(status.fgState==VideoActive) { status.fgState=VideoStarting; status.fgReason=ReasonReset; }
              if(any&&ok) work=w=next;
              idleStatus=status;
            }
            if(!w) { g.reset(); p.reset(); }
            notify(); continue;
        }
        if(!in || !g || !p) continue;
        auto& status=w->status;
        VideoFrame frame=in->frame;
        int64_t started=videoNow();
        // Fixed game-rate sampling: the 30 FPS override, or 60 FPS when the capture
        // mode runs faster than any game (120/144/240 Hz repeat game frames).
        int64_t gamePeriod=elga::gameRatePeriod(w->config.gameFps,cadence.nominal);
        bool manualCadence=gamePeriod!=0;
        // The game-rate limit applies before any enhancement: frames outside the
        // sampling grid are dropped here, whether or not frame generation is
        // active, so super resolution and generation only see game frames.
        bool skipRepeat=false;
        if(manualCadence && !timeline.discontinuity(frame.timestamp,cadence.nominal,fixedCadence.period)) {
            auto selection=fixedCadence;
            skipRepeat=!selection.accept(frame.timestamp);
        }
        bool inspectCadence=false;
        { std::lock_guard<std::mutex> lock(mutex);
          inspectCadence=!manualCadence && (w->config.requested&p->caps().supported&ELGA_FG)!=0 && status.fgState!=VideoPaused;
        }
        // The explicit 30 FPS override does not need to convert the second HDMI
        // repeat. Return its slot without issuing another full-frame pass.
        unsigned next=current^1u;
        bool copied=skipRepeat, equal=false;
        // The blit runs on its own, with a CPU wait, only when something needs
        // it finished before the frame's main list: the duplicate comparison's
        // readback, or optical flow, which starts once the blit is done.
        // Otherwise it stays pending at the head of the main list.
        bool pending=false;
        auto inputDone=[&] { std::lock_guard<std::mutex> lock(mutex); in->consumed=gpu.value; in->state=0; w->lastWorker=gpu.value; };
        if(!skipRepeat && g->begin()) {
            g->blit(in->texture.Get(),g->frames[next].Get(),frame.flipped!=0);
            bool compare=inspectCadence && havePrevious;
            if(compare) g->same(g->frames[next].Get(),g->frames[current].Get());
            // The caller's copy into this input precedes everything on its queue.
            gpu.queue->Wait(inputFence.Get(),in->copied);
            bool flowPossible=p->needsMotion() || ((w->config.requested&ELGA_FG) && w->config.generator==GeneratorDLSS);
            if(compare || flowPossible) {
                uint64_t value=gpu.execute();
                copied=value && gpu.wait(value);
                if(copied && compare) equal=g->equal();
            } else copied=pending=true;
        }
        // A pending blit still reads the input; it is released with the main list.
        if(!pending) inputDone();
        if(!copied) {
            discardQueued(w);
            std::lock_guard<std::mutex> lock(mutex);
            if(w->config.requested&ELGA_SR) pause(w,ELGA_SR,ReasonDevice);
            if(w->config.requested&ELGA_FG) pause(w,ELGA_FG,ReasonDevice);
            status.delay=0; notify(); continue;
        }
        if(skipRepeat) { timeline.observe(frame.timestamp,frame.arrival); continue; }
        bool discontinuity=timeline.discontinuity(frame.timestamp,cadence.nominal,manualCadence?fixedCadence.period:0);
        bool cadenceChanged=inspectCadence && cadence.observe(frame.timestamp,havePrevious&&equal);
        if(discontinuity || cadenceChanged) {
            timeline.reset(); fgSeeded=false; havePrevious=false;
            fixedCadence.reset(cadence.nominal,gamePeriod);
            // Pending frames have the old temporal spacing; leased frames remain valid.
            discardQueued(w);
        }
        int64_t sourcePeriod=manualCadence?fixedCadence.period:cadence.period();
        timeline.observe(frame.timestamp,frame.arrival);
        bool sr=false,fg=false;
        { std::lock_guard<std::mutex> lock(mutex);
          sr=status.srState==VideoActive;
          if((w->config.requested&ELGA_FG) && status.fgState!=VideoUnavailable && status.fgState!=VideoPaused) {
              fg=elga::displayCanDouble(w->config.refreshHz,sourcePeriod) && sourcePeriod*2<=2500000;
              status.fgState=fg?VideoActive:VideoNotNeeded; status.fgReason=fg?ReasonNone:ReasonDisplay;
          }
          status.sourceHz=double(elga::second)/sourcePeriod; status.delay=fg?sourcePeriod*2:0;
        }
        // Once a repeat pattern is locked, consume duplicates without advancing
        // generation. Static scenes hold the last output and do not invent motion.
        if(fg && havePrevious && equal) continue;
        if(manualCadence) {
            if(!fixedCadence.accept(frame.timestamp)) {
                // Not processed after all: finish the pending blit so the list
                // is closed and the input released.
                if(pending) { uint64_t value=gpu.execute(); if(value) gpu.wait(value); inputDone(); }
                continue;
            }
            frame.timestamp=fixedCadence.timestamp();
        }
        if(havePrevious && !equal && frame.timestamp-previousTime>sourcePeriod*3/2) {
            // A whole game frame was lost. Prime generation again without
            // flushing valid scheduled output or changing the audio delay.
            fgSeeded=false;
        }
        int64_t delay=fg?sourcePeriod*2:0;
        // Motion vectors from this frame back to the previous one.
        bool generationMotion=fg && w->config.generator==GeneratorDLSS, upscaleMotion=sr && p->needsMotion();
        bool motion=generationMotion || upscaleMotion;
        bool validMotion=havePrevious;
        if(motion && validMotion && !p->flow(next,gpu.value,false)) {
            // Optical flow failed: stop the features that depend on it.
            if(generationMotion) discardQueued(w);
            std::lock_guard<std::mutex> lock(mutex);
            if(generationMotion) { pause(w,ELGA_FG,ReasonSDK); status.delay=0; fg=false; delay=0; }
            if(upscaleMotion) { pause(w,ELGA_SR,ReasonSDK); sr=false; }
            motion=false;
        }
        bool recorded=pending || g->begin();
        if(recorded && motion) g->refineMotion(g->frames[next].Get(),g->frames[current].Get(),!validMotion);
        bool upscaled=false;
        if(recorded && sr) {
            upscaled=p->upscale(gpu.list.Get(),g->frames[next].Get(),g->motion.Get(),!validMotion,g->real.Get());
            if(!upscaled) { std::lock_guard<std::mutex> lock(mutex); pause(w,ELGA_SR,ReasonSDK); }
        }
        if(recorded && !upscaled) g->blit(g->frames[next].Get(),g->real.Get(),false);
        bool generated=false;
        // A generated frame goes straight into an output slot, taken when the
        // generator is ready to write (VFG first spends a CPU wait and a CUDA
        // run). After a reset, or without a free slot, the generator writes into
        // the scratch texture instead; it keeps this frame as the previous one.
        Output* generatedOut=nullptr;
        if(recorded && fg) {
            generated=p->generate(gpu.list.Get(),g->real.Get(),g->fgMotion.Get(),!fgSeeded,[&]()->ID3D12Resource* {
                if(fgSeeded && !generatedOut) generatedOut=acquire(w);
                return generatedOut?generatedOut->texture.Get():g->generated.Get();
            });
            if(!generated) {
                if(generatedOut) { std::lock_guard<std::mutex> lock(mutex); generatedOut->state=0; generatedOut=nullptr; }
                discardQueued(w);
                std::lock_guard<std::mutex> lock(mutex);
                pause(w,ELGA_FG,ReasonSDK); status.delay=0; fg=false; delay=0;
            }
        }
        Output* realOut=recorded ? acquire(w) : nullptr;
        if(realOut) g->copy(realOut->texture.Get(),g->real.Get());
        uint64_t value=recorded ? gpu.execute() : 0;
        bool done=value && gpu.wait(value);
        if(pending) inputDone();
        { std::lock_guard<std::mutex> lock(mutex); w->lastWorker=gpu.value; }
        if(!done) {
            { std::lock_guard<std::mutex> lock(mutex);
              for(auto* o:{generatedOut,realOut}) if(o) o->state=0; }
            discardQueued(w);
            std::lock_guard<std::mutex> lock(mutex);
            if(w->config.requested&ELGA_SR) pause(w,ELGA_SR,ReasonDevice);
            if(w->config.requested&ELGA_FG) pause(w,ELGA_FG,ReasonDevice);
            status.delay=0; notify(); continue;
        }
        if(generatedOut && realOut && dump.due()) {
            dump.write(gpu,realOut->texture.Get(),L"real"); dump.write(gpu,generatedOut->texture.Get(),L"generated");
            dump.write(gpu,g->fgMotion.Get(),L"motion",true); ++dump.written;
        }
        int64_t middle=fgSeeded?(previousTime+frame.timestamp)/2:frame.timestamp;
        if(generatedOut) publish(w,generatedOut,frame,timeline.due(middle,delay),true);
        if(realOut) publish(w,realOut,frame,fg?timeline.due(frame.timestamp,delay):videoNow(),false);
        fgSeeded=fg && generated;
        current=next; havePrevious=true; previousTime=frame.timestamp;
        int64_t elapsed=videoNow()-started;
        { std::lock_guard<std::mutex> lock(mutex);
          status.processingMs=double(elapsed)/10000;
          if(elapsed>sourcePeriod) { ++late; ++status.missed; ++w->misses.late; } else late=0;
          if(videoDiagnostics() && started-lastReport>=2*elga::second) {
              lastReport=started;
              videoLog("Video worker: %.2f ms; missed: %llu no input slot, %llu no output slot, %llu superseded, %llu over the source period\n",
                  status.processingMs,(unsigned long long)w->misses.input,(unsigned long long)w->misses.output,
                  (unsigned long long)w->misses.superseded,(unsigned long long)w->misses.late);
          }
          if(late>=30) {
              if(sr) pause(w,ELGA_SR,ReasonLate);
              else if(fg) pause(w,ELGA_FG,ReasonLate);
              if(status.fgState!=VideoActive) {
                  status.delay=0;
                  ++status.history;
                  for(auto& o:w->out) if(o.state==1) o.state=0;
              }
              late=0;
          }
        }
    }
    gpu.idle(); g.reset(); p.reset(); w.reset(); providerCache.reset();
    CoUninitialize();
}
bool nvidiaDevice(ID3D12Device* device) {
    ComPtr<IDXGIFactory4> factory; ComPtr<IDXGIAdapter> adapter; DXGI_ADAPTER_DESC desc{};
    return SUCCEEDED(CreateDXGIFactory2(0,IID_PPV_ARGS(&factory))) &&
        SUCCEEDED(factory->EnumAdapterByLuid(device->GetAdapterLuid(),IID_PPV_ARGS(&adapter))) &&
        SUCCEEDED(adapter->GetDesc(&desc)) && desc.VendorId==0x10de;
}
void __cdecl query(ID3D12Device* device,VideoCaps* caps) {
    if(!caps) return; *caps={0,ReasonRuntime,ReasonRuntime,0};
    if(!device) return;
    if(!nvidiaDevice(device)) {
        ComPtr<IDXGIFactory4> factory; ComPtr<IDXGIAdapter> adapter;
        // Only a known adapter that is not NVIDIA is reported as the wrong GPU.
        if(SUCCEEDED(CreateDXGIFactory2(0,IID_PPV_ARGS(&factory))) && SUCCEEDED(factory->EnumAdapterByLuid(device->GetAdapterLuid(),IID_PPV_ARGS(&adapter))))
            caps->srReason=caps->fgReason=ReasonAdapter;
        return;
    }
    // Actual feature creation/capability probing runs on the worker. Do not
    // initialize SDKs or block the UI just to open the Settings menu.
    *caps={ELGA_SR|ELGA_FG,ReasonNone,ReasonNone,0};
}
void* __cdecl create(ID3D12Device* device,void* window,uint32_t message) {
    if(!device) return nullptr;
    try { auto s=std::make_unique<Session>(); s->window=static_cast<HWND>(window); s->message=message;
          if(!s->gpu.init(device) || FAILED(device->CreateFence(0,D3D12_FENCE_FLAG_NONE,IID_PPV_ARGS(&s->inputFence))) ||
             FAILED(device->CreateFence(0,D3D12_FENCE_FLAG_NONE,IID_PPV_ARGS(&s->releaseFence)))) return nullptr;
          s->thread=std::thread([p=s.get()] { try {p->run();} catch(...) { std::lock_guard<std::mutex> lock(p->mutex); p->work.reset(); p->idleStatus.srState=p->idleStatus.fgState=VideoPaused; p->idleStatus.srReason=p->idleStatus.fgReason=ReasonDevice; p->idleStatus.delay=0; p->notify(); } }); return s.release(); }
    catch(...) { return nullptr; }
}
void __cdecl configure(void* ptr,const VideoConfig* config) {
    if(!ptr||!config) return; auto& s=*static_cast<Session*>(ptr);
    { std::lock_guard<std::mutex> lock(s.mutex);
      if(config->retry!=s.desired.retry) s.paused=0;
      s.desired=*config; s.changed=true; s.work.reset(); s.idleStatus={};
      s.idleStatus.srState=(config->requested&ELGA_SR)?VideoStarting:VideoOff;
      s.idleStatus.fgState=(config->requested&ELGA_FG)?VideoStarting:VideoOff; }
    s.wake.notify_one();
}
uint32_t __cdecl submit(void* ptr,ID3D12CommandQueue* queue,ID3D12Resource* source,const VideoFrame* frame) {
    if(!ptr||!queue||!source||!frame) return 0; auto& s=*static_cast<Session*>(ptr);
    std::unique_lock<std::mutex> lock(s.mutex,std::try_to_lock);
    if(!lock || s.changed || !s.work || frame->generation!=s.work->config.generation) return 0;
    D3D12_RESOURCE_DESC d=source->GetDesc();
    if(d.Dimension!=D3D12_RESOURCE_DIMENSION_TEXTURE2D || d.Width!=s.work->config.width || d.Height!=s.work->config.height || d.Format!=DXGI_FORMAT_B8G8R8A8_UNORM) return 0;
    // An input is reusable once the worker's GPU reads of it have completed.
    uint64_t completed=s.gpu.fence->GetCompletedValue();
    for(auto& i:s.work->in) if(i.state==0 && completed>=i.consumed && completed!=UINT64_MAX) {
        if(FAILED(i.allocator->Reset()) || FAILED(i.list->Reset(i.allocator.Get(),nullptr))) break;
        D3D12_RESOURCE_BARRIER b[2]{};
        for(auto& x:b) { x.Type=D3D12_RESOURCE_BARRIER_TYPE_TRANSITION; x.Transition.Subresource=D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES; }
        b[0].Transition={source,D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_SOURCE};
        b[1].Transition={i.texture.Get(),D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES,D3D12_RESOURCE_STATE_COMMON,D3D12_RESOURCE_STATE_COPY_DEST};
        i.list->ResourceBarrier(2,b);
        i.list->CopyResource(i.texture.Get(),source);
        for(auto& x:b) std::swap(x.Transition.StateBefore,x.Transition.StateAfter);
        i.list->ResourceBarrier(2,b);
        if(FAILED(i.list->Close())) break;
        ID3D12CommandList* lists[]={i.list.Get()}; queue->ExecuteCommandLists(1,lists);
        if(FAILED(queue->Signal(s.inputFence.Get(),++s.inputValue))) break;
        i.copied=s.inputValue; s.work->lastInput=s.inputValue;
        i.frame=*frame; i.state=1; ++s.work->status.submitted; s.wake.notify_one(); return 1;
    }
    ++s.work->status.missed; ++s.work->misses.input; return 0;
}
uint32_t __cdecl poll(void* ptr,int64_t now,VideoOutput* output,VideoStatus* status) {
    if(!ptr||!output||!status) return 0; auto& s=*static_cast<Session*>(ptr);
    std::unique_lock<std::mutex> lock(s.mutex,std::try_to_lock); if(!lock) return 0;
    *status=s.work?s.work->status:s.idleStatus; status->nextDeadline=0;
    if(s.changed || !s.work || s.leaseToken) return 0;
    // Queued outputs are complete: the worker waits for its GPU work first.
    Output* chosen=nullptr;
    for(auto& o:s.work->out) if(o.state==1 && o.frame.deadline<=s.work->presentedDeadline) o.state=0;
    for(auto& o:s.work->out) if(o.state==1) {
        if(o.frame.deadline<=now) {
            // Keep the most recent due output.
            if(!chosen || o.frame.deadline>chosen->frame.deadline) chosen=&o;
        }
        else if(!status->nextDeadline || o.frame.deadline<status->nextDeadline) status->nextDeadline=o.frame.deadline;
    }
    for(auto& o:s.work->out) if(chosen && o.state==1 && &o!=chosen && o.frame.deadline<=chosen->frame.deadline) {
        o.state=0; ++s.work->status.missed; ++s.work->misses.superseded;
    }
    if(!chosen) return 0;
    s.work->presentedDeadline=chosen->frame.deadline;
    chosen->state=2; *output=chosen->frame; s.leaseWork=s.work; s.leaseToken=output->token; return 1;
}
void __cdecl release(void* ptr,ID3D12CommandQueue* queue,uint64_t token) {
    if(!ptr||!token) return; auto& s=*static_cast<Session*>(ptr);
    std::lock_guard<std::mutex> lock(s.mutex);
    if(token!=s.leaseToken || !s.leaseWork) return;
    for(auto& o:s.leaseWork->out) if(o.frame.token==token && o.state==2) {
        // Without a queue the caller has no outstanding GPU reads.
        if(queue && SUCCEEDED(queue->Signal(s.releaseFence.Get(),s.releaseValue+1))) {
            o.released=++s.releaseValue; s.leaseWork->lastRelease=s.releaseValue;
        }
        o.state=0; break;
    }
    s.leaseToken=0; s.leaseWork.reset();
}
void __cdecl destroy(void* ptr) {
    if(!ptr) return; auto* s=static_cast<Session*>(ptr);
    { std::lock_guard<std::mutex> lock(s->mutex); s->stop=true; }
    s->wake.notify_one(); if(s->thread.joinable()) s->thread.join();
    release(s,nullptr,s->leaseToken);
    { std::lock_guard<std::mutex> lock(s->mutex); s->work.reset(); }
    // Resources still used by queued caller work are released once it completes.
    for(int64_t limit=videoNow()+2*elga::second;;) {
        s->sweep();
        { std::lock_guard<std::mutex> lock(s->graveMutex); if(s->graveyard.empty()) break; }
        if(videoNow()>limit) {
            // A hung queue: leaking is safer than freeing memory the GPU may write.
            std::lock_guard<std::mutex> lock(s->graveMutex); s->graveyard.clear(); break;
        }
        Sleep(1);
    }
    delete s;
}
}
extern "C" __declspec(dllexport) uint32_t __cdecl elga_video_get_api(uint32_t version,uint32_t size,VideoAPI* api) {
    if(version!=ELGA_VIDEO_ABI || size!=sizeof(VideoAPI) || !api) return 0;
    *api={ELGA_VIDEO_ABI,sizeof(VideoAPI),query,create,configure,submit,poll,release,destroy}; return 1;
}
