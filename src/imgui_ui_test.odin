package main

import "core:testing"
import "core:sync"
import win32 "core:sys/windows"
import imgui "../vendor/odin-imgui"

// Dear ImGui stores its current context globally, even for private contexts.
// Serialize these fixtures while the rest of the suite runs in parallel.
test_imgui_mutex: sync.Mutex

@(test)
imgui_bindings_match_compiled_library_test :: proc(t: ^testing.T) {
	// Regenerated bindings must agree with the vendored static library on the
	// version and on the layout of every struct shared across the boundary.
	testing.expect_value(t, imgui.GetVersion(), cstring(imgui.VERSION))
	testing.expect(t, imgui.DebugCheckVersionAndDataLayout(imgui.VERSION, size_of(imgui.IO), size_of(imgui.Style), size_of(imgui.Vec2), size_of(imgui.Vec4), size_of(imgui.DrawVert), size_of(imgui.DrawIdx)))
}

@(test)
imgui_focus_events_remain_bounded_without_rendering_test :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_imgui_mutex)
	defer sync.mutex_unlock(&test_imgui_mutex)
	previous_context := imgui.GetCurrentContext()
	ui_context := imgui.CreateContext()
	defer {
		imgui.DestroyContext(ui_context)
		imgui.SetCurrentContext(previous_context)
	}
	imgui.SetCurrentContext(ui_context)
	io := imgui.GetIO()
	ui := ImGui_State{ready = true}
	imgui.IO_AddMouseButtonEvent(io, 0, true)
	imgui.UpdateInputEvents(true)
	testing.expect(t, io.MouseDown[0])
	// Fullscreen can hide the overlay indefinitely, and minimized windows also
	// skip NewFrame. Focus notifications must not build an unbounded queue.
	for _ in 0..<10000 {
		imgui_ui_process_message(&ui, nil, win32.WM_KILLFOCUS, 0, 0)
		imgui_ui_process_message(&ui, nil, win32.WM_SETFOCUS, 0, 0)
	}
	testing.expect(t, ui_context.InputEventsQueue.Size <= 2)
	imgui_ui_flush_mouse_position(&ui, io)
	testing.expect(t, ui_context.InputEventsQueue.Size <= 2)
	imgui.UpdateInputEvents(false)
	testing.expect(t, !io.AppFocusLost)
	testing.expect(t, !io.MouseDown[0])
	testing.expect(t, !ui.focus_dirty && !ui.focus_lost)
	// Focus is applied before the first new click, so losing focus does not
	// discard a click delivered after the application is activated again.
	imgui_ui_process_message(&ui, nil, win32.WM_KILLFOCUS, 0, 0)
	imgui_ui_flush_mouse_position(&ui, io)
	imgui.UpdateInputEvents(false)
	testing.expect(t, io.AppFocusLost)
	imgui_ui_process_message(&ui, nil, win32.WM_SETFOCUS, 0, 0)
	imgui_ui_queue_mouse_button(&ui, io, 0, true, win32.MAKELPARAM(30, 40))
	imgui.UpdateInputEvents(false)
	testing.expect(t, !io.AppFocusLost)
	testing.expect(t, io.MouseDown[0])
	testing.expect_value(t, io.MousePos, imgui.Vec2{30, 40})
}

@(test)
imgui_mouse_input_order_test :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_imgui_mutex)
	defer sync.mutex_unlock(&test_imgui_mutex)
	// A private ImGui context exercises real event trickling without a window,
	// D3D device, or changing the application's global UI state.
	previous_context := imgui.GetCurrentContext()
	ui_context := imgui.CreateContext()
	defer {
		imgui.DestroyContext(ui_context)
		imgui.SetCurrentContext(previous_context)
	}
	imgui.SetCurrentContext(ui_context)
	io := imgui.GetIO()
	ui: ImGui_State
	imgui.IO_AddMousePosEvent(io, 10, 20)
	imgui.UpdateInputEvents(true)

	// Several events arrive before a render: move, press, move, release, move.
	// Each button must retain its own location when consumed on later frames.
	ui.mouse_pos, ui.mouse_dirty = {100, 120}, true
	imgui_ui_queue_mouse_button(&ui, io, 0, true, win32.MAKELPARAM(100, 120))
	ui.mouse_pos, ui.mouse_dirty = {130, 140}, true
	imgui_ui_queue_mouse_button(&ui, io, 0, false, win32.MAKELPARAM(130, 140))
	ui.mouse_pos, ui.mouse_dirty = {200, 220}, true
	imgui_ui_flush_mouse_position(&ui, io)

	imgui.UpdateInputEvents(true)
	testing.expect_value(t, io.MousePos, imgui.Vec2{100, 120})
	testing.expect(t, io.MouseDown[0])
	imgui.UpdateInputEvents(true)
	testing.expect_value(t, io.MousePos, imgui.Vec2{130, 140})
	testing.expect(t, !io.MouseDown[0])
	imgui.UpdateInputEvents(true)
	testing.expect_value(t, io.MousePos, imgui.Vec2{200, 220})
	testing.expect(t, !ui.mouse_dirty)

	// Button coordinates also work without a preceding move notification,
	// including negative client coordinates while dragging outside the window.
	imgui_ui_queue_mouse_button(&ui, io, 1, true, win32.MAKELPARAM(-12, -34))
	imgui.UpdateInputEvents(true)
	testing.expect_value(t, io.MousePos, imgui.Vec2{-12, -34})
	testing.expect(t, io.MouseDown[1])
}

@(test)
imgui_release_reaches_hidden_overlay_test :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_imgui_mutex)
	defer sync.mutex_unlock(&test_imgui_mutex)
	previous_context := imgui.GetCurrentContext()
	previous_visible := app.controls_visible
	ui_context := imgui.CreateContext()
	defer {
		imgui.DestroyContext(ui_context)
		imgui.SetCurrentContext(previous_context)
		app.controls_visible = previous_visible
	}
	imgui.SetCurrentContext(ui_context)
	io := imgui.GetIO()
	ui := ImGui_State{ready = true}

	// Press on the fullscreen bar, which then hides before the release.
	app.controls_visible = true
	imgui_ui_process_message(&ui, nil, win32.WM_LBUTTONDOWN, 0, win32.MAKELPARAM(10, 10))
	imgui.UpdateInputEvents(true)
	testing.expect(t, io.MouseDown[0])
	app.controls_visible = false
	imgui_ui_process_message(&ui, nil, win32.WM_LBUTTONUP, 0, win32.MAKELPARAM(10, 300))
	imgui_ui_process_message(&ui, nil, win32.WM_CAPTURECHANGED, 0, 0)
	testing.expect(t, !ui.capture_lost)
	imgui.UpdateInputEvents(true)
	testing.expect(t, !io.MouseDown[0])
	testing.expect(t, ui.held_buttons == {})

	// Canvas clicks on the hidden overlay are still ignored.
	imgui_ui_process_message(&ui, nil, win32.WM_RBUTTONDOWN, 0, win32.MAKELPARAM(10, 300))
	imgui_ui_process_message(&ui, nil, win32.WM_RBUTTONUP, 0, win32.MAKELPARAM(10, 300))
	testing.expect_value(t, ui_context.InputEventsQueue.Size, 0)
	testing.expect(t, ui.held_buttons == {})
}

@(test)
picture_drag_capture_loss_test :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_imgui_mutex)
	defer sync.mutex_unlock(&test_imgui_mutex)
	previous := imgui.GetCurrentContext()
	ui: ImGui_State
	defer {
		ui.ready = false // No DX12 backend in this fixture.
		imgui_ui_destroy(&ui)
		imgui.SetCurrentContext(previous)
	}
	if !testing.expect(t, imgui_ui_create_context(&ui, 144)) do return
	io := imgui.GetIO()
	io.BackendFlags += {.RendererHasTextures}
	io.DisplaySize = {960, 540}
	ui.ready, ui.menu_open = true, true
	ui.device.generation = 2
	r := Renderer{ready = true, capture_ready = 1, capture_generation = 2,
		edid = {device_generation = 2, device_valid = true}}
	r.capture_event = win32.CreateEventW(nil, false, false, nil)
	if !testing.expect(t, r.capture_event != nil) do return
	defer win32.CloseHandle(r.capture_event)
	r.edid.device.settings.picture[.Brightness] = {-100, 100, 5, 0, -20, true}
	ui.device.picture[.Brightness] = -20
	frame :: proc(ui: ^ImGui_State, r: ^Renderer) {
		imgui_ui_flush_mouse_position(ui, imgui.GetIO())
		imgui.NewFrame()
		imgui.PushFontFloat(ui.font, ui.font_size)
		imgui.SetNextWindowPos({0, 0}, .Always)
		imgui.SetNextWindowSize({714, 440}, .Always)
		imgui.Begin("##picture", nil, AUDIO_VOLUME_WINDOW_FLAGS)
		device_panel_picture(ui, r, &r.edid.device.settings)
		imgui.End()
		imgui.PopFont()
		imgui.EndFrame()
	}
	pos := win32.MAKELPARAM(475, 35)
	imgui.IO_AddMousePosEvent(io, 475, 35)
	frame(&ui, &r)
	for msg in ([?]win32.UINT{win32.WM_CAPTURECHANGED, win32.WM_CANCELMODE, win32.WM_KILLFOCUS, win32.WM_LBUTTONUP}) {
		imgui_ui_process_message(&ui, nil, win32.WM_LBUTTONDOWN, 0, pos)
		frame(&ui, &r)
		testing.expect(t, ui.device.picture[.Brightness] > 0 && r.edid.request_id == 0)
		imgui_ui_process_message(&ui, nil, msg, 0, pos)
		if msg == win32.WM_KILLFOCUS do imgui_ui_process_message(&ui, nil, win32.WM_SETFOCUS, 0, 0)
		frame(&ui, &r)
		testing.expect(t, ui.held_buttons == {} && !io.MouseDown[0])
		if msg != win32.WM_LBUTTONUP {
			testing.expect_value(t, ui.device.picture[.Brightness], -20)
			testing.expect_value(t, r.edid.request_id, u32(0))
		}
	}
	testing.expect(t, r.edid.request_id == 1 && r.edid.change.picture == .Brightness && r.edid.change.value > 0)
}

// The visible track is narrow, but the entire original row still accepts
// input. Dragging outside must reach both limits and commit exactly once.
@(test)
imgui_styled_slider_drag_test :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_imgui_mutex)
	defer sync.mutex_unlock(&test_imgui_mutex)
	previous := imgui.GetCurrentContext()
	ui: ImGui_State
	defer {
		imgui_ui_destroy(&ui)
		imgui.SetCurrentContext(previous)
	}
	if !testing.expect(t, imgui_ui_create_context(&ui, 144)) do return
	io := imgui.GetIO()
	io.BackendFlags += {.RendererHasTextures}
	io.DisplaySize = {480, 333}

	frame :: proc(ui: ^ImGui_State, value: ^i32) -> bool {
		imgui.NewFrame()
		imgui.PushFontFloat(ui.font, ui.font_size)
		imgui.SetNextWindowPos({0, 0}, .Always)
		imgui.SetNextWindowSize({330, 100}, .Always)
		imgui.Begin("##test_slider", nil, AUDIO_VOLUME_WINDOW_FLAGS)
		imgui.SetNextItemWidth(-1)
		ui_slider_int(ui, "##value", value, -100, 100)
		save := imgui.IsItemDeactivatedAfterEdit()
		imgui.End()
		imgui.PopFont()
		imgui.EndFrame()
		return save
	}
	value := i32(-90)
	imgui.IO_AddMousePosEvent(io, 165, 20)
	frame(&ui, &value)
	imgui.IO_AddMouseButtonEvent(io, 0, true)
	testing.expect(t, !frame(&ui, &value) && abs(value) <= 1)
	imgui.IO_AddMousePosEvent(io, 410, 125)
	testing.expect(t, !frame(&ui, &value) && value == 100)
	imgui.IO_AddMousePosEvent(io, 2, 125)
	testing.expect(t, !frame(&ui, &value) && value == -100)
	imgui.IO_AddMouseButtonEvent(io, 0, false)
	testing.expect(t, frame(&ui, &value))
	testing.expect(t, !frame(&ui, &value))
}

@(test)
imgui_dpi_round_trip_keeps_style_test :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_imgui_mutex)
	defer sync.mutex_unlock(&test_imgui_mutex)
	previous_context := imgui.GetCurrentContext()
	ui_context := imgui.CreateContext()
	defer {
		imgui.DestroyContext(ui_context)
		imgui.SetCurrentContext(previous_context)
	}
	imgui.SetCurrentContext(ui_context)
	style := imgui.GetStyle()
	style.FramePadding, style.ItemSpacing, style.WindowRounding = {10, 6}, {6, 6}, 7
	ui := ImGui_State{ctx = ui_context, dpi_scale = 1, base_style = style^}
	// Truncating relative rescales shrank the style on every monitor crossing.
	for _ in 0..<4 {
		imgui_ui_set_dpi(&ui, 144)
		testing.expect_value(t, ui.title_bar_px, u32(63))
		testing.expect_value(t, style.FramePadding, imgui.Vec2{15, 9})
		imgui_ui_set_dpi(&ui, 120)
		testing.expect_value(t, ui.title_bar_px, u32(53))
		imgui_ui_set_dpi(&ui, 96)
		testing.expect_value(t, ui.title_bar_px, u32(42))
	}
	testing.expect_value(t, style.FramePadding, imgui.Vec2{10, 6})
	testing.expect_value(t, style.ItemSpacing, imgui.Vec2{6, 6})
	testing.expect_value(t, style.WindowRounding, 7)
	imgui_ui_set_dpi(&ui, 192)
	testing.expect_value(t, style.FramePadding, imgui.Vec2{20, 12})
}

@(test)
capture_label_mode_change_test :: proc(t: ^testing.T) {
	label: UI_Capture_Label
	ui_capture_label_update(&label, 3840, 2160, 119.88)
	testing.expect_value(t, string(cstring(&label.with_fps[0])), "3840x2160  /  119.9 FPS")
	ui_capture_label_update(&label, 640, 480, 60)
	ui_capture_label_update(&label, 640, 480, 5)
	testing.expect_value(t, string(cstring(&label.resolution[0])), "640x480")
	testing.expect_value(t, string(cstring(&label.with_fps[0])), "640x480  /  5.0 FPS")
}
