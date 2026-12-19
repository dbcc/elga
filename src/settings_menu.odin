package main

import "core:fmt"
import "core:sync"
import imgui "../vendor/odin-imgui"

Settings_Page :: enum {
	Home,
	Device,
	Resolution,
	Format,
	Enhancements,
	Output,
	Window,
	Health,
}

@(rodata)
SETTINGS_TITLE := [Settings_Page]cstring{
	.Home         = "Settings",
	.Device       = "Device settings",
	.Resolution   = "Resolution",
	.Format       = "Color format",
	.Enhancements = "Video enhancements",
	.Output       = "Audio output",
	.Window       = "Window options",
	.Health       = "Capture health",
}

settings_bounds :: proc(page: Settings_Page, width, height, s: f32) -> (pos, size: imgui.Vec2) {
	w := f32(358)
	if page == .Enhancements || page == .Output do w = 398
	if page == .Device || page == .Health do w = 474
	w = min(w*s, width-12*s)
	anchor := title_bar_controls_end(s)-UI_ICON_BUTTON_SIZE*s
	pos = title_bar_popup_pos(anchor, w, width, s)
	return pos, {w, height-pos.y-6*s}
}

imgui_build_settings :: proc(ui: ^ImGui_State, r: ^Renderer, close_menus: bool) {
	if !imgui.IsPopupOpen("settings") do return
	if close_menus {
		// Dismiss before BeginPopup draws its background, including any
		// open combo or profile chooser inside the settings popup.
		imgui.ClosePopupToLevel(0, true)
		ui.settings_first_height = 0
		return
	}
	s := ui.dpi_scale
	page := ui.settings_page
	pos, size := settings_bounds(page, f32(r.width), f32(r.height), s)
	imgui.SetNextWindowPos(pos, .Always)
	if ui.settings_first_height > 0 {
		imgui.SetNextWindowSize({size.x, ui.settings_first_height}, .Always)
		ui.settings_first_height = 0
	}
	imgui.SetNextWindowSizeConstraints({size.x, 0}, size)
	if !imgui.BeginPopup("settings", {.NoMove, .NoScrollbar, .NoScrollWithMouse}) do return
	defer imgui.EndPopup()
	ui.menu_open = true
	audio_flyout_close(ui)
	defer {
		if page != ui.settings_page do renderer_request_redraw(r)
	}

	if page != .Home {
		if imgui.Button("Back") do ui.settings_page = .Home
		imgui.SameLine()
		imgui.AlignTextToFramePadding()
		imgui.TextUnformatted("Elgato 4K X" if page == .Device else SETTINGS_TITLE[page])
		if page == .Device {
			imgui.SameLine(size.x-imgui.GetStyle().WindowPadding.x-imgui.CalcTextSize("Refresh").x-2*imgui.GetStyle().FramePadding.x)
			imgui.BeginDisabled(!renderer_can_request_edid(r))
			if imgui.Button("Refresh") do ui.device.refresh_requested = true
			imgui.EndDisabled()
			ui_item_tooltip(ui, "Read the signal and settings from the connected 4K X.")
		}
		imgui.Separator()
	}

	// Only the page body scrolls. A separate child per page keeps Back in
	// reach and restores the previous position on the main menu.
	entering := imgui.IsWindowAppearing() || ui.entering_page
	if entering do imgui.SetNextWindowScroll({0, 0})
	body_height := size.y-imgui.GetCursorPosY()-imgui.GetStyle().WindowPadding.y
	imgui.SetNextWindowSizeConstraints({0, 0}, {size.x, body_height})
	visible := imgui.BeginChild(SETTINGS_TITLE[page], {}, {.AutoResizeY})
	defer imgui.EndChild()
	if !visible do return
	ui.entering_page = false
	can_configure := r.ready && !r.capture_suspended && r.reconnect_thread == nil && !renderer_edid_busy(r)
	capture_ready := sync.atomic_load_explicit(&r.capture_ready, .Acquire) != 0
	switch page {
	case .Home:
		settings_home(ui, r, can_configure, capture_ready)
	case .Device:
		imgui_build_device_panel(ui, r, entering)
	case .Resolution, .Format:
		imgui.BeginDisabled(!can_configure)
		settings_capture_modes(ui, r, page, capture_ready)
		imgui.EndDisabled()
	case .Enhancements:
		imgui_build_video_enhancements(ui, &r.enhancements)
	case .Output:
		settings_output(ui)
	case .Window:
		if settings_row(ui, "Pin window position", checked = app.position_pin, kind = .Toggle) do post_ui_action(.Pin)
		if settings_row(ui, "Always on top", checked = app.always_on_top, kind = .Toggle) do post_ui_action(.Topmost)
		if settings_row(ui, "Show frame rate", "P", app.fps_visible, .Toggle) do post_ui_action(.FPS_Visible)
		if app.layout.save_failed do ui_notice("Window layout could not be saved")
	case .Health:
		imgui.PushTextWrapPos()
		imgui_build_capture_health(r)
		imgui.PopTextWrapPos()
	}
	if entering {
		// The auto-sized child reports its height one frame after the
		// popup. Use its measured content on the first visible frame so a
		// stalled source cannot leave an empty strip under the title bar.
		content := imgui.GetCursorPosY()-imgui.GetStyle().ItemSpacing.y
		ui.settings_first_height = size.y-body_height+min(content, body_height)
		renderer_request_redraw(r)
	}
}

ui_notice :: proc(text: cstring) {
	imgui.PushStyleColorImVec4(.Text, UI_WARNING_COLOR)
	imgui.TextWrappedUnformatted(text)
	imgui.PopStyleColor()
}

settings_section :: proc(label: cstring) {
	imgui.PushStyleColorImVec4(.Text, UI_SECTION_COLOR)
	imgui.SeparatorText(label)
	imgui.PopStyleColor()
}

Settings_Row_Kind :: enum {Item, Link, Toggle}

// Reserve the trailing column before wrapping the label. In particular,
// Windows endpoint names may span several lines or contain ImGui's ## marker.
settings_row :: proc(ui: ^ImGui_State, label: cstring, detail: cstring = nil, checked := false, kind: Settings_Row_Kind = .Item) -> bool {
	s := ui.dpi_scale
	p := imgui.GetCursorScreenPos()
	width := imgui.GetContentRegionAvail().x
	detail_x := width-f32(42 if kind == .Toggle else 24)*s
	if detail != nil do detail_x -= imgui.CalcTextSize(detail).x
	wrap := max(1, detail_x-12*s)
	height := imgui.CalcTextSize(label, nil, false, wrap).y
	imgui.PushID(label)
	clicked := imgui.Selectable("##row", false, {.NoAutoClosePopups}, {0, height+6*s})
	imgui.PopID()
	if !imgui.IsItemVisible() do return clicked
	draw := imgui.GetWindowDrawList()
	imgui.DrawList_AddTextImFontPtr(draw, imgui.GetFont(), imgui.GetFontSize(), {p.x+4*s, p.y+3*s}, imgui.GetColorU32(.Text), label, nil, wrap)
	if detail != nil {
		imgui.DrawList_AddText(draw, {p.x+detail_x, p.y+3*s+(height-imgui.GetFontSize())*0.5}, imgui.GetColorU32(.Text, 0.72), detail)
	}
	x, y := p.x+width-11*s, p.y+height*0.5+3*s
	if kind == .Toggle {
		x = p.x+width-18*s
		track := UI_ACCENT_COLOR if checked else UI_TRACK_COLOR
		imgui.DrawList_AddRectFilled(draw, {x-14*s, y-8*s}, {x+14*s, y+8*s}, imgui.GetColorU32ImVec4(track), 8*s)
		imgui.DrawList_AddCircleFilled(draw, {x+f32(6 if checked else -6)*s, y}, 5*s, imgui.GetColorU32(.Text))
	} else if kind == .Link {
		color := imgui.GetColorU32(.Text, 0.7)
		imgui.DrawList_AddLine(draw, {x-2*s, y-4*s}, {x+2*s, y}, color, 1.5*s)
		imgui.DrawList_AddLine(draw, {x+2*s, y}, {x-2*s, y+4*s}, color, 1.5*s)
	} else if checked {
		color := imgui.GetColorU32(.CheckMark)
		imgui.DrawList_AddLine(draw, {x-6*s, y}, {x-2*s, y+4*s}, color, 2*s)
		imgui.DrawList_AddLine(draw, {x-2*s, y+4*s}, {x+5*s, y-4*s}, color, 2*s)
	}
	return clicked
}

settings_link :: proc(ui: ^ImGui_State, page: Settings_Page, detail: cstring = nil) {
	if settings_row(ui, SETTINGS_TITLE[page], detail, kind = .Link) {
		ui.settings_page = page
		ui.entering_page = true
	}
}

settings_home :: proc(ui: ^ImGui_State, r: ^Renderer, can_configure, capture_ready: bool) {
	settings_section("Capture")
	settings_link(ui, .Device, "4K X")
	ui_item_tooltip(ui, "Check the HDMI signal and configure video, audio input, picture and EDID on your 4K X.")
	imgui.BeginDisabled(!can_configure)
	resolution: cstring = "Auto"
	if r.requested_width != 0 {
		resolution = fmt.ctprintf("%dx%d", r.requested_width, r.requested_height)
	} else if capture_ready {
		resolution = fmt.ctprintf("Auto  %dx%d", r.mode.width, r.mode.height)
	}
	settings_link(ui, .Resolution, resolution)
	format := CAPTURE_FORMAT_NAME[r.capture_format]
	if r.format_auto do format = fmt.ctprintf("Auto  %s", format) if capture_ready else "Auto"
	settings_link(ui, .Format, format)
	imgui.EndDisabled()

	settings_section("Viewer")
	if settings_row(ui, "Game frame rate: 30 FPS", checked = .Game_30_FPS in r.enhancements.preferences, kind = .Toggle) do post_ui_action(.Video_Game_30_FPS)
	ui_item_tooltip(ui, "For 30 FPS games, including many on Switch 2. Drops the repeated HDMI frame for even playback. Frame generation doubles it to 60 FPS. This also limits 60 FPS games to 30 FPS.")
	settings_link(ui, .Enhancements)
	settings_link(ui, .Output, "Default" if app.audio.selected_output < 0 else nil)
	settings_link(ui, .Window)
	if app.layout.save_failed do ui_notice("Window layout could not be saved")

	settings_section("Tools")
	can_screenshot := can_configure && capture_ready &&
		sync.atomic_load_explicit(&r.video_sequence, .Acquire) != 0 && !screenshot_busy(&app.screenshot)
	imgui.BeginDisabled(!can_screenshot)
	if settings_row(ui, "Save screenshot", "F8") {
		post_ui_action(.Screenshot)
		imgui.CloseCurrentPopup()
	}
	imgui.EndDisabled()
	settings_link(ui, .Health)
	imgui.BeginDisabled(!renderer_can_reconnect(r))
	if settings_row(ui, "Reconnecting..." if r.reconnect_thread != nil else "Reconnect capture") {
		post_ui_action(.Reconnect)
		imgui.CloseCurrentPopup()
	}
	imgui.EndDisabled()
}

settings_capture_modes :: proc(ui: ^ImGui_State, r: ^Renderer, page: Settings_Page, capture_ready: bool) {
	if page == .Resolution {
		auto_mode: cstring = fmt.ctprintf("%dx%d", r.mode.width, r.mode.height) if capture_ready && r.requested_width == 0 else nil
		if settings_row(ui, "Auto", auto_mode, r.requested_width == 0) {
			post_ui_action(.Resolution, 0)
			imgui.CloseCurrentPopup()
		}
		ui_item_tooltip(ui, "Use the highest resolution available for this color format.")
		imgui.Separator()
		count := int(sync.atomic_load_explicit(&r.capture_mode_count, .Acquire))
		last_width, last_height: u32
		for i in 0..<count {
			mode := capture_mode_at(r, i)
			if mode.width == last_width && mode.height == last_height do continue
			last_width, last_height = mode.width, mode.height
			selected := r.requested_width == mode.width && r.requested_height == mode.height
			if settings_row(ui, fmt.ctprintf("%dx%d", mode.width, mode.height), checked = selected) {
				post_ui_action(.Resolution, int(u64(mode.width)<<32 | u64(mode.height)))
				imgui.CloseCurrentPopup()
			}
		}
	} else {
		auto_format: cstring = CAPTURE_FORMAT_NAME[r.capture_format] if capture_ready && r.format_auto else nil
		if settings_row(ui, "Auto", auto_format, r.format_auto) {
			post_ui_action(.Color_Format, CAPTURE_FORMAT_COUNT)
			imgui.CloseCurrentPopup()
		}
		ui_item_tooltip(ui, "Match the best native format for the selected resolution.")
		imgui.Separator()
		for format in Capture_Format {
			if !capture_format_available(r, format) do continue
			if settings_row(ui, CAPTURE_FORMAT_MENU_LABEL[format], checked = !r.format_auto && r.capture_format == format) {
				post_ui_action(.Color_Format, int(format))
				imgui.CloseCurrentPopup()
			}
		}
	}
}

settings_output :: proc(ui: ^ImGui_State) {
	if settings_row(ui, "Windows default output", checked = app.audio.selected_output < 0) {
		post_ui_action(.Output, 0)
		imgui.CloseCurrentPopup()
	}
	if app.audio.output_count > 0 do imgui.Separator()
	for i in 0..<app.audio.output_count {
		imgui.PushIDInt(i32(i))
		if settings_row(ui, cstring(&app.audio.outputs[i].name[0]), checked = app.audio.selected_output == i) {
			post_ui_action(.Output, i+1)
			imgui.CloseCurrentPopup()
		}
		imgui.PopID()
	}
}
