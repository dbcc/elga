package main

import "core:fmt"
import "base:runtime"
import "core:sync"
import "core:thread"
import win32 "core:sys/windows"
import d3d11 "vendor:directx/d3d11"

Capture_Mode :: struct {
	width:   u32,
	height:  u32,
	fps_num: u32,
	fps_den: u32,
	range:   Video_Range,
	format:  Capture_Format,
	yuv_matrix: u32,
	stride: i32,
	native_index: u32,
}

// NV12, P010 and YUY2 enter the D3D11 video processor directly. The others are
// converted by Media Foundation first.
Capture_Format :: enum u8 {
	NV12,
	P010,
	YUY2,
	I420,
	RGB24,
	MJPEG,
}

CAPTURE_FORMAT_COUNT :: len(Capture_Format)

Capture_Formats :: bit_set[Capture_Format; u32]

// Formats the D3D11 video processor accepts without a Windows transform.
CAPTURE_GPU_FORMATS :: Capture_Formats{.NV12, .P010, .YUY2}
// Formats uploaded as a full-size luma plane followed by half-height chroma.
CAPTURE_PLANAR_FORMATS :: Capture_Formats{.NV12, .P010, .I420, .MJPEG}

// Bytes per pixel of the first plane as uploaded: I420/MJPEG arrive as NV12,
// RGB24 as 32-bit RGB.
@(rodata)
CAPTURE_FORMAT_UPLOAD_BYTES := [Capture_Format]u64{
	.NV12  = 1,
	.P010  = 2,
	.YUY2  = 2,
	.I420  = 1,
	.RGB24 = 4,
	.MJPEG = 1,
}

@(rodata)
CAPTURE_FORMAT_NAME := [Capture_Format]cstring{
	.NV12  = "NV12",
	.P010  = "P010",
	.YUY2  = "YUY2",
	.I420  = "I420",
	.RGB24 = "RGB24",
	.MJPEG = "MJPEG",
}

@(rodata)
CAPTURE_FORMAT_MENU_LABEL := [Capture_Format]cstring{
	.NV12  = "NV12 - 8-bit 4:2:0",
	.P010  = "P010 - 10-bit 4:2:0",
	.YUY2  = "YUY2 - 8-bit 4:2:2",
	.I420  = "I420 - converted to NV12",
	.RGB24 = "RGB24 - expanded to 32-bit RGB",
	.MJPEG = "MJPEG - decoded to NV12",
}

Video_Range :: enum u8 {
	Unknown,
	Full,
	Limited,
}

@(rodata)
VIDEO_RANGE_NAME := [Video_Range]string{
	.Unknown = "unknown (limited fallback)",
	.Full    = "full",
	.Limited = "limited",
}

Source_Reader_Callback :: struct {
	using vtable: ^IMFSourceReaderCallback_VTable,
	ref_count: u32,
	renderer:  ^Renderer,
	reader:    ^IMFSourceReader,
	mutex:     sync.Mutex,
	flush_event: win32.HANDLE,
}

source_reader_callback_vtable := IMFSourceReaderCallback_VTable {
	unknown_vtable = win32.IUnknown_VTable {
		QueryInterface = source_reader_query_interface,
		AddRef = source_reader_add_ref,
		Release = source_reader_release,
	},
	OnReadSample = source_reader_on_read_sample,
	OnFlush = source_reader_on_flush,
	OnEvent = source_reader_on_event,
}

source_reader_query_interface :: proc "system" (this: ^win32.IUnknown, iid: win32.REFIID, object: ^rawptr) -> win32.HRESULT {
	E_NOINTERFACE :: win32.HRESULT(-2147467262)
	if object == nil || iid == nil do return E_NOINTERFACE
	if iid^ != win32.IUnknown_UUID^ && iid^ != IID_IMFSourceReaderCallback_Value {
		object^ = nil
		return E_NOINTERFACE
	}
	object^ = rawptr(this)
	source_reader_add_ref(this)
	return win32.HRESULT(win32.S_OK)
}

source_reader_add_ref :: proc "system" (this: ^win32.IUnknown) -> win32.ULONG {
	callback := cast(^Source_Reader_Callback)this
	return win32.ULONG(sync.atomic_add_explicit(&callback.ref_count, 1, .Relaxed)+1)
}

source_reader_release :: proc "system" (this: ^win32.IUnknown) -> win32.ULONG {
	context = runtime.default_context()
	callback := cast(^Source_Reader_Callback)this
	remaining := sync.atomic_sub_explicit(&callback.ref_count, 1, .Acq_Rel)-1
	if remaining == 0 {
		if callback.flush_event != nil do win32.CloseHandle(callback.flush_event)
		free(callback)
	}
	return win32.ULONG(remaining)
}

source_reader_on_read_sample :: proc "system" (this: ^IMFSourceReaderCallback, status: win32.HRESULT, stream, flags: u32, timestamp: i64, sample: ^IMFSample) -> win32.HRESULT {
	context = runtime.default_context()
	callback := cast(^Source_Reader_Callback)this
	sync.mutex_lock(&callback.mutex)
	defer sync.mutex_unlock(&callback.mutex)
	r := callback.renderer
	if r == nil || !sync.atomic_load_explicit(&r.capture_running, .Acquire) do return win32.HRESULT(win32.S_OK)
	// An error or end of stream can arrive with S_OK and no sample. Reading
	// again at once would only spin; recover the source like a failed read.
	if failed(status) || flags & (MF_SOURCE_READERF_ERROR | MF_SOURCE_READERF_ENDOFSTREAM) != 0 {
		if sync.atomic_load_explicit(&r.edid.operation_active, .Acquire) != EDID_OPERATION_WRITE {
			sync.atomic_add_explicit(&r.health.source_errors, 1, .Relaxed)
			capture_request_refresh(r)
		}
	} else if sample != nil {
		capture_health_note_sample(&r.health)
		capture_copy_sample(r, sample, timestamp)
	}
	if capture_should_read(r) do capture_read_next(r, callback.reader)
	return win32.HRESULT(win32.S_OK)
}

source_reader_on_flush :: proc "system" (this: ^IMFSourceReaderCallback, stream: u32) -> win32.HRESULT {
	callback := cast(^Source_Reader_Callback)this
	win32.SetEvent(callback.flush_event)
	return win32.HRESULT(win32.S_OK)
}

source_reader_on_event :: proc "system" (this: ^IMFSourceReaderCallback, stream: u32, event: rawptr) -> win32.HRESULT {
	return win32.HRESULT(win32.S_OK)
}

// Detach before releasing the reader or GPU resources. Late COM callbacks keep
// their own reference alive, but can no longer touch this capture session.
source_reader_detach :: proc(callback: ^Source_Reader_Callback) {
	sync.mutex_lock(&callback.mutex)
	defer sync.mutex_unlock(&callback.mutex)
	callback.renderer = nil
	callback.reader = nil
}

capture_wait_for_flush :: proc(r: ^Renderer, callback: ^Source_Reader_Callback) -> bool {
	handles := [2]win32.HANDLE{callback.flush_event, r.capture_event}
	for sync.atomic_load_explicit(&r.capture_running, .Acquire) {
		result := win32.WaitForMultipleObjects(2, &handles[0], false, win32.INFINITE)
		if result == win32.WAIT_OBJECT_0 do return true
		if result != win32.WAIT_OBJECT_0+1 do return false
	}
	return false
}

// Stops the callback chain: drain any callback already executing (it may still
// issue ReadSample), then cancel the one outstanding asynchronous read.
capture_flush :: proc(r: ^Renderer, callback: ^Source_Reader_Callback, reader: ^IMFSourceReader) -> bool {
	sync.mutex_lock(&callback.mutex)
	sync.mutex_unlock(&callback.mutex)
	return !failed(reader.Flush(reader, MF_SOURCE_READER_FIRST_VIDEO_STREAM)) && capture_wait_for_flush(r, callback)
}

capture_should_read :: proc(r: ^Renderer) -> bool {
	return sync.atomic_load_explicit(&r.capture_running, .Acquire) &&
		sync.atomic_load_explicit(&r.capture_refresh, .Acquire) == 0 &&
		sync.atomic_load_explicit(&r.edid.operation_active, .Acquire) != EDID_OPERATION_WRITE
}

// Requests the next asynchronous sample. A failure schedules source recovery.
capture_read_next :: proc(r: ^Renderer, reader: ^IMFSourceReader) {
	if !failed(reader.ReadSample(reader, MF_SOURCE_READER_FIRST_VIDEO_STREAM, 0, nil, nil, nil, nil)) do return
	sync.atomic_add_explicit(&r.health.source_errors, 1, .Relaxed)
	capture_request_refresh(r)
}

capture_request_refresh :: proc(r: ^Renderer) {
	if sync.atomic_exchange_explicit(&r.capture_refresh, 1, .Acq_Rel) == 0 {
		capture_health_note_recovery(&r.health)
	}
	if r.capture_event != nil do win32.SetEvent(r.capture_event)
}

capture_start :: proc(r: ^Renderer) -> bool {
	if r.capture_thread != nil do return true
	capture_health_reset_timing(r)
	sync.atomic_store_explicit(&r.capture_ready, 0, .Release)
	sync.atomic_store_explicit(&r.capture_refresh, 0, .Release)
	sync.atomic_store_explicit(&r.capture_mode_count, 0, .Release)
	sync.atomic_store_explicit(&r.source_mode_count, 0, .Release)
	sync.atomic_store_explicit(&r.capture_formats, Capture_Formats{}, .Release)
	sync.atomic_store_explicit(&r.edid.request_kind, EDID_Request_Kind.None, .Release)
	sync.atomic_store_explicit(&r.edid.operation_active, 0, .Release)
	// The new generation makes any unhandled result stale. Leaving it pending
	// would keep renderer_edid_busy true and lock the capture settings.
	sync.atomic_store_explicit(&r.edid.result_pending, 0, .Release)
	r.edid.device_valid = false
	r.edid.device = {}
	renderer_set_edid_state(r, .Reading, .None)
	renderer_set_color_range_state(r, .Reading, .None)
	r.capture_event = win32.CreateEventW(nil, false, false, nil)
	if r.capture_event == nil {
		fmt.eprintln("Capture control event creation failed")
		return false
	}
	sync.atomic_store_explicit(&r.capture_running, true, .Release)
	sync.atomic_add_explicit(&r.capture_generation, 1, .Acq_Rel)
	r.capture_thread = thread.create(capture_thread_proc, .High, "elgato-mf")
	if r.capture_thread == nil {
		sync.atomic_store_explicit(&r.capture_running, false, .Release)
		win32.CloseHandle(r.capture_event)
		r.capture_event = nil
		fmt.eprintln("Capture thread creation failed")
		return false
	}
	r.capture_thread.data = r
	thread.start(r.capture_thread)
	return true
}

capture_stop :: proc(r: ^Renderer) {
	if r.capture_thread != nil {
		sync.atomic_store_explicit(&r.capture_running, false, .Release)
		win32.SetEvent(r.capture_event)
		thread.join(r.capture_thread)
		thread.destroy(r.capture_thread)
		r.capture_thread = nil
	}
	if r.capture_event != nil {
		win32.CloseHandle(r.capture_event)
		r.capture_event = nil
	}
	sync.atomic_store_explicit(&r.capture_ready, 0, .Release)
}

capture_thread_proc :: proc(t: ^thread.Thread) {
	r := cast(^Renderer)t.data
	if r == nil do return
	generation := sync.atomic_load_explicit(&r.capture_generation, .Acquire)
	defer {
		unexpected_stop := sync.atomic_load_explicit(&r.capture_running, .Acquire)
		sync.atomic_store_explicit(&r.capture_ready, 0, .Release)
		sync.atomic_store_explicit(&r.capture_running, false, .Release)
		capture_abandon_requests(r)
		if unexpected_stop {
			sync.atomic_add_explicit(&r.health.source_errors, 1, .Relaxed)
			win32.PostMessageW(r.hwnd, CAPTURE_FAILED_MESSAGE, win32.WPARAM(generation), 0)
		}
	}
	if !check(win32.CoInitializeEx(nil, .MULTITHREADED), "Capture COM initialization") do return
	defer win32.CoUninitialize()
	if !check(MFStartup(MF_VERSION, MFSTARTUP_FULL), "Media Foundation startup") do return
	defer MFShutdown()

	callback := new(Source_Reader_Callback, runtime.default_context().allocator)
	callback^ = Source_Reader_Callback {
		vtable = &source_reader_callback_vtable,
		ref_count = 1,
		renderer = r,
	}
	defer com_release(callback)
	callback.flush_event = win32.CreateEventW(nil, false, false, nil)
	if callback.flush_event == nil do return
	reader, source, mode, edid_identity_verified, ok := capture_open_reader(r, cast(^IMFSourceReaderCallback)callback)
	defer com_release(source)
	defer {
		if source != nil do source.Shutdown(source)
	}
	defer com_release(reader)
	defer source_reader_detach(callback)
	if !ok {
		renderer_set_edid_state(r, .Unavailable, .Unsupported)
		renderer_set_color_range_state(r, .Unavailable, .Unsupported)
		fmt.eprintln("Elgato 4K X capture initialization failed")
		return
	}

	// The controller borrows source, which outlives it in this scope.
	edid_controller: EDID_Windows_Controller
	edid_available := false
	edid_mode := EDID_Mode.Internal
	edid_error := EDID_Protocol_Error.Unsupported
	if edid_identity_verified {
		edid_controller, edid_mode, edid_error, edid_available = edid_windows_open(source, r)
	}
	edid_transport := edid_windows_transport(&edid_controller)
	color_range := Color_Range.Auto
	color_range_error := EDID_Protocol_Error.Unsupported
	if edid_available && edid_error == .None {
		color_range, color_range_error = edid_read_color_range(&edid_transport)
	}
	renderer_publish_edid_open(r, generation, edid_available, edid_mode, edid_error, edid_controller.node_id, color_range, color_range_error)

	if mode.width != r.resource_width || mode.height != r.resource_height {
		fmt.eprintf("Capture/resource size mismatch: %dx%d vs %dx%d\n", mode.width, mode.height, r.resource_width, r.resource_height)
		return
	}
	r.mode = mode
	video_processor_set_color(r)
	callback.reader = reader
	sync.atomic_store_explicit(&r.capture_ready, 1, .Release)
	pipeline := "native GPU" if capture_format_is_gpu(mode.format) else "Media Foundation -> 32-bit RGB" if mode.format == .RGB24 else "Media Foundation -> NV12"
	presentation := "D3D11 copy" if mode.format == .RGB24 else "D3D11 video processor"
	fmt.eprintf("Capture ready: %dx%d @ %.3f FPS, %s, %s range (%s -> %s -> D3D12)\n", mode.width, mode.height, f64(mode.fps_num)/f64(mode.fps_den), CAPTURE_FORMAT_NAME[mode.format], VIDEO_RANGE_NAME[mode.range], pipeline, presentation)
	fmt.eprintf("Color metadata: matrix=%d\n", mode.yuv_matrix)
	if !check(reader.ReadSample(reader, MF_SOURCE_READER_FIRST_VIDEO_STREAM, 0, nil, nil, nil, nil), "Media Foundation asynchronous ReadSample") do return
	win32.PostMessageW(r.hwnd, CAPTURE_READY_MESSAGE, win32.WPARAM(generation), 0)

	for sync.atomic_load_explicit(&r.capture_running, .Acquire) {
		// The EDID mailbox and the refresh flag share one auto-reset event, and
		// the flush and backoff waits below also consume its signals. Block only
		// while neither has work, so no request is stranded by a lost signal.
		if !capture_has_work(r) {
			if win32.WaitForSingleObject(r.capture_event, win32.INFINITE) != win32.WAIT_OBJECT_0 do break
			continue
		}
		// Consume the signal for the work about to run; the state is re-read
		// below. A leftover signal would otherwise cut the backoff short.
		win32.WaitForSingleObject(r.capture_event, 0)
		capture_service_edid_request(r, generation, edid_available, &edid_transport, callback, reader, source)
		if sync.atomic_load_explicit(&r.capture_refresh, .Acquire) == 0 do continue
		if !capture_flush(r, callback, reader) do break
		// Back off a temporarily unavailable HDMI source, but wake on shutdown.
		win32.WaitForSingleObject(r.capture_event, 250)
		if sync.atomic_load_explicit(&r.capture_running, .Acquire) {
			sync.atomic_store_explicit(&r.capture_refresh, 0, .Release)
			capture_read_next(r, reader)
		}
	}
}

capture_has_work :: proc(r: ^Renderer) -> bool {
	return sync.atomic_load_explicit(&r.edid.request_kind, .Acquire) != .None ||
		sync.atomic_load_explicit(&r.capture_refresh, .Acquire) != 0
}

// Capture thread exit. A request queued for this session would otherwise keep
// renderer_edid_in_flight true, and a pending refresh would keep the capture
// settings and Reconnect disabled, until the app restarts.
capture_abandon_requests :: proc(r: ^Renderer) {
	sync.atomic_store_explicit(&r.capture_refresh, 0, .Release)
	kind := sync.atomic_exchange_explicit(&r.edid.request_kind, EDID_Request_Kind.None, .Acq_Rel)
	sync.atomic_store_explicit(&r.edid.operation_active, 0, .Release)
	if kind == .None do return
	renderer_publish_edid_result(r, {
		request_id = sync.atomic_load_explicit(&r.edid.request_id, .Acquire),
		generation = sync.atomic_load_explicit(&r.edid.request_generation, .Relaxed),
		kind = kind,
		error = .Cancelled,
		color_range_error = .Cancelled,
	})
}

// The capture thread is the sole consumer of the settings mailbox.
capture_service_edid_request :: proc(
	r: ^Renderer,
	generation: u32,
	edid_available: bool,
	transport: ^EDID_Transport,
	callback: ^Source_Reader_Callback,
	reader: ^IMFSourceReader,
	source: ^IMFMediaSource,
) -> bool {
	kind := sync.atomic_load_explicit(&r.edid.request_kind, .Acquire)
	if kind == .None do return false
	// Publish active before removing the mailbox entry so the UI never
	// observes a false idle window between the two states.
	operation := EDID_OPERATION_READ if kind == .Refresh else EDID_OPERATION_WRITE
	sync.atomic_store_explicit(&r.edid.operation_active, operation, .Release)
	sync.atomic_store_explicit(&r.edid.request_kind, EDID_Request_Kind.None, .Release)
	// Acquiring request_kind makes the mailbox payload visible.
	result := EDID_Result{
		request_id = sync.atomic_load_explicit(&r.edid.request_id, .Acquire),
		generation = sync.atomic_load_explicit(&r.edid.request_generation, .Relaxed),
		kind = kind,
	}
	if result.generation != generation || !edid_available {
		result.error = .Unsupported
		result.color_range_error = .Unsupported
		renderer_publish_edid_result(r, result)
		return true
	}
	// A snapshot can take a second over USB. Leave asynchronous video
	// running for reads. Drain it before making any change to the card.
	if operation == EDID_OPERATION_WRITE && !capture_flush(r, callback, reader) {
		result.error = .Transfer_Failed
		result.color_range_error = .Transfer_Failed
	} else {
		switch kind {
		case .None, .Refresh:
			result.mode, result.error = edid_read_mode(transport)
			result.mode_known = result.error == .None
			// A transport or protocol failure would fail the color range read the
			// same way, after the same retries.
			result.color_range_error = result.error
			if result.error == .None || result.error == .Unknown_Mode {
				result.color_range, result.color_range_error = edid_read_color_range(transport)
			}
			result.color_range_known = result.color_range_error == .None
			if result.error == .None do result.device.settings = device_read_settings(transport, source)
		case .Set:
			requested := sync.atomic_load_explicit(&r.edid.requested_mode, .Relaxed)
			result.mode, result.mode_known, result.disposition, result.error = edid_set_mode(transport, requested)
		case .Set_Color_Range:
			requested := sync.atomic_load_explicit(&r.edid.requested_color_range, .Relaxed)
			result.color_range, result.color_range_known, result.color_range_disposition, result.color_range_error = edid_set_color_range(transport, requested)
			if result.color_range_error != .None {
				fmt.eprintf("Color range change result: request=%d error=%v disposition=%v\n", result.request_id, result.color_range_error, result.color_range_disposition)
			}
		case .Set_Device:
			result.device = device_apply_change(transport, source, &r.edid.change, &r.edid.device.settings)
			if r.edid.change.control == .Profile do result.disposition = result.device.disposition
		}
	}
	renderer_publish_edid_result(r, result)
	// An applied mode change restarts the session; otherwise resume sampling.
	if operation == EDID_OPERATION_WRITE && !edid_requires_reconnect(result.disposition) && capture_should_read(r) {
		capture_read_next(r, reader)
	}
	return true
}

// Matches the 4K X by friendly name. Only known USB IDs get the EDID extension.
capture_device_identity :: proc(attributes: ^IMFAttributes) -> (matches, supports_edid: bool) {
	name, link: ^u16
	length: u32
	if failed(attributes.GetAllocatedString(attributes, &MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME, &name, &length)) do return
	matches = contains_ascii_fold((cast([^]u16)name)[:length], "4k x")
	win32.CoTaskMemFree(rawptr(name))
	if !matches || failed(attributes.GetAllocatedString(attributes, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, &link, &length)) do return
	defer win32.CoTaskMemFree(rawptr(link))
	id := (cast([^]u16)link)[:length]
	supports_edid = contains_ascii_fold(id, "vid_0fd9") && (contains_ascii_fold(id, "pid_009b") || contains_ascii_fold(id, "pid_009c"))
	return
}

capture_open_reader :: proc(r: ^Renderer, callback: ^IMFSourceReaderCallback) -> (reader: ^IMFSourceReader, source: ^IMFMediaSource, selected_mode: Capture_Mode, edid_identity_verified: bool, ok: bool) {
	enum_attributes: ^IMFAttributes
	if failed(MFCreateAttributes(&enum_attributes, 1)) do return
	defer com_release(enum_attributes)
	if failed(enum_attributes.SetGUID(enum_attributes, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID)) do return

	devices: ^^IMFActivate
	device_count: u32
	if failed(MFEnumDeviceSources(enum_attributes, &devices, &device_count)) do return
	defer win32.CoTaskMemFree(rawptr(devices))

	activation: ^IMFActivate
	for device in (cast([^]^IMFActivate)devices)[:device_count] {
		if activation == nil {
			if matches, supports_edid := capture_device_identity(cast(^IMFAttributes)device); matches {
				activation, edid_identity_verified = device, supports_edid
				continue
			}
		}
		com_release(device)
	}
	if activation == nil do return
	defer com_release(activation)

	if failed(activation.ActivateObject(activation, IID_IMFMediaSource, cast(^rawptr)&source)) do return

	token: u32
	manager: ^IMFDXGIDeviceManager
	if failed(MFCreateDXGIDeviceManager(&token, &manager)) do return
	defer com_release(manager)
	if failed(manager.ResetDevice(manager, cast(^win32.IUnknown)r.capture_device_11, token)) do return

	reader_attributes: ^IMFAttributes
	if failed(MFCreateAttributes(&reader_attributes, 5)) do return
	defer com_release(reader_attributes)
	if failed(reader_attributes.SetUnknown(reader_attributes, &MF_SOURCE_READER_D3D_MANAGER, cast(^win32.IUnknown)manager)) do return
	if failed(reader_attributes.SetUnknown(reader_attributes, &MF_SOURCE_READER_ASYNC_CALLBACK, cast(^win32.IUnknown)callback)) do return
	reader_attributes.SetUINT32(reader_attributes, &MF_LOW_LATENCY, 1)
	reader_attributes.SetUINT32(reader_attributes, &MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, 1)
	reader_attributes.SetUINT32(reader_attributes, &MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSING, 1)
	if failed(MFCreateSourceReaderFromMediaSource(source, reader_attributes, &reader)) do return
	// Audio is monitored separately through WASAPI. Unread selected streams can
	// otherwise accumulate samples inside the Media Foundation source.
	if failed(reader.SetStreamSelection(reader, MF_SOURCE_READER_ALL_STREAMS, false)) do return
	if failed(reader.SetStreamSelection(reader, MF_SOURCE_READER_FIRST_VIDEO_STREAM, true)) do return
	reader_ex: ^IMFSourceReaderEx
	if failed(reader.QueryInterface(reader, IID_IMFSourceReaderEx, cast(^rawptr)&reader_ex)) do return
	defer com_release(reader_ex)

	mode_count := capture_enumerate_modes(reader, r.capture_format, r)
	for i in 0..<mode_count {
		mode := capture_mode_at(r, i)
		if r.requested_width != 0 && (mode.width != r.requested_width || mode.height != r.requested_height) do continue
		if capture_select_mode(reader, reader_ex, mode) {
			selected_mode = mode
			capture_read_current_metadata(reader, &selected_mode)
			return reader, source, selected_mode, edid_identity_verified, true
		}
	}
	return
}

// Selects the exact native source mode, then inserts the smallest Windows
// transform needed by the GPU presentation path.
capture_select_mode :: proc(reader: ^IMFSourceReader, reader_ex: ^IMFSourceReaderEx, mode: Capture_Mode) -> bool {
	native_type: ^IMFMediaType
	if failed(reader.GetNativeMediaType(reader, MF_SOURCE_READER_FIRST_VIDEO_STREAM, mode.native_index, &native_type)) do return false
	stream_flags: u32
	hr := reader_ex.SetNativeMediaType(reader_ex, MF_SOURCE_READER_FIRST_VIDEO_STREAM, native_type, &stream_flags)
	com_release(native_type)
	if failed(hr) do return false
	if capture_format_is_gpu(mode.format) do return true

	converted: ^IMFMediaType
	if failed(MFCreateMediaType(&converted)) do return false
	defer com_release(converted)
	attributes := cast(^IMFAttributes)converted
	output_subtype := &MFVideoFormat_ARGB32 if mode.format == .RGB24 else &MFVideoFormat_NV12
	return !failed(attributes.SetGUID(attributes, &MF_MT_MAJOR_TYPE, &MFMediaType_Video)) &&
		!failed(attributes.SetGUID(attributes, &MF_MT_SUBTYPE, output_subtype)) &&
		!failed(attributes.SetUINT64(attributes, &MF_MT_FRAME_SIZE, u64(mode.width)<<32 | u64(mode.height))) &&
		!failed(attributes.SetUINT64(attributes, &MF_MT_FRAME_RATE, u64(mode.fps_num)<<32 | u64(mode.fps_den))) &&
		!failed(reader.SetCurrentMediaType(reader, MF_SOURCE_READER_FIRST_VIDEO_STREAM, nil, converted))
}

// Records every usable 16:9 source mode, and indexes those in the requested
// format from best to worst.
capture_enumerate_modes :: proc(reader: ^IMFSourceReader, requested: Capture_Format, r: ^Renderer) -> int {
	count := 0
	source_count := 0
	available: Capture_Formats
	sync.atomic_store_explicit(&r.capture_mode_count, 0, .Relaxed)
	sync.atomic_store_explicit(&r.source_mode_count, 0, .Relaxed)
	for index in u32(0)..<MAX_CAPTURE_MODES {
		media_type: ^IMFMediaType
		if failed(reader.GetNativeMediaType(reader, MF_SOURCE_READER_FIRST_VIDEO_STREAM, index, &media_type)) do break
		attributes := cast(^IMFAttributes)media_type
		major, subtype: win32.GUID
		size, rate: u64
		valid := !failed(attributes.GetGUID(attributes, &MF_MT_MAJOR_TYPE, &major)) && major == MFMediaType_Video &&
			!failed(attributes.GetGUID(attributes, &MF_MT_SUBTYPE, &subtype)) &&
			!failed(attributes.GetUINT64(attributes, &MF_MT_FRAME_SIZE, &size)) &&
			!failed(attributes.GetUINT64(attributes, &MF_MT_FRAME_RATE, &rate))
		com_release(media_type)
		if !valid do continue
		format, known := capture_format_from_guid(subtype)
		if !known do continue
		mode := Capture_Mode {
			width = u32(size>>32), height = u32(size),
			fps_num = u32(rate>>32), fps_den = u32(rate),
			format = format,
			native_index = index,
		}
		if mode.height == 0 || mode.fps_num == 0 || mode.fps_den == 0 || u64(mode.width)*9 != u64(mode.height)*16 do continue
		available += {format}
		if source_count >= len(r.source_modes) do continue
		r.source_modes[source_count] = mode
		source_count += 1
		if format != requested || count >= len(r.capture_mode_indices) do continue

		insert := count
		for insert > 0 && mode_better(mode, capture_mode_at(r, insert-1), r.requested_width == 0) {
			r.capture_mode_indices[insert] = r.capture_mode_indices[insert-1]
			insert -= 1
		}
		r.capture_mode_indices[insert] = u16(source_count-1)
		count += 1
	}
	sync.atomic_store_explicit(&r.source_mode_count, u32(source_count), .Release)
	sync.atomic_store_explicit(&r.capture_mode_count, u32(count), .Release)
	sync.atomic_store_explicit(&r.capture_formats, available, .Release)
	return count
}

capture_mode_at :: proc(r: ^Renderer, index: int) -> Capture_Mode {
	return r.source_modes[int(r.capture_mode_indices[index])]
}

capture_format_from_guid :: proc(subtype: win32.GUID) -> (Capture_Format, bool) {
	switch subtype {
	case MFVideoFormat_NV12: return .NV12, true
	case MFVideoFormat_P010: return .P010, true
	case MFVideoFormat_YUY2: return .YUY2, true
	case MFVideoFormat_I420: return .I420, true
	case MFVideoFormat_RGB24: return .RGB24, true
	case MFVideoFormat_MJPG: return .MJPEG, true
	}
	return .NV12, false
}

capture_format_is_gpu :: proc(format: Capture_Format) -> bool {
	return format in CAPTURE_GPU_FORMATS
}

capture_format_available :: proc(r: ^Renderer, format: Capture_Format) -> bool {
	return format in sync.atomic_load_explicit(&r.capture_formats, .Acquire)
}

capture_resolution_available :: proc(r: ^Renderer, width, height: u32) -> bool {
	count := int(sync.atomic_load_explicit(&r.capture_mode_count, .Acquire))
	for i in 0..<count {
		mode := capture_mode_at(r, i)
		if mode.width == width && mode.height == height do return true
	}
	return false
}

capture_resolution_available_for_format :: proc(r: ^Renderer, format: Capture_Format, width, height: u32) -> bool {
	_, found := capture_best_mode(r, format, width, height)
	return found
}

// Picks the best enumerated source mode. A zero width matches any size; a nil
// format matches any format the GPU accepts directly.
capture_best_mode :: proc(r: ^Renderer, format: Maybe(Capture_Format), width, height: u32, prefer_uhd_60 := false) -> (best: Capture_Mode, found: bool) {
	count := int(sync.atomic_load_explicit(&r.source_mode_count, .Acquire))
	for mode in r.source_modes[:count] {
		wanted := capture_format_is_gpu(mode.format)
		if specific, ok := format.?; ok do wanted = mode.format == specific
		if !wanted || (width != 0 && (mode.width != width || mode.height != height)) do continue
		if !found || mode_better(mode, best, prefer_uhd_60) {
			best, found = mode, true
		}
	}
	return
}

capture_pick_auto_format :: proc(r: ^Renderer, width, height: u32) -> (Capture_Format, bool) {
	best, found := capture_best_mode(r, nil, width, height, width == 0)
	return best.format, found
}

// Texture size for a format before its session confirms a mode: the best
// enumerated mode, or the provisional 4K allocation when none is known yet.
capture_default_size :: proc(r: ^Renderer, format: Capture_Format, prefer_uhd_60: bool) -> (width, height: u32) {
	if best, found := capture_best_mode(r, format, 0, 0, prefer_uhd_60); found do return best.width, best.height
	return CAPTURE_AUTO_WIDTH, CAPTURE_AUTO_HEIGHT
}

capture_read_current_metadata :: proc(reader: ^IMFSourceReader, mode: ^Capture_Mode) {
	media_type: ^IMFMediaType
	if failed(reader.GetCurrentMediaType(reader, MF_SOURCE_READER_FIRST_VIDEO_STREAM, &media_type)) do return
	defer com_release(media_type)
	attributes := cast(^IMFAttributes)media_type
	nominal_range, yuv_matrix, stride: u32
	if !failed(attributes.GetUINT32(attributes, &MF_MT_VIDEO_NOMINAL_RANGE, &nominal_range)) {
		mode.range = .Full if nominal_range == 1 else .Limited if nominal_range == 2 else .Unknown
	}
	if !failed(attributes.GetUINT32(attributes, &MF_MT_YUV_MATRIX, &yuv_matrix)) do mode.yuv_matrix = yuv_matrix
	if !failed(attributes.GetUINT32(attributes, &MF_MT_DEFAULT_STRIDE, &stride)) do mode.stride = i32(stride)
}

mode_better :: proc(a, b: Capture_Mode, prefer_uhd_60 := false) -> bool {
	a_pixels := u64(a.width)*u64(a.height)
	b_pixels := u64(b.width)*u64(b.height)
	if a_pixels != b_pixels do return a_pixels > b_pixels
	if prefer_uhd_60 && a.width >= 3840 && a.height >= 2160 {
		// The 4K X advertises high-rate USB capture modes independently of the
		// HDMI timing. Requesting 4K144 for a 4K60 input only makes the card emit
		// duplicate samples. Prefer the highest rate at or below 60 Hz. If no
		// such mode exists, use the lowest advertised rate rather than asking the
		// card to synthesize still more frames.
		a_at_most_60 := u64(a.fps_num) <= 60*u64(a.fps_den)
		b_at_most_60 := u64(b.fps_num) <= 60*u64(b.fps_den)
		if a_at_most_60 != b_at_most_60 do return a_at_most_60
		if !a_at_most_60 {
			return u64(a.fps_num)*u64(b.fps_den) < u64(b.fps_num)*u64(a.fps_den)
		}
	}
	return u64(a.fps_num)*u64(b.fps_den) > u64(b.fps_num)*u64(a.fps_den)
}

// Keeps one capture frame per slot of a fixed frame-rate grid, by capture
// timestamp (100 ns), so a 30 FPS game in a 60 FPS signal loses only its HDMI
// repeats. Timestamps, not callback counts, keep the phase across lost frames;
// a period that is a whole multiple of the capture period within 1% (29.97 from
// 59.94) stays locked to the input. The grid rule is elga::FixedCadence's in the
// add-on; this one also fills a slot only once its frame is shown and starts a
// new grid after a restart or stall.
Frame_Limiter :: struct {
	fps: u32,
	nominal, period, tolerance, origin, last, last_slot: i64,
	seeded: bool,
}

frame_limiter_reset :: proc(l: ^Frame_Limiter, fps: u32, nominal: i64) {
	l^ = {fps = fps, nominal = max(nominal, 1)}
	l.period = max(VIDEO_TICKS_PER_SECOND/i64(max(fps, 1)), l.nominal)
	multiple := max(1, (l.period+l.nominal/2)/l.nominal)
	aligned := multiple*l.nominal
	if aligned >= l.period-l.period/100 && aligned <= l.period+l.period/100 do l.period = aligned
	l.tolerance = l.nominal/4
}

// Whether this frame falls in a slot that no frame has filled yet.
frame_limiter_accept :: proc(l: ^Frame_Limiter, timestamp: i64) -> bool {
	// The first frame, a restarted stream or a long stall starts a new grid.
	if !l.seeded || timestamp <= l.last || timestamp-l.last > 3*l.period do l.seeded, l.origin, l.last_slot = true, timestamp, -1
	l.last = timestamp
	return (timestamp-l.origin+l.tolerance)/l.period > l.last_slot
}

// Fills the frame's slot once it is actually shown. A frame that was dropped
// (busy slots, failed upload) leaves the slot open for its HDMI repeat.
frame_limiter_commit :: proc(l: ^Frame_Limiter, timestamp: i64) {
	if l.seeded do l.last_slot = max(l.last_slot, (timestamp-l.origin+l.tolerance)/l.period)
}

// Capture thread. False when the display limit drops this frame.
capture_frame_limit_accept :: proc(r: ^Renderer, timestamp: i64) -> bool {
	fps := sync.atomic_load_explicit(&r.frame_limit_fps, .Relaxed)
	l := &r.frame_limiter
	if fps == 0 {
		l.fps = 0
		return true
	}
	nominal := i64(VIDEO_TICKS_PER_SECOND/60)
	if r.mode.fps_num != 0 do nominal = VIDEO_TICKS_PER_SECOND*i64(max(r.mode.fps_den, 1))/i64(r.mode.fps_num)
	if l.fps != fps || l.nominal != nominal do frame_limiter_reset(l, fps, nominal)
	return frame_limiter_accept(l, timestamp)
}

capture_copy_sample :: proc(r: ^Renderer, sample: ^IMFSample, timestamp := i64(0)) {
	if !capture_frame_limit_accept(r, timestamp) {
		sync.atomic_add_explicit(&r.health.repeats_removed, 1, .Relaxed)
		return
	}
	// Drop a busy frame before querying COM buffers or merging software samples.
	index, acquired := video_slot_begin_write(r)
	if !acquired {
		sync.atomic_add_explicit(&r.health.busy_drops, 1, .Relaxed)
		return
	}
	ok := capture_upload_sample(r, sample, index) && capture_process_uploaded_frame(r, index)
	if !ok do sync.atomic_add_explicit(&r.health.upload_errors, 1, .Relaxed)
	// Failed uploads/conversions leave the previous frame current.
	if video_slot_end_write(r, index, ok, timestamp) {
		if r.frame_limiter.fps != 0 do frame_limiter_commit(&r.frame_limiter, timestamp)
		renderer_request_redraw(r)
	}
}

// Capture thread. Picks a slot that is neither the newest frame nor held by a
// reader, and whose last GPU read has completed. Returns false when every slot
// is busy; the frame is then dropped rather than waited for.
video_slot_begin_write :: proc(r: ^Renderer) -> (index: int, ok: bool) {
	completed := u64(0)
	if r.frame_fence != nil do completed = r.frame_fence.GetCompletedValue(r.frame_fence)
	sync.mutex_lock(&r.video_lock)
	defer sync.mutex_unlock(&r.video_lock)
	for &slot, i in r.video_slots {
		if slot.texture_11 == nil || slot.pinned || slot.writing || completed < slot.read do continue
		if i == r.video_latest && slot.written != 0 do continue
		slot.writing = true
		return i, true
	}
	return
}

// Capture thread. A successful frame signals the shared capture fence after the
// copy/conversion commands and becomes the newest frame; the render queue
// waits for that value on the GPU before reading it.
video_slot_end_write :: proc(r: ^Renderer, index: int, ok: bool, timestamp: i64) -> bool {
	ok := ok
	value := r.capture_fence_value + 1
	if ok {
		ok = r.capture_context_4 != nil && r.capture_fence_11 != nil &&
			!failed(r.capture_context_4.Signal(r.capture_context_4, r.capture_fence_11, value))
		// Submit the work so the render queue's wait can complete.
		if r.capture_context_11 != nil do r.capture_context_11.Flush(r.capture_context_11)
		if ok do r.capture_fence_value = value
	}
	sync.mutex_lock(&r.video_lock)
	defer sync.mutex_unlock(&r.video_lock)
	slot := &r.video_slots[index]
	slot.writing = false
	if ok {
		slot.written = value
		slot.timestamp = timestamp
		slot.arrival = video_now()
		// Numbered while the lock is held, so a reader that pins this slot
		// always sees the sequence of the frame it actually reads.
		slot.sequence = sync.atomic_add_explicit(&r.video_sequence, 1, .Release) + 1
		r.video_latest = index
	}
	return ok
}

// RGB24 arrives display-ready and is written straight to the shared slot.
capture_upload_target :: proc(r: ^Renderer, index: int) -> ^d3d11.IResource {
	return cast(^d3d11.IResource)r.video_slots[index].texture_11 if r.capture_format == .RGB24 else cast(^d3d11.IResource)r.capture_texture
}

capture_upload_sample :: proc(r: ^Renderer, sample: ^IMFSample, index: int) -> bool {
	count: u32
	if failed(sample.GetBufferCount(sample, &count)) || count == 0 do return false
	buffer: ^IMFMediaBuffer
	if count == 1 {
		if failed(sample.GetBufferByIndex(sample, 0, &buffer)) do return false
	} else {
		if failed(sample.ConvertToContiguousBuffer(sample, &buffer)) do return false
	}
	defer com_release(buffer)

	dxgi_buffer: ^IMFDXGIBuffer
	if !failed(buffer.QueryInterface(buffer, IID_IMFDXGIBuffer, cast(^rawptr)&dxgi_buffer)) {
		texture: ^d3d11.ITexture2D
		subresource: u32
		hr := dxgi_buffer.GetResource(dxgi_buffer, d3d11.ITexture2D_UUID, cast(^rawptr)&texture)
		if !failed(hr) do hr = dxgi_buffer.GetSubresourceIndex(dxgi_buffer, &subresource)
		com_release(dxgi_buffer)
		defer com_release(texture)
		if !failed(hr) && texture != nil do return capture_copy_texture(r, texture, subresource, index)
	}

	// Read 2D software surfaces in place. IMFMediaBuffer.Lock can allocate a
	// packed copy and copy it back on Unlock; a read-only 2D lock avoids that
	// work and supplies the actual surface pitch instead of media-type metadata.
	buffer_2d: ^IMF2DBuffer2
	if !failed(buffer.QueryInterface(buffer, IID_IMF2DBuffer2, cast(^rawptr)&buffer_2d)) {
		defer com_release(buffer_2d)
		scanline, buffer_start: ^u8
		stride: i32
		length: u32
		if !failed(buffer_2d.Lock2DSize(buffer_2d, MF2DBuffer_LockFlags_Read, &scanline, &stride, &buffer_start, &length)) {
			defer buffer_2d.Unlock2D(buffer_2d)
			data, pitch, valid := capture_upload_2d_data(r.capture_format, r.mode.width, r.mode.height, stride, scanline, buffer_start, length)
			if !valid do return false
			capture_upload_pixels(r, data, pitch, stride < 0, index)
			return true
		}
	}

	// Plain software buffers still use the contiguous fallback.
	data: ^u8
	max_length, current_length: u32
	if failed(buffer.Lock(buffer, &data, &max_length, &current_length)) do return false
	defer buffer.Unlock(buffer)
	if data == nil || current_length > max_length do return false
	pitch, valid := capture_upload_pitch(r.capture_format, r.mode.width, r.mode.height, r.mode.stride, current_length)
	if !valid do return false
	capture_upload_pixels(r, data, pitch, r.mode.stride < 0, index)
	return true
}

capture_copy_texture :: proc(r: ^Renderer, texture: ^d3d11.ITexture2D, subresource: u32, index: int) -> bool {
	desc: d3d11.TEXTURE2D_DESC
	texture.GetDesc(texture, &desc)
	if desc.MipLevels == 0 || u64(subresource) >= u64(desc.MipLevels)*u64(desc.ArraySize) do return false
	mip := subresource%desc.MipLevels
	if desc.Format != CAPTURE_FORMAT_DXGI[r.capture_format] ||
	   max(desc.Width>>mip, 1) < r.mode.width || max(desc.Height>>mip, 1) < r.mode.height {
		return false
	}
	// Decoder surfaces may include alignment padding beyond the image.
	box := d3d11.BOX{right = r.mode.width, bottom = r.mode.height, back = 1}
	r.capture_context_11.CopySubresourceRegion(r.capture_context_11, capture_upload_target(r, index), 0, 0, 0, 0, cast(^d3d11.IResource)texture, subresource, &box)
	r.video_slots[index].flipped = 0
	return true
}

capture_upload_pixels :: proc(r: ^Renderer, data: ^u8, pitch: u32, bottom_up: bool, index: int) {
	// SrcDepthPitch is unused for these 2D textures.
	r.capture_context_11.UpdateSubresource(r.capture_context_11, capture_upload_target(r, index), 0, nil, rawptr(data), pitch, 0)
	// Only the slot being written; readers see it once the frame is published.
	r.video_slots[index].flipped = 1 if r.capture_format == .RGB24 && bottom_up else 0
}

capture_upload_2d_data :: proc(format: Capture_Format, width, height: u32, stride: i32, scanline, buffer_start: ^u8, length: u32) -> (data: ^u8, pitch: u32, valid: bool) {
	if scanline == nil || buffer_start == nil || height == 0 || stride == 0 do return
	start_address := uintptr(buffer_start)
	scanline_address := uintptr(scanline)
	if scanline_address < start_address do return
	offset := u64(scanline_address-start_address)
	if offset > u64(length) do return
	if stride < 0 {
		// Lock2DSize returns the displayed top row, which is last in memory for
		// bottom-up RGB. Upload from the lowest row and let the shader flip it.
		preceding_rows := u64(abs(i64(stride)))*u64(height-1)
		if preceding_rows > offset do return
		offset -= preceding_rows
	}
	pitch, valid = capture_upload_pitch(format, width, height, stride, length-u32(offset))
	if valid do data = cast(^u8)(start_address+uintptr(offset))
	return
}

capture_process_uploaded_frame :: proc(r: ^Renderer, index: int) -> bool {
	if r.capture_format == .RGB24 do return true
	stream := d3d11.VIDEO_PROCESSOR_STREAM{Enable = true, pInputSurface = r.video_input_view}
	return !failed(r.video_context.VideoProcessorBlt(r.video_context, r.video_processor, r.video_slots[index].output_view, 0, 1, &stream))
}

capture_upload_pitch :: proc(format: Capture_Format, width, height: u32, stride: i32, length: u32) -> (u32, bool) {
	if width == 0 || height == 0 do return 0, false
	planar := format in CAPTURE_PLANAR_FORMATS
	if planar && (width%2 != 0 || height%2 != 0 || stride < 0) do return 0, false
	if format == .YUY2 && (width%2 != 0 || stride < 0) do return 0, false
	row_bytes := u64(width)*CAPTURE_FORMAT_UPLOAD_BYTES[format]
	pitch := u64(abs(i64(stride))) if stride != 0 else row_bytes
	rows := u64(height)
	if planar do rows += u64(height)/2
	// Only the final row's pixels must be readable; trailing padding need not
	// exist. Division avoids overflow for malformed dimensions and strides.
	if pitch < row_bytes || row_bytes > u64(length) do return 0, false
	if rows > 1 && pitch > (u64(length)-row_bytes)/(rows-1) do return 0, false
	return u32(pitch), true
}
