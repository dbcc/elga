package main

import "core:testing"
import win32 "core:sys/windows"

// Only the common IUnknown prefix is used on the source. Its QueryInterface
// hands out the same test object as an IAMVideoProcAmp.
Picture_Test :: struct {
	vtable: ^IAMVideoProcAmp_VTable,
	value: i32,
	step: i32,
	caps: i32,
	flags: i32,
	read_count, write_count, releases: int,
	last_control: i32,
	fault: enum {None, Unsupported_Hue, Set, Readback, Mismatch},
}

picture_test_query :: proc "system" (this: ^win32.IUnknown, iid: win32.REFIID, object: ^rawptr) -> win32.HRESULT {
	if iid^ != IID_IAMVideoProcAmp^ do return -1
	object^ = rawptr(this)
	return 0
}

picture_test_release :: proc "system" (this: ^win32.IUnknown) -> win32.ULONG {
	f := cast(^Picture_Test)this
	f.releases += 1
	return 0
}

picture_test_range :: proc "system" (this: ^IAMVideoProcAmp, property: i32, min, max, step, default_value, capabilities: ^i32) -> win32.HRESULT {
	f := cast(^Picture_Test)this
	if property == 2 && f.fault == .Unsupported_Hue do return -1
	min^, max^, step^, default_value^, capabilities^ = 0, 255, f.step, 128, f.caps
	return 0
}

picture_test_get :: proc "system" (this: ^IAMVideoProcAmp, property: i32, value, flags: ^i32) -> win32.HRESULT {
	f := cast(^Picture_Test)this
	f.read_count += 1
	if f.fault == .Readback && f.write_count > 0 do return -1
	value^, flags^ = f.value, f.flags
	return 0
}

picture_test_set :: proc "system" (this: ^IAMVideoProcAmp, property, value, flags: i32) -> win32.HRESULT {
	f := cast(^Picture_Test)this
	f.write_count += 1
	f.last_control = property
	if flags != 2 || f.fault == .Set do return -1
	if f.fault != .Mismatch do f.value = value
	return 0
}

picture_test_vtable := IAMVideoProcAmp_VTable{
	unknown_vtable = {QueryInterface = picture_test_query, Release = picture_test_release},
	GetRange = picture_test_range,
	Set = picture_test_set,
	Get = picture_test_get,
}

@(test)
device_picture_read_and_edit_test :: proc(t: ^testing.T) {
	f := Picture_Test{vtable = &picture_test_vtable, value = 127, step = 1, caps = 2, flags = 2, fault = .Unsupported_Hue}
	source := cast(^IMFMediaSource)&f
	picture := device_read_picture(source)
	testing.expect(t, !picture[.Hue].known)
	for control in Device_Picture {
		if control == .Hue do continue
		testing.expect_value(t, picture[control], Device_Picture_Value{0, 255, 1, 128, 127, true})
	}
	testing.expect_value(t, f.read_count, 3)
	testing.expect_value(t, f.write_count, 0)
	testing.expect_value(t, f.releases, 1)

	actual, err := device_set_picture(source, .Saturation, 128)
	testing.expect_value(t, err, EDID_Protocol_Error.None)
	testing.expect(t, actual.known && actual.value == 128)
	testing.expect_value(t, f.last_control, i32(3))
	testing.expect_value(t, f.read_count, 5)
	testing.expect_value(t, f.write_count, 1)
	testing.expect_value(t, f.releases, 2)

	// No-op and out-of-range requests must leave the device untouched.
	_, err = device_set_picture(source, .Saturation, 128)
	testing.expect_value(t, err, EDID_Protocol_Error.None)
	_, err = device_set_picture(source, .Contrast, 256)
	testing.expect_value(t, err, EDID_Protocol_Error.Device_Rejected)
	_, err = device_set_picture(source, .Hue, 64)
	testing.expect_value(t, err, EDID_Protocol_Error.Unsupported)
	f.caps = 1
	_, err = device_set_picture(source, .Brightness, 42)
	testing.expect_value(t, err, EDID_Protocol_Error.Unsupported)
	f.caps, f.step = 2, 0
	_, err = device_set_picture(source, .Brightness, 42)
	testing.expect_value(t, err, EDID_Protocol_Error.Unsupported)
	testing.expect_value(t, f.write_count, 1)
	testing.expect_value(t, f.releases, 7)
}

@(test)
device_picture_readback_test :: proc(t: ^testing.T) {
	f := Picture_Test{vtable = &picture_test_vtable, value = 127, step = 1, caps = 2, flags = 2, fault = .Mismatch}
	source := cast(^IMFMediaSource)&f
	actual, err := device_set_picture(source, .Contrast, 90)
	testing.expect_value(t, err, EDID_Protocol_Error.Readback_Mismatch)
	testing.expect(t, actual.known && actual.value == 127)
	f.fault = .Set
	actual, err = device_set_picture(source, .Contrast, 90)
	testing.expect_value(t, err, EDID_Protocol_Error.Write_Failed)
	testing.expect(t, actual.known && actual.value == 127)
	f.fault, f.write_count = .Readback, 0
	actual, err = device_set_picture(source, .Contrast, 90)
	testing.expect_value(t, err, EDID_Protocol_Error.Readback_Failed)
	testing.expect(t, !actual.known)
	testing.expect_value(t, f.write_count, 1)
	testing.expect_value(t, f.read_count, 6)
	testing.expect_value(t, f.releases, 3)

	stepped := Device_Picture_Value{min = -100, max = 100, step = 5}
	testing.expect(t, device_picture_allows(stepped, -15))
	testing.expect(t, !device_picture_allows(stepped, -14))
}
