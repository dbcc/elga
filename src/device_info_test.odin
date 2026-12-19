package main

import "core:testing"

// Model the 4K X packet sizes, with a synthetic serial and HDMI signal.
Device_Info_Test :: struct {
	commands: [6]u8,
	count: int,
	reply: [137]u8,
	length: u16,
	stable, usb, eotf: u8,
	fail: u8,
}

device_info_test_property :: proc(ctx: rawptr, property_id, flags: u32, data: rawptr, data_length: u32, bytes_returned: ^u32) -> bool {
	f := cast(^Device_Info_Test)ctx
	bytes := (cast([^]u8)data)[:data_length]
	if property_id == EDID_PROPERTY_LENGTH {
		if data_length != 2 do return false
		if flags == EDID_PROPERTY_SET do return (cast(^u16)data)^ == 9
		(cast(^u16)data)^ = f.length
		bytes_returned^ = 2
		return true
	}
	if property_id != EDID_PROPERTY_DATA do return false
	if flags == EDID_PROPERTY_GET {
		if data_length != EDID_MAX_TRANSFER do return false
		copy(bytes, f.reply[:f.length])
		bytes_returned^ = u32(f.length)
		return true
	}
	if f.count >= len(f.commands) || len(bytes) != 9 || edid_checksum(bytes) != 0 do return false
	command := bytes[4]
	if bytes[0] != 0xa1 || bytes[1] != 6 || bytes[2] != 0 || bytes[3] != 0 ||
	   bytes[5] != 0 || bytes[6] != 0 || bytes[7] != 0 {
		return false
	}
	f.commands[f.count] = command
	f.count += 1
	if command == f.fail do return false
	f.reply = {}
	f.reply[0] = 0xa1
	payload := f.reply[4:]
	switch command {
	case 0x77:
		f.length = 133
		copy(payload, "250210")
	case 0x50:
		f.length = 137
		payload[0] = 14
		copy(payload[4:], "X1ABC12345D6E7")
	case 0x40:
		f.length = 9
		payload[0] = f.usb
	case 0x38:
		f.length = 9
		payload[0] = f.stable
	case 0x37:
		f.length = 45
		payload[6], payload[7] = 0x70, 0x08
		payload[8], payload[9] = 0x00, 0x0f
		payload[14], payload[15] = 0x6a, 0x17
	case 0x65:
		f.length = 37
		payload[0], payload[3] = 0x87, f.eotf
	case:
		return false
	}
	if f.length >= 131 {
		f.reply[1], f.reply[2] = 0x80, u8(f.length-4)
	} else {
		f.reply[1] = u8(f.length-3)
	}
	f.reply[f.length-1] = edid_checksum(f.reply[:f.length-1])
	return true
}

@(test)
device_info_read_test :: proc(t: ^testing.T) {
	fixture := Device_Info_Test{stable = 1, usb = 2, eotf = 2}
	transport := EDID_Transport{ctx = &fixture, property = device_info_test_property}
	info := device_read_info(&transport)
	testing.expect_value(t, fixture.commands, [6]u8{0x77, 0x50, 0x40, 0x38, 0x37, 0x65})
	testing.expect_value(t, string(device_firmware_text(&info)), "25.02.10")
	testing.expect_value(t, string(device_serial_text(&info)), "X1ABC12345D6E7")
	testing.expect_value(t, string(device_usb_text(&info)), "10 Gbps")
	testing.expect_value(t, string(device_signal_text(&info)), "3840x2160 at 59.94 Hz HDR")
	testing.expect_value(t, transport.poll_limit, u32(0))

	fixture = {stable = 1, usb = 1, fail = 0x77}
	info = device_read_info(&transport)
	testing.expect_value(t, string(device_firmware_text(&info)), "Unavailable")
	testing.expect_value(t, string(device_usb_text(&info)), "5 Gbps")
	testing.expect_value(t, string(device_signal_text(&info)), "3840x2160 at 59.94 Hz SDR")

	fixture = {stable = 1, fail = 0x65}
	info = device_read_info(&transport)
	testing.expect_value(t, string(device_usb_text(&info)), "480 Mbps")
	testing.expect_value(t, string(device_signal_text(&info)), "3840x2160 at 59.94 Hz")

	fixture = {usb = 3}
	info = device_read_info(&transport)
	testing.expect_value(t, string(device_usb_text(&info)), "Unavailable")
	testing.expect_value(t, string(device_signal_text(&info)), "No signal")
	testing.expect_value(t, fixture.count, 4)

	fixture = {stable = 2}
	info = device_read_info(&transport)
	testing.expect_value(t, string(device_signal_text(&info)), "Unavailable")
	testing.expect_value(t, fixture.count, 4)
}

@(test)
device_info_validation_test :: proc(t: ^testing.T) {
	testing.expect_value(t, device_decode_firmware("20250210"), device_decode_firmware("250210"))
	testing.expect_value(t, device_decode_firmware("25021"), [9]u8{})
	testing.expect_value(t, device_decode_firmware("25\n210"), [9]u8{})
	testing.expect_value(t, device_decode_serial([]u8{5, 0, 0, 0, 'X', 'Y'}), [33]u8{})
	testing.expect_value(t, device_decode_serial([]u8{2, 1, 0, 0, 'X', 'Y'}), [33]u8{})
	testing.expect_value(t, device_decode_serial([]u8{3, 0, 0, 0, 'X', 0, 'Y'}), [33]u8{})
	testing.expect_value(t, device_decode_serial([]u8{2, 0, 0, 0, 'X', '\n'}), [33]u8{})
}
