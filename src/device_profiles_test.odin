package main

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:testing"

profile_fixture :: proc(blocks: int) -> (p: Device_Profile) {
	p.size = blocks*128
	copy(p.data[:8], "\x00\xff\xff\xff\xff\xff\xff\x00")
	p.data[18], p.data[19], p.data[20] = 1, 4, 0x80
	copy(p.data[54:72], "\x00\x00\x00\xfc\x00Profile Test\n")
	p.data[126] = u8(blocks-1)
	for offset := 128; offset < p.size; offset += 128 {
		p.data[offset], p.data[offset+1] = 2, 3
	}
	if blocks == 4 {
		// 4K X ultrawide presets carry two additional blocks via HF-EEODB.
		p.data[126] = 1
		p.data[130] = 7
		p.data[132], p.data[133], p.data[134] = 0xe2, 0x78, 3
	}
	for offset := 0; offset < p.size; offset += 128 {
		p.data[offset+127] = edid_checksum(p.data[offset:offset+127])
	}
	return
}

@(test)
device_profile_files_test :: proc(t: ^testing.T) {
	directory, err := os.make_directory_temp("", "elga-profile-test-*", context.temp_allocator)
	testing.expect(t, err == nil)
	if err != nil do return
	defer os.remove(directory)
	path, path_error := filepath.join([]string{directory, "EDID.bin"}, context.temp_allocator)
	testing.expect(t, path_error == nil)
	if path_error != nil do return
	defer os.remove(path)
	_, missing := device_profile_load(path)
	testing.expect_value(t, missing, EDID_Protocol_Error.Profile_IO)
	for blocks in 1..=4 {
		p := profile_fixture(blocks)
		testing.expect(t, os.write_entire_file(path, p.data[:p.size]) == nil)
		got, read_error := device_profile_load(path)
		testing.expect_value(t, read_error, EDID_Protocol_Error.None)
		testing.expect_value(t, got, p)
		if blocks == 4 do testing.expect_value(t, string(device_profile_name(&got)), "Profile Test (512 bytes)")
		p.data[p.size-1] += 1
		testing.expect_value(t, device_profile_size(p.data[:]), 0)
	}
	p := profile_fixture(2)
	oversized: [640]u8
	copy(oversized[:], p.data[:])
	for size in ([?]int{0, 127, 128, 255, 257, 512, 640}) {
		testing.expect(t, os.write_entire_file(path, oversized[:size]) == nil)
		_, invalid := device_profile_load(path)
		testing.expect_value(t, invalid, EDID_Protocol_Error.Invalid_Profile)
	}
	p.data[0] = 1
	p.data[127] -= 1
	testing.expect_value(t, device_profile_size(p.data[:]), 0)
}

Profile_Test_Transport :: struct {
	wire: EDID_Test_Transport,
	slot: Device_Profile,
	reads, writes: int,
	fault: enum {None, Write, Mismatch, Readback, Refused},
}

profile_test_property :: proc(ctx: rawptr, id, flags: u32, data: rawptr, length: u32, returned: ^u32) -> bool {
	f := cast(^Profile_Test_Transport)ctx
	if flags == EDID_PROPERTY_SET && id == EDID_PROPERTY_DATA && length == 13 {
		packet := (cast([^]u8)data)[:length]
		if f.wire.expected_length != 13 || edid_checksum(packet) != 0 ||
		   string(packet[:8]) != "\xa1\x0a\x00\x00\x54\x00\x00\x00" ||
		   packet[10] != 128 || packet[11] != 0 {
			return false
		}
		offset := int(packet[8]) | int(packet[9])<<8
		if offset != f.reads%4*128 do return false
		f.reads += 1
		f.wire.response_length = 133
		reply := f.wire.response[:]
		reply[0], reply[1], reply[2], reply[3] = 0xa1, 0x80, 0x81, 0
		copy(reply[4:132], f.slot.data[offset:offset+128])
		reply[132] = edid_checksum(reply[:132])
		returned^ = 0
		return true
	}
	return edid_test_property(&f.wire, id, flags, data, length, returned)
}

profile_test_program :: proc(transport: ^EDID_Transport, current, requested: ^Device_Profile) -> EDID_Protocol_Error {
	f := cast(^Profile_Test_Transport)transport.ctx
	if current^ != f.slot || f.fault == .Refused do return .Device_Rejected
	f.writes += 1
	switch f.fault {
	case .Write:    return .Write_Failed
	case .Mismatch: return .None
	case .Readback: f.slot = {}
	case .None:     f.slot = requested^
	case .Refused:  unreachable()
	}
	return .None
}

@(test)
device_profile_set_test :: proc(t: ^testing.T) {
	for fault in type_of(Profile_Test_Transport{}.fault) {
		f := Profile_Test_Transport{slot = profile_fixture(4), fault = fault}
		f.wire.version = 4
		transport := EDID_Transport{ctx = &f, property = profile_test_property}
		requested := profile_fixture(2)
		actual, known, disposition, error := device_profile_set(&transport, requested, profile_test_program)
		testing.expect_value(t, f.writes, 0 if fault == .Refused else 1)
		switch fault {
		case .None:
			testing.expect(t, known && actual == requested && disposition == .Applied && error == .None)
			testing.expect_value(t, f.reads, 8)
		case .Mismatch:
			testing.expect(t, known && actual == f.slot && disposition == .Applied_Mismatch && error == .Readback_Mismatch)
		case .Readback:
			testing.expect(t, !known && disposition == .May_Have_Applied && error == .Readback_Failed)
		case .Write:
			testing.expect(t, !known && disposition == .May_Have_Applied && error == .Write_Failed)
		case .Refused:
			testing.expect(t, known && disposition == .Not_Applied && error == .Device_Rejected)
		}
	}
}

@(test)
device_profile_set_guard_test :: proc(t: ^testing.T) {
	f := Profile_Test_Transport{slot = profile_fixture(2)}
	f.wire.version = 4
	transport := EDID_Transport{ctx = &f, property = profile_test_property}
	f.slot.data[260] = 9 // old data outside the declared blocks
	_, known, disposition, error := device_profile_set(&transport, profile_fixture(2), profile_test_program)
	testing.expect(t, known && disposition == .Not_Applied && error == .None)
	_, _, _, invalid := device_profile_set(&transport, {}, profile_test_program)
	testing.expect_value(t, invalid, EDID_Protocol_Error.Invalid_Profile)
	stale := profile_fixture(4)
	_, _, _, changed := device_profile_set(&transport, profile_fixture(3), profile_test_program, &stale)
	testing.expect_value(t, changed, EDID_Protocol_Error.Readback_Mismatch)
	f.wire.mode = 4
	_, _, _, merged := device_profile_set(&transport, profile_fixture(3), profile_test_program)
	testing.expect_value(t, merged, EDID_Protocol_Error.Device_Rejected)
	testing.expect_value(t, f.writes, 0)
}

@(test)
device_profile_sdk_binding_test :: proc(t: ^testing.T) {
	api := Profile_SDK{
		get_serial = proc "c" (buffer: ^u8, capacity: u32, length: ^u32) -> i32 {
			if capacity < 4 do return 1
			copy((cast([^]u8)buffer)[:4], "TEST")
			length^ = 4
			return 0
		},
		get_table = proc "c" (slot: u8, buffer: ^u8, size: u16) -> i32 {
			if slot != 0 || size != 512 do return 1
			context = runtime.default_context()
			current := profile_fixture(4)
			copy((cast([^]u8)buffer)[:512], current.data[:])
			return 0
		},
	}
	current := profile_fixture(4)
	serial: [33]u8
	copy(serial[:], "TEST")
	testing.expect(t, device_profile_verify(&api, serial, &current))
	serial[3] = '2'
	testing.expect(t, !device_profile_verify(&api, serial, &current))
	serial[3] = 'T'
	current = profile_fixture(2)
	testing.expect(t, !device_profile_verify(&api, serial, &current))
}
