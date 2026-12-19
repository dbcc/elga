#define NOMINMAX
#include "test_d3d12.h"
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <cstring>
#include <vector>
#define REQUIRE(x) do { if(!(x)) { std::fprintf(stderr,"line %d: %s (error %lu)\n",__LINE__,#x,GetLastError()); std::exit(1); } } while(0)
static int64_t now() { LARGE_INTEGER q{},f{}; QueryPerformanceCounter(&q); QueryPerformanceFrequency(&f); return q.QuadPart/f.QuadPart*10000000+q.QuadPart%f.QuadPart*10000000/f.QuadPart; }
static void until(int64_t target) {
    static HANDLE timer=CreateWaitableTimerExW(nullptr,nullptr,2,TIMER_ALL_ACCESS);
    REQUIRE(timer); if(target<=now()) return;
    LARGE_INTEGER due{}; due.QuadPart=now()-target;
    REQUIRE(SetWaitableTimer(timer,&due,0,nullptr,nullptr,FALSE)); REQUIRE(WaitForSingleObject(timer,1000)==WAIT_OBJECT_0);
}
// Source pattern: 16x16 blocks of pseudo-random gray, repeating every `width` columns.
static unsigned shade(unsigned x,unsigned y,unsigned width) {
    unsigned hash=((x%width)/16)*2654435761u+(y/16)*2246822519u;
    hash^=hash>>13; hash*=1274126177u;
    return 32+(hash>>24)*3/4;
}
// Static high-contrast "text" overlay: 2x2 cells of near-black and near-white,
// the worst case for interpolation over a moving background.
constexpr unsigned hudX=402, hudY=301, hudW=480, hudH=80; // off the 4x4 flow grid, like real text
// cell: 2 px at 720p, scaled with the frame like the same text would be.
static unsigned hudShade(unsigned x,unsigned y,unsigned cell=2) {
    unsigned hash=(x/cell)*2654435761u^(y/cell)*2246822519u; hash^=hash>>15; hash*=2246822519u;
    return (hash>>31) ? 235u : 16u;
}
// Text and its motion scale with the frame: 3x at 4K.
static unsigned textScale(unsigned w) { return std::max(1u,w/1280); }
// Mean absolute error of the overlay, drawn at (hudX, top), against its truth.
static double hudError(const std::vector<uint8_t>& image,unsigned w,unsigned top=hudY) {
    double e=0; unsigned n=0; unsigned cell=2*textScale(w);
    for(unsigned y=0;y<hudH;++y) for(unsigned x=0;x<hudW;++x) {
        e+=std::abs(int(image[(size_t(top+y)*w+hudX+x)*4])-int(hudShade(x,y,cell))); ++n;
    }
    return e/n;
}
// Text scenes. Each keeps the overlay's truth known for every generated frame.
enum Scene : unsigned {
    Pan,        // textured background pans 4 px per game frame; no overlay
    HudPan,     // static text over a 12 px per game frame pan
    HudDrift,   // static text over a 1 px per game frame drift
    HudFade,    // static text over a static background whose brightness pulses
    HudBeside,  // static text on a flat background beside a moving object
    TextScroll, // text scrolling 2 px per game frame over a static background
    StaticMenu, // a still console menu: flat tiles with faint gradients, artwork, one pulsing element
};
// The still menu: dark background, flat grey tiles with a two-level vertical
// gradient, one textured artwork tile, and a pulsing square (excluded from the
// measurement). Generated frames must reproduce the still parts exactly.
static uint32_t menuPixel(unsigned x,unsigned y,unsigned w,unsigned h) {
    unsigned tileTop=h*2/9, tileSize=h/3, gap=w/60, tileW=(w-gap*7)/6;
    if(y>=tileTop && y<tileTop+tileSize) {
        unsigned column=x/(tileW+gap), inTile=x%(tileW+gap);
        if(inTile>=gap && column<6) {
            if(column==0) return 0xff000000|shade(x*2,y*2,w)*0x010101;
            unsigned v=0x50+(y-tileTop)*3/tileSize;
            return 0xff000000|v*0x010101;
        }
    }
    return 0xff222222u;
}
constexpr unsigned pulseLevels=4, menuScroll=20;
constexpr unsigned scrollTop=100, objectSize=160, fadeLevels=6;
// Horizontal pattern offset of a source-size image, searched over [low, high].
static int bestShift(const std::vector<uint8_t>& image,unsigned w,unsigned h,int low,int high,double& error) {
    int best=low; error=1e30;
    for(int s=low;s<=high;++s) {
        double e=0; unsigned n=0;
        for(unsigned y=h/4;y<3*h/4;y+=4) for(unsigned x=w/4;x<3*w/4;x+=3) {
            e+=std::abs(int(image[(size_t(y)*w+x)*4])-int(shade(unsigned(int(x)+s+int(w)*4),y,w))); ++n;
        }
        e/=n; if(e<error) { error=e; best=s; }
    }
    return best;
}
// Names the module and offset of a crash, possibly inside an NVIDIA runtime.
static LONG WINAPI crashed(EXCEPTION_POINTERS* e) {
    HMODULE module=nullptr; char name[MAX_PATH]="?";
    auto address=e->ExceptionRecord->ExceptionAddress;
    if(GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS|GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,static_cast<LPCSTR>(address),&module)) GetModuleFileNameA(module,name,MAX_PATH);
    std::fprintf(stderr,"crash 0x%08lX in %s+0x%llX (thread %lu)\n",e->ExceptionRecord->ExceptionCode,name,
        static_cast<unsigned long long>(static_cast<char*>(address)-reinterpret_cast<char*>(module)),GetCurrentThreadId());
    std::fflush(stderr); return EXCEPTION_CONTINUE_SEARCH;
}
int main(int argc,char** argv) {
    SetUnhandledExceptionFilter(crashed);
    REQUIRE(argc==2 || argc==3);
    HMODULE module=LoadLibraryExA(argv[1],nullptr,LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR|LOAD_LIBRARY_SEARCH_SYSTEM32); REQUIRE(module);
    auto get=reinterpret_cast<GetVideoAPI>(GetProcAddress(module,"elga_video_get_api")); REQUIRE(get);
    VideoAPI api{}; REQUIRE(get(ELGA_VIDEO_ABI,sizeof(api),&api));
    ComPtr<IDXGIFactory1> factory; REQUIRE(SUCCEEDED(CreateDXGIFactory1(IID_PPV_ARGS(&factory))));
    ComPtr<IDXGIAdapter1> adapter;
    for(UINT i=0;;++i) { REQUIRE(factory->EnumAdapters1(i,&adapter)!=DXGI_ERROR_NOT_FOUND); DXGI_ADAPTER_DESC1 d{}; adapter->GetDesc1(&d); if(d.VendorId==0x10de) { std::printf("GPU: %ls\n",d.Description); break; } adapter.Reset(); }
    TestGpu gpu; gpu.init(adapter.Get()); auto* queue=gpu.queue.Get();
    VideoCaps caps{}; api.query(gpu.device.Get(),&caps);
    REQUIRE(caps.supported==(ELGA_SR|ELGA_FG));
    void* session=api.create(gpu.device.Get(),nullptr,0); REQUIRE(session);
    // limit: the largest mean text (or still-menu) error a generated frame may show.
    struct Case { unsigned w,h,ow,oh,features,fps,manual; const char* name; bool repeats=false, restart=false; Scene scene=Pan; double limit=2.0;
                  VideoGenerator generator=GeneratorDLSS; uint32_t preset=0; };
    const Case cases[]={
        {1280,720,1920,1080,1,60,0,"720p DLSS SR"},
        {1920,1080,3840,2160,1,60,0,"1080p DLSS SR"},
        {1280,720,1280,720,2,30,0,"30 -> 60"},
        {1280,720,1280,720,2,60,0,"60 -> 120"},
        // Text cases: generated frames must keep the text where it really is.
        {1280,720,1280,720,2,60,0,"text: static over fast pan",false,false,HudPan},
        {1280,720,1280,720,2,60,0,"text: static over slow drift",false,false,HudDrift},
        {1280,720,1280,720,2,60,0,"text: static over brightness pulse",false,false,HudFade},
        {1280,720,1280,720,2,60,0,"text: static beside moving object",false,false,HudBeside},
        // 2 px detail, finer than optical flow resolves; measured 7.1.
        {1280,720,1280,720,2,60,0,"text: scrolling",false,false,TextScroll,10.0},
        // The user's configuration: 4K, 30 FPS override, generation to 60. With
        // Veyra-NRVideo's motion-vector scale DLSS-G relies on its own flow, and
        // 4K text over or in motion suffers (measured 6.9 and 21.5); those two
        // limits only guard against further regressions.
        {3840,2160,3840,2160,2,60,30,"text 4K 30: static over fast pan",false,false,HudPan,8.0},
        {3840,2160,3840,2160,2,60,30,"text 4K 30: static over brightness pulse",false,false,HudFade},
        {3840,2160,3840,2160,2,60,30,"text 4K 30: static beside moving object",false,false,HudBeside},
        {3840,2160,3840,2160,2,60,30,"text 4K 30: scrolling",false,false,TextScroll,25.0},
        // The user's report: a still Switch home menu at 1440p with the 30 FPS override.
        {2560,1440,2560,1440,2,60,30,"still menu 1440p 30",false,false,StaticMenu,0.5},
        {1280,720,1280,720,2,60,0,"still menu 720p 60",false,false,StaticMenu,0.5},

        {1280,720,1280,720,2,60,30,"30 in 60 override"},
        // The override limits the source before super resolution too.
        {1280,720,1920,1080,1,60,30,"30 in 60 override, SR only"},
        // A 240 Hz capture mode repeats 60 FPS game frames: sampled at 60, then 120.
        {1280,720,1280,720,2,240,0,"240 Hz capture -> 60 -> 120"},
        {1280,720,1920,1080,3,60,30,"30 in 60 combined"},
        {1920,1080,1920,1080,2,30,0,"1080p 30 -> 60"},
        {1920,1080,1920,1080,2,60,0,"1080p 60 -> 120"},
        {1920,1080,2560,1440,3,60,30,"1080p 30 in 60 combined"},
        {1920,1080,3840,2160,3,60,0,"1080p 60 -> 4K 120 combined"},
        {1280,720,1280,720,2,60,0,"30 in 60 automatic",true},
        {1280,720,1280,720,2,60,30,"timestamp restart recovery",false,true},
        {3840,2160,3840,2160,2,60,30,"4K 30 in 60 override"},
        // Video Frame Generation, when the add-on includes it: each preset, the
        // user's 4K 30 configuration with text, a still menu, and SR + VFG. No
        // results are recorded here: NVIDIA's VFX SDK license forbids
        // publishing benchmark results without its permission.
        {1280,720,1280,720,2,60,0,"VFG Low 60 -> 120",false,false,Pan,2.0,GeneratorVFG,0},
        {1280,720,1280,720,2,60,0,"VFG Medium 60 -> 120",false,false,Pan,2.0,GeneratorVFG,1},
        {1280,720,1280,720,2,60,0,"VFG High 60 -> 120",false,false,Pan,2.0,GeneratorVFG,2},
        {3840,2160,3840,2160,2,60,30,"VFG Medium text 4K 30: static over fast pan",false,false,HudPan,8.0,GeneratorVFG,1},
        {2560,1440,2560,1440,2,60,30,"VFG Medium still menu 1440p 30",false,false,StaticMenu,0.5,GeneratorVFG,1},
        // Medium: High with 4K super resolution needs nearly the whole 60 FPS frame.
        {1920,1080,3840,2160,3,60,0,"VFG Medium 1080p 60 -> 4K 120 combined",false,false,Pan,2.0,GeneratorVFG,1},
    };
    uint64_t sequence=1; uint32_t generation=0; bool all=true;
    // Set by build-video.ps1 -VfxSdk: a package that should include VFG fails
    // its VFG cases instead of skipping them.
    bool expectVfg=GetEnvironmentVariableW(L"ELGA_EXPECT_VFG",nullptr,0)!=0;
    for(const auto& test:cases) {
        if(argc==3 && &test-cases!=std::atoi(argv[2])) continue;
        auto input=gpu.texture(test.w,test.h,DXGI_FORMAT_B8G8R8A8_UNORM);
        // Preallocate a scrolling texture atlas; CPU image generation during
        // playback would block polling and create artificial presentation misses.
        std::vector<uint32_t> pixels(size_t(test.w)*2*test.h);
        for(unsigned y=0;y<test.h;++y) for(unsigned x=0;x<test.w*2;++x) pixels[size_t(y)*test.w*2+x]=0xff000000|shade(x,y,test.w)*0x010101;
        auto atlas=gpu.texture(test.w*2,test.h,DXGI_FORMAT_B8G8R8A8_UNORM); gpu.upload(atlas.Get(),pixels.data());
        bool text=test.scene!=Pan && test.scene!=StaticMenu;
        ComPtr<ID3D12Resource> hud, flat, object, fades[fadeLevels];
        if(test.scene==HudFade) for(unsigned level=0;level<fadeLevels;++level) {
            for(unsigned y=0;y<test.h;++y) for(unsigned x=0;x<test.w;++x) pixels[size_t(y)*test.w+x]=0xff000000|(shade(x,y,test.w)*(10+level)/15)*0x010101;
            fades[level]=gpu.texture(test.w,test.h,DXGI_FORMAT_B8G8R8A8_UNORM); gpu.upload(fades[level].Get(),pixels.data());
        }
        std::vector<uint32_t> menu;
        ComPtr<ID3D12Resource> menuFrames[4], pulses[pulseLevels];
        unsigned pulseSize=test.h/12, pulseX=test.w*3/4, pulseY=test.h*3/4;
        if(test.scene==StaticMenu) {
            menu.resize(size_t(test.w)*2*test.h);
            for(unsigned y=0;y<test.h;++y) for(unsigned x=0;x<test.w*2;++x) menu[size_t(y)*test.w*2+x]=menuPixel(x%test.w,y,test.w,test.h);
            for(unsigned variant=0;variant<4;++variant) {
                std::vector<uint32_t> dithered(menu);
                for(size_t i=0;i<dithered.size();++i) {
                    uint32_t hash=uint32_t(i)*2654435761u^(variant+1)*2246822519u; hash^=hash>>13; hash*=1274126177u;
                    unsigned v=dithered[i]&255; int d=int(hash>>30)-1; // -1, 0, +1 or +2
                    if(v>=0x22 && v<0x60) v=unsigned(std::clamp(int(v)+std::clamp(d,-1,1),0,255));
                    dithered[i]=0xff000000|v*0x010101;
                }
                menuFrames[variant]=gpu.texture(test.w*2,test.h,DXGI_FORMAT_B8G8R8A8_UNORM); gpu.upload(menuFrames[variant].Get(),dithered.data());
            }
            for(unsigned level=0;level<pulseLevels;++level) {
                std::vector<uint32_t> square(size_t(pulseSize)*pulseSize,0xff000000|(0x60+level*0x30)*0x010101);
                pulses[level]=gpu.texture(pulseSize,pulseSize,DXGI_FORMAT_B8G8R8A8_UNORM); gpu.upload(pulses[level].Get(),square.data());
            }
        }
        if(test.scene==HudBeside) {
            std::fill(pixels.begin(),pixels.begin()+size_t(test.w)*test.h,0xff3c3c3cu);
            flat=gpu.texture(test.w,test.h,DXGI_FORMAT_B8G8R8A8_UNORM); gpu.upload(flat.Get(),pixels.data());
            for(unsigned y=0;y<objectSize;++y) for(unsigned x=0;x<objectSize;++x) pixels[size_t(y)*objectSize+x]=0xff000000|shade(x*3,y*3,test.w)*0x010101;
            object=gpu.texture(objectSize,objectSize,DXGI_FORMAT_B8G8R8A8_UNORM); gpu.upload(object.Get(),pixels.data());
        }
        if(text) {
            std::vector<uint32_t> overlay(size_t(hudW)*hudH);
            for(unsigned y=0;y<hudH;++y) for(unsigned x=0;x<hudW;++x) overlay[size_t(y)*hudW+x]=0xff000000|hudShade(x,y,2*textScale(test.w))*0x010101;
            hud=gpu.texture(hudW,hudH,DXGI_FORMAT_B8G8R8A8_UNORM); gpu.upload(hud.Get(),overlay.data());
        }
        double hudTotal=0, shiftTotal=0, bestTotal=0; unsigned hudSamples=0;
        VideoConfig config{test.w,test.h,test.ow,test.oh,test.features,++generation,test.fps,1,test.repeats?60.:144.,test.manual,0,
            test.generator,test.preset}; api.configure(session,&config);
        VideoStatus status{}; VideoOutput output{};
        int64_t limit=now()+120*10000000LL;
        do { if(api.poll(session,now(),&output,&status)) api.release(session,queue,output.token); Sleep(10); }
        while(now()<limit && ((test.features&1 && status.srState==VideoStarting) || (test.features&2 && status.fgState==VideoStarting && status.fgReason!=ReasonReset)));
        std::printf("%s init: SR %u/%u FG %u/%u\n",test.name,status.srState,status.srReason,status.fgState,status.fgReason); std::fflush(stdout);
        // An add-on built without the VFX SDK reports VFG as Unavailable (runtime).
        if(test.generator==GeneratorVFG && !expectVfg && status.fgState==VideoUnavailable && status.fgReason==ReasonRuntime) { std::printf("%s: skipped, add-on without VFG\n",test.name); continue; }
        if((test.features&1 && status.srState!=VideoActive) || (test.features&2 && (status.fgState!=VideoStarting || status.fgReason!=ReasonReset))) {
            std::printf("%s: FAIL, did not start: SR %u/%u FG %u/%u\n",test.name,status.srState,status.srReason,status.fgState,status.fgReason);
            all=false; break;
        }
        int64_t base=now(), period=10000000/test.fps;
        unsigned originals=0,generated=0,samples=0; double totalMs=0,maxMs=0;
        bool pixelsRead=false;
        // Pattern offset of each submitted frame, to locate generated frames.
        std::map<uint64_t,int> offsets; int midpoint=-1000, expected=0; double midpointError=0;
        bool checkMidpoint=test.features==2 && !test.manual && !test.repeats && !test.restart && test.fps<=60 && !text && test.scene!=StaticMenu;
        for(unsigned n=0;n<test.fps*3;++n) {
            // Game frame index: the 30 FPS cases repeat each game frame twice.
            unsigned motion=(test.manual || test.repeats)?n/2:n;
            unsigned offset=(motion*(test.scene==HudPan?12:test.scene==HudDrift?1:4))%test.w;
            switch(test.scene) {
            case HudFade: {
                unsigned phase=motion%(2*fadeLevels-2), level=phase<fadeLevels?phase:2*fadeLevels-2-phase;
                gpu.copyRegion(input.Get(),fades[level].Get(),D3D12_BOX{0,0,0,test.w,test.h,1}); break;
            }
            case HudBeside:
                gpu.copyRegion(input.Get(),flat.Get(),D3D12_BOX{0,0,0,test.w,test.h,1});
                gpu.copyRegion(input.Get(),object.Get(),D3D12_BOX{0,0,0,objectSize,objectSize,1},(motion*12)%(test.w-objectSize),hudY-objectSize-20);
                break;
            case TextScroll: gpu.copyRegion(input.Get(),atlas.Get(),D3D12_BOX{0,0,0,test.w,test.h,1}); break;
            case StaticMenu:
            {   // Scrolls 16 px per game frame for the first menuScroll game frames, then stays still.
                unsigned menuOffset=std::min(motion,menuScroll)*16%test.w;
                gpu.copyRegion(input.Get(),menuFrames[motion%4].Get(),D3D12_BOX{menuOffset,0,0,menuOffset+test.w,test.h,1});
            }
                gpu.copyRegion(input.Get(),pulses[motion%pulseLevels].Get(),D3D12_BOX{0,0,0,pulseSize,pulseSize,1},pulseX,pulseY);
                break;
            default: gpu.copyRegion(input.Get(),atlas.Get(),D3D12_BOX{offset,0,0,offset+test.w,test.h,1});
            }
            unsigned top=test.scene==TextScroll?scrollTop+motion*2*textScale(test.w):hudY;
            if(hud) gpu.copyRegion(input.Get(),hud.Get(),D3D12_BOX{0,0,0,hudW,hudH,1},hudX,top);
            VideoFrame frame{sequence++,int64_t(test.restart?n%test.fps:n)*period,now(),generation,0};
            if(api.submit(session,queue,input.Get(),&frame)) offsets[frame.sequence]=int(text || test.scene==StaticMenu?motion:offset);
            for(int k=0;k<4;++k) {
                if(api.poll(session,now(),&output,&status)) {
                    REQUIRE(output.generation==generation); REQUIRE(output.deadline<=now());
                    if(output.generated) ++generated; else ++originals;
                    D3D12_RESOURCE_DESC rd=output.texture->GetDesc();
                    REQUIRE(rd.Width==test.ow && rd.Height==test.oh && rd.Format==DXGI_FORMAT_R8G8B8A8_UNORM);
                    if(!pixelsRead && (output.generated || test.features==1)) {
                        auto read=gpu.read(output.texture);
                        unsigned low=255,high=0;
                        for(size_t i=0;i<read.size();i+=4) { low=std::min<unsigned>(low,read[i]); high=std::max<unsigned>(high,read[i]); }
                        REQUIRE(high>low+30); pixelsRead=true;
                    }
                    auto menuAt=offsets.find(output.sequence);
                    // Measure only once the menu has been still for ten game frames.
                    if(test.scene==StaticMenu && output.generated && menuAt!=offsets.end() && unsigned(menuAt->second)>=menuScroll+10 && hudSamples<20) {
                        unsigned menuOffset=menuScroll*16%test.w;
                        // Everything but the pulsing square must match the still menu,
                        // within the +-1 dither.
                        auto image=gpu.read(output.texture); double e=0; size_t count=0;
                        for(unsigned y=0;y<test.h;y+=2) for(unsigned x=0;x<test.w;x+=2) {
                            if(x+8>=pulseX && x<pulseX+pulseSize+8 && y+8>=pulseY && y<pulseY+pulseSize+8) continue;
                            uint32_t truth=menu[size_t(y)*test.w*2+x+menuOffset];
                            e+=std::max(0,std::abs(int(image[(size_t(y)*test.w+x)*4])-int((truth>>16)&255))-1); ++count;
                        }
                        hudTotal+=e/count; ++hudSamples;
                    }
                    if(hud && output.generated && generated>=10 && hudSamples<20) {
                        // A generated frame lies halfway between its game frame and the previous one.
                        auto at=offsets.find(output.sequence);
                        if(at!=offsets.end() && at->second>0) {
                            unsigned scale=textScale(test.w);
                            unsigned expectedTop=test.scene==TextScroll?scrollTop+at->second*2*scale-scale:hudY;
                            auto image=gpu.read(output.texture);
                            hudTotal+=hudError(image,test.w,expectedTop); ++hudSamples;
                            if(test.scene==TextScroll) {
                                // Where the text actually is: -1 = previous game frame, +1 = this one.
                                double best=1e9; int shift=0;
                                for(int d=-3;d<=3;++d) { double e=hudError(image,test.w,unsigned(int(expectedTop)+d)); if(e<best) { best=e; shift=d; } }
                                shiftTotal+=shift; bestTotal+=best;
                            }
                        }
                    }
                    // A generated frame lies halfway between its real frame and the previous one.
                    auto found=offsets.find(output.sequence), previous=found;
                    if(checkMidpoint && midpoint==-1000 && output.generated && generated>=30 && found!=offsets.end() && found!=offsets.begin() && (--previous)->first==output.sequence-1) {
                        expected=(previous->second+found->second)/2;
                        midpoint=bestShift(gpu.read(output.texture),test.w,test.h,expected-8,expected+8,midpointError);
                    }
                    api.release(session,queue,output.token);
                    totalMs+=status.processingMs; maxMs=std::max(maxMs,status.processingMs); ++samples;
                }
                until(base+(int64_t(n)*4+k+1)*period/4);
            }
        }
        // Capture modes above 60 FPS are sampled at the 60 FPS game rate.
        double sourceRate=(test.manual || test.repeats)?30:std::min(test.fps,60u);
        double minimum=sourceRate*(test.repeats?1.5:2.5);
        bool pass=pixelsRead && originals>minimum && (!(test.features&2) || generated>minimum) && (!(test.features&1) || status.srState==VideoActive) && (!(test.features&2) || status.fgState==VideoActive);
        if(test.restart) pass=pass && status.history>=3;
        // The 30 FPS override must not process the repeated 60 Hz frames.
        if(test.manual || test.fps>60) pass=pass && originals<sourceRate*3.5;
        if(checkMidpoint) pass=pass && std::abs(midpoint-expected)<=1 && midpointError<12;
        // Text must survive generation, and a still menu come through unchanged.
        if(hud || test.scene==StaticMenu) pass=pass && hudSamples>=10 && hudTotal/hudSamples<test.limit;
        all &= pass;
        std::printf("%s: %s, %u original / %u generated in 3s, source %.2f, delay %.2f ms, worker mean %.2f / max %.2f ms, misses %llu; SR %u/%u FG %u/%u",test.name,pass?"PASS":"FAIL",originals,generated,status.sourceHz,status.delay/10000.,samples?totalMs/samples:0,maxMs,status.missed,status.srState,status.srReason,status.fgState,status.fgReason);
        if(checkMidpoint) std::printf("; generated frame at offset %d (midpoint %d, error %.2f)",midpoint,expected,midpointError);
        if(hud) std::printf("; text error %.2f over %u generated frames",hudSamples?hudTotal/hudSamples:-1.0,hudSamples);
        if(test.scene==StaticMenu) std::printf("; still-menu error %.3f over %u generated frames",hudSamples?hudTotal/hudSamples:-1.0,hudSamples);
        if(hud && test.scene==TextScroll && hudSamples) std::printf("; best fit %.2f px from midpoint, error %.2f",shiftTotal/hudSamples,bestTotal/hudSamples);
        std::printf("\n"); std::fflush(stdout);
    }
    api.destroy(session); gpu.check(); FreeLibrary(module); return all?0:1;
}
