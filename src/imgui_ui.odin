package main

import "base:runtime"
import "core:time"
import "core:fmt"
import "core:sync"
import win32 "core:sys/windows"
import imgui "../vendor/odin-imgui"
import imgui_dx12 "../vendor/odin-imgui/imgui_impl_dx12"
import d3d12 "vendor:directx/d3d12"

UI_FONT_SIZE            :: 16.0
UI_ICON_BUTTON_SIZE     :: 28.0
UI_ICON_SCALE           :: 0.82
TITLE_BAR_HEIGHT        :: 42.0
TITLE_BAR_DRAG_WIDTH    :: 64.0
TITLE_BAR_BUTTON_WIDTH  :: 40.0
TITLE_BAR_ITEM_SPACING  :: 6.0
AUDIO_VOLUME_HOVER_DELAY :: 0.30
AUDIO_VOLUME_LEAVE_DELAY :: 0.25
AUDIO_VOLUME_FLYOUT_WIDTH :: 220.0

UI_TEXT_COLOR    :: imgui.Vec4{0.82, 0.84, 0.87, 1}
UI_SURFACE_COLOR :: imgui.Vec4{0.018, 0.018, 0.018, 1}
UI_HOVER_COLOR   :: imgui.Vec4{0.13, 0.13, 0.13, 1}
UI_ACTIVE_COLOR  :: imgui.Vec4{0.20, 0.20, 0.20, 1}
UI_SECTION_COLOR :: imgui.Vec4{0.56, 0.70, 0.84, 1}
UI_TRACK_COLOR   :: imgui.Vec4{0.20, 0.22, 0.25, 1}
UI_ACCENT_COLOR  :: imgui.Vec4{0.24, 0.48, 0.73, 1}
UI_POPUP_COLOR   :: imgui.Vec4{0.035, 0.035, 0.035, 1}
UI_MUTED_COLOR   :: imgui.Vec4{0.56, 0.59, 0.64, 1}
UI_WARNING_COLOR :: imgui.Vec4{0.95, 0.74, 0.42, 1}
UI_SUCCESS_COLOR :: imgui.Vec4{0.38, 0.65, 0.48, 1}

Control_Icon :: enum {
	Fullscreen,
	Audio,
	Muted,
	Wake,
	Settings,
	Minimize,
	Maximize,
	Restore,
	Close,
}

TITLE_BAR_WINDOW_FLAGS :: imgui.WindowFlags_NoDecoration | imgui.WindowFlags {
	.NoMove, .NoSavedSettings, .NoFocusOnAppearing,
	.NoNavInputs, .NoNavFocus, .NoDocking,
}

AUDIO_VOLUME_WINDOW_FLAGS :: imgui.WindowFlags_NoDecoration | imgui.WindowFlags {
	.NoMove, .NoSavedSettings, .NoFocusOnAppearing,
	.NoNavFocus, .NoDocking,
}

ImGui_State :: struct {
	// The context, fonts and style outlive the render device; ready means the
	// DX12 backend is bound to the current one.
	ctx: ^imgui.Context,
	ready: bool,
	menu_open: bool,
	last_frame: time.Time,
	mouse_pos: imgui.Vec2,
	mouse_dirty: bool,
	mouse_tracking: bool,
	// Buttons whose press ImGui received; their releases are always delivered.
	held_buttons: bit_set[0..<3],
	focus_dirty: bool,
	focus_lost: bool,
	capture_lost: bool,
	focused: bool,
	dpi_scale: f32,
	title_bar_px: u32,
	font: ^imgui.Font,
	font_size: f32,
	// The style at 100% scale. Each DPI change rescales a fresh copy, since
	// ScaleAllSizes truncates and repeated relative scaling drifts.
	base_style: imgui.Style,
	audio_volume_open: bool,
	audio_hover_started: f64,
	audio_leave_started: f64,
	capture_label: UI_Capture_Label,
	settings_page: Settings_Page,
	entering_page: bool,
	settings_first_height: f32,
	device: Device_Panel,
	// Escape was pressed: the next frame closes any open menu.
	close_menus: bool,
}

imgui_ui_init :: proc(ui: ^ImGui_State, r: ^Renderer) -> bool {
	if !imgui_ui_create_context(ui, win32.GetDpiForWindow(r.hwnd)) do return false
	if !imgui_ui_attach_device(ui, r) {
		imgui_ui_destroy(ui)
		return false
	}
	ui.last_frame = time.now()
	return true
}

imgui_ui_create_context :: proc(ui: ^ImGui_State, dpi: u32) -> bool {
	// Stops on a mismatch between the vendored bindings and the static library.
	imgui.CHECKVERSION()
	ui.ctx = imgui.CreateContext()
	// CreateContext keeps an existing current context current.
	imgui.SetCurrentContext(ui.ctx)
	io := imgui.GetIO()
	io.IniFilename = nil
	io.LogFilename = nil
	ui.dpi_scale = dpi_scale(dpi)
	ui.title_bar_px = u32(title_bar_height_for_dpi(dpi))
	ui.font_size = UI_FONT_SIZE*ui.dpi_scale
	ui.font = imgui.FontAtlas_AddFontDefaultVector(io.Fonts)
	if ui.font == nil {
		imgui_ui_destroy(ui)
		return false
	}
	io.FontDefault = ui.font
	imgui.StyleColorsDark()
	style := imgui.GetStyle()
	// All floating surfaces share these defaults, including non-popup
	// windows such as the volume control and screenshot notification.
	style.WindowRounding, style.PopupRounding = 7, 7
	style.WindowBorderSize, style.PopupBorderSize = 1, 1
	style.FrameRounding, style.SelectableRounding = 4, 4
	style.FrameBorderSize = 0
	style.WindowPadding = {12, 10}
	style.FramePadding = {10, 6}
	style.ItemSpacing = {7, 8}
	style.SeparatorTextBorderSize = 1
	style.SeparatorTextPadding = {0, 3}
	style.Colors[imgui.Col.Text] = UI_TEXT_COLOR
	style.Colors[imgui.Col.TextDisabled] = UI_MUTED_COLOR
	style.Colors[imgui.Col.WindowBg] = UI_POPUP_COLOR
	style.Colors[imgui.Col.PopupBg] = UI_POPUP_COLOR
	style.Colors[imgui.Col.Border] = {0.18, 0.18, 0.18, 1}
	style.Colors[imgui.Col.Button] = {0.12, 0.13, 0.15, 1}
	style.Colors[imgui.Col.ButtonHovered] = {0.21, 0.23, 0.27, 1}
	style.Colors[imgui.Col.ButtonActive] = {0.26, 0.29, 0.34, 1}
	style.Colors[imgui.Col.FrameBg] = {0.075, 0.080, 0.094, 1}
	style.Colors[imgui.Col.FrameBgHovered] = UI_HOVER_COLOR
	style.Colors[imgui.Col.FrameBgActive] = UI_ACTIVE_COLOR
	style.Colors[imgui.Col.Header] = {0.085, 0.09, 0.105, 1}
	style.Colors[imgui.Col.HeaderHovered] = UI_HOVER_COLOR
	style.Colors[imgui.Col.HeaderActive] = UI_ACTIVE_COLOR
	style.Colors[imgui.Col.ScrollbarBg] = UI_POPUP_COLOR
	style.Colors[imgui.Col.ScrollbarGrab] = UI_TRACK_COLOR
	style.Colors[imgui.Col.ScrollbarGrabHovered] = UI_MUTED_COLOR
	style.Colors[imgui.Col.ScrollbarGrabActive] = UI_ACCENT_COLOR
	style.Colors[imgui.Col.CheckMark] = {0.52, 0.77, 1, 1}
	ui.base_style = style^
	imgui.Style_ScaleAllSizes(style, ui.dpi_scale)
	return true
}

// Dear ImGui 1.92 copies the whole init struct, including two obsolete legacy
// descriptor fields that the Odin binding omits. Keep them zeroed here so the
// copy never reads past the binding's struct.
ImGui_DX12_Init_Info :: struct {
	using info: imgui_dx12.InitInfo,
	legacy_cpu: d3d12.CPU_DESCRIPTOR_HANDLE,
	legacy_gpu: d3d12.GPU_DESCRIPTOR_HANDLE,
}

// ImGui allocates its texture descriptors from the renderer's shader-visible
// heap, after the slots reserved for video frames.
imgui_srv_alloc :: proc "c" (info: ^imgui_dx12.InitInfo, cpu: ^d3d12.CPU_DESCRIPTOR_HANDLE, gpu: ^d3d12.GPU_DESCRIPTOR_HANDLE) {
	context = runtime.default_context()
	r := cast(^Renderer)info.UserData
	for index in SRV_IMGUI_FIRST..<SRV_HEAP_SIZE {
		if r.srv_used[index] do continue
		r.srv_used[index] = true
		cpu^, gpu^ = renderer_srv_cpu(r, u32(index)), renderer_srv_gpu(r, u32(index))
		return
	}
	cpu^, gpu^ = {}, {}
}

imgui_srv_free :: proc "c" (info: ^imgui_dx12.InitInfo, cpu: d3d12.CPU_DESCRIPTOR_HANDLE, gpu: d3d12.GPU_DESCRIPTOR_HANDLE) {
	context = runtime.default_context()
	r := cast(^Renderer)info.UserData
	if r.srv_heap == nil || r.srv_size == 0 do return
	start := renderer_srv_cpu(r, 0)
	if cpu.ptr < start.ptr do return
	index := int((cpu.ptr-start.ptr)/uint(r.srv_size))
	if index >= SRV_IMGUI_FIRST && index < SRV_HEAP_SIZE do r.srv_used[index] = false
}

// Binds the DX12 backend to the render device. After device recovery the
// backend recreates the font atlas textures on its first frame.
imgui_ui_attach_device :: proc(ui: ^ImGui_State, r: ^Renderer) -> bool {
	if ui.ctx == nil do return false
	if !ui.ready {
		init := ImGui_DX12_Init_Info{}
		init.Device = r.device
		init.CommandQueue = r.queue
		init.NumFramesInFlight = SWAP_CHAIN_BUFFER_COUNT
		init.RTVFormat = RENDER_FORMAT
		init.DSVFormat = .UNKNOWN
		init.UserData = r
		init.SrvDescriptorHeap = r.srv_heap
		init.SrvDescriptorAllocFn = imgui_srv_alloc
		init.SrvDescriptorFreeFn = imgui_srv_free
		ui.ready = imgui_dx12.Init(&init.info)
	}
	return ui.ready
}

// Releases the backend's references and textures on the render device. The
// caller first waits for the render queue to finish frames that used them.
imgui_ui_release_device :: proc(ui: ^ImGui_State) {
	if !ui.ready do return
	imgui_dx12.Shutdown()
	ui.ready = false
	// A button-up during recovery cannot reach the detached backend.
	// Discard the interrupted drag and dismiss popups on the next frame.
	if ui.held_buttons != {} {
		ui.held_buttons = {}
		if app.hwnd != nil && win32.GetCapture() == app.hwnd do win32.ReleaseCapture()
	}
	ui.capture_lost = true
	ui.close_menus = true
	ui.menu_open = false
	audio_flyout_close(ui)
}

imgui_ui_destroy :: proc(ui: ^ImGui_State) {
	imgui_ui_release_device(ui)
	if ui.ctx != nil {
		imgui.DestroyContext(ui.ctx)
		ui.ctx = nil
	}
}

imgui_ui_set_dpi :: proc(ui: ^ImGui_State, dpi: u32) {
	ui.title_bar_px = u32(title_bar_height_for_dpi(dpi))
	new_scale := dpi_scale(dpi)
	old_scale := max(ui.dpi_scale, 1.0)
	if abs(new_scale-old_scale) < 0.001 do return
	ui.dpi_scale = new_scale
	ui.font_size = UI_FONT_SIZE*new_scale
	// The style belongs to the context, which stays alive through device recovery.
	if ui.ctx != nil {
		style := imgui.GetStyle()
		style^ = ui.base_style
		imgui.Style_ScaleAllSizes(style, new_scale)
	}
}

imgui_ui_new_frame :: proc(ui: ^ImGui_State, r: ^Renderer) -> ^imgui.DrawData {
	if !ui.ready do return nil
	now := time.now()
	delta := f32(time.duration_seconds(time.since(ui.last_frame)))
	ui.last_frame = now
	if delta <= 0 || delta > 0.25 do delta = 1.0/60.0

	io := imgui.GetIO()
	io.DisplaySize = {f32(r.width), f32(r.height)}
	io.DisplayFramebufferScale = {1, 1}
	io.DeltaTime = delta
	imgui_ui_flush_mouse_position(ui, io)

	imgui_dx12.NewFrame()
	imgui.NewFrame()
	imgui.PushFontFloat(ui.font, ui.font_size)
	imgui_build_overlay(ui, r)
	imgui_build_capture_feedback(ui, r)
	imgui.PopFont()
	imgui.Render()
	return imgui.GetDrawData()
}

imgui_ui_render :: proc(ui: ^ImGui_State, draw_data: ^imgui.DrawData, list: ^d3d12.IGraphicsCommandList) {
	if !ui.ready || draw_data == nil do return
	imgui_dx12.RenderDrawData(draw_data, list)
}

title_bar_controls_end :: proc(dpi_scale: f32) -> f32 {
	return (TITLE_BAR_DRAG_WIDTH + 3*UI_ICON_BUTTON_SIZE + 2*TITLE_BAR_ITEM_SPACING)*dpi_scale
}

title_bar_wake_start :: proc(client_width, dpi_scale: f32) -> f32 {
	return client_width - (3*TITLE_BAR_BUTTON_WIDTH + UI_ICON_BUTTON_SIZE + TITLE_BAR_ITEM_SPACING)*dpi_scale
}

audio_flyout_close :: proc(ui: ^ImGui_State) {
	ui.audio_volume_open = false
	ui.audio_hover_started = 0
	ui.audio_leave_started = 0
}

imgui_build_overlay :: proc(ui: ^ImGui_State, r: ^Renderer) {
	ui.menu_open = false
	close_menus := ui.close_menus
	ui.close_menus = false
	if close_menus do audio_flyout_close(ui)
	if !app.controls_visible {
		audio_flyout_close(ui)
		return
	}
	s := ui.dpi_scale
	imgui.PushStyleVar(.WindowRounding, 0)
	imgui.PushStyleVar(.WindowBorderSize, 0)
	imgui.PushStyleVarImVec2(.WindowPadding, {0, 0})
	imgui.PushStyleColorImVec4(.WindowBg, UI_SURFACE_COLOR)
	imgui.SetNextWindowPos({0, 0}, .Always)
	imgui.SetNextWindowSize({f32(r.width), TITLE_BAR_HEIGHT*s}, .Always)
	imgui.SetNextWindowBgAlpha(1)
	imgui.Begin("##custom_title_bar", nil, TITLE_BAR_WINDOW_FLAGS)
	imgui.PopStyleColor()
	imgui.PopStyleVar(3)
	imgui.PushStyleVarX(.ItemSpacing, TITLE_BAR_ITEM_SPACING*s)
	imgui.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
	imgui.PushStyleColorImVec4(.ButtonHovered, UI_HOVER_COLOR)
	imgui.PushStyleColorImVec4(.ButtonActive, UI_ACTIVE_COLOR)
	title_draw := imgui.GetWindowDrawList()
	outline := imgui.ColorConvertFloat4ToU32({0.14, 0.14, 0.14, 1})
	imgui.DrawList_AddLine(title_draw, {0, TITLE_BAR_HEIGHT*s-0.5*s}, {f32(r.width), TITLE_BAR_HEIGHT*s-0.5*s}, outline, 1*s)

	imgui.SetCursorPos({10*s, 6*s})
	imgui.AlignTextToFramePadding()
	imgui.TextUnformatted("ELGA")
	imgui.SetCursorPos({TITLE_BAR_DRAG_WIDTH*s, 7*s})
	if icon_button(ui, "##fullscreen", .Fullscreen) do post_ui_action(.Fullscreen)
	ui_item_tooltip(ui, "Exit fullscreen (F)" if app.fullscreen else "Fullscreen (F)")
	imgui.SameLine()

	muted := audio_is_muted(&app.audio)
	if icon_button(ui, "##audio", .Muted if muted else .Audio, muted) do post_ui_action(.Audio)
	audio_button_hovered := imgui.IsItemHovered()
	audio_button_x := imgui.GetItemRectMin().x
	now := imgui.GetTime()
	if audio_button_hovered {
		ui.audio_leave_started = 0
		if !ui.audio_volume_open {
			if ui.audio_hover_started == 0 do ui.audio_hover_started = now
			if now-ui.audio_hover_started >= AUDIO_VOLUME_HOVER_DELAY do ui.audio_volume_open = true
		}
	} else if !ui.audio_volume_open {
		ui.audio_hover_started = 0
	}
	if !ui.audio_volume_open {
		ui_item_tooltip(ui, "Click to mute or unmute. Right-click to select an audio output.")
	}
	if audio_button_hovered && imgui.IsMouseReleased(.Right) {
		ui.settings_page = .Output
		imgui.OpenPopup("settings")
	}
	imgui.SameLine()
	if icon_button(ui, "##settings", .Settings) {
		ui.settings_page = .Home
		imgui.OpenPopup("settings")
	}
	ui_item_tooltip(ui, "Settings")

	// Keep the standard window commands fixed to the right edge, independent
	// of which capture controls or status text fit in the middle.
	button_x := f32(r.width) - 3*TITLE_BAR_BUTTON_WIDTH*s
	wake_x := title_bar_wake_start(f32(r.width), s)
	imgui_draw_capture_status(ui, r, title_draw, title_bar_controls_end(s)+16*s, wake_x-14*s)
	imgui.SetCursorPos({wake_x, 7*s})
	wake_status := wake_get_status(&app.wake)
	imgui.BeginDisabled(!wake_is_online(&app.wake) || wake_status == .Sending || wake_request_in_flight(&app.wake))
	if icon_button(ui, "##wake_switch", .Wake, wake_status == .Sending || wake_status == .Success) do post_ui_action(.Wake)
	imgui.EndDisabled()
	if ui_tooltip_hovered() do ui_tooltip(ui, wake_tooltip(&app.wake))
	imgui.PushStyleVar(.FrameRounding, 0)
	imgui.SetCursorPos({button_x, 0})
	if title_bar_button(ui, "##minimize", .Minimize) do post_ui_action(.Minimize)
	ui_item_tooltip(ui, "Minimize")
	imgui.SameLine(0, 0)
	maximized := app.fullscreen || win32.IsZoomed(app.hwnd)
	if title_bar_button(ui, "##maximize", .Restore if maximized else .Maximize) do post_ui_action(.Maximize)
	ui_item_tooltip(ui, "Restore" if maximized else "Maximize")
	imgui.SameLine(0, 0)
	if title_bar_button(ui, "##close", .Close) do post_ui_action(.Close)
	ui_item_tooltip(ui, "Close")
	imgui.PopStyleColor(3)
	imgui.PopStyleVar(2)
	imgui_build_settings(ui, r, close_menus)
	if ui.menu_open && !imgui.IsPopupOpen("settings") {
		ui.menu_open = false
		renderer_request_redraw(r)
	}
	imgui.End()

	if ui.audio_volume_open {
		audio_volume_flyout(ui, audio_button_x, audio_button_hovered)
	}
}

// Each effect shows its state in the right-hand column; the tooltip explains
// it. The generator is a plain choice in the same menu, not a third level.
imgui_build_video_enhancements :: proc(ui: ^ImGui_State, e: ^Video_Enhancements) {
	effect :: proc(ui: ^ImGui_State, label: cstring, on: bool, state: Video_Effect_State, detail, description: cstring) -> bool {
		clicked := settings_row(ui, label, video_enhancement_short_text(state) if on else nil, on, .Toggle)
		if ui_tooltip_hovered() {
			ui_tooltip(ui, fmt.ctprintf("%s\n\n%s", description, detail) if on && state != .Active else description)
		}
		return clicked
	}
	if effect(ui, "DLSS Super Resolution", .Super_Resolution in e.preferences, e.status.sr_state,
		video_enhancement_text(e.status.sr_state, e.status.sr_reason),
		"Upscale captured video to the window size, up to 4K, with NVIDIA DLSS. RTX 20 series or newer; requires the optional enhancement add-on.") {
		post_ui_action(.Video_Super_Resolution)
	}
	if effect(ui, "Frame Generation (2x)", .Frame_Generation in e.preferences, e.status.fg_state,
		video_enhancement_text(e.status.fg_state, e.status.fg_reason, frame_generation = true, generator = e.generator),
		"Generate an in-between frame for every captured one with the generator below. RTX 40 series or newer. Adds about 33 ms at 60 FPS or 67 ms at 30 FPS, with matching audio delay; the display must run at twice the frame rate.") {
		post_ui_action(.Video_Frame_Generation)
	}
	settings_section("Frame generator")
	for info, generator in FRAME_GENERATORS {
		if settings_row(ui, info.name, checked = e.generator == generator) do post_ui_action(.Video_Frame_Generator, int(generator))
		ui_item_tooltip(ui, info.tooltip)
	}
	if e.save_failed {
		imgui.Separator()
		ui_notice("Video preferences could not be saved")
	}
}

ui_tooltip_hovered :: proc() -> bool {
	return imgui.IsItemHovered(imgui.HoveredFlags_ForTooltip | imgui.HoveredFlags_AllowWhenDisabled)
}

ui_item_tooltip :: proc(ui: ^ImGui_State, text: cstring) {
	if ui_tooltip_hovered() do ui_tooltip(ui, text)
}

ui_tooltip :: proc(ui: ^ImGui_State, text: cstring) {
	width := imgui.CalcTextSize(text).x+2*imgui.GetStyle().WindowPadding.x+2
	imgui.SetNextWindowSize({min(width, 320*ui.dpi_scale, imgui.GetIO().DisplaySize.x-12*ui.dpi_scale), 0}, .Always)
	if imgui.BeginTooltip() {
		imgui.TextWrappedUnformatted(text)
		imgui.EndTooltip()
	}
}

edid_status_text :: proc(r: ^Renderer, status: EDID_Availability, known: bool, mode: EDID_Mode) -> cstring {
	error := sync.atomic_load_explicit(&r.edid.error, .Relaxed)
	notice := sync.atomic_load_explicit(&r.edid.notice, .Relaxed)
	switch status {
	case .Reading: return "Reading mode..."
	case .Applying: return "Applying mode..."
	case .Reconnecting: return "Mode applied; reconnecting capture..."
	case .Unknown: return "Mode unknown - refresh required"
	case .Applied_Capture_Unavailable: return "Mode applied; capture unavailable"
	case .Unavailable:
		if error == .Unsupported do return "EDID extension unavailable for this device"
		if error == .Protocol_Version do return "Unsupported 4K X EDID protocol"
		return fmt.ctprintf("EDID verification failed: %s", EDID_ERROR_TEXT[error])
	case .Error, .Ready:
		mismatch := (error if status == .Error else notice) == .Readback_Mismatch
		if mismatch && known do return fmt.ctprintf("Card reports %s; requested mode did not match", EDID_MODE_NAME[mode])
		if status == .Error do return fmt.ctprintf("Mode read failed: %s", EDID_ERROR_TEXT[error])
		if known do return fmt.ctprintf("Current: %s", EDID_MODE_NAME[mode])
	}
	return "EDID control unavailable"
}

color_range_status_text :: proc(r: ^Renderer, status: EDID_Availability, known: bool, range: Color_Range) -> cstring {
	error := sync.atomic_load_explicit(&r.edid.color_range_error, .Relaxed)
	#partial switch status {
	case .Reading: return "Reading setting..."
	case .Applying: return "Applying setting..."
	case .Unknown: return "Setting unknown - refresh required"
	case .Unavailable:
		if error == .Unsupported do return "Color range control unavailable for this device"
		return fmt.ctprintf("Color range unavailable: %s", EDID_ERROR_TEXT[error])
	case .Error:
		return fmt.ctprintf("Setting read failed: %s", EDID_ERROR_TEXT[error])
	case .Ready:
		if error == .Readback_Mismatch && known do return fmt.ctprintf("Card reports %s; requested setting did not match", COLOR_RANGE_NAME[range])
		if known do return fmt.ctprintf("Current: %s", COLOR_RANGE_NAME[range])
	}
	return "Color range control unavailable"
}

// Stack long values below their labels so they can wrap at full width.
ui_metric :: proc(label, value: cstring) {
	value_x := imgui.GetContentRegionAvail().x-imgui.CalcTextSize(value).x
	imgui.TextDisabledUnformatted(label)
	if value_x >= imgui.CalcTextSize(label).x+imgui.GetStyle().ItemSpacing.x {
		imgui.SameLine(imgui.GetCursorPosX()+value_x)
	}
	imgui.TextWrappedUnformatted(value)
}

imgui_build_capture_health :: proc(r: ^Renderer) {
	h := &r.health
	totals := capture_health_totals(h)
	settings_section("Live capture")
	if r.reconnect_thread != nil {
		imgui.TextUnformatted("Reconnecting capture...")
	} else if r.capture_suspended {
		imgui.TextUnformatted("Capture paused")
	} else if !sync.atomic_load_explicit(&r.capture_running, .Acquire) {
		ui_notice("Capture unavailable")
	} else if sync.atomic_load_explicit(&r.capture_ready, .Acquire) == 0 {
		imgui.TextUnformatted("Connecting...")
	} else {
		imgui.TextUnformatted("Waiting for frames" if !h.has_samples || h.capture_stalled else "Frames arriving")
		capture_fps := f64(r.mode.fps_num)/f64(max(r.mode.fps_den, u32(1)))
		format := CAPTURE_FORMAT_NAME[r.capture_format]
		format_label := fmt.ctprintf("Auto (%s)", format) if r.format_auto else format
		imgui.TextDisabledUnformatted(fmt.ctprintf("%dx%d @ %.1f FPS / %s", r.mode.width, r.mode.height, capture_fps, format_label))
	}
	if r.reconnect_error do ui_notice("Reconnect could not start. Try again.")
	ui_metric("Capture", fmt.ctprintf("%.1f FPS", h.capture_fps))
	ui_metric("Displayed", fmt.ctprintf("%.1f FPS", h.present_fps))
	if !h.has_samples {
		imgui.TextDisabledUnformatted("No frames received yet")
	} else {
		ui_metric("Last frame", fmt.ctprintf("%.0f ms ago", h.sample_age_ms))
	}

	e := &r.enhancements
	if e.preferences & {.Super_Resolution, .Frame_Generation} != {} {
		settings_section("Video enhancements")
		if e.status.fg_state == .Active {
			mode := "30 FPS override" if .Game_30_FPS in e.preferences else "automatic"
			ui_metric("Source cadence", fmt.ctprintf("%.2f FPS (%s)", e.status.source_hz, mode))
		}
		ui_metric("Original frames", fmt.ctprintf("%.1f FPS", e.original_fps))
		ui_metric("Generated frames", fmt.ctprintf("%.1f FPS", e.generated_fps))
		ui_metric("Processing", fmt.ctprintf("%.2f ms", e.status.processing_ms))
		ui_metric("Added delay", fmt.ctprintf("%.1f ms", f64(e.status.delay)/VIDEO_TICKS_PER_MS))
		ui_metric("Enhancement misses", fmt.ctprintf("%d", e.status.missed))
		ui_metric("Super resolution", video_enhancement_text(e.status.sr_state, e.status.sr_reason))
		ui_metric("Frame generator", FRAME_GENERATORS[e.generator].name)
		ui_metric("Frame generation", video_enhancement_text(
			e.status.fg_state, e.status.fg_reason, frame_generation = true, generator = e.generator,
		))
	}

	settings_section("Since Elga opened")
	ui_metric("Frames received", fmt.ctprintf("%d", totals.samples_received))
	ui_metric("Frames displayed", fmt.ctprintf("%d", totals.presented_frames))
	ui_metric("Dropped while busy", fmt.ctprintf("%d", totals.busy_drops))
	if totals.repeats_removed > 0 do ui_metric("Removed by 30 FPS limit", fmt.ctprintf("%d", totals.repeats_removed))
	ui_metric("Frame conversion errors", fmt.ctprintf("%d", totals.upload_errors))
	ui_metric("Capture errors", fmt.ctprintf("%d", totals.source_errors))
	ui_metric("Recovery requests", fmt.ctprintf("%d", totals.recovery_requests))
	if r.device_recoveries > 0 do ui_metric("Graphics device recoveries", fmt.ctprintf("%d", r.device_recoveries))
	imgui.TextDisabledUnformatted("Drop counts cover only frames lost in the viewer.")

	settings_section("Recent stalls")
	if h.stall_count == 0 do imgui.TextDisabledUnformatted("None recorded")
	for i in 0..<min(h.stall_count, 5) {
		stall := h.stalls[(h.stall_next-1-i+len(h.stalls))%len(h.stalls)]
		kind: cstring = "Capture" if stall.kind == .Capture else "Display"
		ui_metric(kind, fmt.ctprintf("%.0f ms%s", stall.duration_ms, " (ongoing)" if stall.ongoing else ""))
	}
}

imgui_build_capture_feedback :: proc(ui: ^ImGui_State, r: ^Renderer) {
	if !screenshot_feedback_visible() do return
	s := ui.dpi_scale
	text := screenshot_status_text(&app.screenshot)
	width := imgui.CalcTextSize(text).x+2*imgui.GetStyle().WindowPadding.x+2
	imgui.SetNextWindowPos({16*s, f32(r.height)-16*s}, .Always, {0, 1})
	imgui.SetNextWindowSize({min(width, 420*s, f32(r.width)-32*s), 0}, .Always)
	imgui.Begin("##screenshot_feedback", nil, imgui.WindowFlags_NoDecoration | imgui.WindowFlags_NoInputs | {.AlwaysAutoResize, .NoSavedSettings, .NoFocusOnAppearing})
	if app.screenshot.status == .Failed || app.screenshot.status == .Unavailable {
		ui_notice(text)
	} else {
		imgui.TextColoredUnformatted(UI_SUCCESS_COLOR if app.screenshot.status == .Saved else UI_SECTION_COLOR, text)
	}
	imgui.End()
}

// The displayed rate changes twice a second. Keep both width variants
// across frames, independently of the temporary frame arena and DPI.
UI_Capture_Label :: struct {
	width, height: u32,
	fps: f64,
	resolution: [24]u8,
	with_fps: [64]u8,
}

ui_capture_label_update :: proc(label: ^UI_Capture_Label, width, height: u32, fps: f64) {
	if label.resolution[0] != 0 && label.width == width && label.height == height && label.fps == fps do return
	label.width, label.height, label.fps = width, height, fps
	short := fmt.bprintf(label.resolution[:len(label.resolution)-1], "%dx%d", width, height)
	label.resolution[len(short)] = 0
	full := fmt.bprintf(label.with_fps[:len(label.with_fps)-1], "%s  /  %.1f FPS", short, fps)
	label.with_fps[len(full)] = 0
}

imgui_draw_capture_status :: proc(ui: ^ImGui_State, r: ^Renderer, draw: ^imgui.DrawList, left, right: f32) {
	s := ui.dpi_scale
	if right-left < 18*s do return
	capture_ready := r.reconnect_thread == nil && sync.atomic_load_explicit(&r.capture_ready, .Acquire) != 0
	capture_running := sync.atomic_load_explicit(&r.capture_running, .Acquire)
	status_color := UI_SUCCESS_COLOR
	label: cstring = "Capture unavailable"
	short_label: cstring = "Unavailable"
	if capture_ready {
		ui_capture_label_update(&ui.capture_label, r.mode.width, r.mode.height, r.display_fps)
		short_label = cstring(&ui.capture_label.resolution[0])
		label = cstring(&ui.capture_label.with_fps[0]) if app.fps_visible else short_label
	} else if capture_running {
		status_color = UI_WARNING_COLOR
		label = "Reconnecting..." if r.reconnect_thread != nil else "Connecting..."
		short_label = "Connecting"
	} else {
		status_color = {0.63, 0.34, 0.34, 1}
		if r.reconnect_thread != nil do label = "Reconnecting..."
	}
	text_left := left+13*s
	text_size := imgui.CalcTextSize(label)
	if text_size.x > right-text_left {
		label = short_label
		text_size = imgui.CalcTextSize(label)
	}
	// Status shares the drag region, but never the window command buttons.
	imgui.DrawList_PushClipRect(draw, {left, 0}, {right, TITLE_BAR_HEIGHT*s}, true)
	imgui.DrawList_AddCircleFilled(draw, {left+3*s, TITLE_BAR_HEIGHT*s*0.5}, 2.5*s, imgui.ColorConvertFloat4ToU32(status_color), 12)
	if text_size.x <= right-text_left {
		imgui.DrawList_AddText(draw, {text_left, (TITLE_BAR_HEIGHT*s-text_size.y)*0.5}, imgui.GetColorU32(.TextDisabled), label)
	}
	imgui.DrawList_PopClipRect(draw)
}

title_bar_popup_pos :: proc(anchor, width, client_width, s: f32) -> imgui.Vec2 {
	return {min(anchor, client_width-width-6*s), (TITLE_BAR_HEIGHT+4)*s}
}

audio_volume_flyout :: proc(ui: ^ImGui_State, button_x: f32, button_hovered: bool) {
	s := ui.dpi_scale
	ui.menu_open = true
	width := AUDIO_VOLUME_FLYOUT_WIDTH*s
	imgui.SetNextWindowPos(title_bar_popup_pos(button_x, width, imgui.GetIO().DisplaySize.x, s), .Always)
	imgui.SetNextWindowSize({width, 0}, .Always)
	imgui.Begin("##audio_volume_flyout", nil, AUDIO_VOLUME_WINDOW_FLAGS | {.AlwaysAutoResize})
	header := imgui.GetCursorScreenPos()
	right := header.x+imgui.GetContentRegionAvail().x
	imgui.TextColoredUnformatted(UI_SECTION_COLOR, "Volume")
	volume := i32(audio_get_volume_percent(&app.audio))
	imgui.SetNextItemWidth(-1)
	if ui_slider_int(ui, "##audio_volume", &volume, 0, 100, audio_is_muted(&app.audio)) {
		audio_set_volume_percent(&app.audio, u32(volume))
	}
	slider_active := imgui.IsItemActive()
	if imgui.IsItemDeactivatedAfterEdit() do audio_save_settings(&app.audio)
	value := fmt.ctprintf("%s%d%%", "Muted  " if audio_is_muted(&app.audio) else "", volume)
	imgui.DrawList_AddText(imgui.GetWindowDrawList(), {right-imgui.CalcTextSize(value).x, header.y}, imgui.GetColorU32(.Text), value)
	if audio_settings_save_failed(&app.audio) do ui_notice("Volume could not be saved beside Elga")
	flyout_hovered := imgui.IsWindowHovered()
	imgui.End()

	now := imgui.GetTime()
	if button_hovered || flyout_hovered || slider_active {
		ui.audio_leave_started = 0
		return
	}
	if ui.audio_leave_started == 0 do ui.audio_leave_started = now
	if now-ui.audio_leave_started >= AUDIO_VOLUME_LEAVE_DELAY do audio_flyout_close(ui)
}

// Keep the full native drag target and edit lifecycle behind the slim rail.
ui_slider_int :: proc(ui: ^ImGui_State, id: cstring, value: ^i32, low, high: i32, muted := false) -> bool {
	s := ui.dpi_scale
	grab := 14*s
	imgui.PushStyleVar(.GrabMinSize, grab)
	imgui.PushStyleVar(.Alpha, 0)
	changed := imgui.SliderInt(id, value, low, high, "", {.NoInput})
	imgui.PopStyleVar(2)
	if !imgui.IsItemVisible() do return changed

	// ImGui reserves two physical pixels beyond the grab on each end.
	a, b := imgui.GetItemRectMin(), imgui.GetItemRectMax()
	inset := 2+grab*0.5
	left, right := a.x+inset, b.x-inset
	y := (a.y+b.y)*0.5
	fraction := f32(i64(clamp(value^, low, high))-i64(low))/f32(i64(high)-i64(low))
	x := left+(right-left)*fraction
	draw := imgui.GetWindowDrawList()
	fill := UI_MUTED_COLOR if muted && !changed else UI_ACCENT_COLOR
	imgui.DrawList_AddRectFilled(draw, {left, y-3*s}, {right, y+3*s}, imgui.GetColorU32ImVec4(UI_TRACK_COLOR), 3*s)
	if x > left do imgui.DrawList_AddRectFilled(draw, {left, y-3*s}, {x, y+3*s}, imgui.GetColorU32ImVec4(fill), 3*s)
	if imgui.IsItemActive() || imgui.IsItemHovered() {
		halo := UI_ACCENT_COLOR
		halo.w = 0.45
		imgui.DrawList_AddCircleFilled(draw, {x, y}, 10*s, imgui.GetColorU32ImVec4(halo))
	}
	imgui.DrawList_AddCircleFilled(draw, {x, y}, grab*0.5, imgui.GetColorU32(.Text))
	return changed
}

icon_button :: proc(ui: ^ImGui_State, id: cstring, icon: Control_Icon, active := false) -> bool {
	size := UI_ICON_BUTTON_SIZE*ui.dpi_scale
	clicked := imgui.Button(id, {size, size})
	color := imgui.GetColorU32(.CheckMark if active else .Text)
	draw_control_icon(imgui.GetWindowDrawList(), icon, imgui.GetItemRectMin(), imgui.GetItemRectMax(), color, ui.dpi_scale*UI_ICON_SCALE)
	return clicked
}

title_bar_button :: proc(ui: ^ImGui_State, id: cstring, icon: Control_Icon) -> bool {
	if icon == .Close {
		imgui.PushStyleColorImVec4(.ButtonHovered, {0.78, 0.10, 0.12, 1})
		imgui.PushStyleColorImVec4(.ButtonActive, {0.58, 0.06, 0.08, 1})
	}
	clicked := imgui.Button(id, {TITLE_BAR_BUTTON_WIDTH*ui.dpi_scale, TITLE_BAR_HEIGHT*ui.dpi_scale})
	draw_control_icon(imgui.GetWindowDrawList(), icon, imgui.GetItemRectMin(), imgui.GetItemRectMax(), imgui.GetColorU32(.Text), ui.dpi_scale*UI_ICON_SCALE)
	if icon == .Close do imgui.PopStyleColor(2)
	return clicked
}

draw_control_icon :: proc(draw: ^imgui.DrawList, icon: Control_Icon, min, max: imgui.Vec2, color: u32, scale: f32) {
	c := imgui.Vec2{(min.x+max.x)*0.5, (min.y+max.y)*0.5}
	s := scale
	stroke := 1.75*s
	switch icon {
	case .Fullscreen:
		// Four corner brackets.
		leg := 6*s
		for x in ([2]f32{-1, 1}) {
			for y in ([2]f32{-1, 1}) {
				corner := imgui.Vec2{c.x+x*9*s, c.y+y*9*s}
				imgui.DrawList_AddLine(draw, corner, {corner.x-x*leg, corner.y}, color, stroke)
				imgui.DrawList_AddLine(draw, corner, {corner.x, corner.y-y*leg}, color, stroke)
			}
		}
	case .Audio, .Muted:
		imgui.DrawList_PathLineTo(draw, {c.x-10*s, c.y-4*s})
		imgui.DrawList_PathLineTo(draw, {c.x-5*s, c.y-4*s})
		imgui.DrawList_PathLineTo(draw, {c.x+1*s, c.y-9*s})
		imgui.DrawList_PathLineTo(draw, {c.x+1*s, c.y+9*s})
		imgui.DrawList_PathLineTo(draw, {c.x-5*s, c.y+4*s})
		imgui.DrawList_PathLineTo(draw, {c.x-10*s, c.y+4*s})
		imgui.DrawList_PathFillConvex(draw, color)
		if icon == .Muted {
			imgui.DrawList_AddLine(draw, {c.x+6*s, c.y-5*s}, {c.x+13*s, c.y+5*s}, color, stroke)
			imgui.DrawList_AddLine(draw, {c.x+13*s, c.y-5*s}, {c.x+6*s, c.y+5*s}, color, stroke)
		} else {
			imgui.DrawList_PathArcTo(draw, {c.x+1*s, c.y}, 7*s, -0.75, 0.75, 8)
			imgui.DrawList_PathStroke(draw, color, stroke)
			imgui.DrawList_PathArcTo(draw, {c.x+1*s, c.y}, 12*s, -0.65, 0.65, 8)
			imgui.DrawList_PathStroke(draw, color, stroke)
		}
	case .Wake:
		imgui.DrawList_PathArcTo(draw, c, 9*s, -0.75, 3.89, 20)
		imgui.DrawList_PathStroke(draw, color, stroke)
		imgui.DrawList_AddLine(draw, {c.x, c.y-11*s}, {c.x, c.y-1*s}, color, stroke)
	case .Settings:
		for i in 0..<3 {
			offset := f32(i-1)*7
			imgui.DrawList_AddCircleFilled(draw, {c.x+offset*s, c.y}, 1.7*s, color, 12)
		}
	case .Minimize:
		imgui.DrawList_AddLine(draw, {c.x-7*s, c.y+5*s}, {c.x+7*s, c.y+5*s}, color, stroke)
	case .Maximize:
		imgui.DrawList_AddRect(draw, {c.x-7*s, c.y-7*s}, {c.x+7*s, c.y+7*s}, color, 0, stroke)
	case .Restore:
		imgui.DrawList_AddRect(draw, {c.x-5*s, c.y-7*s}, {c.x+7*s, c.y+5*s}, color, 0, stroke)
		imgui.DrawList_AddRect(draw, {c.x-8*s, c.y-4*s}, {c.x+4*s, c.y+8*s}, color, 0, stroke)
	case .Close:
		imgui.DrawList_AddLine(draw, {c.x-7*s, c.y-7*s}, {c.x+7*s, c.y+7*s}, color, stroke)
		imgui.DrawList_AddLine(draw, {c.x+7*s, c.y-7*s}, {c.x-7*s, c.y+7*s}, color, stroke)
	}
}

imgui_ui_process_message :: proc(ui: ^ImGui_State, hwnd: win32.HWND, msg: win32.UINT, wparam: win32.WPARAM, lparam: win32.LPARAM) {
	if !ui.ready do return
	switch msg {
	case win32.WM_SETFOCUS, win32.WM_KILLFOCUS:
		// Hidden and minimized overlays do not run NewFrame. Keep only the
		// latest focus state instead of allocating an event for every alt-tab.
		ui.focus_dirty = true
		ui.focused = msg == win32.WM_SETFOCUS
		ui.focus_lost = ui.focus_lost || !ui.focused
		if !ui.focused {
			ui.held_buttons = {}
			if hwnd != nil && win32.GetCapture() == hwnd do win32.ReleaseCapture()
		}
		return
	case win32.WM_CAPTURECHANGED, win32.WM_CANCELMODE:
		// Normal button-up clears held_buttons before ReleaseCapture sends
		// WM_CAPTURECHANGED. Only cancel a drag interrupted by another window.
		if ui.held_buttons != {} {
			ui.held_buttons = {}
			ui.capture_lost = true
		}
		return
	case win32.WM_MOUSEMOVE:
		ui.mouse_pos = {f32(win32.GET_X_LPARAM(lparam)), f32(win32.GET_Y_LPARAM(lparam))}
		ui.mouse_dirty = true
		if !ui.mouse_tracking {
			tracking := win32.TRACKMOUSEEVENT {
				cbSize = size_of(win32.TRACKMOUSEEVENT),
				dwFlags = win32.TME_LEAVE,
				hwndTrack = hwnd,
			}
			ui.mouse_tracking = bool(win32.TrackMouseEvent(&tracking))
		}
		return
	case win32.WM_MOUSELEAVE:
		ui.mouse_pos = {-1, -1}
		ui.mouse_dirty = true
		ui.mouse_tracking = false
		return
	}
	// Do not accumulate stale canvas clicks while ImGui is completely hidden.
	// Mouse movement is retained separately for the next visible frame. The
	// overlay can hide mid-click, so a release of a button ImGui saw pressed
	// is still delivered, and releases the mouse capture taken for it.
	hidden := !app.controls_visible && !ui.menu_open
	button: i32
	down: bool
	switch msg {
	case win32.WM_LBUTTONDOWN, win32.WM_LBUTTONDBLCLK: button, down = 0, true
	case win32.WM_RBUTTONDOWN, win32.WM_RBUTTONDBLCLK: button, down = 1, true
	case win32.WM_MBUTTONDOWN, win32.WM_MBUTTONDBLCLK: button, down = 2, true
	case win32.WM_LBUTTONUP: button = 0
	case win32.WM_RBUTTONUP: button = 1
	case win32.WM_MBUTTONUP: button = 2
	case win32.WM_MOUSEWHEEL, win32.WM_MOUSEHWHEEL:
		if hidden do return
		io := imgui.GetIO()
		imgui_ui_flush_mouse_position(ui, io)
		delta := f32(win32.GET_WHEEL_DELTA_WPARAM(wparam))/f32(win32.WHEEL_DELTA)
		if msg == win32.WM_MOUSEWHEEL {
			imgui.IO_AddMouseWheelEvent(io, 0, delta)
		} else {
			imgui.IO_AddMouseWheelEvent(io, delta, 0)
		}
		return
	case:
		return
	}
	if down {
		if hidden do return
		// Without the capture, any recorded press was already cancelled.
		if win32.GetCapture() != hwnd do ui.held_buttons = {}
		imgui_ui_queue_mouse_button(ui, imgui.GetIO(), button, true, lparam)
		ui.held_buttons += {int(button)}
		if hwnd != nil do win32.SetCapture(hwnd)
		return
	}
	if hidden && int(button) not_in ui.held_buttons do return
	imgui_ui_queue_mouse_button(ui, imgui.GetIO(), button, false, lparam)
	ui.held_buttons -= {int(button)}
	// Releasing one button must not end a drag still held with another.
	if ui.held_buttons == {} && hwnd != nil && win32.GetCapture() == hwnd do win32.ReleaseCapture()
}

imgui_ui_flush_focus :: proc(ui: ^ImGui_State, io: ^imgui.IO) {
	if ui.focus_lost || ui.capture_lost {
		// A loss followed by a gain before the next frame must still release
		// held input, including a mouse release delivered while UI was hidden.
		imgui.IO_ClearEventsQueue(io)
		imgui.IO_ClearInputKeys(io)
		imgui.IO_ClearInputMouse(io)
		ui.mouse_dirty = true
		ui.capture_lost = false
	}
	if !ui.focus_dirty do return
	imgui.IO_AddFocusEvent(io, ui.focused)
	ui.focus_dirty, ui.focus_lost = false, false
}

imgui_ui_flush_mouse_position :: proc(ui: ^ImGui_State, io: ^imgui.IO) {
	imgui_ui_flush_focus(ui, io)
	if !ui.mouse_dirty do return
	imgui.IO_AddMousePosEvent(io, ui.mouse_pos.x, ui.mouse_pos.y)
	ui.mouse_dirty = false
}

imgui_ui_queue_mouse_button :: proc(ui: ^ImGui_State, io: ^imgui.IO, button: i32, down: bool, lparam: win32.LPARAM) {
	// Preserve the position at each button transition before ImGui trickles its
	// input queue across frames. Waiting until NewFrame applies fast clicks to
	// the previous position, and a later move can overwrite the click location.
	ui.mouse_pos = {f32(win32.GET_X_LPARAM(lparam)), f32(win32.GET_Y_LPARAM(lparam))}
	ui.mouse_dirty = true
	imgui_ui_flush_mouse_position(ui, io)
	imgui.IO_AddMouseButtonEvent(io, button, down)
}
