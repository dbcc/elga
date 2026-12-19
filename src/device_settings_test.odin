package main

import "core:testing"
import "core:thread"
import win32 "core:sys/windows"

@(test)
device_result_deferred_during_draw_test :: proc(t: ^testing.T) {
	r := Renderer{ready = true, capture_generation = 3, drawing = true}
	defer {
		if r.reconnect_thread != nil {
			thread.join(r.reconnect_thread)
			thread.destroy(r.reconnect_thread)
		}
	}
	renderer_publish_edid_result(&r, {
		kind = .Set, generation = 3, request_id = 4,
		mode = .Internal, mode_known = true, disposition = .Applied,
	})
	renderer_handle_edid_result(&r, 3, 4)
	renderer_poll_edid_result(&r)
	testing.expect(t, r.edid.result_pending == 1 && r.edid.restore_pending == 0)
	testing.expect(t, r.reconnect_thread == nil && r.edid.status == .Reconnecting)

	r.drawing = false
	renderer_poll_edid_result(&r)
	testing.expect(t, r.edid.result_pending == 0 && r.edid.restore_pending == 1)
	testing.expect(t, r.reconnect_thread != nil && r.capture_generation == 4)
}

@(test)
device_picture_rejected_edit_test :: proc(t: ^testing.T) {
	r := Renderer{ready = true, capture_ready = 1, capture_generation = 2,
		edid = {device_generation = 2, device_valid = true}}
	r.capture_event = win32.CreateEventW(nil, false, false, nil)
	if !testing.expect(t, r.capture_event != nil) do return
	defer win32.CloseHandle(r.capture_event)
	r.edid.device.settings.picture[.Hue] = {-100, 100, 5, 0, -20, true}
	panel := Device_Panel{generation = 2}
	r.capture_refresh = 1
	for value in ([?]i32{0, 47}) {
		panel.picture[.Hue] = value
		device_panel_commit_picture(&panel, &r, .Hue)
		testing.expect_value(t, panel.picture[.Hue], -20)
		testing.expect_value(t, r.edid.request_kind, EDID_Request_Kind.None)
	}
	r.capture_refresh = 0
	panel.picture[.Hue] = -101
	device_panel_commit_picture(&panel, &r, .Hue)
	testing.expect_value(t, panel.picture[.Hue], -20)
	testing.expect_value(t, r.edid.request_kind, EDID_Request_Kind.None)
	panel.picture[.Hue] = 47
	device_panel_commit_picture(&panel, &r, .Hue)
	testing.expect_value(t, panel.picture[.Hue], 45)
	testing.expect_value(t, r.edid.request_kind, EDID_Request_Kind.Set_Device)
	testing.expect(t, r.edid.change.picture == .Hue && r.edid.change.value == 45)
}

@(test)
tone_mapping_wire_and_readback_test :: proc(t: ^testing.T) {
	f := EDID_Test_Transport{version = 4, tone_mapping = 1}
	tx := edid_test_transport(&f)
	enabled, disposition, error := device_set_tone_mapping(&tx, false)
	testing.expect(t, !enabled && error == .None && disposition == .Applied)
	testing.expect_value(t, f.command_count, 5)
	testing.expect_value(t, f.commands[1], u32(0x90))
	testing.expect_value(t, f.commands[4], u32(0x90))
	testing.expect_value(t, f.command_bytes[2], [16]u8{0xa1, 7, 0, 0, 0x1f, 0, 0, 0, 0, 0x39, 0, 0, 0, 0, 0, 0})

	for fault in ([?]EDID_Test_Fault{.None, .Length_Write, .Data_Write, .Mismatch}) {
		f = {version = 4, fault = fault}
		enabled, disposition, error = device_set_tone_mapping(&tx, true)
		#partial switch fault {
		case .None: testing.expect(t, enabled && error == .None && disposition == .Applied)
		case .Length_Write: testing.expect(t, error == .Length_Write_Failed && disposition == .Not_Applied)
		case .Data_Write: testing.expect(t, error == .Write_Failed && disposition == .May_Have_Applied)
		case .Mismatch: testing.expect(t, !enabled && error == .Readback_Mismatch && disposition == .Applied_Mismatch)
		}
		if fault != .Length_Write {
			testing.expect_value(t, f.commands[2], u32(0x1f))
			testing.expect_value(t, f.command_bytes[2][8], u8(1))
		} else {
			testing.expect_value(t, f.command_count, 2)
		}
	}
	f = {version = 4, tone_mapping = 2}
	_, disposition, error = device_set_tone_mapping(&tx, true)
	testing.expect(t, error == .Unknown_Tone_Mapping && disposition == .Not_Applied)
	testing.expect_value(t, f.command_count, 2)
	f = {version = 4, tone_mapping = 1}
	_, disposition, error = device_set_tone_mapping(&tx, true)
	testing.expect(t, error == .None && disposition == .Not_Applied)
	testing.expect_value(t, f.command_count, 2)
}

@(test)
device_panel_session_and_request_test :: proc(t: ^testing.T) {
	r := Renderer{ready = true, capture_ready = 1, capture_running = true, capture_generation = 3}
	r.capture_event = win32.CreateEventW(nil, false, false, nil)
	if !testing.expect(t, r.capture_event != nil) do return
	defer win32.CloseHandle(r.capture_event)
	panel: Device_Panel
	device_panel_sync(&panel, &r, true)
	testing.expect_value(t, r.edid.request_kind, EDID_Request_Kind.Refresh)
	r.edid.request_kind, r.edid.operation_active = .None, EDID_OPERATION_READ
	testing.expect(t, capture_should_read(&r) && !renderer_can_reconnect(&r))
	renderer_publish_edid_result(&r, {
		kind = .Refresh, generation = 3, request_id = 1,
		mode = .Merged, mode_known = true, color_range_known = true,
		device = {settings = {gain = 150, files = {writer = true}, picture = {
			.Brightness = {}, .Contrast = {}, .Saturation = {}, .Hue = {0, 254, 2, 128, 120, true},
		}}},
	})
	testing.expect(t, !r.edid.device_valid && renderer_edid_busy(&r))
	renderer_handle_edid_result(&r, 2, 1)
	testing.expect(t, !r.edid.device_valid)
	renderer_poll_edid_result(&r)
	device_panel_sync(&panel, &r, false)
	testing.expect(t, r.edid.device_valid && !renderer_edid_busy(&r))
	testing.expect_value(t, panel.gain, 150)
	testing.expect_value(t, panel.picture[.Hue], 120)

	testing.expect(t, !renderer_request_device_change(&r, 2, {control = .Tone_Mapping, value = 1}))
	testing.expect(t, !renderer_request_device_change(&r, 3, {control = .Gain, value = 120}))
	testing.expect(t, !renderer_request_device_change(&r, 3, {control = .Audio_Input, value = 2}))
	testing.expect(t, !renderer_request_device_change(&r, 3, {control = .Picture, picture = .Hue, value = 129}))
	testing.expect(t, !renderer_request_device_change(&r, 3, {control = .Profile, profile = profile_fixture(2)}))
	testing.expect(t, renderer_request_device_change(&r, 3, {control = .Audio_Input, value = 0}))
	testing.expect(t, !renderer_edid_busy(&r))
	panel.input = .Analog
	testing.expect(t, renderer_request_device_change(&r, 3, {control = .Tone_Mapping, value = 1}))
	testing.expect(t, !renderer_request_edid_refresh(&r) && !renderer_request_color_range(&r, .Expand))
	testing.expect_value(t, r.edid.request_kind, EDID_Request_Kind.Set_Device)
	r.edid.request_kind, r.edid.operation_active = .None, EDID_OPERATION_WRITE
	testing.expect(t, !capture_should_read(&r))
	f := EDID_Test_Transport{version = 4}
	tx := edid_test_transport(&f)
	outcome := device_apply_change(&tx, nil, &r.edid.change, &r.edid.device.settings)
	renderer_publish_edid_result(&r, {kind = .Set_Device, generation = 3, request_id = 2, device = outcome})
	renderer_poll_edid_result(&r)
	device_panel_sync(&panel, &r, false)
	testing.expect(t, r.edid.device.settings.tone_mapping && r.edid.mode == .Merged && r.edid.color_range_known != 0)
	testing.expect(t, panel.input == .Analog && r.edid.device.settings.input == .HDMI)
	testing.expect(t, r.reconnect_thread == nil && capture_should_read(&r))

	panel.candidate = profile_fixture(2)
	r.capture_generation = 4
	r.capture_ready = 0
	device_panel_sync(&panel, &r, false)
	testing.expect(t, panel.candidate.size == 0 && panel.refresh_requested && panel.input == .HDMI)
}

@(test)
device_profile_and_abandoned_request_test :: proc(t: ^testing.T) {
	r := Renderer{ready = true, capture_ready = 1, capture_running = true, capture_generation = 7,
		edid = {device_generation = 7, device_valid = true, status = .Ready, mode_known = 1, mode = .Internal}}
	r.capture_event = win32.CreateEventW(nil, false, false, nil)
	if !testing.expect(t, r.capture_event != nil) do return
	defer win32.CloseHandle(r.capture_event)
	change := Device_Change{control = .Profile, profile = profile_fixture(2)}
	testing.expect(t, !renderer_request_device_change(&r, 7, change))
	r.edid.device.settings.files.writer = true
	testing.expect(t, renderer_request_device_change(&r, 7, change))
	change.profile.data[20] = 0
	testing.expect_value(t, r.edid.change.profile, profile_fixture(2))
	r.capture_running, r.capture_ready = false, 0
	renderer_edid_capture_failed(&r, 6)
	testing.expect_value(t, r.edid.request_kind, EDID_Request_Kind.Set_Device)
	renderer_edid_capture_failed(&r, 7)
	renderer_poll_edid_result(&r)
	testing.expect(t, !r.edid.device_valid && renderer_can_reconnect(&r))
	testing.expect_value(t, r.edid.device.error, EDID_Protocol_Error.Cancelled)

	// A later refresh must not silently dismiss an unconfirmed profile write.
	renderer_publish_edid_result(&r, {kind = .Set_Device, generation = 7, request_id = 2,
		device = {changed = Device_Control.Profile, error = .Readback_Failed, disposition = .May_Have_Applied}})
	renderer_poll_edid_result(&r)
	r.capture_generation = 8
	renderer_publish_edid_result(&r, {kind = .Refresh, generation = 8, request_id = 3})
	renderer_poll_edid_result(&r)
	testing.expect_value(t, r.edid.profile_warning, EDID_Protocol_Error.Readback_Failed)
}
