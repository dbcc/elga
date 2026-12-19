package main

import win32 "core:sys/windows"

// These values match VideoProcAmpProperty in strmif.h. The device applies
// the controls before capture. The viewer's video processor stays unchanged.
Device_Picture :: enum u32 {
	Brightness = 0,
	Contrast   = 1,
	Hue        = 2,
	Saturation = 3,
}

@(rodata)
DEVICE_PICTURE_NAME := [Device_Picture]cstring{
	.Brightness = "Brightness",
	.Contrast   = "Contrast",
	.Hue        = "Hue",
	.Saturation = "Saturation",
}

Device_Picture_Value :: struct {
	min, max, step: i32,
	default_value: i32,
	value: i32,
	known: bool,
}

IID_IAMVideoProcAmp := &win32.GUID{0xc6e13360, 0x30ac, 0x11d0, {0xa1, 0x8c, 0x00, 0xa0, 0xc9, 0x11, 0x89, 0x56}}
VIDEO_PROC_AMP_MANUAL :: i32(2)

IAMVideoProcAmp :: struct #raw_union {
	#subtype unknown: win32.IUnknown,
	using vtable: ^IAMVideoProcAmp_VTable,
}
IAMVideoProcAmp_VTable :: struct {
	using unknown_vtable: win32.IUnknown_VTable,
	GetRange: proc "system" (this: ^IAMVideoProcAmp, property: i32, min, max, step, default_value, capabilities: ^i32) -> win32.HRESULT,
	Set: proc "system" (this: ^IAMVideoProcAmp, property, value, flags: i32) -> win32.HRESULT,
	Get: proc "system" (this: ^IAMVideoProcAmp, property: i32, value, flags: ^i32) -> win32.HRESULT,
}

device_picture_open :: proc(source: ^IMFMediaSource) -> ^IAMVideoProcAmp {
	if source == nil do return nil
	amp: ^IAMVideoProcAmp
	if failed(source.QueryInterface(source, IID_IAMVideoProcAmp, cast(^rawptr)&amp)) do return nil
	return amp
}

device_picture_allows :: proc(p: Device_Picture_Value, value: i32) -> bool {
	return value >= p.min && value <= p.max && p.step > 0 && (i64(value)-i64(p.min))%i64(p.step) == 0
}

device_picture_get :: proc(amp: ^IAMVideoProcAmp, control: Device_Picture) -> (p: Device_Picture_Value, error: EDID_Protocol_Error) {
	caps, flags: i32
	hr := amp.GetRange(amp, i32(control), &p.min, &p.max, &p.step, &p.default_value, &caps)
	if failed(hr) || caps & VIDEO_PROC_AMP_MANUAL == 0 || p.min >= p.max ||
	   !device_picture_allows(p, p.default_value) || !device_picture_allows(p, p.max) {
		return {}, .Unsupported
	}
	if failed(amp.Get(amp, i32(control), &p.value, &flags)) do return {}, .Transfer_Failed
	if flags != VIDEO_PROC_AMP_MANUAL || !device_picture_allows(p, p.value) do return {}, .Unsupported
	p.known = true
	return p, .None
}

device_read_picture :: proc(source: ^IMFMediaSource) -> (picture: [Device_Picture]Device_Picture_Value) {
	amp := device_picture_open(source)
	if amp == nil do return
	defer com_release(amp)
	for control in Device_Picture {
		picture[control], _ = device_picture_get(amp, control)
	}
	return
}

// Query on the active source and revalidate the range before each edit.
// Always report the separate readback after Set, even if the driver failed.
device_set_picture :: proc(source: ^IMFMediaSource, control: Device_Picture, requested: i32) -> (actual: Device_Picture_Value, error: EDID_Protocol_Error) {
	if u32(control) >= len(Device_Picture) do return {}, .Unsupported
	amp := device_picture_open(source)
	if amp == nil do return {}, .Unsupported
	defer com_release(amp)
	before := device_picture_get(amp, control) or_return
	if !device_picture_allows(before, requested) do return before, .Device_Rejected
	if before.value == requested do return before, .None
	hr := amp.Set(amp, i32(control), requested, VIDEO_PROC_AMP_MANUAL)
	actual, error = device_picture_get(amp, control)
	if failed(hr) do return actual, .Write_Failed
	if error != .None do return {}, .Readback_Failed
	if actual.value != requested do return actual, .Readback_Mismatch
	return actual, .None
}
