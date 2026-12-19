package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import win32 "core:sys/windows"

// The 4K X uses slot zero, with up to four 128-byte EDID blocks. Keep the
// bytes inline so a pending operation never borrows a picker or UI buffer.
Device_Profile :: struct {
	data: [512]u8,
	size: int,
}

DEVICE_PROFILE_BLOCK :: 128
DEVICE_PROFILE_GET :: u32(0x54)

// The HDMI Forum EDID extension override, when present, is the first
// extended data block of the first CTA extension. The two 4K X ultrawide
// profiles use it and declare just one extension in the base block.
device_profile_size :: proc(data: []u8) -> int {
	if len(data) < DEVICE_PROFILE_BLOCK || string(data[:8]) != "\x00\xff\xff\xff\xff\xff\xff\x00" do return 0
	if data[18] != 1 || data[19] > 4 || data[20]&0x80 == 0 do return 0
	extensions := int(data[126])
	if extensions == 1 && len(data) >= 2*DEVICE_PROFILE_BLOCK &&
	   data[128] == 2 && data[129] >= 3 && data[130] >= 7 && data[132] == 0xe2 && data[133] == 0x78 {
		extensions = int(data[134])
		if extensions < 2 do return 0
	}
	size := (1+extensions)*DEVICE_PROFILE_BLOCK
	if size > len(data) || size > 512 do return 0
	for offset := 0; offset < size; offset += DEVICE_PROFILE_BLOCK {
		block := data[offset:offset+DEVICE_PROFILE_BLOCK]
		if offset > 0 && block[0] == 0 do return 0
		if edid_checksum(block) != 0 do return 0
	}
	return size
}

device_profile_load :: proc(path: string) -> (Device_Profile, EDID_Protocol_Error) {
	file, open_error := os.open(path)
	if open_error != nil do return {}, .Profile_IO
	defer os.close(file)
	size, size_error := os.file_size(file)
	if size_error != nil do return {}, .Profile_IO
	profile: Device_Profile
	if size < DEVICE_PROFILE_BLOCK || size > len(profile.data) || size%DEVICE_PROFILE_BLOCK != 0 do return {}, .Invalid_Profile
	profile.size = int(size)
	_, read_error := os.read_full(file, profile.data[:profile.size])
	if read_error != nil do return {}, .Profile_IO
	if device_profile_size(profile.data[:profile.size]) != profile.size do return {}, .Invalid_Profile
	return profile, .None
}

device_profile_name :: proc(p: ^Device_Profile) -> cstring {
	if p == nil || p.size < DEVICE_PROFILE_BLOCK || p.size > len(p.data) do return "Unknown"
	for offset := 54; offset < 126; offset += 18 {
		descriptor := p.data[offset:offset+18]
		if string(descriptor[:5]) != "\x00\x00\x00\xfc\x00" do continue
		end := 5
		for end < len(descriptor) && descriptor[end] >= 32 && descriptor[end] <= 126 do end += 1
		name := strings.trim_space(string(descriptor[5:end]))
		if name != "" do return fmt.ctprintf("%s (%d bytes)", name, p.size)
	}
	return fmt.ctprintf("EDID %d.%d (%d bytes)", p.data[18], p.data[19], p.size)
}

device_profile_read :: proc(transport: ^EDID_Transport) -> (result: Device_Profile, error: EDID_Protocol_Error) {
	edid_validate_protocol(transport) or_return
	// AT_EDID_Flash_Get_table takes a little-endian u16 offset and size.
	profile: Device_Profile
	for offset := 0; offset < len(profile.data); offset += DEVICE_PROFILE_BLOCK {
		input := [4]u8{u8(offset), u8(offset >> 8), DEVICE_PROFILE_BLOCK, 0}
		length := edid_query_reply(transport, DEVICE_PROFILE_GET, input[:], profile.data[offset:offset+DEVICE_PROFILE_BLOCK]) or_return
		if length != DEVICE_PROFILE_BLOCK do return {}, .Unexpected_Response_Length
	}
	// A shorter profile can leave old data after the final declared block.
	profile.size = device_profile_size(profile.data[:])
	if profile.size == 0 do return {}, .Invalid_Profile
	for &value in profile.data[profile.size:] do value = 0
	return profile, .None
}

// Only the vendor SDK can program an internal profile. Never issue raw
// erase/write commands or fall back to the first camera the SDK can open.
Profile_SDK :: struct {
	initialize, uninitialize, open_port, close_port: proc "c" () -> i32,
	set_port: proc "c" (u32, cstring) -> i32,
	get_serial: proc "c" (^u8, u32, ^u32) -> i32,
	get_table, set_table: proc "c" (u8, ^u8, u16) -> i32,
}

device_profile_sdk :: proc(module: win32.HMODULE) -> (api: Profile_SDK, ok: bool) {
	if module == nil do return
	// RTICE_SDK imports RTK_IO. Its initialize() also installs an unhandled
	// exception filter that would dangle after unloading it. Call the imported
	// initializer directly, preserving the application's own filter.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	io_path := win32.utf8_to_utf16(device_utility_path("RTK_IO_x64.dll"))
	if len(io_path) == 0 do return
	io := win32.GetModuleHandleW(cstring16(raw_data(io_path)))
	if io == nil do return
	api.initialize = cast(type_of(api.initialize))win32.GetProcAddress(io, "rtk_initialize")
	api.uninitialize = cast(type_of(api.uninitialize))win32.GetProcAddress(io, "rtk_uninitialize")
	api.set_port = cast(type_of(api.set_port))win32.GetProcAddress(module, "setPort")
	api.open_port = cast(type_of(api.open_port))win32.GetProcAddress(module, "openPort")
	api.close_port = cast(type_of(api.close_port))win32.GetProcAddress(module, "closePort")
	api.get_serial = cast(type_of(api.get_serial))win32.GetProcAddress(module, "AT_USB_Get_SerialNum")
	api.get_table = cast(type_of(api.get_table))win32.GetProcAddress(module, "AT_EDID_Flash_Get_table")
	api.set_table = cast(type_of(api.set_table))win32.GetProcAddress(module, "AT_EDID_Flash_Set_table")
	ok = api.initialize != nil && api.uninitialize != nil && api.set_port != nil &&
	     api.open_port != nil && api.close_port != nil && api.get_serial != nil &&
	     api.get_table != nil && api.set_table != nil
	return
}

// Verify the SDK handle against the actual MF source immediately before
// programming. setPort can also match by name, so its success alone is
// insufficient. Check the complete serial and the current profile.
device_profile_verify :: proc(api: ^Profile_SDK, serial: [33]u8, current: ^Device_Profile) -> bool {
	if serial[0] == 0 || current.size < DEVICE_PROFILE_BLOCK || current.size > len(current.data) do return false
	actual: [33]u8
	length: u32
	if api.get_serial(&actual[0], len(actual), &length) != 0 || length == 0 ||
	   length >= len(actual) || actual != serial || length != u32(len(cast(cstring)&actual[0])) {
		return false
	}
	table: [512]u8
	if api.get_table(0, &table[0], len(table)) != 0 do return false
	return device_profile_size(table[:]) == current.size &&
	       string(table[:current.size]) == string(current.data[:current.size])
}

device_profile_program :: proc(transport: ^EDID_Transport, current, requested: ^Device_Profile) -> EDID_Protocol_Error {
	response: [132]u8
	n, error := edid_query_reply(transport, DEVICE_GET_SERIAL, nil, response[:])
	if error != .None do return .Transfer_Failed
	serial := device_decode_serial(response[:n])
	if serial[0] == 0 do return .Unsupported
	module := device_profile_library()
	if module == nil do return .Unsupported
	defer win32.FreeLibrary(module)
	api, ok := device_profile_sdk(module)
	if !ok do return .Unsupported
	if api.initialize() != 0 do return .Transfer_Failed
	defer api.uninitialize()
	if api.set_port(2, cast(cstring)&serial[0]) != 0 || api.open_port() != 0 do return .Transfer_Failed
	defer api.close_port()
	if !device_profile_verify(&api, serial, current) do return .Device_Rejected
	if edid_transport_cancelled(transport) do return .Cancelled
	if api.set_table(0, &requested.data[0], u16(requested.size)) != 0 do return .Write_Failed
	return .None
}

device_profile_set :: proc(
	transport: ^EDID_Transport,
	requested: Device_Profile,
	program := device_profile_program,
	expected: ^Device_Profile = nil,
) -> (profile: Device_Profile, known: bool, disposition: EDID_Set_Disposition, error: EDID_Protocol_Error) {
	candidate := requested
	if candidate.size < DEVICE_PROFILE_BLOCK || candidate.size > len(candidate.data) ||
	   device_profile_size(candidate.data[:candidate.size]) != candidate.size {
		return {}, false, .Not_Applied, .Invalid_Profile
	}
	for &value in candidate.data[candidate.size:] do value = 0
	mode := edid_read_mode(transport) or_return
	if mode != .Internal do return {}, false, .Not_Applied, .Device_Rejected
	current := device_profile_read(transport) or_return
	if current == candidate do return current, true, .Not_Applied, .None
	// Refuse to replace an EDID that changed after the user reviewed it.
	if expected != nil && current != expected^ do return current, true, .Not_Applied, .Readback_Mismatch
	error = program(transport, &current, &candidate)
	if error == .Write_Failed do return {}, false, .May_Have_Applied, error
	if error != .None do return current, true, .Not_Applied, error
	actual, read_error := device_profile_read(transport)
	if read_error != .None do return {}, false, .May_Have_Applied, .Readback_Failed
	if actual != candidate do return actual, true, .Applied_Mismatch, .Readback_Mismatch
	return actual, true, .Applied, .None
}
