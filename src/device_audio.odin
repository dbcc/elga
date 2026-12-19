package main

// 4K X hardware routing. This is separate from the Windows playback endpoint
// and the viewer's software volume. The enum values are the card's wire values.
Audio_Input :: enum u32 {
	HDMI,
	Analog,
}

@(rodata)
AUDIO_INPUT_NAME := [Audio_Input]cstring{
	.HDMI   = "HDMI",
	.Analog = "Analog (3.5 mm)",
}

AUDIO_INPUT_OFFSET :: 0
AUDIO_GAIN_OFFSET  :: 2
AUDIO_CODEC_READ   :: u32(0x1b)
AUDIO_CODEC_WRITE  :: u32(0x1c)
AUDIO_CODEC_ADDR   :: u8(0x4a)
AUDIO_GPIO_SET     :: u32(0x5b)
AUDIO_BLOCK_READ   :: u32(0x52)
AUDIO_BLOCK_WRITE  :: u32(0x51)

// Only two bytes of this shared block belong to these controls. Always
// preserve every other byte, including the independent PCM gain at index 1.
Audio_Card_Block :: [32]u8

audio_codec_read :: proc(t: ^EDID_Transport, register: u8) -> (value: u8, error: EDID_Protocol_Error) {
	// Bus, address, little-endian write length, register, read length.
	request := [7]u8{0, AUDIO_CODEC_ADDR, 1, 0, register, 1, 0}
	reply: [4]u8
	n := edid_query_reply(t, AUDIO_CODEC_READ, request[:], reply[:]) or_return
	if n < 2 do return 0, .Unexpected_Response_Length
	if reply[0] != 1 do return 0, .Device_Rejected
	return reply[1], .None
}

// Both the MCU write and GPIO command return a success byte. A valid RTICE
// envelope alone does not establish that the transaction succeeded.
audio_card_command :: proc(t: ^EDID_Transport, command: u32, request: []u8) -> EDID_Protocol_Error {
	reply: [4]u8
	n := edid_command_reply(t, command, request, reply[:]) or_return
	if n == 0 do return .Unexpected_Response_Length
	if reply[0] != 1 do return .Device_Rejected
	return .None
}

audio_codec_write :: proc(t: ^EDID_Transport, register, value: u8) -> EDID_Protocol_Error {
	request := [6]u8{0, AUDIO_CODEC_ADDR, 2, 0, register, value}
	return audio_card_command(t, AUDIO_CODEC_WRITE, request[:])
}

audio_card_read_block :: proc(t: ^EDID_Transport) -> (block: Audio_Card_Block, error: EDID_Protocol_Error) {
	edid_validate_protocol(t) or_return
	edid_query_command(t, AUDIO_BLOCK_READ, block[:]) or_return
	if block[AUDIO_INPUT_OFFSET] > u8(Audio_Input.Analog) do return {}, .Unknown_Audio_Input
	return block, .None
}

audio_card_read_verified :: proc(t: ^EDID_Transport) -> (block: Audio_Card_Block, error: EDID_Protocol_Error) {
	block = audio_card_read_block(t) or_return
	// USB IDs are shared across revisions. Only program a CS42L51. Bits
	// 7:3 of register 1 identify the chip, bits 2:0 are its revision.
	chip := audio_codec_read(t, 1) or_return
	if chip >> 3 != 0x1b do return {}, .Unsupported
	return block, .None
}

edid_read_audio_settings :: proc(t: ^EDID_Transport) -> (input: Audio_Input, gain: u8, error: EDID_Protocol_Error) {
	block := audio_card_read_verified(t) or_return
	return Audio_Input(block[AUDIO_INPUT_OFFSET]), block[AUDIO_GAIN_OFFSET], .None
}

Audio_Codec_Setting :: struct {
	register, value: u8,
}

// Verify the live mixer before making the change persistent. No write in
// this sequence is replayed on an ambiguous or missing reply.
audio_codec_apply :: proc(t: ^EDID_Transport, settings: []Audio_Codec_Setting) -> EDID_Protocol_Error {
	for setting in settings {
		audio_codec_write(t, setting.register, setting.value) or_return
	}
	for setting in settings {
		value := audio_codec_read(t, setting.register) or_return
		if value != setting.value do return .Readback_Mismatch
	}
	return .None
}

// Elgato Studio's CS42L51 routing sequence. Registers 0x0e/0x0f control
// the ADC mix, 0x10/0x11 the PCM mix. Bit 7 is mute. Keep the gain bits
// intact so switching inputs does not reset analog gain.
audio_codec_route :: proc(t: ^EDID_Transport, input: Audio_Input) -> EDID_Protocol_Error {
	control := audio_codec_read(t, 4) or_return
	adc := audio_codec_read(t, 0x0e) or_return
	pcm := audio_codec_read(t, 0x10) or_return
	adc = (adc & 0x7f) | (0x80 if input == .HDMI else 0)
	pcm = (pcm & 0x7f) | (0x80 if input == .Analog else 0)

	audio_codec_write(t, 9, 0x42) or_return
	audio_codec_write(t, 3, 0xa0) or_return
	gpio := [3]u8{0, 5, 0}
	audio_card_command(t, AUDIO_GPIO_SET, gpio[:]) or_return
	audio_codec_write(t, 4, control & 0xfe) or_return
	audio_codec_write(t, 7, 0) or_return
	return audio_codec_apply(t, {
		{0x0e, adc}, {0x0f, adc}, {0x10, pcm}, {0x11, pcm},
		{4, (control & 0xbe) | 2}, {7, 0},
	})
}

// Studio uses 128 as unity. Positive gain goes through the analog PGA
// first, then the ADC mixer. Negative values use the ADC attenuator.
audio_codec_gain :: proc(t: ^EDID_Transport, gain: u8) -> EDID_Protocol_Error {
	adc := audio_codec_read(t, 0x0e) or_return
	pga := u8(clamp(int(gain)-128, 0, 24))
	mix := (adc & 0x80) | u8(clamp(int(gain)-152, 0, 24))
	if gain < 128 {
		attenuation := gain+128
		return audio_codec_apply(t, {
			{0x0a, 0}, {0x0b, 0}, {0x0c, attenuation}, {0x0d, attenuation}, {0x0e, mix}, {0x0f, mix},
		})
	}
	return audio_codec_apply(t, {
		{0x0a, pga}, {0x0b, pga}, {0x0e, mix}, {0x0f, mix}, {0x0c, 0}, {0x0d, 0},
	})
}

// Keep flash writes single-shot. Re-read just before committing to avoid
// overwriting another utility's change during the codec transaction.
audio_card_apply :: proc(t: ^EDID_Transport, offset: int, value: u8) -> (actual: u8, known: bool, disposition: EDID_Set_Disposition, error: EDID_Protocol_Error) {
	if offset != AUDIO_INPUT_OFFSET && offset != AUDIO_GAIN_OFFSET do return 0, false, .Not_Applied, .Unsupported
	before := audio_card_read_verified(t) or_return
	// Another utility can switch to HDMI while the analog gain UI is open.
	if offset == AUDIO_GAIN_OFFSET && before[AUDIO_INPUT_OFFSET] != u8(Audio_Input.Analog) {
		return 0, false, .Not_Applied, .Readback_Mismatch
	}
	if before[offset] == value do return value, true, .Not_Applied, .None

	// A partial codec update can change the live signal even if flash
	// remains untouched. Never report the old value as confirmed then.
	if offset == AUDIO_INPUT_OFFSET {
		error = audio_codec_route(t, Audio_Input(value))
	} else {
		error = audio_codec_gain(t, value)
	}
	if error != .None do return 0, false, .May_Have_Applied, error
	block, refresh_error := audio_card_read_block(t)
	if refresh_error != .None do return 0, false, .May_Have_Applied, refresh_error
	if block != before do return 0, false, .May_Have_Applied, .Readback_Mismatch
	block[offset] = value
	reply: [32]u8
	_, error = edid_command_reply(t, AUDIO_BLOCK_WRITE, block[:], reply[:])
	if error != .None do return 0, false, .May_Have_Applied, error
	confirmed, readback_error := audio_card_read_block(t)
	if readback_error != .None do return 0, false, .May_Have_Applied, .Readback_Failed
	if confirmed != block do return confirmed[offset], true, .Applied_Mismatch, .Readback_Mismatch
	return value, true, .Applied, .None
}

edid_set_audio_input :: proc(t: ^EDID_Transport, requested: Audio_Input) -> (Audio_Input, bool, EDID_Set_Disposition, EDID_Protocol_Error) {
	if requested != .HDMI && requested != .Analog do return .HDMI, false, .Not_Applied, .Unknown_Audio_Input
	value, known, disposition, error := audio_card_apply(t, AUDIO_INPUT_OFFSET, u8(requested))
	return Audio_Input(value), known, disposition, error
}

edid_set_audio_gain :: proc(t: ^EDID_Transport, requested: u8) -> (u8, bool, EDID_Set_Disposition, EDID_Protocol_Error) {
	return audio_card_apply(t, AUDIO_GAIN_OFFSET, requested)
}
