package main

import "base:runtime"
import "core:sync"
import "core:testing"
import win32 "core:sys/windows"
import d3d11 "vendor:directx/d3d11"
import d3d12 "vendor:directx/d3d12"

test_empty_sample :: proc "system" (this: ^IMFSample, count: ^u32) -> win32.HRESULT {
	count^ = 0
	return 0
}

// Stands in for slot textures in tests that never reach the GPU.
test_slot_texture :: proc(r: ^Renderer) {
	for &slot in r.video_slots {
		slot.texture_11 = cast(^d3d11.ITexture2D)uintptr(16)
		slot.texture = cast(^d3d12.IResource)uintptr(16)
	}
}

@(test)
capture_frame_drop_cleanup_test :: proc(t: ^testing.T) {
	r: Renderer
	// Without a free slot the sample is dropped before it is dereferenced.
	capture_copy_sample(&r, nil)
	testing.expect_value(t, r.video_sequence, u64(0))
	testing.expect_value(t, capture_health_totals(&r.health).busy_drops, u64(1))

	test_slot_texture(&r)
	sample_vtable := IMFSample_VTable{GetBufferCount = test_empty_sample}
	sample := IMFSample{vtable = &sample_vtable}
	capture_copy_sample(&r, &sample)
	// A failed upload returns its slot and publishes nothing.
	testing.expect_value(t, r.video_sequence, u64(0))
	testing.expect_value(t, capture_health_totals(&r.health).upload_errors, u64(1))
	for slot in r.video_slots do testing.expect(t, !slot.writing && slot.written == 0)
}

@(test)
video_slot_selection_test :: proc(t: ^testing.T) {
	r: Renderer
	test_slot_texture(&r)
	// The newest frame and a pinned frame are never overwritten.
	r.video_slots[0].written, r.video_latest = 5, 0
	r.video_slots[1].pinned = true
	index, ok := video_slot_begin_write(&r)
	testing.expect(t, ok)
	testing.expect_value(t, index, 2)
	testing.expect(t, r.video_slots[2].writing)
	// Every slot busy: the frame is dropped instead of waited for.
	_, ok = video_slot_begin_write(&r)
	testing.expect(t, !ok)
	// A failed write leaves the newest frame unchanged.
	testing.expect(t, !video_slot_end_write(&r, index, false, 0))
	testing.expect_value(t, r.video_latest, 0)
	testing.expect(t, !r.video_slots[2].writing)
	// The renderer reads only a published frame and records its GPU read.
	pinned, pinned_ok := video_slot_pin(&r)
	testing.expect(t, pinned_ok)
	testing.expect_value(t, pinned, 0)
	video_slot_unpin(&r, pinned, 9)
	testing.expect(t, !r.video_slots[0].pinned)
	testing.expect_value(t, r.video_slots[0].read, u64(9))
	r = {}
	_, pinned_ok = video_slot_pin(&r)
	testing.expect(t, !pinned_ok)
}

@(test)
capture_upload_bounds_test :: proc(t: ^testing.T) {
	Case :: struct {
		format: Capture_Format,
		width, height: u32,
		stride: i32,
		length, pitch: u32,
		valid: bool,
	}
	cases := []Case{
		{.NV12, 1920, 1080, 0, 3110400, 1920, true},
		{.P010, 1920, 1080, 0, 6220800, 3840, true},
		{.YUY2, 1920, 1080, 0, 4147200, 3840, true},
		{.RGB24, 1920, 1080, -7680, 8294400, 7680, true},
		{.I420, 1920, 1080, 2048, 3317760, 2048, true},
		{.RGB24, 4, 4, 32, 112, 32, true},
		{.RGB24, 4, 4, 32, 111, 0, false},
		{.NV12, 4, 4, 16, 84, 16, true},
		{.NV12, 4, 4, 16, 83, 0, false},
		{.MJPEG, 1920, 1080, 0, 3110399, 0, false},
		{.NV12, 1920, 1080, -1920, 3110400, 0, false},
		{.NV12, 1920, 1081, 0, 4000000, 0, false},
		{.YUY2, 1919, 1080, 0, 4147200, 0, false},
		{.RGB24, 1920, 1080, 100, 8294400, 0, false},
		{.RGB24, 1920, 1080, -2147483648, 0xffffffff, 0, false},
		{.RGB24, 0xffffffff, 0xffffffff, 0, 0xffffffff, 0, false},
		{.NV12, 0, 1080, 0, 3110400, 0, false},
		{.NV12, 1920, 0, 0, 3110400, 0, false},
	}
	for c in cases {
		pitch, valid := capture_upload_pitch(c.format, c.width, c.height, c.stride, c.length)
		testing.expect_value(t, valid, c.valid)
		testing.expect_value(t, pitch, c.pitch)
	}
}

@(test)
capture_upload_2d_bounds_test :: proc(t: ^testing.T) {
	pixels: [192]u8
	start := &pixels[0]
	Case :: struct {
		format: Capture_Format,
		width, height: u32,
		stride: i32,
		scanline_offset: int,
		length: u32,
		valid: bool,
		data_offset: int,
		pitch: u32,
	}
	cases := []Case{
		{.RGB24, 4, 4, 32, 8, 136, true, 8, 32},
		{.RGB24, 4, 4, -32, 104, 136, true, 8, 32},
		{.NV12, 4, 4, 16, 8, 104, true, 8, 16},
		{.RGB24, 4, 4, 32, 8, 120, true, 8, 32},
		{.RGB24, 4, 4, 32, 8, 119, false, 0, 0},
		{.RGB24, 4, 4, -32, 95, 128, false, 0, 0},
		{.RGB24, 4, 4, 32, 129, 128, false, 0, 0},
		{.RGB24, 4, 4, 0, 0, 128, false, 0, 0},
		{.NV12, 4, 4, -16, 48, 96, false, 0, 0},
		{.RGB24, 4, 0xffffffff, -2147483648, 0, 128, false, 0, 0},
	}
	for c in cases {
		data, pitch, valid := capture_upload_2d_data(c.format, c.width, c.height, c.stride, &pixels[c.scanline_offset], start, c.length)
		testing.expect_value(t, valid, c.valid)
		testing.expect_value(t, pitch, c.pitch)
		if c.valid {
			testing.expect(t, data == &pixels[c.data_offset])
		} else {
			testing.expect(t, data == nil)
		}
	}
	_, _, valid := capture_upload_2d_data(.RGB24, 4, 4, 32, &pixels[0], &pixels[1], 128)
	testing.expect(t, !valid)
	_, _, valid = capture_upload_2d_data(.RGB24, 4, 4, 32, nil, start, 128)
	testing.expect(t, !valid)
}

@(test)
capture_rejected_buffer_cleanup_test :: proc(t: ^testing.T) {
	if !testing.expect(t, !failed(win32.CoInitializeEx(nil, .MULTITHREADED))) do return
	defer win32.CoUninitialize()
	if !testing.expect(t, !failed(MFStartup(MF_VERSION, MFSTARTUP_FULL))) do return
	defer MFShutdown()
	// Real software buffers exercise COM ownership without a capture card or GPU.
	// Each undersized frame must release its temporary references and 2D lock.
	r := Renderer{capture_format = .NV12, mode = {width = 64, height = 36}}
	for iteration in 0..<32 {
		buffer: ^IMFMediaBuffer
		sample: ^IMFSample
		defer {
			if sample != nil {
				unknown := cast(^win32.IUnknown)sample
				testing.expect_value(t, unknown.Release(unknown), win32.ULONG(0))
			}
			if buffer != nil {
				unknown := cast(^win32.IUnknown)buffer
				testing.expect_value(t, unknown.Release(unknown), win32.ULONG(0))
			}
		}
		if iteration%2 == 0 {
			if !testing.expect(t, !failed(MFCreateMemoryBuffer(32*18*3/2, &buffer))) do return
			if !testing.expect(t, !failed(buffer.SetCurrentLength(buffer, 32*18*3/2))) do return
		} else {
			if !testing.expect(t, !failed(MFCreate2DMediaBuffer(32, 18, MFVideoFormat_NV12.Data1, false, &buffer))) do return
		}
		if !testing.expect(t, !failed(MFCreateSample(&sample))) do return
		if !testing.expect(t, !failed(sample.AddBuffer(sample, buffer))) do return
		testing.expect(t, !capture_upload_sample(&r, sample, 0))
		// A surviving Lock2DSize prevents switching to the contiguous Lock API.
		data: ^u8
		if testing.expect(t, !failed(buffer.Lock(buffer, &data, nil, nil))) {
			buffer.Unlock(buffer)
		}
	}
}

@(test)
capture_callback_lifetime_test :: proc(t: ^testing.T) {
	// COM owns its reference after the capture thread drops its initial one.
	callback := new(Source_Reader_Callback, runtime.default_context().allocator)
	callback^ = {vtable = &source_reader_callback_vtable, ref_count = 1}
	callback.flush_event = win32.CreateEventW(nil, false, false, nil)
	testing.expect(t, callback.flush_event != nil)
	unknown := cast(^win32.IUnknown)callback
	testing.expect_value(t, source_reader_add_ref(unknown), win32.ULONG(2))
	r: Renderer
	callback.renderer = &r
	source_reader_detach(callback)
	testing.expect(t, callback.renderer == nil && callback.reader == nil)
	testing.expect_value(t, source_reader_release(unknown), win32.ULONG(1))
	iface := cast(^IMFSourceReaderCallback)callback
	testing.expect_value(t, source_reader_on_read_sample(iface, 0, 0, 0, 0, nil), win32.HRESULT(0))
	source_reader_on_flush(iface, 0)
	testing.expect_value(t, win32.WaitForSingleObject(callback.flush_event, 0), win32.DWORD(win32.WAIT_OBJECT_0))
	testing.expect_value(t, source_reader_release(unknown), win32.ULONG(0))
}

@(test)
capture_flush_wait_test :: proc(t: ^testing.T) {
	r: Renderer
	r.capture_event = win32.CreateEventW(nil, false, false, nil)
	callback: Source_Reader_Callback
	callback.flush_event = win32.CreateEventW(nil, false, true, nil)
	defer win32.CloseHandle(r.capture_event)
	defer win32.CloseHandle(callback.flush_event)
	testing.expect(t, r.capture_event != nil && callback.flush_event != nil)
	sync.atomic_store_explicit(&r.capture_running, true, .Release)
	testing.expect(t, capture_wait_for_flush(&r, &callback))
	sync.atomic_store_explicit(&r.capture_running, false, .Release)
	testing.expect(t, !capture_wait_for_flush(&r, &callback))
}

@(test)
capture_mode_selection_test :: proc(t: ^testing.T) {
	r: Renderer
	r.source_modes[0] = {width = 1920, height = 1080, fps_num = 60, fps_den = 1, format = .NV12}
	r.source_modes[1] = {width = 3840, height = 2160, fps_num = 60000, fps_den = 1001, format = .P010}
	r.source_modes[2] = {width = 3840, height = 2160, fps_num = 60, fps_den = 1, format = .YUY2}
	r.source_modes[3] = {width = 3840, height = 2160, fps_num = 120, fps_den = 1, format = .MJPEG}
	r.source_modes[4] = r.source_modes[2]
	r.source_modes[4].format = .NV12
	sync.atomic_store_explicit(&r.source_mode_count, 5, .Release)
	format, found := capture_pick_auto_format(&r, 0, 0)
	testing.expect(t, found)
	testing.expect_value(t, format, Capture_Format.YUY2)
	format, found = capture_pick_auto_format(&r, 1920, 1080)
	testing.expect(t, found)
	testing.expect_value(t, format, Capture_Format.NV12)
	_, found = capture_pick_auto_format(&r, 1280, 720)
	testing.expect(t, !found)
	// Equal modes preserve native driver order; comparison uses exact fractions.
	testing.expect(t, !mode_better(r.source_modes[4], r.source_modes[2]))
	testing.expect(t, mode_better(r.source_modes[2], r.source_modes[1]))
	// High-rate 4K capture modes can duplicate a 60 Hz HDMI signal. Automatic
	// selection prefers a native 60 Hz mode. Lower resolutions retain the
	// highest-rate policy.
	uhd_144 := Capture_Mode{width = 3840, height = 2160, fps_num = 144, fps_den = 1}
	uhd_120 := Capture_Mode{width = 3840, height = 2160, fps_num = 120, fps_den = 1}
	uhd_60 := Capture_Mode{width = 3840, height = 2160, fps_num = 60, fps_den = 1}
	testing.expect(t, mode_better(uhd_60, uhd_144, true))
	testing.expect(t, mode_better(uhd_120, uhd_144, true))
	testing.expect(t, !mode_better(uhd_144, uhd_60, true))
	testing.expect(t, mode_better(uhd_144, uhd_60))
	hd_60 := Capture_Mode{width = 1920, height = 1080, fps_num = 60, fps_den = 1}
	hd_120 := Capture_Mode{width = 1920, height = 1080, fps_num = 120, fps_den = 1}
	testing.expect(t, mode_better(hd_120, hd_60))
}

@(test)
capture_failure_while_minimized_test :: proc(t: ^testing.T) {
	r := Renderer{
		ready = true, capture_suspended = true, capture_generation = 3,
		capture_format = .P010, last_working_valid = true, last_working = {capture_format = .NV12},
	}
	// A queued failure must not recreate GPU resources or start a hidden capture.
	renderer_handle_capture_failure(&r, 3)
	testing.expect(t, r.capture_suspended && r.last_working_valid)
	testing.expect_value(t, r.capture_format, Capture_Format.P010)
	testing.expect(t, r.capture_thread == nil && r.capture_texture == nil)
}

@(test)
capture_exit_abandons_requests_test :: proc(t: ^testing.T) {
	r := Renderer{ready = true, capture_generation = 4, capture_refresh = 1, edid = {
		status = .Applying,
		request_kind = .Set,
		request_id = 7,
		request_generation = 4,
		operation_active = 1,
	}}
	testing.expect(t, capture_has_work(&r))
	// A failing refresh must not grey out Reconnect, the user's way out of it.
	r.edid.request_kind, r.edid.operation_active = .None, 0
	testing.expect(t, renderer_edid_busy(&r) && renderer_can_reconnect(&r))
	r.edid.request_kind, r.edid.operation_active = .Set, 1

	// A capture thread that exits with work queued leaves nothing stuck behind.
	capture_abandon_requests(&r)
	testing.expect(t, !capture_has_work(&r))
	testing.expect(t, !renderer_edid_in_flight(&r))
	testing.expect_value(t, r.edid.error, EDID_Protocol_Error.Cancelled)
	testing.expect_value(t, r.edid.status, EDID_Availability.Error)
	testing.expect_value(t, r.edid.result_pending, 1)
	testing.expect(t, !renderer_can_reconnect(&r))
	renderer_handle_edid_result(&r, 4, 7)
	testing.expect(t, !renderer_edid_busy(&r) && renderer_can_reconnect(&r))

	// An empty mailbox publishes nothing.
	capture_abandon_requests(&r)
	testing.expect_value(t, r.edid.result_pending, 0)
}

@(test)
capture_ready_ends_rollback_test :: proc(t: ^testing.T) {
	r := Renderer{
		ready = true, capture_generation = 5, capture_format = .P010,
		last_working_valid = true, last_working = {capture_format = .NV12},
	}
	// A stale ready message does not confirm the current configuration.
	renderer_handle_capture_ready(&r, 4)
	testing.expect(t, r.last_working_valid)
	renderer_handle_capture_ready(&r, 5)
	testing.expect(t, !r.last_working_valid)
	// A later failure of the confirmed configuration keeps the user's choice.
	renderer_handle_capture_failure(&r, 5)
	testing.expect_value(t, r.capture_format, Capture_Format.P010)
	testing.expect(t, r.capture_thread == nil && r.capture_texture == nil)
}

@(test)
frame_limiter_test :: proc(t: ^testing.T) {
	SIXTY :: i64(166_667)
	// A frame that is accepted and then shown.
	show :: proc(l: ^Frame_Limiter, timestamp: i64) -> bool {
		if !frame_limiter_accept(l, timestamp) do return false
		frame_limiter_commit(l, timestamp)
		return true
	}
	l: Frame_Limiter
	frame_limiter_reset(&l, 30, SIXTY)
	// 60 -> 30: every other frame, whatever the first timestamp.
	kept := 0
	for i in 0..<60 do if show(&l, 1_000_000+i64(i)*SIXTY) do kept += 1
	testing.expect_value(t, kept, 30)
	// 59.94 stays locked to the input: exactly half over a long run.
	ntsc := i64(166_833)
	frame_limiter_reset(&l, 30, ntsc)
	kept = 0
	for i in 0..<6000 do if show(&l, i64(i)*ntsc) do kept += 1
	testing.expect_value(t, kept, 3000)
	// A lost frame does not shift the phase: its HDMI repeat stands in for it,
	// and the next frame is back on the grid.
	frame_limiter_reset(&l, 30, SIXTY)
	testing.expect(t, show(&l, 0))
	testing.expect(t, !show(&l, SIXTY))
	testing.expect(t, show(&l, 3*SIXTY))
	testing.expect(t, show(&l, 4*SIXTY))
	testing.expect(t, !show(&l, 5*SIXTY))
	// A kept frame that could not be shown leaves its slot to the repeat.
	frame_limiter_reset(&l, 30, SIXTY)
	testing.expect(t, show(&l, 0))
	testing.expect(t, frame_limiter_accept(&l, 2*SIXTY))
	testing.expect(t, show(&l, 3*SIXTY))
	testing.expect(t, !show(&l, 3*SIXTY+SIXTY/2))
	// Also for the very first frame.
	frame_limiter_reset(&l, 30, SIXTY)
	testing.expect(t, frame_limiter_accept(&l, 0))
	testing.expect(t, show(&l, SIXTY))
	testing.expect(t, show(&l, 2*SIXTY))
	// A 30 FPS capture keeps every frame.
	frame_limiter_reset(&l, 30, 2*SIXTY)
	for i in 0..<10 do testing.expect(t, show(&l, i64(i)*2*SIXTY))
	// A restarted stream (timestamps back at zero) starts a new grid at once.
	frame_limiter_reset(&l, 30, SIXTY)
	testing.expect(t, show(&l, 50*SIXTY))
	testing.expect(t, show(&l, 0))
	testing.expect(t, !show(&l, SIXTY))
}

@(test)
capture_frame_limit_accept_test :: proc(t: ^testing.T) {
	r: Renderer
	r.mode.fps_num, r.mode.fps_den = 60, 1
	// Off keeps every frame.
	for i in 0..<4 do testing.expect(t, capture_frame_limit_accept(&r, i64(i)*166_667))
	sync.atomic_store_explicit(&r.frame_limit_fps, 30, .Relaxed)
	kept := 0
	for i in 4..<64 {
		timestamp := i64(i)*166_667
		if capture_frame_limit_accept(&r, timestamp) {
			frame_limiter_commit(&r.frame_limiter, timestamp)
			kept += 1
		}
	}
	testing.expect_value(t, kept, 30)
	sync.atomic_store_explicit(&r.frame_limit_fps, 0, .Relaxed)
	testing.expect(t, capture_frame_limit_accept(&r, 64*166_667))
	testing.expect(t, capture_frame_limit_accept(&r, 65*166_667))
}
