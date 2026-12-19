package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:sync"
import win32 "core:sys/windows"

// The optional profile writer and built-in profiles come from the user's
// 4K Capture Utility installation. Never search PATH or the working directory.
device_known_folder :: proc(id: win32.GUID) -> string {
	folder := id
	path: win32.LPWSTR
	if failed(win32.SHGetKnownFolderPath(&folder, 0, nil, &path)) || path == nil do return ""
	defer win32.CoTaskMemFree(path)
	return win32.wstring_to_utf8(cstring16(path), -1, context.temp_allocator) or_else ""
}

device_utility_path :: proc(name: string) -> string {
	base := device_known_folder(win32.FOLDERID_ProgramFilesX64)
	if base == "" do return ""
	return fmt.tprintf("%s\\Elgato\\4KCaptureUtility\\%s", base, name)
}

device_profile_library :: proc() -> win32.HMODULE {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	path := device_utility_path("RTICE_SDK_x64.dll")
	if path == "" do return nil
	wide := win32.utf8_to_utf16(path)
	if len(wide) == 0 do return nil
	return win32.LoadLibraryExW(cstring16(raw_data(wide)), nil, {.LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR, .LOAD_LIBRARY_SEARCH_SYSTEM32})
}

Device_Preset :: struct {
	label: cstring,
	file: string,
}

@(rodata)
DEVICE_PRESETS := [?]Device_Preset{
	{"4K X default", "EDID_4K_X.bin"},
	{"Switch 2 VRR", "Custom_EDID_4K_X_Switch2_VRR.bin"},
	{"1080p", "Custom_EDID_1080p.bin"},
	{"1080p HDR", "Custom_EDID_1080p_HDR.bin"},
	{"1440p", "Custom_EDID_1440p.bin"},
	{"1440p HDR", "Custom_EDID_1440p_HDR.bin"},
	{"2560 x 1080", "Custom_EDID_4K_X_2560x1080.bin"},
	{"3440 x 1440", "Custom_EDID_4K_X_3440x1440.bin"},
	{"3440 x 1440 HDR", "Custom_EDID_3440x1440_HDR.bin"},
	{"Steam Deck 1080p", "Custom_EDID_1080p_for_Steam_Deck.bin"},
	{"Steam Deck 1280 x 800", "Custom_EDID_1280x800_for_Steam_Deck.bin"},
	{"Mobile 1080p120", "Custom_EDID_1080p120_for_mobile.bin"},
}

Device_Profile_Files :: struct {
	writer: bool,
	presets: [len(DEVICE_PRESETS)]bool,
	current: cstring,
}

// Prefer Studio's current EDID data, never its package cache for code.
device_preset_path :: proc(cache, name: string) -> string {
	if cache != "" {
		path := fmt.tprintf("%s\\Packages\\Elgato.Studio_g54w8ztgkx496\\TempState\\EDIDFiles\\%s", cache, name)
		if os.exists(path) do return path
	}
	return device_utility_path(name)
}

device_profile_files :: proc(current: ^Device_Profile) -> (files: Device_Profile_Files) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	files.writer = os.exists(device_utility_path("RTICE_SDK_x64.dll")) && os.exists(device_utility_path("RTK_IO_x64.dll"))
	cache := device_known_folder(win32.FOLDERID_LocalAppData)
	for preset, i in DEVICE_PRESETS {
		path := device_preset_path(cache, preset.file)
		if path == "" || !os.exists(path) do continue
		profile, error := device_profile_load(path)
		if error != .None do continue
		files.presets[i] = true
		if profile == current^ do files.current = preset.label
	}
	return
}

Device_File_Action :: enum {None, Browse, Export, Preset}

// Run outside the ImGui frame. Windows may pump messages, including
// disconnects and reconnects, while the file dialog is showing.
device_profile_file_action :: proc(panel: ^Device_Panel, r: ^Renderer) {
	action := panel.file_action
	panel.file_action = .None
	generation := panel.generation
	if action == .None || !r.edid.device_valid || generation != r.edid.device_generation ||
	   generation != sync.atomic_load_explicit(&r.capture_generation, .Acquire) || !renderer_can_request_edid(r) {
		return
	}
	current := r.edid.device.settings.profile
	if r.edid.device.settings.profile_error != .None || current.size == 0 do return
	panel.file_message = nil
	path: string
	if action == .Preset {
		if panel.preset < 0 || panel.preset >= len(DEVICE_PRESETS) do return
		path = device_preset_path(device_known_folder(win32.FOLDERID_LocalAppData), DEVICE_PRESETS[panel.preset].file)
	} else {
		buffer: [32768]u16
		dialog := win32.OPENFILENAMEW{
			lStructSize = size_of(win32.OPENFILENAMEW),
			hwndOwner = r.hwnd,
			lpstrFile = &buffer[0],
			nMaxFile = len(buffer),
			lpstrFilter = win32.L("EDID files (*.bin)\x00*.bin\x00"),
			lpstrDefExt = win32.L("bin"),
			Flags = win32.OFN_NOCHANGEDIR | win32.OFN_EXPLORER | win32.OFN_PATHMUSTEXIST | win32.OFN_HIDEREADONLY,
		}
		if action == .Export {
			dialog.lpstrTitle = win32.L("Save a copy of the current internal EDID")
			dialog.Flags |= win32.OFN_OVERWRITEPROMPT
			if !win32.GetSaveFileNameW(&dialog) do return
		} else {
			dialog.lpstrTitle = win32.L("Select an internal EDID for the 4K X")
			dialog.Flags |= win32.OFN_FILEMUSTEXIST
			if !win32.GetOpenFileNameW(&dialog) do return
		}
		path = win32.wstring_to_utf8(cstring16(&buffer[0]), -1, context.temp_allocator) or_else ""
	}
	if generation != sync.atomic_load_explicit(&r.capture_generation, .Acquire) || !renderer_can_request_edid(r) do return
	if action == .Export {
		panel.file_message = "EDID copy saved." if os.write_entire_file(path, current.data[:current.size]) == nil else "Could not save this EDID."
		return
	}
	candidate, error := device_profile_load(path)
	panel.candidate = {}
	if error != .None {
		panel.file_message = "Invalid EDID. Check the file size, header and block checksums." if error == .Invalid_Profile else "Could not read the EDID file."
	} else if candidate == current {
		panel.file_message = "This EDID is already on the card."
	} else {
		panel.candidate = candidate
		panel.candidate_name = {}
		name := filepath.base(path)
		if len(name) < len(panel.candidate_name) do copy(panel.candidate_name[:], name)
	}
}
