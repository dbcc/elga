package main

import "core:sync"

// The extended panel is read on demand. No additional device traffic at
// startup, on background reconnects, or on every video frame.
Device_Settings :: struct {
	info: Device_Info,
	tone_mapping: bool,
	tone_error: EDID_Protocol_Error,
	input: Audio_Input,
	gain: u8,
	audio_error: EDID_Protocol_Error,
	picture: [Device_Picture]Device_Picture_Value,
	profile: Device_Profile,
	profile_error: EDID_Protocol_Error,
	files: Device_Profile_Files,
}

Device_Control :: enum {
	Tone_Mapping,
	Audio_Input,
	Gain,
	Picture,
	Profile,
}

Device_Change :: struct {
	control: Device_Control,
	value: i32,
	picture: Device_Picture,
	profile: Device_Profile,
}

Device_Result :: struct {
	settings: Device_Settings,
	changed: Maybe(Device_Control), // nil for a complete refresh
	error: EDID_Protocol_Error,
	disposition: EDID_Set_Disposition,
}

// Studio's AT_Get_HDR2SDR_OnOff_Status reports the user's switch. The
// active HDR signal and whether conversion is happening are separate facts.
DEVICE_GET_TONE_MAPPING :: u32(0x90)
DEVICE_SET_TONE_MAPPING :: u32(0x1f)

device_read_tone_mapping :: proc(t: ^EDID_Transport) -> (enabled: bool, error: EDID_Protocol_Error) {
	edid_validate_protocol(t) or_return
	reply: [4]u8
	n := edid_query_reply(t, DEVICE_GET_TONE_MAPPING, nil, reply[:]) or_return
	if n == 0 do return false, .Unexpected_Response_Length
	if reply[0] > 1 do return false, .Unknown_Tone_Mapping
	return reply[0] == 1, .None
}

device_set_tone_mapping :: proc(t: ^EDID_Transport, enabled: bool) -> (actual: bool, disposition: EDID_Set_Disposition, error: EDID_Protocol_Error) {
	current := device_read_tone_mapping(t) or_return
	if current == enabled do return current, .Not_Applied, .None
	input := [1]u8{u8(enabled)}
	reply: [4]u8
	_, error = edid_command_reply(t, DEVICE_SET_TONE_MAPPING, input[:], reply[:])
	if error == .Length_Write_Failed do return current, .Not_Applied, error
	if error != .None do return false, .May_Have_Applied, error
	actual, error = device_read_tone_mapping(t)
	if error != .None do return false, .May_Have_Applied, .Readback_Failed
	if actual != enabled do return actual, .Applied_Mismatch, .Readback_Mismatch
	return actual, .Applied, .None
}

device_read_settings :: proc(t: ^EDID_Transport, source: ^IMFMediaSource) -> (s: Device_Settings) {
	s.info = device_read_info(t)
	s.tone_mapping, s.tone_error = device_read_tone_mapping(t)
	s.input, s.gain, s.audio_error = edid_read_audio_settings(t)
	s.picture = device_read_picture(source)
	s.profile, s.profile_error = device_profile_read(t)
	if s.profile_error == .None do s.files = device_profile_files(&s.profile)
	return
}

// Window thread. Never queue data from a previous card or an unverified
// setting. The worker verifies hardware values again before each write.
renderer_request_device_change :: proc(r: ^Renderer, generation: u32, change: Device_Change) -> bool {
	if !renderer_can_request_edid(r) || generation != sync.atomic_load_explicit(&r.capture_generation, .Acquire) ||
	   generation != r.edid.device_generation || !r.edid.device_valid {
		return false
	}
	s := &r.edid.device.settings
	v := change.value
	switch change.control {
	case .Tone_Mapping:
		if s.tone_error != .None || v < 0 || v > 1 do return false
		if s.tone_mapping == (v == 1) do return true
	case .Audio_Input:
		if s.audio_error != .None || v < 0 || v >= len(Audio_Input) do return false
		if s.input == Audio_Input(v) do return true
	case .Gain:
		if s.audio_error != .None || s.input != .Analog || v < 0 || v > 255 do return false
		if s.gain == u8(v) do return true
	case .Picture:
		if int(change.picture) >= len(Device_Picture) do return false
		p := s.picture[change.picture]
		if !p.known || !device_picture_allows(p, v) do return false
		if v == p.value do return true
	case .Profile:
		if !s.files.writer || s.profile_error != .None || sync.atomic_load_explicit(&r.edid.status, .Acquire) != .Ready ||
		   sync.atomic_load_explicit(&r.edid.mode_known, .Relaxed) == 0 ||
		   sync.atomic_load_explicit(&r.edid.mode, .Relaxed) != .Internal {
			return false
		}
		profile := change.profile
		if profile.size <= 0 || profile.size > len(profile.data) ||
		   device_profile_size(profile.data[:profile.size]) != profile.size {
			return false
		}
		if change.profile == s.profile do return true
	}
	r.edid.change = change
	renderer_queue_edid_request(r, .Set_Device)
	return true
}

// The worker owns the previous snapshot until it publishes result_pending.
// Only a profile change can require the HDMI link to be renegotiated.
device_apply_change :: proc(t: ^EDID_Transport, source: ^IMFMediaSource, change: ^Device_Change, previous: ^Device_Settings) -> (result: Device_Result) {
	result.settings = previous^
	result.changed = change.control
	s := &result.settings
	known: bool
	switch change.control {
	case .Tone_Mapping:
		s.tone_mapping, result.disposition, result.error = device_set_tone_mapping(t, change.value == 1)
		if result.disposition != .Applied_Mismatch do s.tone_error = result.error
	case .Audio_Input:
		s.input, known, result.disposition, result.error = edid_set_audio_input(t, Audio_Input(change.value))
		if !known do s.audio_error = result.error
	case .Gain:
		s.gain, known, result.disposition, result.error = edid_set_audio_gain(t, u8(change.value))
		if !known do s.audio_error = result.error
	case .Picture:
		s.picture[change.picture], result.error = device_set_picture(source, change.picture, change.value)
	case .Profile:
		s.profile, known, result.disposition, result.error = device_profile_set(t, change.profile, expected = &previous.profile)
		if known && s.profile != previous.profile do s.files.current = nil
		if !known do s.profile_error = result.error
	}
	return
}
