package main

import "core:fmt"
import "core:strconv"
import "core:sync"
import imgui "../vendor/odin-imgui"

// Drafts live on the window thread only. A capture restart discards them,
// so e.g. a profile selected for one card cannot be applied to another.
Device_Panel :: struct {
	refresh_requested: bool,
	generation, revision: u32,
	picture: [Device_Picture]i32,
	input: Audio_Input,
	gain: i32,
	file_action: Device_File_Action,
	preset: int,
	file_message: cstring,
	candidate: Device_Profile,
	candidate_name: [1024]u8,
}

device_panel_sync :: proc(panel: ^Device_Panel, r: ^Renderer, appearing: bool) {
	generation := sync.atomic_load_explicit(&r.capture_generation, .Acquire)
	if appearing || panel.generation != generation {
		// Leave an uncertain EDID mode visible until the user chooses
		// Refresh. An automatic refresh would silently clear the warning.
		verified := sync.atomic_load_explicit(&r.edid.notice, .Relaxed) == .None
		panel^ = {generation = generation, refresh_requested = verified}
	}
	if panel.refresh_requested && renderer_request_edid_refresh(r) {
		panel.refresh_requested = false
		panel.candidate, panel.file_message = {}, nil
	}
	if panel.revision != r.edid.device_revision && generation == r.edid.device_generation {
		s := &r.edid.device.settings
		control, changed := r.edid.device.changed.?
		if panel.revision == 0 || !changed || control == .Audio_Input || control == .Gain {
			panel.input, panel.gain = s.input, i32(s.gain)
		}
		panel.revision = r.edid.device_revision
		for p, control in s.picture do panel.picture[control] = p.value
	}
}

device_panel_label :: proc(ui: ^ImGui_State, label: cstring, width := f32(182)) {
	stack := imgui.GetContentRegionAvail().x < 390*ui.dpi_scale
	if !stack do imgui.AlignTextToFramePadding()
	imgui.TextUnformatted(label)
	if !stack do imgui.SameLine(width*ui.dpi_scale)
	imgui.SetNextItemWidth(-1)
}

device_panel_header :: proc(label: cstring, open := false) -> bool {
	imgui.PushStyleColorImVec4(.Text, UI_SECTION_COLOR)
	defer imgui.PopStyleColor()
	return imgui.CollapsingHeader(label, {.DefaultOpen} if open else {})
}

// Leave the value visible outside the thumb and report a completed drag
// before the numeric readout becomes the most recent ImGui item.
device_panel_slider :: proc(ui: ^ImGui_State, id: cstring, value: ^i32, low, high: i32) -> bool {
	width := imgui.CalcItemWidth()
	right := imgui.GetCursorPosX()+width
	// The common device ranges all fit four digits. Allow wider driver
	// ranges without measuring the bounds of every slider on every frame.
	number :: proc(buf: ^[12]u8, n: i32) -> cstring {
		digits := strconv.write_int(buf[:], i64(n), 10)
		buf[len(digits)] = 0
		return cstring(&buf[0])
	}
	buffer: [12]u8
	number_width := imgui.CalcTextSize("-999").x
	if low < -999 do number_width = max(number_width, imgui.CalcTextSize(number(&buffer, low)).x)
	if high > 9999 do number_width = max(number_width, imgui.CalcTextSize(number(&buffer, high)).x)
	imgui.SetNextItemWidth(width-number_width-imgui.GetStyle().ItemSpacing.x)
	ui_slider_int(ui, id, value, low, high)
	save := imgui.IsItemDeactivatedAfterEdit()
	text := number(&buffer, value^)
	imgui.SameLine(right-imgui.CalcTextSize(text).x)
	imgui.AlignTextToFramePadding()
	imgui.TextUnformatted(text)
	return save
}

device_panel_choice :: proc(ui: ^ImGui_State, label: cstring, selected := false) -> bool {
	if !settings_row(ui, label, checked = selected) do return false
	imgui.CloseCurrentPopup()
	return true
}

imgui_build_device_panel :: proc(ui: ^ImGui_State, r: ^Renderer, entering: bool) {
	panel := &ui.device
	device_panel_sync(panel, r, entering)
	ready := sync.atomic_load_explicit(&r.capture_ready, .Acquire) != 0 && !r.capture_suspended && r.reconnect_thread == nil
	idle := renderer_can_request_edid(r)
	valid := r.edid.device_valid && panel.generation == r.edid.device_generation
	settings := &r.edid.device.settings
	if r.edid.profile_warning != .None {
		ui_notice(fmt.ctprintf("Could not confirm the internal EDID (%s). Check the current profile before trying again.", EDID_ERROR_TEXT[r.edid.profile_warning]))
		if imgui.Button("Dismiss warning") do r.edid.profile_warning = .None
	}
	if !ready {
		if r.reconnect_thread != nil || sync.atomic_load_explicit(&r.capture_running, .Acquire) {
			imgui.TextDisabledUnformatted("Connecting to the capture card...")
		} else {
			ui_notice("4K X unavailable. Connect the card and choose Reconnect capture.")
		}
		return
	}
	status := sync.atomic_load_explicit(&r.edid.status, .Acquire)
	if !idle || panel.refresh_requested {
		imgui.TextDisabledUnformatted("Reading settings..." if status == .Reading || panel.refresh_requested else "Applying settings...")
	} else if r.edid.device.error != .None {
		suffix := " Refresh to check the card." if r.edid.device.disposition == .May_Have_Applied else ""
		ui_notice(fmt.ctprintf("Device request failed (%s).%s", EDID_ERROR_TEXT[r.edid.device.error], suffix))
	} else if !valid && sync.atomic_load_explicit(&r.edid.notice, .Relaxed) != .None {
		ui_notice("Choose Refresh to verify the EDID mode and load all device settings.")
	} else if valid {
		imgui.PushStyleColorImVec4(.Text, UI_MUTED_COLOR)
		imgui.TextWrappedUnformatted(fmt.ctprintf("HDMI   %s", device_signal_text(&settings.info)))
		imgui.PopStyleColor()
	}
	imgui.BeginDisabled(!idle || panel.refresh_requested)
	defer imgui.EndDisabled()
	if device_panel_header("Video", true) do device_panel_video(ui, r, valid)
	if valid {
		if device_panel_header("Audio input", true) do device_panel_audio(ui, r, settings)
		if device_panel_header("Picture") do device_panel_picture(ui, r, settings)
	}
	if device_panel_header("EDID", true) do device_panel_edid(ui, r, valid)
	if !valid do return
	if device_panel_header("Device information") {
		info := &settings.info
		ui_metric("Firmware", device_firmware_text(info))
		ui_metric("Serial number", device_serial_text(info))
		ui_metric("USB speed", device_usb_text(info))
		ui_metric("Capture", fmt.ctprintf("%dx%d %s", r.mode.width, r.mode.height, CAPTURE_FORMAT_NAME[r.mode.format]))
	}
}

device_panel_edid :: proc(ui: ^ImGui_State, r: ^Renderer, valid: bool) {
	Normal :: bit_set[EDID_Availability]{.Ready, .Reading, .Applying}
	mode_status := sync.atomic_load_explicit(&r.edid.status, .Acquire)
	mode_known := sync.atomic_load_explicit(&r.edid.mode_known, .Relaxed) != 0
	mode := sync.atomic_load_explicit(&r.edid.mode, .Relaxed)
	device_panel_label(ui, "Input EDID mode")
	imgui.BeginDisabled(mode_status != .Ready || !mode_known)
	if imgui.BeginCombo("##edid", EDID_MODE_NAME[mode] if mode_known else "Unknown") {
		for option in ([?]struct {mode: EDID_Mode, tooltip: cstring}{
			{.Merged, "Combine the display and capture card capabilities."},
			{.Display, "Use only the capabilities reported by your TV or monitor."},
			{.Internal, "Use the EDID stored on the card. An unsupported mode can blank your display."},
		}) {
			if device_panel_choice(ui, EDID_MODE_NAME[option.mode], mode == option.mode) do renderer_request_edid_mode(r, option.mode)
			ui_item_tooltip(ui, option.tooltip)
		}
		imgui.EndCombo()
	}
	imgui.EndDisabled()
	ui_item_tooltip(ui, "Changing the EDID briefly interrupts HDMI and reopens capture.")
	if mode_status not_in Normal || sync.atomic_load_explicit(&r.edid.notice, .Relaxed) != .None {
		ui_notice(edid_status_text(r, mode_status, mode_known, mode))
	}

	if valid do device_panel_profiles(ui, r, &r.edid.device.settings, mode_status == .Ready && mode_known && mode == .Internal)
}

device_panel_video :: proc(ui: ^ImGui_State, r: ^Renderer, valid: bool) {
	Normal :: bit_set[EDID_Availability]{.Ready, .Reading, .Applying}
	range_status := sync.atomic_load_explicit(&r.edid.color_range_status, .Acquire)
	range_known := sync.atomic_load_explicit(&r.edid.color_range_known, .Relaxed) != 0
	range := sync.atomic_load_explicit(&r.edid.color_range, .Relaxed)
	device_panel_label(ui, "HDMI color range")
	imgui.BeginDisabled(range_status != .Ready || !range_known)
	if imgui.BeginCombo("##range", COLOR_RANGE_NAME[range] if range_known else "Unknown") {
		for option in Color_Range {
			if device_panel_choice(ui, COLOR_RANGE_NAME[option], range == option) do renderer_request_color_range(r, option)
			switch option {
			case .Auto: ui_item_tooltip(ui, "Match the range sent by the HDMI source.")
			case .Expand: ui_item_tooltip(ui, "Convert limited range (16-235) to full range (0-255).")
			case .Shrink: ui_item_tooltip(ui, "Convert full range (0-255) to limited range (16-235).")
			}
		}
		imgui.EndCombo()
	}
	imgui.EndDisabled()
	if range_status not_in Normal || sync.atomic_load_explicit(&r.edid.color_range_error, .Relaxed) != .None {
		ui_notice(color_range_status_text(r, range_status, range_known, range))
	}
	if !valid do return
	settings := &r.edid.device.settings
	if settings.tone_error == .None {
		if settings_row(ui, "HDR tone mapping", checked = settings.tone_mapping, kind = .Toggle) {
			renderer_request_device_change(r, ui.device.generation, {control = .Tone_Mapping, value = i32(!settings.tone_mapping)})
		}
		ui_item_tooltip(ui, "Let the 4K X convert HDR input to SDR for capture. This does not change HDMI passthrough.")
	} else {
		device_panel_label(ui, "HDR tone mapping")
		imgui.TextDisabledUnformatted("Unavailable")
		ui_item_tooltip(ui, EDID_ERROR_TEXT[settings.tone_error])
	}
}

device_panel_audio :: proc(ui: ^ImGui_State, r: ^Renderer, s: ^Device_Settings) {
	if s.audio_error != .None {
		ui_notice(fmt.ctprintf("Audio controls unavailable (%s).", EDID_ERROR_TEXT[s.audio_error]))
		return
	}
	panel := &ui.device
	device_panel_label(ui, "Source")
	if imgui.BeginCombo("##input", AUDIO_INPUT_NAME[panel.input]) {
		for option in Audio_Input {
			if device_panel_choice(ui, AUDIO_INPUT_NAME[option], panel.input == option) do panel.input = option
		}
		imgui.EndCombo()
	}
	ui_item_tooltip(ui, "Select HDMI or the 3.5 mm line input for Chat Link. The title bar controls playback volume separately.")
	if panel.input != s.input {
		imgui.TextWrappedUnformatted(fmt.ctprintf("The card currently uses %s.", AUDIO_INPUT_NAME[s.input]))
		if imgui.Button("Save input to card") {
			renderer_request_device_change(r, panel.generation, {control = .Audio_Input, value = i32(panel.input)})
		}
		imgui.SameLine()
		if imgui.Button("Cancel##input") do panel.input = s.input
	} else if s.input == .Analog {
		device_panel_label(ui, "Line-in gain")
		device_panel_slider(ui, "##gain", &panel.gain, 0, 255)
		imgui.BeginDisabled(panel.gain == i32(s.gain))
		if imgui.Button("Save gain") {
			renderer_request_device_change(r, panel.generation, {control = .Gain, value = panel.gain})
		}
		imgui.EndDisabled()
		imgui.SameLine()
		if imgui.Button("Default (128)") do panel.gain = 128
	}
}

// Capture recovery can begin between a slider press and its release. If the
// worker cannot accept the edit, show the last value read from the card.
device_panel_commit_picture :: proc(panel: ^Device_Panel, r: ^Renderer, control: Device_Picture) {
	p := r.edid.device.settings.picture[control]
	value := &panel.picture[control]
	if p.known && p.step > 0 && value^ >= p.min && value^ <= p.max {
		value^ -= i32((i64(value^)-i64(p.min))%i64(p.step))
		if renderer_request_device_change(r, panel.generation, {control = .Picture, picture = control, value = value^}) do return
	}
	value^ = p.value
}

device_panel_picture :: proc(ui: ^ImGui_State, r: ^Renderer, s: ^Device_Settings) {
	panel := &ui.device
	for p, control in s.picture {
		imgui.PushIDInt(i32(control))
		device_panel_label(ui, DEVICE_PICTURE_NAME[control], 128)
		if p.known {
			imgui.SetNextItemWidth(-73*ui.dpi_scale)
			value := &panel.picture[control]
			save := device_panel_slider(ui, "##picture", value, p.min, p.max)
			// ImGui also deactivates the slider when Windows cancels a
			// drag. Only an actual button release should write to the card.
			if save && !imgui.IsMouseReleased(.Left) {
				value^ = p.value
				save = false
			}
			imgui.SameLine()
			if imgui.Button("Reset") {
				value^ = p.default_value
				save = true
			}
			if ui_tooltip_hovered() do ui_tooltip(ui, fmt.ctprintf("Restore the device default of %d.", p.default_value))
			if save do device_panel_commit_picture(panel, r, control)
		} else {
			imgui.TextDisabledUnformatted("Unavailable")
		}
		imgui.PopID()
	}
}

device_panel_profiles :: proc(ui: ^ImGui_State, r: ^Renderer, s: ^Device_Settings, internal: bool) {
	panel := &ui.device
	device_panel_label(ui, "Internal EDID")
	if s.profile_error != .None {
		imgui.TextDisabledUnformatted("Unavailable")
		ui_item_tooltip(ui, EDID_ERROR_TEXT[s.profile_error])
		return
	}
	imgui.TextWrappedUnformatted(s.files.current if s.files.current != nil else device_profile_name(&s.profile))
	if imgui.Button("Save copy...") {
		panel.file_action = .Export
		post_ui_action(.Profile_File)
	}
	imgui.SameLine()
	imgui.BeginDisabled(!internal || !s.files.writer)
	if imgui.Button("Change...") do imgui.OpenPopup("##profile_list")
	imgui.EndDisabled()
	if !internal {
		ui_item_tooltip(ui, "Select Internal as the input EDID mode to change this profile.")
	}
	if !s.files.writer {
		imgui.TextWrappedUnformatted("Install Elgato 4K Capture Utility to write an EDID.")
	}
	size := imgui.GetIO().DisplaySize
	width := min(286*ui.dpi_scale, size.x-12*ui.dpi_scale)
	imgui.SetNextWindowSizeConstraints({width, 0}, {width, size.y-12*ui.dpi_scale})
	if imgui.BeginPopup("##profile_list") {
		for preset, i in DEVICE_PRESETS {
			if !s.files.presets[i] do continue
			if device_panel_choice(ui, preset.label, preset.label == s.files.current) {
				panel.candidate = {}
				panel.preset = i
				panel.file_action = .Preset
				post_ui_action(.Profile_File)
			}
			if preset.file == "Custom_EDID_4K_X_Switch2_VRR.bin" {
				ui_item_tooltip(ui, "For Switch 2 games with VRR. This preset does not advertise 4K HDR.")
			}
		}
		imgui.Separator()
		if device_panel_choice(ui, "Custom .bin file...") {
			panel.candidate = {}
			panel.preset = -1
			panel.file_action = .Browse
			post_ui_action(.Profile_File)
		}
		imgui.EndPopup()
	}
	if panel.file_message != nil do imgui.TextWrappedUnformatted(panel.file_message)
	if internal && panel.candidate.size > 0 {
		label := DEVICE_PRESETS[panel.preset].label if panel.preset >= 0 else cast(cstring)&panel.candidate_name[0]
		imgui.TextWrappedUnformatted(fmt.ctprintf("Selected   %s", label))
		ui_notice("This replaces the EDID on the card. An unsupported mode can blank your display. Keep USB connected while saving.")
		if imgui.Button("Apply EDID") {
			if renderer_request_device_change(r, panel.generation, {control = .Profile, profile = panel.candidate}) {
				panel.candidate = {}
			}
		}
		imgui.SameLine()
		if imgui.Button("Cancel##profile") do panel.candidate = {}
	}
}
