package main

import "core:sync"
import "core:testing"
import win32 "core:sys/windows"
import imgui "../vendor/odin-imgui"

@(test)
settings_fit_window_test :: proc(t: ^testing.T) {
	for scale in ([?]f32{1, 1.25, 1.5, 2}) {
		bar_width := MIN_CLIENT_W*scale
		volume_width := AUDIO_VOLUME_FLYOUT_WIDTH*scale
		speaker := (TITLE_BAR_DRAG_WIDTH+UI_ICON_BUTTON_SIZE+TITLE_BAR_ITEM_SPACING)*scale
		volume_pos := title_bar_popup_pos(speaker, volume_width, bar_width, scale)
		testing.expect(t, volume_pos.x >= 6*scale && volume_pos.x+volume_width <= bar_width-6*scale)
		testing.expect(t, volume_pos.y > TITLE_BAR_HEIGHT*scale)
		for page in Settings_Page {
			for width in ([?]f32{MIN_CLIENT_W, 512, 640, 1920}) {
				height := (MIN_CLIENT_H+TITLE_BAR_HEIGHT)*scale
				pos, size := settings_bounds(page, width*scale, height, scale)
				testing.expect(t, pos.x >= 6*scale && pos.y >= TITLE_BAR_HEIGHT*scale)
				testing.expect(t, size.x >= (MIN_CLIENT_W-12)*scale && size.y >= 160*scale)
				testing.expect(t, pos.x+size.x <= width*scale-6*scale && pos.y+size.y <= height-6*scale)
			}
		}
	}
}

// Exercise the real popup and its child windows with synthetic mouse events.
// No renderer backend or capture worker is attached.
@(test)
settings_navigation_test :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_imgui_mutex)
	defer sync.mutex_unlock(&test_imgui_mutex)
	previous_context := imgui.GetCurrentContext()
	previous_visible, previous_hwnd, previous_fullscreen := app.controls_visible, app.hwnd, app.fullscreen
	hwnd := test_renderer_window(t)
	if hwnd == nil do return
	defer win32.DestroyWindow(hwnd)
	app.hwnd = hwnd
	ui: ImGui_State
	defer {
		imgui_ui_destroy(&ui)
		imgui.SetCurrentContext(previous_context)
		app.controls_visible, app.hwnd, app.fullscreen = previous_visible, previous_hwnd, previous_fullscreen
	}
	if !testing.expect(t, imgui_ui_create_context(&ui, 96)) do return
	io := imgui.GetIO()
	io.BackendFlags += {.RendererHasTextures}
	app.controls_visible = true
	r := Renderer{ready = true, width = MIN_CLIENT_W, height = MIN_CLIENT_H+TITLE_BAR_HEIGHT, capture_ready = 1, capture_generation = 1}
	r.capture_event = win32.CreateEventW(nil, false, false, nil)
	if !testing.expect(t, r.capture_event != nil) do return
	defer win32.CloseHandle(r.capture_event)

	frames :: proc(ui: ^ImGui_State, r: ^Renderer, count := 1) {
		imgui.GetIO().DisplaySize = {f32(r.width), f32(r.height)}
		for _ in 0..<count {
			imgui.NewFrame()
			imgui.PushFontFloat(ui.font, ui.font_size)
			imgui_build_overlay(ui, r)
			imgui.PopFont()
			imgui.EndFrame()
		}
	}
	click :: proc(ui: ^ImGui_State, r: ^Renderer, x, y: f32, button := i32(0), after_release := 4) {
		io := imgui.GetIO()
		imgui.IO_AddMousePosEvent(io, x, y)
		frames(ui, r)
		imgui.IO_AddMouseButtonEvent(io, button, true)
		frames(ui, r)
		imgui.IO_AddMouseButtonEvent(io, button, false)
		frames(ui, r, after_release)
	}

	expect_action :: proc(t: ^testing.T, action: UI_Action, value := 0) {
		msg: win32.MSG
		if !testing.expect(t, bool(win32.PeekMessageW(&msg, app.hwnd, UI_ACTION_MESSAGE, UI_ACTION_MESSAGE, win32.PM_REMOVE))) do return
		testing.expect_value(t, msg.wParam, win32.WPARAM(action))
		testing.expect_value(t, msg.lParam, win32.LPARAM(value))
	}

	frames(&ui, &r)
	click(&ui, &r, 145, 20) // Settings
	testing.expect(t, ui.menu_open && ui.settings_page == .Home)
	testing.expect_value(t, r.edid.request_id, u32(0))
	click(&ui, &r, 75, 96) // Device settings
	testing.expect(t, ui.menu_open && ui.settings_page == .Device)
	testing.expect(t, r.edid.request_kind == .Refresh && r.edid.request_id == 1)
	r.edid.request_kind = .None
	ui.device.gain = 207
	imgui.IO_AddMousePosEvent(io, 95, 155)
	frames(&ui, &r)
	imgui.IO_AddMouseWheelEvent(io, 0, -6)
	frames(&ui, &r, 3)
	click(&ui, &r, 40, 70) // Back stays visible even on a short window.
	testing.expect(t, ui.menu_open && ui.settings_page == .Home)
	click(&ui, &r, 75, 96)
	testing.expect(t, r.edid.request_kind == .Refresh && r.edid.request_id == 2)
	testing.expect_value(t, ui.device.gain, i32(0))

	ui.close_menus = true
	frames(&ui, &r, 2)
	testing.expect(t, !ui.menu_open)
	// The volume flyout stays open during the short crossing from the
	// speaker. The output shortcut takes its place without leaving both up.
	imgui.IO_AddMousePosEvent(io, 110, 20)
	frames(&ui, &r, 24)
	testing.expect(t, ui.audio_volume_open && ui.menu_open)
	imgui.IO_AddMousePosEvent(io, 111, 43)
	frames(&ui, &r, 3)
	imgui.IO_AddMousePosEvent(io, 150, 90)
	frames(&ui, &r, 20)
	testing.expect(t, ui.audio_volume_open && ui.menu_open)
	click(&ui, &r, 110, 20, 1) // Speaker shortcut
	testing.expect(t, ui.menu_open && ui.settings_page == .Output && !ui.audio_volume_open)
	click(&ui, &r, 40, 70)
	testing.expect(t, ui.menu_open && ui.settings_page == .Home)
	click(&ui, &r, 2, 180) // Outside
	testing.expect(t, !ui.menu_open)

	// The regular fullscreen overlay posts actions to the window. Inspect
	// them without applying any preferences or reconfiguring hardware.
	r.width, r.height = 1280, 720
	app.fullscreen = true
	frames(&ui, &r, 2)
	click(&ui, &r, 145, 20)
	click(&ui, &r, 205, 127) // Resolution disabled while a read is pending.
	testing.expect(t, ui.menu_open && ui.settings_page == .Home)
	click(&ui, &r, 205, 218)
	expect_action(t, .Video_Game_30_FPS)
	testing.expect(t, ui.menu_open && ui.settings_page == .Home)
	r.edid.request_kind = .None
	r.source_modes[0] = {width = 1920, height = 1080}
	r.capture_mode_count = 1
	click(&ui, &r, 205, 127)
	testing.expect(t, ui.menu_open && ui.settings_page == .Resolution)
	click(&ui, &r, 205, 152)
	expect_action(t, .Resolution, 1920<<32 | 1080)
	testing.expect(t, !ui.menu_open)
	click(&ui, &r, 110, 20, 1)
	click(&ui, &r, 205, 112)
	expect_action(t, .Output, 0)
	testing.expect(t, !ui.menu_open)

	// 150% fullscreen uses physical pixels, including the extreme corner
	// of the Close button. The title bar must not inherit popup padding.
	r.width, r.height = 1920, 1080
	imgui_ui_set_dpi(&ui, 144)
	frames(&ui, &r, 2)
	testing.expect_value(t, ui.title_bar_px, u32(63))
	click(&ui, &r, 1919, 0)
	expect_action(t, .Close)
	click(&ui, &r, 217, 31, after_release = 2)
	testing.expect(t, ui.menu_open && ui.settings_page == .Home)
	// ImGui measures an auto-sized popup on release. The very next
	// frame should already have room for the entire menu.
	stack := &ui.ctx.OpenPopupStack
	if !testing.expect(t, stack.Size == 1 && stack.Data.Window_ != nil) do return
	first_height := stack.Data.Window_.Size.y
	testing.expect(t, first_height > 500)
	frames(&ui, &r, 2)
	testing.expect_value(t, stack.Data.Window_.Size.y, first_height)
	click(&ui, &r, 285, 460) // Window options
	testing.expect(t, ui.menu_open && ui.settings_page == .Window)
	click(&ui, &r, 270, 258)
	expect_action(t, .FPS_Visible)
	// Moving an open menu to a smaller display keeps Back reachable.
	imgui_ui_set_dpi(&ui, 96)
	r.width, r.height = MIN_CLIENT_W, MIN_CLIENT_H+TITLE_BAR_HEIGHT
	frames(&ui, &r, 3)
	click(&ui, &r, 40, 70)
	testing.expect(t, ui.menu_open && ui.settings_page == .Home)
	imgui_ui_set_dpi(&ui, 144)
	r.width, r.height = 480, 333
	frames(&ui, &r, 3)
	click(&ui, &r, 107, 145)
	testing.expect(t, ui.menu_open && ui.settings_page == .Device)
	testing.expect(t, r.edid.request_id == 3 && r.edid.request_kind == .Refresh)
	click(&ui, &r, 415, 105) // Disabled while the opening read is pending.
	testing.expect(t, r.edid.request_id == 3 && !ui.device.refresh_requested)
	r.edid.request_kind = .None
	click(&ui, &r, 415, 105)
	testing.expect(t, r.edid.request_id == 4 && r.edid.request_kind == .Refresh)
	ui.close_menus = true
	frames(&ui, &r)
	testing.expect(t, !ui.menu_open)
	click(&ui, &r, 170, 31, 1)
	testing.expect(t, ui.menu_open && ui.settings_page == .Output)
	click(&ui, &r, 138, 168)
	expect_action(t, .Output)
	testing.expect(t, !ui.menu_open)
}
