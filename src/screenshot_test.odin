package main

import "base:runtime"
import "core:c"
import "core:os"
import "core:testing"
import "core:time"
import win32 "core:sys/windows"
import d3d11 "vendor:directx/d3d11"
import stbi "vendor:stb/image"

@(test)
screenshot_native_color_orientation_and_padding_test :: proc(t: ^testing.T) {
	// Device alpha and padded bytes must never make it into the opaque image.
	source := [24]u8{3, 2, 1, 0, 6, 5, 4, 128, 99, 99, 99, 99, 9, 8, 7, 255, 12, 11, 10, 0, 77, 77, 77, 77}
	for flipped in ([2]bool{false, true}) {
		actual: [12]u8
		for y in 0..<u32(2) do screenshot_copy_rgb_row(actual[int(y)*6:][:6], &source[0], 12, 2, 2, y, flipped)
		expected := [12]u8{7, 8, 9, 10, 11, 12, 1, 2, 3, 4, 5, 6} if flipped else [12]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12}
		for value, index in actual do testing.expect_value(t, value, expected[index])
	}
}

@(test)
screenshot_rejects_invalid_or_excessive_dimensions_test :: proc(t: ^testing.T) {
	testing.expect(t, screenshot_dimensions_valid(3840, 2160))
	testing.expect(t, screenshot_dimensions_valid(7680, 4320))
	for dimensions in ([5][2]u32{{0, 2160}, {3840, 0}, {0xffffffff, 2}, {16384, 16384}, {16385, 1}}) {
		testing.expect(t, !screenshot_dimensions_valid(dimensions[0], dimensions[1]))
	}
}

@(test)
screenshot_requests_are_bounded_and_no_frame_is_not_saved_test :: proc(t: ^testing.T) {
	s: Screenshot_State
	r: Renderer
	testing.expect(t, !screenshot_request(&s, &r))
	testing.expect_value(t, s.status, Screenshot_Status.Unavailable)
	testing.expect(t, !screenshot_update(&s, &r))
	for status in ([3]Screenshot_Status{.Waiting, .Reading, .Saving}) {
		s.status = status
		testing.expect(t, !screenshot_request(&s, &r))
		testing.expect_value(t, s.status, status)
	}
	// A reconnect cancels a queued readback before any renderer pointers are
	// accessed. No old frame can be labelled as a screenshot of a new session.
	s.status = .Waiting
	s.capture_generation = 1
	r.ready = true
	r.capture_ready = 1
	r.capture_generation = 2
	testing.expect(t, screenshot_update(&s, &r))
	testing.expect_value(t, s.error, Screenshot_Error.Capture_Changed)
	screenshot_destroy(&s)
	testing.expect_value(t, s.status, Screenshot_Status.Idle)
}

@(test)
screenshot_file_collision_preserves_existing_capture_test :: proc(t: ^testing.T) {
	directory, directory_error := os.make_directory_temp("", "elga-shot-ü-*", context.allocator)
	if !testing.expect(t, directory_error == nil) do return
	defer delete(directory)
	defer os.remove(directory)
	stamp := time.now()
	first, first_path := screenshot_open_unique(directory, stamp)
	if !testing.expect(t, first != win32.INVALID_HANDLE) do return
	defer delete(first_path, runtime.heap_allocator())
	defer os.remove(first_path)
	sentinel := [4]u8{1, 2, 3, 4}
	written: u32
	testing.expect(t, bool(win32.WriteFile(first, &sentinel[0], len(sentinel), &written, nil)))
	win32.CloseHandle(first)
	second, second_path := screenshot_open_unique(directory, stamp)
	if !testing.expect(t, second != win32.INVALID_HANDLE) do return
	win32.CloseHandle(second)
	defer delete(second_path, runtime.heap_allocator())
	defer os.remove(second_path)
	testing.expect(t, first_path != second_path)
	data, read_error := os.read_entire_file(first_path, context.allocator)
	if !testing.expect(t, read_error == nil) do return
	defer delete(data)
	if !testing.expect_value(t, len(data), len(sentinel)) do return
	for value, index in data do testing.expect_value(t, value, sentinel[index])
}

@(test)
screenshot_png_native_dimensions_and_lossless_pixels_test :: proc(t: ^testing.T) {
	directory, directory_error := os.make_directory_temp("", "elga-png-*", context.allocator)
	if !testing.expect(t, directory_error == nil) do return
	defer delete(directory)
	defer os.remove(directory)
	job: Screenshot_Job
	job.file, job.path = screenshot_open_unique(directory, time.now())
	if !testing.expect(t, job.file != win32.INVALID_HANDLE) do return
	defer delete(job.path, runtime.heap_allocator())
	defer os.remove(job.path)
	job.write_ok = true
	pixels := [18]u8{255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 128, 129, 130, 255, 255, 255}
	result := stbi.write_png_to_func(screenshot_write_callback, &job, 3, 2, 3, &pixels[0], 9)
	win32.CloseHandle(job.file)
	if !testing.expect(t, result != 0 && job.write_ok) do return
	encoded, read_error := os.read_entire_file(job.path, context.allocator)
	if !testing.expect(t, read_error == nil) do return
	defer delete(encoded)
	width, height, channels: c.int
	decoded := stbi.load_from_memory(raw_data(encoded), c.int(len(encoded)), &width, &height, &channels, 3)
	if !testing.expect(t, decoded != nil) do return
	defer stbi.image_free(decoded)
	testing.expect_value(t, width, c.int(3))
	testing.expect_value(t, height, c.int(2))
	testing.expect_value(t, channels, c.int(3))
	for value, index in pixels do testing.expect_value(t, decoded[index], value)
}

when #config(ELGA_GPU_TESTS, false) {
	@(test)
	screenshot_gpu_copies_native_surface_without_display_scaling_test :: proc(t: ^testing.T) {
		screenshot_gpu_copies_native_surface_without_display_scaling(t)
	}
}

screenshot_gpu_copies_native_surface_without_display_scaling :: proc(t: ^testing.T) {
	hwnd := test_renderer_window(t)
	if hwnd == nil do return
	defer win32.DestroyWindow(hwnd)
	r := Renderer{hwnd = hwnd}
	defer renderer_destroy(&r)
	if !testing.expect(t, renderer_create_device_objects(&r, 640, 480)) do return
	defer testing.expect_value(t, renderer_debug_messages(&r), 0)
	r.capture_format = .RGB24
	if !testing.expect(t, video_resources_create(&r, .RGB24, 4, 2)) do return
	r.ready = true
	r.capture_ready = 1
	r.video_sequence = 1
	source := [32]u8{3, 2, 1, 0, 6, 5, 4, 0, 9, 8, 7, 0, 12, 11, 10, 0, 15, 14, 13, 0, 18, 17, 16, 0, 21, 20, 19, 0, 24, 23, 22, 0}
	// Publish a frame exactly as the capture thread does.
	index, acquired := video_slot_begin_write(&r)
	if !testing.expect(t, acquired) do return
	r.capture_context_11.UpdateSubresource(r.capture_context_11, cast(^d3d11.IResource)r.video_slots[index].texture_11, 0, nil, &source[0], 16, 0)
	r.video_slots[index].flipped = 1
	if !testing.expect(t, video_slot_end_write(&r, index, true, 0)) do return
	s: Screenshot_State
	defer screenshot_destroy(&s)
	if !testing.expect(t, screenshot_request(&s, &r)) do return
	start := time.now()
	for s.status == .Waiting && time.since(start) < SCREENSHOT_READBACK_TIMEOUT {
		screenshot_update(&s, &r)
		if s.status == .Waiting do time.sleep(time.Millisecond)
	}
	if !testing.expect_value(t, s.status, Screenshot_Status.Reading) do return
	testing.expect_value(t, s.width, u32(4))
	testing.expect_value(t, s.height, u32(2))
	testing.expect(t, s.vertical_flip)
	// Inspect only the private GPU copy, without saving a test image in the
	// user's Pictures folder or asking the screenshot worker to write it.
	for !renderer_fence_done(&r, s.fence_value) && time.since(start) < SCREENSHOT_READBACK_TIMEOUT do time.sleep(time.Millisecond)
	if !testing.expect(t, renderer_fence_done(&r, s.fence_value)) do return
	data: rawptr
	if !testing.expect(t, !failed(s.readback.Map(s.readback, 0, nil, &data))) do return
	s.mapped = true
	readback := cast([^]u8)(uintptr(data)+uintptr(s.footprint.Offset))
	pitch := int(s.footprint.Footprint.RowPitch)
	for y in 0..<2 {
		row := readback[y*pitch:y*pitch+16]
		for value, x in row do testing.expect_value(t, value, source[y*16+x])
	}
	// Screenshot readback is observational: the frame stays the newest one and
	// remains available to the renderer.
	pinned, pinned_ok := video_slot_pin(&r)
	if !testing.expect(t, pinned_ok && pinned == index) do return
	video_slot_unpin(&r, pinned, 0)
	// The readback buffer stays valid across a capture reconnect.
	video_resources_release(&r)
	r.capture_generation += 1
	testing.expect(t, screenshot_update(&s, &r))
	testing.expect_value(t, s.error, Screenshot_Error.Capture_Changed)
	testing.expect(t, s.readback == nil && s.list == nil && !s.mapped)
}
