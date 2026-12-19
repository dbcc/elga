package main

import "core:fmt"
import "core:mem"
import "core:os"
import win32 "core:sys/windows"
import "core:thread"
import "core:sync"
import "core:time"
import d3d11 "vendor:directx/d3d11"
import d3d12 "vendor:directx/d3d12"
import d3dc "vendor:directx/d3d_compiler"
import dxgi "vendor:directx/dxgi"

SWAP_CHAIN_BUFFER_COUNT :: 2
MAX_CAPTURE_MODES :: 1024
CAPTURE_AUTO_WIDTH  :: 3840
CAPTURE_AUTO_HEIGHT :: 2160
RENDER_FORMAT :: dxgi.FORMAT.R8G8B8A8_UNORM

// Capture writes one slot while the renderer reads the newest one; the third
// lets capture continue while the GPU still finishes reading an older frame.
VIDEO_SLOT_COUNT :: 3
// Shader-visible descriptors: one per video slot, the enhanced frame, then
// ImGui's font and user textures.
SRV_HEAP_SIZE :: 64
SRV_ENHANCED :: VIDEO_SLOT_COUNT
SRV_IMGUI_FIRST :: SRV_ENHANCED + 1
RETIRED_CAPACITY :: 16

// The user's capture selection plus the size of the GPU resources built for it.
// A zero requested size means Auto (highest resolution).
Capture_Config :: struct {
	capture_format:   Capture_Format,
	format_auto:      bool,
	requested_width:  u32,
	requested_height: u32,
	resource_width:   u32,
	resource_height:  u32,
}

// One BGRA frame shared between the D3D11 capture device and the D3D12 renderer.
// The capture thread writes a slot only while no reader holds it and the GPU has
// finished every read of it (render fence >= read). Guarded by video_lock,
// except that the capture thread alone touches a slot it is writing.
Video_Slot :: struct {
	texture_11:  ^d3d11.ITexture2D,
	output_view: ^d3d11.IVideoProcessorOutputView,
	texture:     ^d3d12.IResource,
	// Capture fence value that completes this frame; 0 before the first write.
	written:     u64,
	// Render fence value after the last GPU read of this slot.
	read:        u64,
	pinned, writing: bool,
	flipped:     u32,
	// video_sequence value assigned when this frame was published.
	sequence:    u64,
	timestamp, arrival: i64,
}

Retired_Object :: struct {
	object: ^win32.IUnknown,
	fence:  u64,
}

Renderer :: struct {
	enhancements: Video_Enhancements,
	ready:          bool,
	hwnd:           win32.HWND,
	width:          u32,
	height:         u32,
	pending_width:  u32,
	pending_height: u32,
	drawing:        bool,
	suspend_requested: bool,
	redraw_retry_pending: bool,
	health: Capture_Health,
	reconnect_thread: ^thread.Thread,
	reconnect_done: u32,
	reconnect_error: bool,
	edid: EDID_Channel,
	// Render device. One direct queue presents and runs the video and UI passes.
	device:         ^d3d12.IDevice,
	queue:          ^d3d12.ICommandQueue,
	allocators:     [SWAP_CHAIN_BUFFER_COUNT]^d3d12.ICommandAllocator,
	command_list:   ^d3d12.IGraphicsCommandList,
	frame_fence:    ^d3d12.IFence,
	frame_fence_value: u64,
	// Render fence value that retires each back buffer's command allocator.
	frame_values:   [SWAP_CHAIN_BUFFER_COUNT]u64,
	fence_event:    win32.HANDLE,
	swap_chain:     ^dxgi.ISwapChain3,
	back_buffers:   [SWAP_CHAIN_BUFFER_COUNT]^d3d12.IResource,
	rtv_heap:       ^d3d12.IDescriptorHeap,
	rtv_size:       u32,
	srv_heap:       ^d3d12.IDescriptorHeap,
	srv_size:       u32,
	srv_used:       [SRV_HEAP_SIZE]bool,
	root_signature: ^d3d12.IRootSignature,
	native_pipeline:  ^d3d12.IPipelineState,
	flipped_pipeline: ^d3d12.IPipelineState,
	retired:        [RETIRED_CAPACITY]Retired_Object,
	allow_tearing:  bool,
	// Capture device. Media Foundation requires D3D11; frames reach the
	// renderer through shared slot textures and the shared capture fence.
	capture_device_11:  ^d3d11.IDevice,
	capture_context_11: ^d3d11.IDeviceContext,
	capture_context_4:  ^ID3D11DeviceContext4,
	capture_fence_11:   ^ID3D11Fence,
	capture_fence:      ^d3d12.IFence,
	// Last value signaled on the capture fence. Capture thread only.
	capture_fence_value: u64,
	capture_texture: ^d3d11.ITexture2D,
	video_slots:    [VIDEO_SLOT_COUNT]Video_Slot,
	video_lock:     sync.Mutex,
	video_latest:   int,
	video_device:   ^d3d11.IVideoDevice,
	video_context:  ^d3d11.IVideoContext,
	video_context_1: ^ID3D11VideoContext1,
	video_enumerator: ^d3d11.IVideoProcessorEnumerator,
	video_processor: ^d3d11.IVideoProcessor,
	video_input_view: ^d3d11.IVideoProcessorInputView,
	viewport:       d3d12.VIEWPORT,
	letterboxed:    bool,
	video_top_inset: u32,
	video_sequence: u64,
	// Display frame-rate limit in frames per second, 0 when off. Written by the
	// window thread; the capture thread drops frames off its grid before upload.
	frame_limit_fps: u32,
	frame_limiter:   Frame_Limiter, // capture thread only
	capture_running: bool,
	capture_ready:   u32,
	capture_refresh: u32,
	capture_thread:  ^thread.Thread,
	capture_event:   win32.HANDLE,
	capture_generation: u32,
	capture_suspended: bool,
	suspended_resource_width: u32,
	suspended_resource_height: u32,
	// Negotiated by the capture thread before capture_ready; zero until then.
	mode:            Capture_Mode,
	using config:    Capture_Config,
	capture_formats: Capture_Formats,
	capture_mode_indices: [MAX_CAPTURE_MODES]u16,
	capture_mode_count: u32,
	source_modes:    [MAX_CAPTURE_MODES]Capture_Mode,
	source_mode_count: u32,
	startup_auto_resolved: bool,
	// The last configuration that delivered frames, restored when a newly
	// selected mode fails to negotiate.
	last_working:       Capture_Config,
	last_working_valid: bool,
	display_fps:        f64,
	fps_window_start:   time.Time,
	fps_window_frames:  u32,
	last_presented_seq: u64,
	last_video_present: time.Time,
	// Set when either device is removed or reset, or when GPU resources could
	// not be restored. The UI tick then rebuilds every GPU object.
	device_lost:        bool,
	device_lost_reason: win32.HRESULT,
	device_retry_at:    time.Time,
	device_retry_count: u32,
	device_recoveries:  u32,
}

renderer_request_redraw :: proc(r: ^Renderer) {
	if r == nil || r.hwnd == nil do return
	// Posted frame messages outrank hardware input and can monopolize the UI
	// thread under capture load. Invalidations coalesce and yield to input,
	// including inside Windows' modal move/resize loop.
	win32.InvalidateRect(r.hwnd, nil, false)
}

// Called only on the window thread. Retry without keeping WM_PAINT permanently
// pending or requiring another capture (the last shared frame may be busy).
renderer_retry_redraw :: proc(r: ^Renderer, delay_ms: u32 = win32.USER_TIMER_MINIMUM) {
	if r.hwnd == nil || !r.ready || r.capture_suspended || r.redraw_retry_pending do return
	r.redraw_retry_pending = win32.SetTimer(r.hwnd, REDRAW_RETRY_TIMER, delay_ms, nil) != 0
}

renderer_cancel_redraw_retry :: proc(r: ^Renderer) {
	if !r.redraw_retry_pending do return
	win32.KillTimer(r.hwnd, REDRAW_RETRY_TIMER)
	r.redraw_retry_pending = false
}

renderer_request_ui_redraw :: proc(r: ^Renderer) {
	if r == nil || !r.ready || r.capture_suspended do return
	// Let incoming frames drive the UI, but keep controls usable if HDMI stalls.
	if r.last_video_present != {} && time.since(r.last_video_present) < 100*time.Millisecond do return
	renderer_request_redraw(r)
}

renderer_init :: proc(r: ^Renderer, hwnd: win32.HWND, width, height: u32) -> (success: bool) {
	defer {
		if !success do renderer_destroy(r)
	}
	r.hwnd = hwnd
	r.capture_format = .NV12
	r.format_auto = true
	sync.atomic_store_explicit(&r.edid.status, EDID_Availability.Unavailable, .Relaxed)
	sync.atomic_store_explicit(&r.capture_formats, Capture_Formats{.NV12}, .Relaxed)
	r.fps_window_start = time.now()
	if !renderer_create_device_objects(r, width, height) do return false
	if !video_resources_create(r, r.capture_format, CAPTURE_AUTO_WIDTH, CAPTURE_AUTO_HEIGHT) do return false
	if !capture_start(r) do return false
	r.ready = true
	return true
}

// Creates the D3D12 render device, the D3D11 capture device on the same
// adapter, the shared capture fence, the swap chain and the fixed video
// pipeline, but no capture-sized resources. A failure can leave some objects
// behind; renderer_release_device_objects frees them.
renderer_create_device_objects :: proc(r: ^Renderer, width, height: u32, allow_basic_render := true) -> bool {
	r.width = max(width, 1)
	r.height = max(height, 1)
	r.allow_tearing = false
	// Always a new factory: one created before a driver reset lists stale adapters.
	factory: ^dxgi.IFactory4
	if !check(dxgi.CreateDXGIFactory2({}, dxgi.IFactory4_UUID, cast(^rawptr)&factory), "CreateDXGIFactory2") do return false
	defer com_release(factory)
	factory_5: ^dxgi.IFactory5
	if !failed(factory.QueryInterface(factory, dxgi.IFactory5_UUID, cast(^rawptr)&factory_5)) {
		tearing_supported: win32.BOOL
		if !failed(factory_5.CheckFeatureSupport(factory_5, .PRESENT_ALLOW_TEARING, &tearing_supported, size_of(tearing_supported))) {
			r.allow_tearing = bool(tearing_supported)
		}
		com_release(factory_5)
	}

	// The primary adapter, as D3D11CreateDevice(nil) chose before. Capture and
	// enhancement textures must stay on it.
	adapter: ^dxgi.IAdapter1
	if !check(factory.EnumAdapters1(factory, 0, &adapter), "Render adapter") do return false
	defer com_release(adapter)
	if !allow_basic_render {
		desc: dxgi.ADAPTER_DESC1
		if !failed(adapter.GetDesc1(adapter, &desc)) && desc.VendorId == BASIC_RENDER_VENDOR_ID && desc.DeviceId == BASIC_RENDER_DEVICE_ID {
			fmt.eprintln("Only the Microsoft Basic Render Driver is available; waiting for the GPU driver")
			return false
		}
	}
	if os.get_env("ELGA_D3D12_DEBUG", context.temp_allocator) == "1" {
		debug: ^d3d12.IDebug
		if !failed(d3d12.GetDebugInterface(d3d12.IDebug_UUID, cast(^rawptr)&debug)) {
			debug.EnableDebugLayer(debug)
			com_release(debug)
		}
	}
	if !check(d3d12.CreateDevice(cast(^dxgi.IUnknown)adapter, ._11_0, d3d12.IDevice_UUID, cast(^rawptr)&r.device), "D3D12CreateDevice") do return false
	info_queue: ^d3d12.IInfoQueue
	if !failed(r.device.QueryInterface(r.device, d3d12.IInfoQueue_UUID, cast(^rawptr)&info_queue)) {
		// Swap-chain buffers cannot carry an optimized clear value. Without this
		// filter the per-frame warning fills the queue and hides real errors.
		denied := [1]d3d12.MESSAGE_ID{.CLEARRENDERTARGETVIEW_MISMATCHINGCLEARVALUE}
		filter := d3d12.INFO_QUEUE_FILTER{DenyList = {NumIDs = 1, pIDList = &denied[0]}}
		info_queue.PushStorageFilter(info_queue, &filter)
		com_release(info_queue)
	}
	queue_desc := d3d12.COMMAND_QUEUE_DESC{Type = .DIRECT}
	if !check(r.device.CreateCommandQueue(r.device, &queue_desc, d3d12.ICommandQueue_UUID, cast(^rawptr)&r.queue), "Render command queue") do return false
	for &allocator in r.allocators {
		if !check(r.device.CreateCommandAllocator(r.device, .DIRECT, d3d12.ICommandAllocator_UUID, cast(^rawptr)&allocator), "Command allocator") do return false
	}
	if !check(r.device.CreateCommandList(r.device, 0, .DIRECT, r.allocators[0], nil, d3d12.IGraphicsCommandList_UUID, cast(^rawptr)&r.command_list), "Command list") do return false
	r.command_list.Close(r.command_list)
	if !check(r.device.CreateFence(r.device, 0, {}, d3d12.IFence_UUID, cast(^rawptr)&r.frame_fence), "Render fence") do return false
	r.frame_fence_value = 0
	r.frame_values = {}
	if r.fence_event == nil do r.fence_event = win32.CreateEventW(nil, false, false, nil)
	if r.fence_event == nil do return false

	rtv_desc := d3d12.DESCRIPTOR_HEAP_DESC{Type = .RTV, NumDescriptors = SWAP_CHAIN_BUFFER_COUNT}
	if !check(r.device.CreateDescriptorHeap(r.device, &rtv_desc, d3d12.IDescriptorHeap_UUID, cast(^rawptr)&r.rtv_heap), "RTV heap") do return false
	r.rtv_size = r.device.GetDescriptorHandleIncrementSize(r.device, .RTV)
	srv_desc := d3d12.DESCRIPTOR_HEAP_DESC{Type = .CBV_SRV_UAV, NumDescriptors = SRV_HEAP_SIZE, Flags = {.SHADER_VISIBLE}}
	if !check(r.device.CreateDescriptorHeap(r.device, &srv_desc, d3d12.IDescriptorHeap_UUID, cast(^rawptr)&r.srv_heap), "SRV heap") do return false
	r.srv_size = r.device.GetDescriptorHandleIncrementSize(r.device, .CBV_SRV_UAV)
	r.srv_used = {}

	swap_desc := dxgi.SWAP_CHAIN_DESC1 {
		Width       = r.width,
		Height      = r.height,
		Format      = RENDER_FORMAT,
		SampleDesc  = {Count = 1},
		BufferUsage = {.RENDER_TARGET_OUTPUT},
		BufferCount = SWAP_CHAIN_BUFFER_COUNT,
		Scaling     = .STRETCH,
		SwapEffect  = .FLIP_DISCARD,
		AlphaMode   = .UNSPECIFIED,
		Flags       = renderer_swap_chain_flags(r),
	}
	swap1: ^dxgi.ISwapChain1
	// D3D12 swap chains present through the command queue.
	if !check(factory.CreateSwapChainForHwnd(factory, cast(^dxgi.IUnknown)r.queue, r.hwnd, &swap_desc, nil, nil, &swap1), "CreateSwapChainForHwnd") do return false
	defer com_release(swap1)
	if !check(swap1.QueryInterface(swap1, dxgi.ISwapChain3_UUID, cast(^rawptr)&r.swap_chain), "IDXGISwapChain3") do return false
	factory.MakeWindowAssociation(factory, r.hwnd, {.NO_ALT_ENTER})

	feature_levels := [1]d3d11.FEATURE_LEVEL{._11_0}
	if !check(d3d11.CreateDevice(cast(^dxgi.IAdapter)adapter, .UNKNOWN, nil, {.BGRA_SUPPORT, .VIDEO_SUPPORT}, &feature_levels[0], 1, d3d11.SDK_VERSION, &r.capture_device_11, nil, &r.capture_context_11), "Capture D3D11CreateDevice") do return false
	// Media Foundation and the capture callback share the capture context.
	multithread: ^ID3D10Multithread
	if !check(r.capture_device_11.QueryInterface(r.capture_device_11, ID3D10Multithread_UUID, cast(^rawptr)&multithread), "Capture multithread protection") do return false
	multithread.SetMultithreadProtected(multithread, true)
	com_release(multithread)
	if !check(r.capture_device_11.QueryInterface(r.capture_device_11, d3d11.IVideoDevice_UUID, cast(^rawptr)&r.video_device), "IVideoDevice") do return false
	if !check(r.capture_context_11.QueryInterface(r.capture_context_11, d3d11.IVideoContext_UUID, cast(^rawptr)&r.video_context), "IVideoContext") do return false
	// Optional on older systems; the legacy color-space path remains available.
	r.capture_context_11.QueryInterface(r.capture_context_11, ID3D11VideoContext1_UUID, cast(^rawptr)&r.video_context_1)
	if !capture_fence_create(r) do return false
	r.video_latest = 0
	if !renderer_create_back_buffers(r) do return false
	return video_pipeline_init(r)
}

// The capture context signals this D3D11 fence after each frame; the render
// queue waits for it on the GPU before reading that frame.
capture_fence_create :: proc(r: ^Renderer) -> bool {
	device_5: ^ID3D11Device5
	if !check(r.capture_device_11.QueryInterface(r.capture_device_11, ID3D11Device5_UUID, cast(^rawptr)&device_5), "Capture ID3D11Device5") do return false
	defer com_release(device_5)
	if !check(r.capture_context_11.QueryInterface(r.capture_context_11, ID3D11DeviceContext4_UUID, cast(^rawptr)&r.capture_context_4), "Capture ID3D11DeviceContext4") do return false
	if !check(device_5.CreateFence(device_5, 0, D3D11_FENCE_FLAG_SHARED, ID3D11Fence_UUID, cast(^rawptr)&r.capture_fence_11), "Capture fence") do return false
	handle: win32.HANDLE
	if !check(r.capture_fence_11.CreateSharedHandle(r.capture_fence_11, nil, win32.GENERIC_ALL, nil, &handle), "Capture fence handle") do return false
	defer win32.CloseHandle(handle)
	r.capture_fence_value = 0
	return check(r.device.OpenSharedHandle(r.device, handle, d3d12.IFence_UUID, cast(^rawptr)&r.capture_fence), "Open capture fence")
}

// Releases every object created on either device. Capture must already be
// stopped. The window, the user's capture selection and session history survive.
renderer_release_device_objects :: proc(r: ^Renderer) {
	video_enhancements_release_device(r)
	renderer_wait_idle(r)
	renderer_release_back_buffers(r)
	video_resources_release(r)
	renderer_collect_retired(r, true)
	com_clear(&r.native_pipeline)
	com_clear(&r.flipped_pipeline)
	com_clear(&r.root_signature)
	com_clear(&r.swap_chain)
	com_clear(&r.capture_fence)
	com_clear(&r.capture_fence_11)
	com_clear(&r.capture_context_4)
	com_clear(&r.video_context_1)
	com_clear(&r.video_context)
	com_clear(&r.video_device)
	com_clear(&r.capture_context_11)
	com_clear(&r.capture_device_11)
	com_clear(&r.srv_heap)
	com_clear(&r.rtv_heap)
	com_clear(&r.command_list)
	for &allocator in r.allocators do com_clear(&allocator)
	com_clear(&r.frame_fence)
	com_clear(&r.queue)
	com_clear(&r.device)
	if r.fence_event != nil {
		win32.CloseHandle(r.fence_event)
		r.fence_event = nil
	}
	r.frame_fence_value = 0
	r.frame_values = {}
}

renderer_swap_chain_flags :: proc(r: ^Renderer) -> dxgi.SWAP_CHAIN {
	return {.ALLOW_TEARING} if r.allow_tearing else {}
}

renderer_resize_swap_chain :: proc(r: ^Renderer, width, height: u32) -> win32.HRESULT {
	// ResizeBuffers must preserve ALLOW_TEARING from swap-chain creation.
	return r.swap_chain.ResizeBuffers(r.swap_chain, SWAP_CHAIN_BUFFER_COUNT, width, height, RENDER_FORMAT, renderer_swap_chain_flags(r))
}

renderer_create_back_buffers :: proc(r: ^Renderer) -> bool {
	for &buffer, index in r.back_buffers {
		if !check(r.swap_chain.GetBuffer(r.swap_chain, u32(index), d3d12.IResource_UUID, cast(^rawptr)&buffer), "Swap-chain buffer") {
			renderer_release_back_buffers(r)
			return false
		}
		r.device.CreateRenderTargetView(r.device, buffer, nil, renderer_rtv(r, u32(index)))
	}
	return true
}

renderer_draw :: proc(r: ^Renderer) {
	if !r.ready do return
	if r.drawing {
		renderer_retry_redraw(r)
		return
	}
	r.drawing = true
	defer {
		r.drawing = false
		if r.suspend_requested do renderer_suspend_capture(r)
	}
	if r.pending_width != 0 && r.pending_height != 0 {
		width, height := r.pending_width, r.pending_height
		r.pending_width, r.pending_height = 0, 0
		renderer_resize(r, width, height)
		if !r.suspend_requested && r.width == width && r.height == height do renderer_resume_capture(r)
	}
	if !r.ready || r.capture_suspended || r.width == 0 || r.height == 0 do return
	frame_allocator := mem.arena_allocator(&app.frame_arena)
	context.allocator = frame_allocator
	context.temp_allocator = frame_allocator
	defer mem.arena_free_all(&app.frame_arena)

	if r.back_buffers[0] == nil do return
	renderer_collect_retired(r)
	index := r.swap_chain.GetCurrentBackBufferIndex(r.swap_chain)
	// Never block the window thread on the GPU: retry once this buffer's
	// previous frame has finished.
	if !renderer_fence_done(r, r.frame_values[index]) {
		renderer_retry_redraw(r)
		return
	}
	if !renderer_begin_commands(r, index) do return
	list := r.command_list
	back_buffer := r.back_buffers[index]
	d3d12_transition(list, back_buffer, d3d12.RESOURCE_STATE_PRESENT, {.RENDER_TARGET})
	rtv := renderer_rtv(r, index)
	list.OMSetRenderTargets(list, 1, &rtv, false, nil)
	heaps := [1]^d3d12.IDescriptorHeap{r.srv_heap}
	list.SetDescriptorHeaps(list, 1, &heaps[0])

	video_update_title_bar(r, app.fullscreen, app.ui.title_bar_px if app.ui.ready && app.controls_visible else 0)
	sequence := sync.atomic_load_explicit(&r.video_sequence, .Acquire)
	has_frame := sequence != 0 && r.reconnect_thread == nil && sync.atomic_load_explicit(&r.capture_ready, .Acquire) != 0
	presented_sequence: u64
	slot := -1

	if !has_frame || r.letterboxed {
		clear := [4]f32{0, 0, 0, 1}
		list.ClearRenderTargetView(list, rtv, &clear, 0, nil)
	}
	if has_frame {
		presented_sequence, slot = video_pipeline_draw(r)
		if presented_sequence == 0 {
			// Keep the previous presentation on screen until a frame is ready.
			renderer_abandon_commands(r, slot)
			renderer_retry_redraw(r)
			return
		}
	}

	// Skip all ImGui work while the fullscreen title bar is hidden.
	if app.ui.ready && (app.controls_visible || app.ui.menu_open || screenshot_feedback_visible()) {
		draw_data := imgui_ui_new_frame(&app.ui, r)
		list.OMSetRenderTargets(list, 1, &rtv, false, nil)
		imgui_ui_render(&app.ui, draw_data, list)
	}

	d3d12_transition(list, back_buffer, {.RENDER_TARGET}, d3d12.RESOURCE_STATE_PRESENT)
	if !renderer_submit_commands(r, index, slot) do return
	if !renderer_present(r) do return
	now := time.now()
	enhanced_new := r.enhancements.cached.token != 0 && r.enhancements.cached.token != r.enhancements.presented_token
	if presented_sequence != 0 && (presented_sequence != r.last_presented_seq || enhanced_new) {
		r.last_presented_seq = presented_sequence
		r.last_video_present = now
		r.fps_window_frames += 1
		capture_health_mark_present(r)
		video_enhancements_presented(r)
	}
	elapsed := time.duration_seconds(time.diff(r.fps_window_start, now))
	if elapsed >= 0.5 {
		r.display_fps = f64(r.fps_window_frames) / elapsed
		r.fps_window_frames = 0
		r.fps_window_start = now
	}
}

renderer_begin_commands :: proc(r: ^Renderer, index: u32) -> bool {
	hr := r.allocators[index].Reset(r.allocators[index])
	if !failed(hr) do hr = r.command_list.Reset(r.command_list, r.allocators[index], nil)
	if failed(hr) {
		renderer_mark_device_lost(r, hr)
		return false
	}
	return true
}

// Executes the frame's command list and returns the slot it read, once the
// render fence value covering that read is known.
renderer_submit_commands :: proc(r: ^Renderer, index: u32, slot: int) -> bool {
	list := r.command_list
	hr := list.Close(list)
	if !failed(hr) {
		lists := [1]^d3d12.ICommandList{cast(^d3d12.ICommandList)list}
		r.queue.ExecuteCommandLists(r.queue, 1, &lists[0])
	}
	value := renderer_signal(r)
	if value != 0 do r.frame_values[index] = value
	if slot >= 0 do video_slot_unpin(r, slot, value if value != 0 else max(u64))
	video_enhancements_submitted(r)
	if failed(hr) || value == 0 {
		renderer_mark_device_lost(r, hr if failed(hr) else RENDERER_RESOURCES_FAILED)
		return false
	}
	return true
}

// Discards a recorded frame. Work already queued for its slot (the capture
// wait and an enhancement copy) still finishes before the slot is reused.
renderer_abandon_commands :: proc(r: ^Renderer, slot: int) {
	r.command_list.Close(r.command_list)
	value := renderer_signal(r)
	if slot >= 0 do video_slot_unpin(r, slot, value if value != 0 else max(u64))
	video_enhancements_submitted(r)
}

renderer_present :: proc(r: ^Renderer) -> bool {
	// A zero sync interval alone can still sleep behind a full display queue.
	// Keep the window thread available for dragging when the compositor is busy.
	present_flags := dxgi.PRESENT{.DO_NOT_WAIT}
	if r.allow_tearing do present_flags += {.ALLOW_TEARING}
	hr := r.swap_chain.Present(r.swap_chain, 0, present_flags)
	switch hr {
	case win32.HRESULT(win32.S_OK):
		renderer_cancel_redraw_retry(r)
		return true
	case dxgi.ERROR_WAS_STILL_DRAWING:
		renderer_retry_redraw(r)
	case dxgi.STATUS_OCCLUDED:
		renderer_retry_redraw(r, 100)
	case:
		// The UI tick rebuilds the GPU objects once this draw has unwound.
		if renderer_device_lost_error(hr) do renderer_mark_device_lost(r, hr)
	}
	return false
}

renderer_request_resize :: proc(r: ^Renderer, width, height: u32) {
	if !r.ready || width == 0 || height == 0 do return
	r.suspend_requested = false
	// Size messages can arrive faster than GPU buffers can be recreated. Apply
	// only the latest client size when the next paint gets its turn.
	r.pending_width, r.pending_height = width, height
	renderer_request_redraw(r)
}

renderer_resize :: proc(r: ^Renderer, width, height: u32) {
	if !r.ready || width == 0 || height == 0 || (r.width == width && r.height == height) do return
	renderer_release_back_buffers(r)
	hr := renderer_resize_swap_chain(r, width, height)
	if renderer_device_lost_error(hr) {
		renderer_mark_device_lost(r, hr)
		return
	}
	if !check(hr, "ResizeBuffers") {
		renderer_restore_back_buffers(r)
		return
	}
	r.width = width
	r.height = height
	renderer_restore_back_buffers(r)
}

renderer_restore_back_buffers :: proc(r: ^Renderer) -> bool {
	if !renderer_create_back_buffers(r) {
		fmt.eprintln("Could not recreate swap-chain render targets")
		r.ready = false
		return false
	}
	video_pipeline_bind(r)
	return true
}

// ResizeBuffers needs every back-buffer reference gone and the GPU done with them.
renderer_release_back_buffers :: proc(r: ^Renderer) {
	if r.back_buffers[0] == nil && r.back_buffers[1] == nil do return
	renderer_wait_idle(r)
	for &buffer in r.back_buffers do com_clear(&buffer)
}

renderer_destroy :: proc(r: ^Renderer) {
	if r == nil do return
	video_enhancements_destroy(r)
	renderer_cancel_redraw_retry(r)
	// The reconnect worker owns capture_stop until it finishes.
	if r.reconnect_thread != nil {
		thread.join(r.reconnect_thread)
		thread.destroy(r.reconnect_thread)
		r.reconnect_thread = nil
	}
	capture_stop(r)
	// Development runs with ELGA_D3D12_DEBUG=1 report validation messages here.
	renderer_debug_messages(r)
	renderer_release_device_objects(r)
	r^ = {}
}

video_pipeline_init :: proc(r: ^Renderer) -> bool {
	range := d3d12.DESCRIPTOR_RANGE{RangeType = .SRV, NumDescriptors = 1}
	parameter := d3d12.ROOT_PARAMETER{ParameterType = .DESCRIPTOR_TABLE, ShaderVisibility = .PIXEL}
	parameter.DescriptorTable = {NumDescriptorRanges = 1, pDescriptorRanges = &range}
	sampler := d3d12.STATIC_SAMPLER_DESC{
		Filter = .MIN_MAG_LINEAR_MIP_POINT, AddressU = .CLAMP, AddressV = .CLAMP, AddressW = .CLAMP,
		MaxLOD = 3.402823466e+38, ShaderVisibility = .PIXEL,
	}
	root_desc := d3d12.ROOT_SIGNATURE_DESC{NumParameters = 1, pParameters = &parameter, NumStaticSamplers = 1, pStaticSamplers = &sampler}
	blob, errors: ^d3d12.IBlob
	if !check(d3d12.SerializeRootSignature(&root_desc, ._1_0, &blob, &errors), "Serialize root signature") {
		com_release(errors)
		return false
	}
	defer com_release(blob)
	com_release(errors)
	if !check(r.device.CreateRootSignature(r.device, 0, blob.GetBufferPointer(blob), blob.GetBufferSize(blob), d3d12.IRootSignature_UUID, cast(^rawptr)&r.root_signature), "Root signature") do return false

	vs := compile_shader("VSMain", "vs_5_0")
	if vs == nil do return false
	defer com_release(vs)
	if !video_pipeline_create(r, vs, "PSNativeRGB", &r.native_pipeline) do return false
	if !video_pipeline_create(r, vs, "PSNativeRGBFlipped", &r.flipped_pipeline) do return false
	video_pipeline_bind(r)
	return true
}

video_pipeline_create :: proc(r: ^Renderer, vs: ^d3dc.ID3DBlob, entry: cstring, pipeline: ^^d3d12.IPipelineState) -> bool {
	ps := compile_shader(entry, "ps_5_0")
	if ps == nil do return false
	defer com_release(ps)
	desc := d3d12.GRAPHICS_PIPELINE_STATE_DESC{
		pRootSignature = r.root_signature,
		VS = {vs.GetBufferPointer(vs), vs.GetBufferSize(vs)},
		PS = {ps.GetBufferPointer(ps), ps.GetBufferSize(ps)},
		SampleMask = 0xffffffff,
		RasterizerState = {FillMode = .SOLID, CullMode = .NONE, DepthClipEnable = true},
		PrimitiveTopologyType = .TRIANGLE,
		NumRenderTargets = 1,
		SampleDesc = {Count = 1},
	}
	desc.BlendState.RenderTarget[0].RenderTargetWriteMask = u8(d3d12.COLOR_WRITE_ENABLE_ALL)
	desc.RTVFormats[0] = RENDER_FORMAT
	return check(r.device.CreateGraphicsPipelineState(r.device, &desc, d3d12.IPipelineState_UUID, cast(^rawptr)pipeline), string(entry))
}

// Builds the capture-side textures and the shared BGRA slots the renderer
// reads. RGB24 arrives display-ready from Media Foundation, so it is copied
// straight into a slot and needs no video processor.
video_resources_create :: proc(r: ^Renderer, format: Capture_Format, width, height: u32) -> (success: bool) {
	defer {
		if !success do video_resources_release(r)
	}
	if format != .RGB24 {
		input_desc := d3d11.TEXTURE2D_DESC {
			Width      = width,
			Height     = height,
			MipLevels  = 1,
			ArraySize  = 1,
			Format     = CAPTURE_FORMAT_DXGI[format],
			SampleDesc = {Count = 1},
			Usage      = .DEFAULT,
			// BindFlags=0 is explicitly valid for a video-processor input view.
			BindFlags  = {},
		}
		if !check(r.capture_device_11.CreateTexture2D(r.capture_device_11, &input_desc, nil, &r.capture_texture), "Video input texture") do return false
	}
	output_desc := d3d11.TEXTURE2D_DESC {
		Width = width, Height = height, MipLevels = 1, ArraySize = 1,
		Format = .B8G8R8A8_UNORM, SampleDesc = {Count = 1}, Usage = .DEFAULT,
		BindFlags = {.RENDER_TARGET, .SHADER_RESOURCE}, MiscFlags = {.SHARED, .SHARED_NTHANDLE},
	}
	for &slot, index in r.video_slots {
		if !check(r.capture_device_11.CreateTexture2D(r.capture_device_11, &output_desc, nil, &slot.texture_11), "Video slot texture") do return false
		shared_resource: ^dxgi.IResource1
		if !check(slot.texture_11.QueryInterface(slot.texture_11, dxgi.IResource1_UUID, cast(^rawptr)&shared_resource), "Video slot IDXGIResource1") do return false
		shared_handle: win32.HANDLE
		hr := shared_resource.CreateSharedHandle(shared_resource, nil, {.READ, .WRITE}, nil, &shared_handle)
		com_release(shared_resource)
		if !check(hr, "Video slot shared handle") do return false
		hr = r.device.OpenSharedHandle(r.device, shared_handle, d3d12.IResource_UUID, cast(^rawptr)&slot.texture)
		win32.CloseHandle(shared_handle)
		if !check(hr, "Open video slot") do return false
		renderer_create_texture_srv(r, slot.texture, .B8G8R8A8_UNORM, u32(index))
		slot.written, slot.read = 0, 0
		slot.pinned, slot.writing = false, false
	}
	r.video_latest = 0
	if format != .RGB24 && !video_processor_create(r, width, height) do return false
	r.resource_width = width
	r.resource_height = height
	return true
}

// Capture must be stopped: no slot is being written.
video_resources_release :: proc(r: ^Renderer) {
	video_enhancements_reset(r)
	renderer_wait_idle(r)
	if r.capture_context_11 != nil do r.capture_context_11.Flush(r.capture_context_11)
	com_clear(&r.video_input_view)
	com_clear(&r.video_processor)
	com_clear(&r.video_enumerator)
	for &slot in r.video_slots {
		com_clear(&slot.output_view)
		com_clear(&slot.texture)
		com_clear(&slot.texture_11)
		slot = {}
	}
	r.video_latest = 0
	com_clear(&r.capture_texture)
	r.resource_width = 0
	r.resource_height = 0
	// D3D11 defers object destruction. Flush again after releasing the final
	// references so format switches and minimize promptly return their memory.
	if r.capture_context_11 != nil do r.capture_context_11.Flush(r.capture_context_11)
}

video_processor_create :: proc(r: ^Renderer, width, height: u32) -> bool {
	if r.video_device == nil || r.video_context == nil do return false
	content := d3d11.VIDEO_PROCESSOR_CONTENT_DESC {
		InputFrameFormat = .PROGRESSIVE,
		InputFrameRate = {Numerator = 60, Denominator = 1},
		InputWidth = width, InputHeight = height,
		OutputFrameRate = {Numerator = 60, Denominator = 1},
		OutputWidth = width, OutputHeight = height,
		Usage = .OPTIMAL_SPEED,
	}
	if !check(r.video_device.CreateVideoProcessorEnumerator(r.video_device, &content, &r.video_enumerator), "Video processor enumerator") do return false
	if !check(r.video_device.CreateVideoProcessor(r.video_device, r.video_enumerator, 0, &r.video_processor), "Video processor") do return false
	input_view_desc := d3d11.VIDEO_PROCESSOR_INPUT_VIEW_DESC{ViewDimension = .TEXTURE2D}
	if !check(r.video_device.CreateVideoProcessorInputView(r.video_device, cast(^d3d11.IResource)r.capture_texture, r.video_enumerator, &input_view_desc, &r.video_input_view), "Video processor input view") do return false
	output_view_desc := d3d11.VIDEO_PROCESSOR_OUTPUT_VIEW_DESC{ViewDimension = .TEXTURE2D}
	for &slot in r.video_slots {
		if !check(r.video_device.CreateVideoProcessorOutputView(r.video_device, cast(^d3d11.IResource)slot.texture_11, r.video_enumerator, &output_view_desc, &slot.output_view), "Video processor output view") do return false
	}
	rect := win32.RECT{0, 0, i32(width), i32(height)}
	r.video_context.VideoProcessorSetStreamFrameFormat(r.video_context, r.video_processor, 0, .PROGRESSIVE)
	r.video_context.VideoProcessorSetStreamSourceRect(r.video_context, r.video_processor, 0, true, &rect)
	r.video_context.VideoProcessorSetStreamDestRect(r.video_context, r.video_processor, 0, true, &rect)
	r.video_context.VideoProcessorSetStreamAutoProcessingMode(r.video_context, r.video_processor, 0, false)
	if r.video_context_1 != nil {
		r.video_context_1.VideoProcessorSetOutputColorSpace1(r.video_context_1, r.video_processor, .RGB_FULL_G22_NONE_P709)
	} else {
		output_color := d3d11.VIDEO_PROCESSOR_COLOR_SPACE{}
		r.video_context.VideoProcessorSetOutputColorSpace(r.video_context, r.video_processor, &output_color)
	}
	return true
}

video_processor_set_color :: proc(r: ^Renderer) {
	if r.video_context == nil || r.video_processor == nil do return
	yuv_matrix := r.mode.yuv_matrix
	if yuv_matrix == 0 do yuv_matrix = 2 if r.mode.height <= 576 else 1
	// The 4K X emits video-range YUV sample values in every tested native
	// NV12/P010/YUY2 mode. Its 4K144 NV12 media type incorrectly advertises
	// full range; honoring that flag lifts 28 to 40 and 59 to 67. For I420 and
	// MJPEG compatibility modes, honor the converted output media type because
	// Windows can legitimately emit full-range NV12.
	full_range := !capture_format_is_gpu(r.capture_format) && r.mode.range == .Full
	if r.video_context_1 != nil {
		color_space := dxgi.COLOR_SPACE_TYPE.YCBCR_FULL_G22_LEFT_P709 if full_range else dxgi.COLOR_SPACE_TYPE.YCBCR_STUDIO_G22_LEFT_P709
		switch yuv_matrix {
		case 2:    color_space = .YCBCR_FULL_G22_LEFT_P601 if full_range else .YCBCR_STUDIO_G22_LEFT_P601
		case 4, 5: color_space = .YCBCR_FULL_G22_LEFT_P2020 if full_range else .YCBCR_STUDIO_G22_LEFT_P2020
		}
		r.video_context_1.VideoProcessorSetStreamColorSpace1(r.video_context_1, r.video_processor, 0, color_space)
		return
	}
	raw: u32
	if yuv_matrix != 2 do raw |= 1<<2 // 0=BT.601, 1=BT.709
	nominal := u32(2) if full_range else u32(1)
	raw |= nominal<<4
	input_color := transmute(d3d11.VIDEO_PROCESSOR_COLOR_SPACE)raw
	r.video_context.VideoProcessorSetStreamColorSpace(r.video_context, r.video_processor, 0, &input_color)
}

// Planar I420 and compressed MJPEG are converted/decoded to NV12 by Media
// Foundation before entering the D3D11 video-processor path.
@(rodata)
CAPTURE_FORMAT_DXGI := [Capture_Format]dxgi.FORMAT{
	.NV12  = .NV12,
	.P010  = .P010,
	.YUY2  = .YUY2,
	.I420  = .NV12,
	.RGB24 = .B8G8R8A8_UNORM,
	.MJPEG = .NV12,
}

compile_shader :: proc(entry, target: cstring) -> ^d3dc.ID3DBlob {
	source := string(VIDEO_SHADER)
	code, errors: ^d3dc.ID3DBlob
	hr := d3dc.Compile(raw_data(source), uint(len(source)), nil, nil, nil, entry, target, u32(d3dc.D3DCOMPILE_OPTIMIZATION_LEVEL3), 0, &code, &errors)
	defer com_release(errors)
	if failed(hr) {
		fmt.eprintf("Shader compile failed (%s, 0x%08x)\n", entry, u32(hr))
		if errors != nil do fmt.eprintf("%s\n", cast(cstring)errors.GetBufferPointer(errors))
		com_release(code)
		return nil
	}
	return code
}

// The windowed title bar has its own space. Fullscreen draws controls over
// the picture so hovering or opening a menu keeps both the viewport and
// the enhancement output dimensions stable.
video_update_title_bar :: proc(r: ^Renderer, fullscreen: bool, bar_height: u32) {
	inset := u32(0) if fullscreen else bar_height
	if r.video_top_inset == inset do return
	r.video_top_inset = inset
	video_pipeline_bind(r)
}

video_viewport :: proc(width, height, top_inset: u32) -> d3d12.VIEWPORT {
	top := min(top_inset, height)
	available_height := height-top
	view_width, view_height := f32(width), f32(available_height)
	if u64(width)*9 > u64(available_height)*16 {
		view_width = view_height * 16.0 / 9.0
	} else {
		view_height = view_width * 9.0 / 16.0
	}
	return d3d12.VIEWPORT{
		TopLeftX = (f32(width)-view_width)*0.5,
		TopLeftY = f32(top)+(f32(available_height)-view_height)*0.5,
		Width = view_width,
		Height = view_height,
		MaxDepth = 1,
	}
}

// D3D12 command lists keep no state between frames; this only recomputes the
// video rectangle after a resize or title-bar change.
video_pipeline_bind :: proc(r: ^Renderer) {
	r.viewport = video_viewport(r.width, r.height, r.video_top_inset)
	// Clear every region outside the video, including the reserved title bar.
	r.letterboxed = r.video_top_inset != 0 || u64(r.width)*9 != u64(r.height)*16
}

// Window thread. Pins the newest frame so capture cannot overwrite it before
// the GPU has read it; video_slot_unpin records when that read completes.
video_slot_pin :: proc(r: ^Renderer) -> (index: int, ok: bool) {
	sync.mutex_lock(&r.video_lock)
	defer sync.mutex_unlock(&r.video_lock)
	latest := r.video_latest
	if latest < 0 || latest >= VIDEO_SLOT_COUNT do return
	slot := &r.video_slots[latest]
	if slot.written == 0 || slot.texture == nil || slot.writing do return
	slot.pinned = true
	return latest, true
}

video_slot_unpin :: proc(r: ^Renderer, index: int, read_value: u64) {
	sync.mutex_lock(&r.video_lock)
	defer sync.mutex_unlock(&r.video_lock)
	slot := &r.video_slots[index]
	slot.read = max(slot.read, read_value)
	slot.pinned = false
}

// Records the video pass. Returns the presented sequence (0 when nothing can
// be drawn yet) and the pinned slot, which the caller unpins after submission.
video_pipeline_draw :: proc(r: ^Renderer) -> (sequence: u64, slot: int) {
	slot = -1
	index, pinned := video_slot_pin(r)
	frame: ^Video_Slot
	if pinned {
		slot = index
		frame = &r.video_slots[index]
		// The capture device may still be writing this frame on the GPU.
		if failed(r.queue.Wait(r.queue, r.capture_fence, frame.written)) {
			renderer_mark_device_lost(r, RENDERER_RESOURCES_FAILED)
			return
		}
	}
	list := r.command_list
	video_enhancements_prepare(r, list)
	// The pinned frame's own number: capture may already have published a
	// newer one, which the next draw submits under its own sequence.
	if frame != nil {
		sequence = frame.sequence
		video_enhancements_submit(r, sequence, frame)
	}
	source: ^d3d12.IResource
	srv := u32(0)
	pipeline := r.native_pipeline
	if r.enhancements.cached_texture != nil {
		source, srv = r.enhancements.cached_texture, SRV_ENHANCED
		sequence = r.enhancements.cached.sequence
	} else if frame != nil {
		source, srv = frame.texture, u32(index)
		if frame.flipped != 0 do pipeline = r.flipped_pipeline
	} else {
		return 0, slot
	}
	d3d12_transition(list, source, d3d12.RESOURCE_STATE_COMMON, {.PIXEL_SHADER_RESOURCE})
	scissor := d3d12.RECT{0, 0, i32(r.width), i32(r.height)}
	list.SetGraphicsRootSignature(list, r.root_signature)
	list.SetPipelineState(list, pipeline)
	list.SetGraphicsRootDescriptorTable(list, 0, renderer_srv_gpu(r, srv))
	list.IASetPrimitiveTopology(list, .TRIANGLELIST)
	list.RSSetViewports(list, 1, &r.viewport)
	list.RSSetScissorRects(list, 1, &scissor)
	list.DrawInstanced(list, 3, 1, 0, 0)
	// Shared textures return to COMMON for the D3D11 capture device and the add-on.
	d3d12_transition(list, source, {.PIXEL_SHADER_RESOURCE}, d3d12.RESOURCE_STATE_COMMON)
	return
}

renderer_suspend_capture :: proc(r: ^Renderer) {
	if !r.ready do return
	renderer_cancel_redraw_retry(r)
	r.pending_width, r.pending_height = 0, 0
	// DXGI can dispatch size messages from inside Present. Finish the current
	// draw before releasing any textures or swap-chain buffers it still uses.
	if r.drawing || r.reconnect_thread != nil || renderer_edid_in_flight(r) {
		r.suspend_requested = true
		return
	}
	r.suspend_requested = false
	if r.capture_suspended do return
	r.suspended_resource_width = r.resource_width
	r.suspended_resource_height = r.resource_height
	capture_stop(r)
	video_resources_release(r)
	renderer_release_back_buffers(r)
	if check(renderer_resize_swap_chain(r, 1, 1), "Shrinking minimized swap chain") {
		r.width = 1
		r.height = 1
	} else {
		renderer_restore_back_buffers(r)
	}
	sync.atomic_store_explicit(&r.video_sequence, 0, .Release)
	r.last_presented_seq = 0
	r.capture_suspended = true
}

renderer_resume_capture :: proc(r: ^Renderer) {
	if !r.ready || !r.capture_suspended || r.reconnect_thread != nil do return
	width, height := r.suspended_resource_width, r.suspended_resource_height
	if width == 0 || height == 0 do width, height = capture_default_size(r, r.capture_format, r.requested_width == 0)
	if !video_resources_create(r, r.capture_format, width, height) {
		fmt.eprintln("Could not restore capture resources after minimize")
		return
	}
	r.capture_suspended = false
	r.suspended_resource_width = 0
	r.suspended_resource_height = 0
	video_pipeline_bind(r)
	if !capture_start(r) {
		fmt.eprintln("Could not resume capture after minimize")
	}
}

renderer_set_capture_format :: proc(r: ^Renderer, format: Capture_Format) {
	if renderer_edid_busy(r) || !capture_format_available(r, format) do return
	if format == r.capture_format {
		r.format_auto = false
		return
	}
	config := Capture_Config{capture_format = format, requested_width = r.requested_width, requested_height = r.requested_height}
	if config.requested_width != 0 && !capture_resolution_available_for_format(r, format, config.requested_width, config.requested_height) {
		config.requested_width, config.requested_height = 0, 0
	}
	renderer_apply_capture_configuration(r, config)
}

renderer_set_capture_format_auto :: proc(r: ^Renderer) {
	if renderer_edid_busy(r) do return
	format, found := capture_pick_auto_format(r, r.requested_width, r.requested_height)
	if !found || format == r.capture_format {
		r.format_auto = true
		return
	}
	renderer_apply_capture_configuration(r, {capture_format = format, format_auto = true, requested_width = r.requested_width, requested_height = r.requested_height})
}

// A zero size selects Auto.
renderer_set_capture_resolution :: proc(r: ^Renderer, width, height: u32) {
	if renderer_edid_busy(r) do return
	config := Capture_Config{capture_format = r.capture_format, format_auto = r.format_auto}
	if width != 0 && height != 0 {
		if !capture_resolution_available(r, width, height) do return
		config.requested_width, config.requested_height = width, height
	}
	if config.requested_width == r.requested_width && config.requested_height == r.requested_height do return
	if r.format_auto {
		config.capture_format = capture_pick_auto_format(r, config.requested_width, config.requested_height) or_else config.capture_format
	}
	renderer_apply_capture_configuration(r, config)
}

// Restarts capture with config. A zero resource size picks the texture size
// from the requested resolution or the best enumerated mode.
renderer_apply_capture_configuration :: proc(r: ^Renderer, config: Capture_Config) {
	if !r.ready || r.capture_suspended || r.reconnect_thread != nil || renderer_edid_in_flight(r) do return
	previous := r.config
	if sync.atomic_load_explicit(&r.capture_ready, .Acquire) != 0 {
		r.last_working = previous
		r.last_working_valid = true
	}
	width, height := config.resource_width, config.resource_height
	if width == 0 || height == 0 {
		width, height = config.requested_width, config.requested_height
		if width == 0 || height == 0 do width, height = capture_default_size(r, config.capture_format, true)
	}
	capture_stop(r)
	video_resources_release(r)
	r.config = config
	if !video_resources_create(r, config.capture_format, width, height) {
		fmt.eprintf("Could not create %s %dx%d GPU resources; restoring previous mode\n", CAPTURE_FORMAT_NAME[config.capture_format], width, height)
		r.config = previous
		if !video_resources_create(r, previous.capture_format, previous.resource_width, previous.resource_height) {
			r.ready = false
			fmt.eprintln("Could not restore capture GPU resources")
			return
		}
	}
	r.mode = {}
	r.last_presented_seq = 0
	sync.atomic_store_explicit(&r.video_sequence, 0, .Release)
	video_pipeline_bind(r)
	if !capture_start(r) {
		fmt.eprintln("Could not restart capture")
		renderer_handle_capture_failure(r, sync.atomic_load_explicit(&r.capture_generation, .Acquire))
	}
}

// The current session delivered its first sample request. Its configuration
// is now the working one, so a later failure must not roll back past it.
renderer_handle_capture_ready :: proc(r: ^Renderer, generation: u32) {
	if generation != sync.atomic_load_explicit(&r.capture_generation, .Acquire) do return
	r.last_working_valid = false
	renderer_edid_capture_ready(r, generation)
	renderer_reconcile_auto_capture(r)
}

renderer_handle_capture_failure :: proc(r: ^Renderer, generation: u32) {
	if !r.ready || r.capture_suspended || r.reconnect_thread != nil do return
	if generation != sync.atomic_load_explicit(&r.capture_generation, .Acquire) do return
	if sync.atomic_load_explicit(&r.capture_ready, .Acquire) != 0 do return
	if !r.last_working_valid {
		renderer_reconcile_auto_capture(r)
		return
	}
	r.last_working_valid = false
	restore := r.last_working
	if r.capture_format == restore.capture_format && r.requested_width == restore.requested_width && r.requested_height == restore.requested_height do return
	fmt.eprintf("Capture negotiation failed for %s; restoring %s\n", CAPTURE_FORMAT_NAME[r.capture_format], CAPTURE_FORMAT_NAME[restore.capture_format])
	renderer_apply_capture_configuration(r, restore)
}

// Startup uses a provisional NV12/4K allocation before the device's modes are
// known. Resolve Auto after enumeration, including devices without that mode.
renderer_reconcile_auto_capture :: proc(r: ^Renderer) {
	if !r.ready || !r.format_auto || r.capture_suspended || r.startup_auto_resolved || r.reconnect_thread != nil do return
	format, found := capture_pick_auto_format(r, r.requested_width, r.requested_height)
	if !found do return
	r.startup_auto_resolved = true
	width, height := r.requested_width, r.requested_height
	if width == 0 {
		best, best_found := capture_best_mode(r, format, 0, 0, true)
		if !best_found do return
		width, height = best.width, best.height
	}
	if format == r.capture_format && width == r.resource_width && height == r.resource_height do return
	renderer_apply_capture_configuration(r, {
		capture_format = format, format_auto = true,
		requested_width = r.requested_width, requested_height = r.requested_height,
		resource_width = width, resource_height = height,
	})
}
