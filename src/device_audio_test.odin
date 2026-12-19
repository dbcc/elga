package main

import "core:testing"

Audio_Card_Fixture :: struct {
	block: Audio_Card_Block,
	registers: [256]u8,
	length: u16,
	response: [40]u8,
	response_length: u16,
	codec_writes, gpio_writes, flash_writes, block_reads: int,
	cancelled, short_block, bad_version, reject_codec_read, reject_gpio: bool,
	ignore_codec_write, concurrent_change, flash_failed, flash_mismatch: bool,
}

// Read-only snapshot of a PID 009B Rev. 2 card in HDMI mode with gain 150.
// The remainder of the shared block is synthetic and deliberately nonzero.
audio_card_fixture :: proc() -> Audio_Card_Fixture {
	f: Audio_Card_Fixture
	f.block[1], f.block[2] = 0x80, 0x96
	for i in 3..<len(f.block) do f.block[i] = u8(i*7)
	f.registers[1] = 0xd9
	f.registers[3], f.registers[4], f.registers[9] = 0xa0, 0x0e, 0x42
	f.registers[0x0a], f.registers[0x0b] = 0x16, 0x16
	f.registers[0x0e], f.registers[0x0f] = 0x80, 0x80
	return f
}

audio_test_transport :: proc(f: ^Audio_Card_Fixture) -> EDID_Transport {
	return {
		ctx = f,
		property = audio_card_test_property,
		cancelled = proc(ctx: rawptr) -> bool {return (cast(^Audio_Card_Fixture)ctx).cancelled},
	}
}

audio_card_test_property :: proc(ctx: rawptr, property_id, flags: u32, data: rawptr, data_length: u32, bytes_returned: ^u32) -> bool {
	f := cast(^Audio_Card_Fixture)ctx
	bytes_returned^ = data_length
	if property_id == EDID_PROPERTY_LENGTH {
		if data_length != 2 do return false
		ptr := cast(^u16)data
		if flags == EDID_PROPERTY_SET {
			f.length = ptr^
		} else {
			ptr^ = f.response_length
		}
		return true
	}
	if property_id != EDID_PROPERTY_DATA do return false
	bytes := (cast([^]u8)data)[:data_length]
	if flags == EDID_PROPERTY_GET {
		if data_length != EDID_MAX_TRANSFER do return false
		bytes_returned^ = u32(f.response_length)
		copy(bytes, f.response[:f.response_length])
		return true
	}
	if data_length != u32(f.length) || data_length < 9 || edid_checksum(bytes) != 0 ||
	   int(bytes[1])+3 != len(bytes) || bytes[0] != edid_service(u32(bytes[4])) ||
	   bytes[2] | bytes[3] | bytes[5] | bytes[6] | bytes[7] != 0 {
		return false
	}
	payload := bytes[8:len(bytes)-1]
	f.response = {}
	f.response[0] = bytes[0]
	f.response[1] = 6
	switch bytes[4] {
	case 0x67:
		f.response[4] = 2 if f.bad_version else 4
	case 0x52:
		if len(payload) != 0 do return false
		f.block_reads += 1
		if f.concurrent_change && f.block_reads == 2 do f.block[1] += 1
		f.response[1] = 33 if f.short_block else 34
		copy(f.response[4:], f.block[:])
	case 0x1b:
		if len(payload) != 7 || string(payload[:4]) != "\x00\x4a\x01\x00" || string(payload[5:]) != "\x01\x00" do return false
		f.response[4] = 0 if f.reject_codec_read else 1
		f.response[5] = f.registers[payload[4]]
	case 0x1c:
		if len(payload) != 6 || string(payload[:4]) != "\x00\x4a\x02\x00" do return false
		f.codec_writes += 1
		if !f.ignore_codec_write do f.registers[payload[4]] = payload[5]
		f.response[4] = 1
	case 0x5b:
		if string(payload) != "\x00\x05\x00" do return false
		f.gpio_writes += 1
		f.response[4] = 0 if f.reject_gpio else 1
	case 0x51:
		if len(payload) != len(f.block) do return false
		f.flash_writes += 1
		if f.flash_failed do return false
		if !f.flash_mismatch do copy(f.block[:], payload)
		f.response[1] = 0
	case:
		return false
	}
	f.response_length = u16(f.response[1])+3
	f.response[f.response_length-1] = edid_checksum(f.response[:f.response_length-1])
	return true
}

@(test)
audio_card_routes_and_preserves_other_settings_test :: proc(t: ^testing.T) {
	f := audio_card_fixture()
	transport := audio_test_transport(&f)
	input, gain, error := edid_read_audio_settings(&transport)
	testing.expect(t, error == .None && input == .HDMI && gain == 150)
	_, current, noop, noop_error := edid_set_audio_input(&transport, .HDMI)
	testing.expect(t, current && noop == .Not_Applied && noop_error == .None)
	_, gain_known, skipped, gain_error := edid_set_audio_gain(&transport, 128)
	testing.expect(t, !gain_known && skipped == .Not_Applied && gain_error == .Readback_Mismatch)
	testing.expect(t, f.flash_writes == 0 && f.gpio_writes == 0 && f.codec_writes == 0)
	f.registers[0x0e], f.registers[0x10] = 0x87, 5
	inputs := [2]Audio_Input{.Analog, .HDMI}
	for requested, i in inputs {
		expected := f.block
		expected[0] = u8(requested)
		actual, known, disposition, err := edid_set_audio_input(&transport, requested)
		testing.expect(t, known && actual == requested && disposition == .Applied && err == .None)
		testing.expect_value(t, f.block, expected)
		testing.expect(t, f.flash_writes == i+1 && f.gpio_writes == i+1 && f.codec_writes == 10*(i+1))
		for channel in 0..<2 {
			testing.expect_value(t, f.registers[0x0e+channel], u8(7 if requested == .Analog else 0x87))
			testing.expect_value(t, f.registers[0x10+channel], u8(0x85 if requested == .Analog else 5))
		}
	}
}

@(test)
audio_card_gain_breakpoints_test :: proc(t: ^testing.T) {
	Case :: struct {gain, pga, attenuator, mix: u8}
	cases := [?]Case{
		{0, 0, 128, 0}, {127, 0, 255, 0}, {128, 0, 0, 0}, {151, 23, 0, 0},
		{152, 24, 0, 0}, {153, 24, 0, 1}, {176, 24, 0, 24}, {255, 24, 0, 24},
	}
	for c in cases {
		f := audio_card_fixture()
		f.block[0] = 1
		f.registers[0x0e], f.registers[0x0f] = 0, 0
		transport := audio_test_transport(&f)
		expected := f.block
		expected[2] = c.gain
		actual, known, disposition, err := edid_set_audio_gain(&transport, c.gain)
		testing.expect(t, known && actual == c.gain && disposition == .Applied && err == .None)
		testing.expect_value(t, f.block, expected)
		for channel in 0..<2 {
			testing.expect_value(t, f.registers[0x0a+channel], c.pga)
			testing.expect_value(t, f.registers[0x0c+channel], c.attenuator)
			testing.expect_value(t, f.registers[0x0e+channel], c.mix)
		}
		_, _, noop, _ := edid_set_audio_gain(&transport, c.gain)
		testing.expect(t, noop == .Not_Applied && f.flash_writes == 1 && f.codec_writes == 6 && f.gpio_writes == 0)
	}
}

@(test)
audio_card_rejects_unverified_writes_test :: proc(t: ^testing.T) {
	for fault in 0..<6 {
		f := audio_card_fixture()
		switch fault {
		case 0: f.bad_version = true
		case 1: f.block[0] = 3
		case 2: f.short_block = true
		case 3: f.registers[1] = 0
		case 4: f.reject_codec_read = true
		case 5: f.cancelled = true
		}
		transport := audio_test_transport(&f)
		_, known, disposition, error := edid_set_audio_input(&transport, .Analog)
		testing.expect(t, !known && disposition == .Not_Applied && error != .None)
		testing.expect(t, f.codec_writes == 0 && f.gpio_writes == 0 && f.flash_writes == 0)
	}
}

@(test)
audio_card_partial_writes_are_never_retried_test :: proc(t: ^testing.T) {
	for fault in 0..<5 {
		f := audio_card_fixture()
		switch fault {
		case 0: f.reject_gpio = true
		case 1: f.ignore_codec_write = true
		case 2: f.concurrent_change = true
		case 3: f.flash_failed = true
		case 4: f.flash_mismatch = true
		}
		transport := audio_test_transport(&f)
		actual, known, disposition, error := edid_set_audio_input(&transport, .Analog)
		testing.expect(t, error != .None && f.gpio_writes == 1)
		testing.expect_value(t, f.flash_writes, 1 if fault >= 3 else 0)
		if f.flash_mismatch {
			testing.expect(t, known && actual == .HDMI && disposition == .Applied_Mismatch && error == .Readback_Mismatch)
		} else {
			testing.expect(t, !known && disposition == .May_Have_Applied)
		}
	}
}
