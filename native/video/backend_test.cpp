#define NOMINMAX
#include "test_d3d12.h"
#include "timing.h"
#include <cstdio>
#include <cstdlib>
#include <vector>
#define REQUIRE(x) do { if(!(x)) { std::fprintf(stderr,"line %d: %s (error %lu)\n",__LINE__,#x,GetLastError()); std::exit(1); } } while(0)
static int64_t now() { LARGE_INTEGER q{},f{}; QueryPerformanceCounter(&q); QueryPerformanceFrequency(&f); return q.QuadPart/f.QuadPart*10000000+q.QuadPart%f.QuadPart*10000000/f.QuadPart; }
static void preciseUntil(int64_t target) {
    static HANDLE timer=CreateWaitableTimerExW(nullptr,nullptr,2,TIMER_ALL_ACCESS);
    REQUIRE(timer); int64_t remaining=target-now(); if(remaining<=0) return;
    LARGE_INTEGER due{}; due.QuadPart=-remaining;
    REQUIRE(SetWaitableTimer(timer,&due,0,nullptr,nullptr,FALSE)); WaitForSingleObject(timer,1000);
}
static void preciseSleep(int ms) { preciseUntil(now()+int64_t(ms)*10000); }
int main(int argc,char** argv) {
    REQUIRE(argc==2);
    HMODULE module=LoadLibraryExA(argv[1],nullptr,LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR|LOAD_LIBRARY_SEARCH_SYSTEM32); REQUIRE(module);
    auto get=reinterpret_cast<GetVideoAPI>(GetProcAddress(module,"elga_video_get_api")); REQUIRE(get);
    VideoAPI api{}; REQUIRE(!get(4,sizeof(api),&api)); REQUIRE(!get(1,sizeof(api),&api)); REQUIRE(!get(ELGA_VIDEO_ABI,sizeof(api)-1,&api)); REQUIRE(get(ELGA_VIDEO_ABI,sizeof(api),&api));
    TestGpu gpu; gpu.init();
    auto* queue=gpu.queue.Get();
    void* session=api.create(gpu.device.Get(),nullptr,0); REQUIRE(session);
    auto inputTexture=gpu.texture(64,36,DXGI_FORMAT_B8G8R8A8_UNORM); auto* input=inputTexture.Get();
    std::vector<uint32_t> pixels(64*36,0xff884422);
    auto setPixels=[&] { gpu.upload(input,pixels.data()); };
    uint64_t sequence=1;
    static_assert(sizeof(VideoAPI)==64 && sizeof(VideoConfig)==56 && sizeof(VideoFrame)==32 && sizeof(VideoOutput)==48 && sizeof(VideoStatus)==80,"x64 ABI changed");
    for(uint32_t requested=1;requested<=3;++requested) {
        VideoConfig config{64,36,128,72,requested,requested,60,1,144}; api.configure(session,&config);
        VideoStatus status{}; VideoOutput output{};
        // configure() is asynchronous. Wait for this generation's history
        // before starting the 60 Hz clock, so cold shader compilation does
        // not consume the frame delivery window.
        const int64_t timeout=now()+5*elga::second;
        while(!status.history) {
            REQUIRE(now()<timeout);
            REQUIRE(!api.poll(session,now(),&output,&status));
            if(!status.history) Sleep(1);
        }
        const int64_t base=now();
        unsigned originals=0,generated=0; bool staleRejected=false, pixelsChecked=false;
        for(int n=0;n<110;++n) {
            pixels[0]=0xff000000|unsigned(n); setPixels();
            VideoFrame frame{sequence++,n*166667LL,now(),requested,0};
            VideoFrame stale=frame; stale.generation=999;
            REQUIRE(api.submit(session,queue,input,&stale)==0); staleRejected=true;
            api.submit(session,queue,input,&frame);
            for(int k=0;k<4;++k) {
                if(api.poll(session,now(),&output,&status)) {
                    REQUIRE(output.generation==requested); REQUIRE(output.deadline<=now()); REQUIRE(output.texture);
                    D3D12_RESOURCE_DESC actual=output.texture->GetDesc();
                    REQUIRE(actual.Width==((requested&ELGA_SR)?128u:64u) && actual.Format==DXGI_FORMAT_R8G8B8A8_UNORM);
                    if(!pixelsChecked) {
                        auto read=gpu.read(output.texture);
                        auto* pixel=read.data()+4; // unchanged second pixel
                        if(requested&ELGA_SR) { REQUIRE(pixel[0]>=63 && pixel[0]<=64); REQUIRE(pixel[1]>=127 && pixel[1]<=128); REQUIRE(pixel[2]>=191 && pixel[2]<=192); }
                        else { REQUIRE(pixel[0]==0x88 && pixel[1]==0x44 && pixel[2]==0x22); }
                        REQUIRE(pixel[3]==255); pixelsChecked=true;
                    }
                    if(output.generated) ++generated; else ++originals;
                    // Hold the lease across one reset to verify the old pool's lifetime.
                    if(n==109) api.configure(session,&config);
                    api.release(session,queue,output.token);
                }
                preciseUntil(base+(int64_t(n)*4+k+1)*166667/4);
            }
        }
        std::printf("combination %u: %u original, %u generated, %.2f ms processing\n",requested,originals,generated,status.processingMs);
        REQUIRE(staleRejected && pixelsChecked); REQUIRE(originals>80); REQUIRE(!(requested&ELGA_FG)||generated>80);
    }
    // Failure of super resolution must not disable independently enabled frame generation.
    SetEnvironmentVariableW(L"ELGA_TEST_FAIL_SR",L"1");
    VideoConfig config{64,36,128,72,3,9,60,1,144}; api.configure(session,&config);
    VideoStatus status{}; VideoOutput output{};
    for(int n=0;n<90;++n) {
        pixels[0]=0xff000000|unsigned(n); setPixels();
        VideoFrame frame{sequence++,n*166667LL,now(),9,0}; api.submit(session,queue,input,&frame);
        if(api.poll(session,now(),&output,&status)) api.release(session,queue,output.token);
        preciseSleep(17);
    }
    REQUIRE(status.srState==VideoPaused); REQUIRE(status.fgState==VideoActive);
    SetEnvironmentVariableW(L"ELGA_TEST_FAIL_SR",nullptr);
    SetEnvironmentVariableW(L"ELGA_TEST_FAIL_FG",L"1");
    config.generation=10; ++config.retry; api.configure(session,&config);
    for(int n=0;n<30;++n) {
        pixels[0]=0xff000000|unsigned(n); setPixels();
        VideoFrame frame{sequence++,n*166667LL,now(),10,0}; api.submit(session,queue,input,&frame);
        if(api.poll(session,now(),&output,&status)) api.release(session,queue,output.token);
        preciseSleep(17);
    }
    REQUIRE(status.fgState==VideoPaused && status.srState==VideoActive && status.delay==0);
    SetEnvironmentVariableW(L"ELGA_TEST_FAIL_FG",nullptr);
    // End-to-end GPU comparison: a 30 FPS source carried by 60 Hz HDMI can
    // interpolate on a 60 Hz display after acquiring the repeating cadence.
    config={64,36,64,36,2,11,60,1,60}; api.configure(session,&config);
    unsigned interpolated=0; int64_t duplicateBase=now();
    for(int n=0;n<160;++n) {
        // Last pixel also exercises the partial compute-shader group at an edge.
        pixels.back()=0xff000000|unsigned(n/2); setPixels();
        VideoFrame frame{sequence++,n*166667LL,now(),11,0}; api.submit(session,queue,input,&frame);
        for(int k=0;k<4;++k) {
            if(api.poll(session,now(),&output,&status)) { interpolated+=output.generated; api.release(session,queue,output.token); }
            preciseUntil(duplicateBase+(int64_t(n)*4+k+1)*166667/4);
        }
    }
    REQUIRE(status.sourceHz>29 && status.sourceHz<31 && status.fgState==VideoActive);
    REQUIRE(status.delay>660000 && status.delay<670000); REQUIRE(interpolated>10);
    // Force 30 FPS even when every captured frame differs (capture noise/HUD).
    // This must start immediately on a 60 Hz display, without cadence acquisition.
    config={64,36,64,36,2,13,60,1,60,30,0}; api.configure(session,&config);
    unsigned forcedOriginals=0, forcedGenerated=0; int64_t forcedBase=now();
    for(int n=0;n<90;++n) {
        pixels[0]=0xff000000|unsigned(n); setPixels();
        VideoFrame frame{sequence++,n*166667LL,now(),13,0}; api.submit(session,queue,input,&frame);
        for(int k=0;k<4;++k) {
            if(api.poll(session,now(),&output,&status)) {
                REQUIRE(output.generation==13);
                if(output.generated) ++forcedGenerated; else ++forcedOriginals;
                api.release(session,queue,output.token);
            }
            preciseUntil(forcedBase+(int64_t(n)*4+k+1)*166667/4);
        }
    }
    REQUIRE(status.sourceHz>29 && status.sourceHz<31 && status.fgState==VideoActive);
    REQUIRE(status.delay>660000 && status.delay<670000);
    REQUIRE(forcedOriginals>30 && forcedOriginals<=45 && forcedGenerated>30 && forcedGenerated<=44);
    // Lost HDMI callbacks must preserve manual sampling phase, output spacing,
    // and audio history. Frame 3 replaces missing frame 2; a whole game-frame
    // gap before frame 8 primes generation but keeps the existing playback clock.
    config={64,36,64,36,2,14,60,1,60,30,0}; api.configure(session,&config);
    int64_t gapBase=now()+elga::second;
    const int64_t tick=elga::second/60;
    uint64_t produced=0;
    for(int n : {0,1,3,4,5,8}) {
        VideoFrame frame{sequence++,n*tick,gapBase+n*tick,14,0};
        int64_t deadline=now()+2*elga::second;
        while(!api.submit(session,queue,input,&frame)) { REQUIRE(now()<deadline); Sleep(1); }
        if(n==1 || n==5) { Sleep(5); continue; }
        produced += (n==0 || n==8)?1:2;
        do { REQUIRE(!api.poll(session,1,&output,&status)); REQUIRE(now()<deadline); Sleep(1); } while(status.produced<produced);
        REQUIRE(status.history==1 && status.delay==4*tick);
    }
    for(int slot : {0,1,2,3,4,8}) {
        REQUIRE(api.poll(session,gapBase+(slot+4)*tick,&output,&status));
        REQUIRE(output.deadline==gapBase+(slot+4)*tick);
        REQUIRE(output.generated==uint32_t(slot==1 || slot==3));
        api.release(session,queue,output.token);
    }
    // Failed optical flow pauses the features that need motion vectors.
    SetEnvironmentVariableW(L"ELGA_TEST_FAIL_FLOW",L"1");
    config={64,36,64,36,2,12,60,1,144}; api.configure(session,&config);
    for(int n=0;n<30;++n) {
        pixels[0]=0xff000000|unsigned(n); setPixels();
        VideoFrame frame{sequence++,n*166667LL,now(),12,0}; api.submit(session,queue,input,&frame);
        if(api.poll(session,now(),&output,&status)) { REQUIRE(!output.generated); api.release(session,queue,output.token); }
        preciseSleep(17);
    }
    REQUIRE(status.fgState==VideoPaused && status.fgReason==ReasonSDK && status.delay==0);
    // A generator that takes only frames (VFG) skips optical flow, so its failure
    // does not stop generation. The synthetic provider also finishes and begins
    // the list again inside generate(), as VFG does.
    config={64,36,64,36,2,16,60,1,144,0,1,GeneratorVFG,1}; api.configure(session,&config);
    unsigned flowFree=0; int64_t flowFreeBase=now();
    for(int n=0;n<40;++n) {
        pixels[0]=0xff000000|unsigned(n); setPixels();
        VideoFrame frame{sequence++,n*166667LL,now(),16,0}; api.submit(session,queue,input,&frame);
        for(int k=0;k<4;++k) {
            if(api.poll(session,now(),&output,&status)) { flowFree+=output.generated; api.release(session,queue,output.token); }
            preciseUntil(flowFreeBase+(int64_t(n)*4+k+1)*166667/4);
        }
    }
    REQUIRE(status.fgState==VideoActive && status.delay>0 && flowFree>25);
    SetEnvironmentVariableW(L"ELGA_TEST_FAIL_FLOW",nullptr);
    // Pausing only super resolution for sustained misses must retain the generation audio delay.
    SetEnvironmentVariableW(L"ELGA_TEST_SLOW_SR",L"1");
    config={64,36,128,72,3,20,60,1,144,0,2}; api.configure(session,&config);
    bool observedPause=false;
    for(int n=0;n<100 && !observedPause;++n) {
        pixels[0]=0xff000000|unsigned(n); setPixels();
        VideoFrame frame{sequence++,n*166667LL,now(),20,0}; api.submit(session,queue,input,&frame);
        for(int k=0;k<5;++k) {
            if(api.poll(session,now(),&output,&status)) api.release(session,queue,output.token);
            if(status.srState==VideoPaused) {
                REQUIRE(status.srReason==ReasonLate && status.fgState==VideoActive && status.delay>330000);
                observedPause=true; break;
            }
            preciseSleep(10);
        }
    }
    REQUIRE(observedPause); SetEnvironmentVariableW(L"ELGA_TEST_SLOW_SR",nullptr);
    // Resizing cannot silently retry a paused effect. The other feature keeps working.
    ++config.generation; config.outputWidth=192; api.configure(session,&config);
    for(int n=0;n<20;++n) {
        pixels[0]=0xff000000|unsigned(n); setPixels();
        VideoFrame frame{sequence++,n*166667LL,now(),config.generation,0}; api.submit(session,queue,input,&frame);
        if(api.poll(session,now(),&output,&status)) api.release(session,queue,output.token);
        preciseSleep(17);
    }
    REQUIRE(status.srState==VideoPaused && status.srReason==ReasonLate && status.fgState==VideoActive);

    // Block old setup, disable everything, then complete that old setup. No old
    // state/resources may be published after configure() returns for the reset.
    wchar_t enteredName[128]{}, releaseName[128]{};
    swprintf_s(enteredName,L"Local\\ElgaTestEntered%lu",GetCurrentProcessId());
    swprintf_s(releaseName,L"Local\\ElgaTestRelease%lu",GetCurrentProcessId());
    HANDLE entered=CreateEventW(nullptr,TRUE,FALSE,enteredName), release=CreateEventW(nullptr,TRUE,FALSE,releaseName);
    REQUIRE(entered && release);
    SetEnvironmentVariableW(L"ELGA_TEST_START_ENTERED",enteredName); SetEnvironmentVariableW(L"ELGA_TEST_START_RELEASE",releaseName);
    config={64,36,128,72,1,22,60,1,144,0,1}; api.configure(session,&config);
    REQUIRE(WaitForSingleObject(entered,5000)==WAIT_OBJECT_0);
    config.requested=0; ++config.generation; api.configure(session,&config);
    REQUIRE(SetEvent(release));
    for(int n=0;n<100;++n) {
        REQUIRE(api.poll(session,now(),&output,&status)==0);
        REQUIRE(status.srState==VideoOff && status.fgState==VideoOff && status.delay==0);
        Sleep(2);
    }
    CloseHandle(entered); CloseHandle(release);
    SetEnvironmentVariableW(L"ELGA_TEST_START_ENTERED",nullptr); SetEnvironmentVariableW(L"ELGA_TEST_START_RELEASE",nullptr);

    // A timestamp restart invalidates future outputs even before they become due.
    config={64,36,64,36,2,30,60,1,144,30,2}; api.configure(session,&config);
    for(int n=0;n<3;++n) {
        VideoFrame frame{sequence++,n*166667LL,now(),30,0};
        int64_t timeout=now()+2*10000000LL;
        while(!api.submit(session,queue,input,&frame)) { REQUIRE(now()<timeout); Sleep(1); }
        Sleep(5);
    }
    int64_t timeout=now()+2*10000000LL;
    do { REQUIRE(!api.poll(session,1,&output,&status)); REQUIRE(now()<timeout); Sleep(1); } while(status.produced<3);
    uint64_t previousHistory=status.history;
    VideoFrame restarted{sequence++,0,now(),30,0}; REQUIRE(api.submit(session,queue,input,&restarted));
    do { REQUIRE(!api.poll(session,1,&output,&status)); REQUIRE(now()<timeout); Sleep(1); } while(status.history==previousHistory || status.produced<4);
    REQUIRE(api.poll(session,now()+10000000,&output,&status));
    REQUIRE(output.sequence==restarted.sequence && !output.generated); api.release(session,queue,output.token);
    config.requested=0; ++config.generation; api.configure(session,&config);
    Sleep(100); REQUIRE(api.poll(session,now(),&output,&status)==0); REQUIRE(status.delay==0);
    api.destroy(session); FreeLibrary(module);
    gpu.check();
    std::puts("Synthetic D3D12 backend tests passed (no NVIDIA inference tested)");
}
