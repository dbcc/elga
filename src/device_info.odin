package main

import "core:fmt"

// A snapshot for the settings menu. All fields are owned by the snapshot,
// including the serial number. Never retain a pointer into a USB response.
Device_Info :: struct {
	firmware: [9]u8,
	serial: [33]u8,
	usb_mbps: u32,
	signal: enum {Unknown, No_Signal, Stable},
	width, height: u16,
	refresh_hundredths: u16,
	hdr: enum {Unknown, SDR, HDR},
}

// Read-only RTICE commands from the 4K X SDK shipped with Elgato Studio.
DEVICE_GET_FIRMWARE :: u32(0x77)
DEVICE_GET_SERIAL   :: u32(0x50)
DEVICE_GET_USB      :: u32(0x40)
DEVICE_GET_TIMING   :: u32(0x37)
DEVICE_GET_STABLE   :: u32(0x38)
DEVICE_GET_HDR      :: u32(0x65)

// The capture worker has just verified the protocol and read the EDID mode.
// These optional reads are single-shot. Limit their polling time while video
// is paused, and allow each piece of information to fail independently.
device_read_info :: proc(transport: ^EDID_Transport) -> (info: Device_Info) {
	if transport == nil do return
	t := transport^
	if t.poll_limit == 0 || t.poll_limit > 10 do t.poll_limit = 10
	firmware: [128]u8
	if n, err := edid_command_reply(&t, DEVICE_GET_FIRMWARE, nil, firmware[:]); err == .None {
		info.firmware = device_decode_firmware(string(firmware[:n]))
	}
	serial: [132]u8
	if n, err := edid_command_reply(&t, DEVICE_GET_SERIAL, nil, serial[:]); err == .None {
		info.serial = device_decode_serial(serial[:n])
	}
	usb: [4]u8
	if edid_command(&t, DEVICE_GET_USB, nil, usb[:]) == .None {
		// USB data rate in megabits per second.
		switch usb {
		case {0, 0, 0, 0}: info.usb_mbps = 480
		case {1, 0, 0, 0}: info.usb_mbps = 5000
		case {2, 0, 0, 0}: info.usb_mbps = 10000
		}
	}
	stable: [4]u8
	if edid_command(&t, DEVICE_GET_STABLE, nil, stable[:]) != .None do return
	if stable == ([4]u8{}) {
		info.signal = .No_Signal
		return
	}
	if stable != ([4]u8{1, 0, 0, 0}) do return
	timing: [40]u8
	if edid_command(&t, DEVICE_GET_TIMING, nil, timing[:]) == .None {
		// AT_HdmiRX_GetRawTimingInfo reports active height before width and
		// vertical frequency in hundredths of one Hz.
		info.height = u16(timing[6]) | u16(timing[7])<<8
		info.width = u16(timing[8]) | u16(timing[9])<<8
		info.refresh_hundredths = u16(timing[14]) | u16(timing[15])<<8
		if info.width != 0 && info.height != 0 && info.refresh_hundredths != 0 do info.signal = .Stable
	}
	metadata: [32]u8
	if n, err := edid_command_reply(&t, DEVICE_GET_HDR, nil, metadata[:]); err == .None && (n == 30 || n == 32) {
		// Studio requires a dynamic range and mastering infoframe plus a
		// nonzero electro-optical transfer function to report HDR.
		info.hdr = .HDR if metadata[0] & 0x0f == 7 && metadata[3] != 0 else .SDR
	}
	return
}

// The MCU version is six or eight ASCII date digits. Follow Studio in
// displaying only the last six digits as YY.MM.DD.
device_decode_firmware :: proc(reply: string) -> (version: [9]u8) {
	end := 0
	for end < len(reply) && reply[end] >= '0' && reply[end] <= '9' do end += 1
	if end != 6 && end != 8 do return
	date := reply[end-6:end]
	return {date[0], date[1], '.', date[2], date[3], '.', date[4], date[5], 0}
}

// AT_USB_Get_SerialNum prefixes the serial with a little-endian u32 length.
// The profile writer checks this identifier too. Reject embedded terminators
// instead of allowing an incomplete prefix to identify another card.
device_decode_serial :: proc(reply: []u8) -> (serial: [33]u8) {
	if len(reply) < 4 || reply[1] != 0 || reply[2] != 0 || reply[3] != 0 do return
	n := int(reply[0])
	if n > len(reply)-4 || n >= len(serial) do return
	for value, i in reply[4:4+n] {
		if value < 0x21 || value > 0x7e do return {}
		serial[i] = value
	}
	return
}

device_firmware_text :: proc(info: ^Device_Info) -> cstring {
	return cast(cstring)&info.firmware[0] if info.firmware[0] != 0 else "Unavailable"
}

device_serial_text :: proc(info: ^Device_Info) -> cstring {
	return cast(cstring)&info.serial[0] if info.serial[0] != 0 else "Unavailable"
}

device_usb_text :: proc(info: ^Device_Info) -> cstring {
	switch info.usb_mbps {
	case 480:   return "480 Mbps"
	case 5000:  return "5 Gbps"
	case 10000: return "10 Gbps"
	}
	return "Unavailable"
}

device_signal_text :: proc(info: ^Device_Info) -> cstring {
	if info.signal == .No_Signal do return "No signal"
	if info.signal != .Stable do return "Unavailable"
	suffix := ""
	switch info.hdr {
	case .Unknown:
	case .SDR: suffix = " SDR"
	case .HDR: suffix = " HDR"
	}
	return fmt.ctprintf("%dx%d at %.2f Hz%s", info.width, info.height, f64(info.refresh_hundredths)/100, suffix)
}
