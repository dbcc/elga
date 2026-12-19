package main

import "core:mem"
import "core:testing"
import win32 "core:sys/windows"
import d3d11 "vendor:directx/d3d11"
import d3d12 "vendor:directx/d3d12"

foreign import gpu_mfplat_lib "system:mfplat.lib"
foreign gpu_mfplat_lib {
	MFCreateSample :: proc "system" (sample: ^^IMFSample) -> win32.HRESULT ---
	MFCreateMemoryBuffer :: proc "system" (length: u32, buffer: ^^IMFMediaBuffer) -> win32.HRESULT ---
	MFCreate2DMediaBuffer :: proc "system" (width, height, fourcc: u32, bottom_up: win32.BOOL, buffer: ^^IMFMediaBuffer) -> win32.HRESULT ---
	MFCreateDXGISurfaceBuffer :: proc "system" (iid: ^win32.GUID, surface: ^win32.IUnknown, subresource: u32, bottom_up: win32.BOOL, buffer: ^^IMFMediaBuffer) -> win32.HRESULT ---
}

// Opt in on a Windows machine with a D3D12 GPU that also offers D3D11 video
// processing. Uses synthetic black/gradient frames and a hidden window; no
// capture card or audio device is needed.
when #config(ELGA_GPU_TESTS, false) {
	@(test)
	capture_gpu_roundtrip_test :: proc(t: ^testing.T) {
		capture_gpu_roundtrip(t)
	}
}

// Opens the current back buffer for recording a test frame.
test_frame_begin :: proc(t: ^testing.T, r: ^Renderer) -> (index: u32, ok: bool) {
	index = r.swap_chain.GetCurrentBackBufferIndex(r.swap_chain)
	if !testing.expect(t, renderer_wait_idle(r) && renderer_begin_commands(r, index)) do return
	list := r.command_list
	d3d12_transition(list, r.back_buffers[index], d3d12.RESOURCE_STATE_PRESENT, {.RENDER_TARGET})
	rtv := renderer_rtv(r, index)
	list.OMSetRenderTargets(list, 1, &rtv, false, nil)
	heaps := [1]^d3d12.IDescriptorHeap{r.srv_heap}
	list.SetDescriptorHeaps(list, 1, &heaps[0])
	clear := [4]f32{0, 0, 0, 1}
	list.ClearRenderTargetView(list, rtv, &clear, 0, nil)
	return index, true
}

// Copies the back buffer to a mapped readback buffer and submits the frame.
// The caller releases the returned buffer.
test_frame_read :: proc(t: ^testing.T, r: ^Renderer, index: u32, slot: int) -> (buffer: ^d3d12.IResource, pixels: [^]u8, pitch: u32, ok: bool) {
	list := r.command_list
	back_buffer := r.back_buffers[index]
	desc: d3d12.RESOURCE_DESC
	back_buffer.GetDesc(back_buffer, &desc)
	footprint: d3d12.PLACED_SUBRESOURCE_FOOTPRINT
	total: u64
	r.device.GetCopyableFootprints(r.device, &desc, 0, 1, 0, &footprint, nil, nil, &total)
	heap := d3d12.HEAP_PROPERTIES{Type = .READBACK}
	buffer_desc := d3d12_buffer_desc(total)
	if !testing.expect(t, !failed(r.device.CreateCommittedResource(r.device, &heap, {}, &buffer_desc, {.COPY_DEST}, nil, d3d12.IResource_UUID, cast(^rawptr)&buffer))) do return
	d3d12_transition(list, back_buffer, {.RENDER_TARGET}, {.COPY_SOURCE})
	destination := d3d12.TEXTURE_COPY_LOCATION{pResource = buffer, Type = .PLACED_FOOTPRINT}
	destination.PlacedFootprint = footprint
	source := d3d12.TEXTURE_COPY_LOCATION{pResource = back_buffer, Type = .SUBRESOURCE_INDEX}
	list.CopyTextureRegion(list, &destination, 0, 0, 0, &source, nil)
	d3d12_transition(list, back_buffer, {.COPY_SOURCE}, d3d12.RESOURCE_STATE_PRESENT)
	if !testing.expect(t, renderer_submit_commands(r, index, slot) && renderer_wait_idle(r)) do return
	data: rawptr
	if !testing.expect(t, !failed(buffer.Map(buffer, 0, nil, &data))) do return
	return buffer, cast([^]u8)(uintptr(data)+uintptr(footprint.Offset)), footprint.Footprint.RowPitch, true
}

capture_gpu_roundtrip :: proc(t: ^testing.T) {
	if !testing.expect(t, !failed(win32.CoInitializeEx(nil, .MULTITHREADED))) do return
	defer win32.CoUninitialize()
	if !testing.expect(t, !failed(MFStartup(MF_VERSION, MFSTARTUP_FULL))) do return
	defer MFShutdown()
	hwnd := test_renderer_window(t)
	if hwnd == nil do return
	defer win32.DestroyWindow(hwnd)
	r := Renderer{hwnd = hwnd}
	defer renderer_destroy(&r)
	// 32x18 is 16:9, so the video fills the back buffer one texel per pixel.
	if !testing.expect(t, renderer_create_device_objects(&r, 32, 18)) do return
	video_pipeline_bind(&r)
	defer testing.expect_value(t, renderer_debug_messages(&r), 0)
	for path_format in 0..<CAPTURE_FORMAT_COUNT*3+1 {
		gpu_surface := path_format >= CAPTURE_FORMAT_COUNT && path_format < CAPTURE_FORMAT_COUNT*2
		software_2d := path_format >= CAPTURE_FORMAT_COUNT*2
		bottom_up := path_format == CAPTURE_FORMAT_COUNT*3
		format := Capture_Format(path_format%CAPTURE_FORMAT_COUNT)
		if bottom_up do format = .RGB24
		r.capture_format = format
		r.mode.width, r.mode.height = 32, 18
		r.mode.yuv_matrix = 1
		r.mode.range = .Limited
		r.video_sequence = 0
		if !testing.expect(t, video_resources_create(&r, format, 32, 18)) do return
		defer video_resources_release(&r)
		video_processor_set_color(&r)
		// GPU sources deliberately have padding on both axes.
		source_width := 64 if gpu_surface else 32
		source_height := 32 if gpu_surface else 18
		source_pixels := source_width*source_height
		pixels: [64*32*4]byte
		length := source_pixels*3/2
		switch format {
		case .NV12, .I420, .MJPEG:
			for i in 0..<length do pixels[i] = 16 if i < source_pixels else 128
		case .P010:
			length *= 2
			for i := 1; i < length; i += 2 do pixels[i] = 16 if i < source_pixels*2 else 128
		case .YUY2:
			length = source_pixels*2
			for i in 0..<length do pixels[i] = 16 if i%2 == 0 else 128
		case .RGB24:
			length = source_pixels*4
			for i := 0; i < length; i += 4 {
				row := u8(i/(source_width*4))
				pixels[i], pixels[i+1], pixels[i+2], pixels[i+3] = 20+row, 40+row, 60+row, 255
			}
		}
		buffer: ^IMFMediaBuffer
		defer com_release(buffer)
		if gpu_surface {
			source: ^d3d11.ITexture2D
			source_desc := d3d11.TEXTURE2D_DESC{
				Width = u32(source_width), Height = u32(source_height), MipLevels = 1, ArraySize = 1,
				Format = CAPTURE_FORMAT_DXGI[format], SampleDesc = {Count = 1}, Usage = .DEFAULT,
			}
			pitch, valid := capture_upload_pitch(format, u32(source_width), u32(source_height), 0, u32(length))
			if !testing.expect(t, valid) do return
			initial := d3d11.SUBRESOURCE_DATA{pSysMem = &pixels[0], SysMemPitch = pitch}
			if !testing.expect(t, !failed(r.capture_device_11.CreateTexture2D(r.capture_device_11, &source_desc, &initial, &source))) do return
			defer com_release(source)
			if !testing.expect(t, !failed(MFCreateDXGISurfaceBuffer(d3d11.ITexture2D_UUID, cast(^win32.IUnknown)source, 0, false, &buffer))) do return
		} else if software_2d {
			fourcc := MFVideoFormat_NV12.Data1
			switch format {
			case .P010: fourcc = MFVideoFormat_P010.Data1
			case .YUY2: fourcc = MFVideoFormat_YUY2.Data1
			case .RGB24: fourcc = MFVideoFormat_ARGB32.Data1
			case .NV12, .I420, .MJPEG:
			}
			if !testing.expect(t, !failed(MFCreate2DMediaBuffer(u32(source_width), u32(source_height), fourcc, win32.BOOL(bottom_up), &buffer))) do return
			buffer_2d: ^IMF2DBuffer2
			if !testing.expect(t, !failed(buffer.QueryInterface(buffer, IID_IMF2DBuffer2, cast(^rawptr)&buffer_2d))) do return
			defer com_release(buffer_2d)
			scanline, buffer_start: ^u8
			stride: i32
			buffer_length: u32
			if !testing.expect(t, !failed(buffer_2d.Lock2DSize(buffer_2d, MF2DBuffer_LockFlags_Write, &scanline, &stride, &buffer_start, &buffer_length))) do return
			row_bytes, valid := capture_upload_pitch(format, u32(source_width), u32(source_height), 0, u32(length))
			if !testing.expect(t, valid) {
				buffer_2d.Unlock2D(buffer_2d)
				return
			}
			for row in 0..<length/int(row_bytes) {
				destination := mem.ptr_offset(scanline, row*int(stride))
				mem.copy_non_overlapping(destination, &pixels[row*int(row_bytes)], int(row_bytes))
			}
			buffer_2d.Unlock2D(buffer_2d)
			// Surface pitch must win over stale/default media-type metadata.
			r.mode.stride = 1
		} else {
			if !testing.expect(t, !failed(MFCreateMemoryBuffer(u32(length), &buffer))) do return
			data: ^u8
			if !testing.expect(t, !failed(buffer.Lock(buffer, &data, nil, nil))) do return
			mem.copy_non_overlapping(data, &pixels[0], length)
			buffer.Unlock(buffer)
			buffer.SetCurrentLength(buffer, u32(length))
		}
		sample: ^IMFSample
		if !testing.expect(t, !failed(MFCreateSample(&sample))) do return
		defer com_release(sample)
		if !testing.expect(t, !failed(sample.AddBuffer(sample, buffer))) do return
		capture_copy_sample(&r, sample)
		testing.expect_value(t, r.video_sequence, u64(1))
		testing.expect_value(t, r.video_slots[r.video_latest].flipped, u32(1) if bottom_up else u32(0))
		r.mode.stride = 0
		// An unpresented frame does not block capture: the next one takes
		// another slot and becomes the newest.
		capture_copy_sample(&r, sample)
		testing.expect_value(t, r.video_sequence, u64(2))
		for repaint in 0..<2 {
			// A repaint must draw the same completed frame without another capture.
			index, began := test_frame_begin(t, &r)
			if !began do return
			sequence, slot := video_pipeline_draw(&r)
			testing.expectf(t, sequence == 2 && slot == r.video_latest, "repaint %d drew %d from slot %d", repaint, sequence, slot)
			readback_buffer, readback, pitch, read := test_frame_read(t, &r, index, slot)
			if !read do return
			defer com_release(readback_buffer)
			if repaint == 1 do continue
			for y in 0..<18 {
				for x in 0..<32 {
					offset := y*int(pitch)+x*4
					// The back buffer is RGBA; the RGB24 source rows are 60/40/20+row.
					for channel in 0..<3 {
						expected := (3-channel)*20+y if format == .RGB24 else 0
						if !testing.expect(t, abs(int(readback[offset+channel])-expected) <= 1) do return
					}
				}
			}
		}
	}
}
