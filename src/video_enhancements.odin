package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:sync"
import win32 "core:sys/windows"
import d3d12 "vendor:directx/d3d12"
import dxgi "vendor:directx/dxgi"

VIDEO_ENHANCEMENT_MESSAGE :: win32.WM_APP + 6
VIDEO_SETTINGS_FILE :: "elga-video.ini"
VIDEO_BACKEND_ABI :: 7
// DLSS Super Resolution, and frame generation by the chosen generator.
VIDEO_SR :: 1
VIDEO_FG :: 2
// Media Foundation timestamps, the add-on ABI, and video_now use 100 ns ticks.
VIDEO_TICKS_PER_SECOND :: 10_000_000
VIDEO_TICKS_PER_MS     :: VIDEO_TICKS_PER_SECOND/1000

// The C ABI mirrors native/video/video_api.h; keep field order and sizes in sync.
Video_Effect_State :: enum u32 { Off, Starting, Active, Not_Needed, Unavailable, Paused }
Video_Effect_Reason :: enum u32 { None, Runtime, Adapter, SDK, Display, Size, Late, Reset, Device }
Video_Config :: struct {
	width, height, output_width, output_height: u32,
	requested, generation, fps_num, fps_den: u32,
	refresh_hz: f64,
	game_fps, retry: u32,
	generator, preset: u32,
}
Video_Frame :: struct {
	sequence: u64,
	timestamp, arrival: i64,
	generation, flipped: u32,
}
Video_Output :: struct {
	// Complete, in COMMON state, and borrowed until release.
	texture: ^d3d12.IResource,
	token, sequence: u64,
	deadline: i64,
	generation, generated, flipped, reserved: u32,
}
Video_Status :: struct {
	sr_state: Video_Effect_State,
	sr_reason: Video_Effect_Reason,
	fg_state: Video_Effect_State,
	fg_reason: Video_Effect_Reason,
	missed, submitted, produced: u64,
	processing_ms, source_hz: f64,
	delay, next_deadline: i64,
	history: u64,
}
Video_Caps :: struct { supported: u32, sr_reason, fg_reason: Video_Effect_Reason, reserved: u32 }
// The add-on shares the render device and runs on its own queue. submit and
// release execute on the render queue, ordered after work already submitted.
Video_API :: struct {
	version, size: u32,
	query: proc "c" (^d3d12.IDevice, ^Video_Caps),
	create: proc "c" (^d3d12.IDevice, win32.HWND, u32) -> rawptr,
	configure: proc "c" (rawptr, ^Video_Config),
	submit: proc "c" (rawptr, ^d3d12.ICommandQueue, ^d3d12.IResource, ^Video_Frame) -> u32,
	poll: proc "c" (rawptr, i64, ^Video_Output, ^Video_Status) -> u32,
	release: proc "c" (rawptr, ^d3d12.ICommandQueue, u64),
	destroy: proc "c" (rawptr),
}
// The add-on's VideoGenerator values.
VIDEO_GENERATOR_DLSS :: 0
VIDEO_GENERATOR_VFG  :: 1

// Frame generators. DLSS takes the add-on's optical-flow motion vectors; VFG
// (NVIDIA Video Effects SDK Video Frame Generation) takes only the two frames
// and runs at one of its three modes.
Frame_Generator :: enum u32 { DLSS, VFG_Low, VFG_Medium, VFG_High }
Frame_Generator_Info :: struct {
	key: string, // in elga-video.ini
	name, tooltip: cstring,
	generator, preset: u32, // sent to the add-on
}

@(rodata)
FRAME_GENERATORS := [Frame_Generator]Frame_Generator_Info{
	.DLSS       = {"dlss", "NVIDIA DLSS Frame Generation", "DLSS Frame Generation, guided by motion vectors Elga computes with NVIDIA Optical Flow.", VIDEO_GENERATOR_DLSS, 0},
	.VFG_Low    = {"vfg_low", "NVIDIA VFG - Low", "NVIDIA Video Effects SDK Video Frame Generation, fastest mode. Interpolates from the two frames alone, without optical flow.", VIDEO_GENERATOR_VFG, 0},
	.VFG_Medium = {"vfg_medium", "NVIDIA VFG - Medium", "NVIDIA Video Effects SDK Video Frame Generation, balanced mode (NVIDIA's default).", VIDEO_GENERATOR_VFG, 1},
	.VFG_High   = {"vfg_high", "NVIDIA VFG - High", "NVIDIA Video Effects SDK Video Frame Generation, highest-quality mode and the most GPU time.", VIDEO_GENERATOR_VFG, 2},
}

// Game_30_FPS limits the captured video to 30 FPS at capture, with or without
// the add-on, and makes the add-on sample on the same 30 FPS grid.
Video_Preference :: enum { Super_Resolution, Frame_Generation, Game_30_FPS }
Video_Preferences :: bit_set[Video_Preference]

@(rodata)
VIDEO_PREFERENCE_KEY := [Video_Preference]string{
	.Super_Resolution = "super_resolution",
	.Frame_Generation = "frame_generation",
	.Game_30_FPS      = "game_30_fps",
}

Video_Enhancements :: struct {
	preferences: Video_Preferences,
	generator: Frame_Generator,
	loaded, load_attempted, save_failed: bool,
	// caps describe the render adapter, which device recovery can replace.
	caps_known: bool,
	// The audio monitor that receives the matching delay, if any.
	audio: ^Audio_State,
	module: win32.HMODULE,
	api: Video_API,
	session: rawptr,
	caps: Video_Caps,
	status: Video_Status,
	config: Video_Config,
	capture_generation, generation: u32,
	timer: win32.HANDLE,
	// A render-device copy of the newest output, drawn through SRV_ENHANCED.
	cached_texture: ^d3d12.IResource,
	cached: Video_Output,
	// An output copied in the frame being recorded; returned after submission.
	pending_release: u64,
	submitted_sequence, presented_token: u64,
	original_presented, generated_presented: u64,
	rate_original, rate_generated: u64,
	rate_start: i64,
	original_fps, generated_fps: f64,
	refresh_checked: i64,
	refresh_hz: f64,
	stalled: bool,
	output_failed: bool,
	history: u64,
	retry: u32,
	diagnostics: bool,
	diagnostic_time: i64,
}

foreign import enhancement_kernel "system:kernel32.lib"
foreign enhancement_kernel {
	CancelWaitableTimer :: proc "system" (timer: win32.HANDLE) -> win32.BOOL ---
}

video_now :: proc() -> i64 {
	q, f: win32.LARGE_INTEGER
	win32.QueryPerformanceCounter(&q)
	win32.QueryPerformanceFrequency(&f)
	return i64(q/f*VIDEO_TICKS_PER_SECOND + q%f*VIDEO_TICKS_PER_SECOND/f)
}

// Only an exact "1" enables a preference; anything else leaves it off. An
// unknown generator name keeps DLSS.
video_preferences_parse :: proc(data: string) -> (p: Video_Preferences, generator: Frame_Generator) {
	it := Ini_Iterator{data = data, section = "[video]"}
	// display_30_fps: a separate display limit from an earlier build, now part
	// of the 30 FPS game rate.
	display_30_fps := false
	for key, value in ini_next(&it) {
		for name, preference in VIDEO_PREFERENCE_KEY {
			if key == name do p = p + {preference} if value == "1" else p - {preference}
		}
		if key == "display_30_fps" do display_30_fps = value == "1"
		if key == "frame_generator" {
			generator = .DLSS
			for info, g in FRAME_GENERATORS do if value == info.key do generator = g
		}
	}
	if display_30_fps do p += {.Game_30_FPS}
	return
}

video_preferences_save_to :: proc(p: Video_Preferences, generator: Frame_Generator, path, temporary: string) -> bool {
	buffer: [256]byte
	length := len(fmt.bprint(buffer[:], "[video]\r\n"))
	for name, preference in VIDEO_PREFERENCE_KEY {
		length += len(fmt.bprintf(buffer[length:], "%s=%d\r\n", name, int(preference in p)))
	}
	length += len(fmt.bprintf(buffer[length:], "frame_generator=%s\r\n", FRAME_GENERATORS[generator].key))
	return settings_write(path, temporary, string(buffer[:length]))
}

video_enhancements_init :: proc(e: ^Video_Enhancements, audio: ^Audio_State) {
	e.audio = audio
	e.diagnostics = os.get_env("ELGA_VIDEO_DIAGNOSTICS", context.temp_allocator) == "1"
	if path, _, ok := settings_paths(VIDEO_SETTINGS_FILE); ok {
		data, read_error := os.read_entire_file(path, context.temp_allocator)
		if read_error == nil {
			e.preferences, e.generator = video_preferences_parse(string(data))
		}
	}
	video_status_set(e, .Starting)
}

// Shows each enabled effect in state and each disabled one as Off.
video_status_set :: proc(e: ^Video_Enhancements, state: Video_Effect_State, sr_reason := Video_Effect_Reason.None, fg_reason := Video_Effect_Reason.None) {
	e.status.sr_state = state if .Super_Resolution in e.preferences else .Off
	e.status.fg_state = state if .Frame_Generation in e.preferences else .Off
	e.status.sr_reason, e.status.fg_reason = sr_reason, fg_reason
}

// Clears worker status for a new configuration. Enabled effects start over.
video_status_restart :: proc(e: ^Video_Enhancements) {
	e.status = {}
	e.history = 0
	video_status_set(e, .Starting)
}

// Discards any delayed audio along with the enhanced video it matched.
video_enhancements_reset_audio :: proc(e: ^Video_Enhancements) {
	if e.audio != nil do audio_reset_video_delay(e.audio)
}

video_backend_valid :: proc(api: Video_API) -> bool {
	return api.version == VIDEO_BACKEND_ABI && api.size == size_of(Video_API) &&
		api.query != nil && api.create != nil && api.configure != nil && api.submit != nil &&
		api.poll != nil && api.release != nil && api.destroy != nil
}

video_backend_load :: proc(r: ^Renderer) {
	e := &r.enhancements
	if !e.load_attempted {
		e.load_attempted = true
		e.caps = {sr_reason = .Runtime, fg_reason = .Runtime}
		video_backend_open(e)
	}
	if e.loaded && !e.caps_known && r.device != nil {
		e.api.query(r.device, &e.caps)
		e.caps_known = true
	}
}

video_backend_open :: proc(e: ^Video_Enhancements) {
	directory, err := os.get_executable_directory(context.temp_allocator)
	if err != nil do return
	path, path_err := filepath.join([]string{directory, "enhancements", "nvidia", "elga-video.dll"}, context.temp_allocator)
	if path_err != nil do return
	wide := win32.utf8_to_utf16(path)
	module := win32.LoadLibraryExW(cstring16(raw_data(wide)), nil, {.LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR, .LOAD_LIBRARY_SEARCH_SYSTEM32})
	if module == nil do return
	get_api := cast(proc "c" (u32, u32, ^Video_API) -> u32)win32.GetProcAddress(module, "elga_video_get_api")
	api: Video_API
	if get_api == nil || get_api(VIDEO_BACKEND_ABI, size_of(Video_API), &api) == 0 || !video_backend_valid(api) {
		win32.FreeLibrary(module)
		return
	}
	e.module, e.api, e.loaded = module, api, true
}

video_enhancements_toggle :: proc(r: ^Renderer, preference: Video_Preference) {
	r.enhancements.preferences ~= {preference}
	video_preferences_changed(r)
}

video_enhancements_set_generator :: proc(r: ^Renderer, generator: Frame_Generator) {
	e := &r.enhancements
	if e.generator == generator do return
	e.generator = generator
	// With frame generation off the choice changes nothing yet: save it
	// without restarting super resolution.
	if .Frame_Generation in e.preferences do video_preferences_changed(r)
	else do video_preferences_save(e)
}

video_preferences_save :: proc(e: ^Video_Enhancements) {
	path, temporary, ok := settings_paths(VIDEO_SETTINGS_FILE)
	e.save_failed = !ok || !video_preferences_save_to(e.preferences, e.generator, path, temporary)
}

// Publishes the display frame-rate limit to the capture thread.
video_frame_limit_apply :: proc(r: ^Renderer) {
	fps := u32(30) if .Game_30_FPS in r.enhancements.preferences else 0
	sync.atomic_store_explicit(&r.frame_limit_fps, fps, .Relaxed)
}

// Saves the choices and restarts processing with them. The new retry ticket
// also clears an effect the add-on paused after a failure.
video_preferences_changed :: proc(r: ^Renderer) {
	e := &r.enhancements
	e.retry += 1
	video_frame_limit_apply(r)
	video_preferences_save(e)
	video_enhancements_reset(r)
	if !e.loaded do e.load_attempted = false
	renderer_request_redraw(r)
}

video_enhancements_clear_cache :: proc(r: ^Renderer) {
	e := &r.enhancements
	// Frames already recorded may still draw it; release after they finish.
	renderer_retire(r, cast(^win32.IUnknown)e.cached_texture)
	e.cached_texture = nil
	e.cached = {}
	e.presented_token = 0
}

// Returns an output copied in the frame just submitted (or abandoned). The
// add-on reuses it once the render queue has finished that frame.
video_enhancements_submitted :: proc(r: ^Renderer) {
	e := &r.enhancements
	if e.pending_release == 0 do return
	if e.session != nil && r.queue != nil do e.api.release(e.session, r.queue, e.pending_release)
	e.pending_release = 0
}

// May be called before capture resources are released; no frame texture is
// retained by submit, and asynchronous worker results carry a new generation.
video_enhancements_reset :: proc(r: ^Renderer) {
	e := &r.enhancements
	video_enhancements_clear_cache(r)
	e.config = {}
	e.generation += 1
	e.submitted_sequence = 0
	e.output_failed = false
	video_status_restart(e)
	e.original_fps, e.generated_fps = 0, 0
	e.rate_start = 0
	e.rate_original, e.rate_generated = e.original_presented, e.generated_presented
	if e.timer != nil {
		CancelWaitableTimer(e.timer)
		if .Frame_Generation not_in e.preferences {
			win32.CloseHandle(e.timer)
			e.timer = nil
		}
	}
	if e.session != nil {
		disabled := Video_Config{generation = e.generation, retry = e.retry}
		e.api.configure(e.session, &disabled)
	}
	video_enhancements_reset_audio(e)
}

// Stops processing and shows enabled effects as paused for reason.
video_enhancements_pause :: proc(r: ^Renderer, reason: Video_Effect_Reason) {
	video_enhancements_reset(r)
	video_status_set(&r.enhancements, .Paused, reason, reason)
}

// The add-on session and every cached texture belong to the render device.
// Device recovery destroys them; preferences, the add-on and the timer remain.
video_enhancements_release_device :: proc(r: ^Renderer) {
	e := &r.enhancements
	video_enhancements_reset(r)
	if e.session != nil {
		// The render queue may still copy from add-on outputs.
		renderer_wait_idle(r)
		e.api.destroy(e.session)
		e.session = nil
	}
	e.caps_known = false
	// Failures on the lost device say nothing about its replacement.
	e.stalled, e.output_failed = false, false
}

video_enhancements_destroy :: proc(r: ^Renderer) {
	e := &r.enhancements
	video_enhancements_reset(r)
	if e.session != nil {
		renderer_wait_idle(r)
		e.api.destroy(e.session)
	}
	if e.timer != nil do win32.CloseHandle(e.timer)
	if e.module != nil do win32.FreeLibrary(e.module)
	e^ = {}
}

video_display_refresh :: proc(r: ^Renderer) -> f64 {
	if r.swap_chain == nil do return 0
	output: ^dxgi.IOutput
	if failed(r.swap_chain.GetContainingOutput(r.swap_chain, &output)) do return 0
	defer com_release(output)
	desc: dxgi.OUTPUT_DESC
	if failed(output.GetDesc(output, &desc)) do return 0
	mode: win32.DEVMODEW
	mode.dmSize = size_of(mode)
	if !win32.EnumDisplaySettingsW(cstring16(&desc.DeviceName[0]), win32.ENUM_CURRENT_SETTINGS, &mode) do return 0
	return f64(mode.dmDisplayFrequency)
}

// Window thread, while list records the frame. Copies a newly due output into
// the render-device cache; video_enhancements_submitted returns it afterwards.
video_enhancements_prepare :: proc(r: ^Renderer, list: ^d3d12.IGraphicsCommandList = nil) {
	e := &r.enhancements
	requested := (u32(VIDEO_SR) if .Super_Resolution in e.preferences else 0) | (u32(VIDEO_FG) if .Frame_Generation in e.preferences else 0)
	if requested == 0 {
		e.status = {}
		return
	}
	if e.stalled || e.output_failed do return
	video_backend_load(r)
	if !e.loaded || e.caps.supported&requested == 0 {
		video_status_set(e, .Unavailable, e.caps.sr_reason, e.caps.fg_reason)
		return
	}
	if e.session == nil {
		e.session = e.api.create(r.device, r.hwnd, VIDEO_ENHANCEMENT_MESSAGE)
		if e.session == nil {
			video_status_set(e, .Paused, .Device, .Device)
			return
		}
	}
	if .Frame_Generation in e.preferences && e.timer == nil {
		// High-resolution timers need Windows 10 1803; fall back to a standard one.
		e.timer = win32.CreateWaitableTimerExW(nil, nil, win32.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, win32.TIMER_ALL_ACCESS)
		if e.timer == nil do e.timer = win32.CreateWaitableTimerExW(nil, nil, 0, win32.TIMER_ALL_ACCESS)
	}
	if e.timer == nil && requested&VIDEO_FG != 0 {
		requested &= ~u32(VIDEO_FG)
		e.status.fg_state, e.status.fg_reason = .Paused, .Device
	}
	view := r.viewport
	now := video_now()
	if e.refresh_checked == 0 || now-e.refresh_checked >= VIDEO_TICKS_PER_SECOND {
		// The refresh rate is part of the configuration, so any change restarts
		// processing. A failed read (0) keeps the last known rate.
		if refresh := video_display_refresh(r); refresh > 0 && refresh != e.refresh_hz {
			if e.diagnostics do fmt.eprintf("Video display refresh: %.2f -> %.2f Hz\n", e.refresh_hz, refresh)
			e.refresh_hz = refresh
		}
		e.refresh_checked = now
	}
	output_width := min(u32(view.Width), u32(3840))
	output_height := min(u32(view.Height), u32(2160))
	// Frame generation never depends on window size. Avoid rebuilding its device,
	// SDK session and history on every resize.
	if .Super_Resolution not_in e.preferences || output_width <= r.resource_width || output_height <= r.resource_height {
		output_width, output_height = r.resource_width, r.resource_height
	}
	capture_generation := sync.atomic_load_explicit(&r.capture_generation, .Acquire)
	config := Video_Config{
		width = r.resource_width, height = r.resource_height,
		output_width = output_width, output_height = output_height,
		requested = requested, generation = e.generation,
		fps_num = r.mode.fps_num, fps_den = max(r.mode.fps_den, 1),
		refresh_hz = e.refresh_hz,
		// The capture limit already delivers 30 FPS; the add-on samples on the
		// same grid rather than treat every missing repeat as a gap.
		game_fps = 30 if .Game_30_FPS in e.preferences else 0,
		retry = e.retry,
	}
	// Only frame generation reads the generator; a change must not restart SR.
	if requested&VIDEO_FG != 0 {
		info := FRAME_GENERATORS[e.generator]
		config.generator, config.preset = info.generator, info.preset
	}
	if config != e.config || capture_generation != e.capture_generation {
		video_enhancements_clear_cache(r)
		e.generation += 1
		config.generation = e.generation
		e.config, e.capture_generation = config, capture_generation
		e.submitted_sequence = 0
		video_status_restart(e)
		video_enhancements_reset_audio(e)
		if e.diagnostics do fmt.eprintf("Video enhancements reconfigured: %dx%d -> %dx%d requested=%d refresh=%.2f game_fps=%d\n", config.width, config.height, config.output_width, config.output_height, config.requested, config.refresh_hz, config.game_fps)
		e.api.configure(e.session, &config)
	}
	output: Video_Output
	has_output := e.api.poll(e.session, now, &output, &e.status) != 0
	if e.history != e.status.history {
		e.history = e.status.history
		video_enhancements_clear_cache(r)
		video_enhancements_reset_audio(e)
	}
	if has_output && !video_enhancements_copy_output(r, list, output) {
		e.api.release(e.session, r.queue, output.token)
		if e.output_failed do return
	}
	if e.timer != nil {
		if e.status.next_deadline > 0 {
			due := win32.LARGE_INTEGER(-max(e.status.next_deadline-video_now(), 1))
			win32.SetWaitableTimerEx(e.timer, &due, 0, nil, nil, nil, 0)
		} else {
			CancelWaitableTimer(e.timer)
		}
	}
	if e.status.sr_state != .Active && e.status.fg_state != .Active do video_enhancements_clear_cache(r)
	if e.timer == nil && .Frame_Generation in e.preferences do e.status.fg_state, e.status.fg_reason = .Paused, .Device
	// No enhanced presentation for a second: report zero rather than a stale rate.
	if e.rate_start != 0 && now-e.rate_start >= VIDEO_TICKS_PER_SECOND {
		e.original_fps, e.generated_fps = 0, 0
		e.rate_start = now
		e.rate_original, e.rate_generated = e.original_presented, e.generated_presented
	}
	if e.audio != nil do audio_set_video_delay(e.audio, e.status.delay)
}

// Records a copy of a due output into the render-device cache. Returns false
// when nothing was recorded, so the caller returns the output at once.
video_enhancements_copy_output :: proc(r: ^Renderer, list: ^d3d12.IGraphicsCommandList, output: Video_Output) -> bool {
	e := &r.enhancements
	if list == nil || output.generation != e.generation || output.texture == nil || r.device == nil do return false
	desc: d3d12.RESOURCE_DESC
	output.texture.GetDesc(output.texture, &desc)
	cached_desc: d3d12.RESOURCE_DESC
	if e.cached_texture != nil do e.cached_texture.GetDesc(e.cached_texture, &cached_desc)
	if e.cached_texture == nil || desc.Width != cached_desc.Width || desc.Height != cached_desc.Height || desc.Format != cached_desc.Format {
		video_enhancements_clear_cache(r)
		heap := d3d12.HEAP_PROPERTIES{Type = .DEFAULT}
		texture_desc := d3d12_texture_desc(u32(desc.Width), desc.Height, desc.Format)
		if failed(r.device.CreateCommittedResource(r.device, &heap, {}, &texture_desc, d3d12.RESOURCE_STATE_COMMON, nil, d3d12.IResource_UUID, cast(^rawptr)&e.cached_texture)) {
			e.cached_texture = nil
			// A failed presentation texture must not leave delayed audio playing
			// alongside the native, undelayed fallback video.
			video_enhancements_pause(r, .Device)
			e.output_failed = true
			return false
		}
		renderer_create_texture_srv(r, e.cached_texture, desc.Format, SRV_ENHANCED)
	}
	d3d12_transition(list, e.cached_texture, d3d12.RESOURCE_STATE_COMMON, {.COPY_DEST})
	d3d12_transition(list, output.texture, d3d12.RESOURCE_STATE_COMMON, {.COPY_SOURCE})
	list.CopyResource(list, e.cached_texture, output.texture)
	d3d12_transition(list, output.texture, {.COPY_SOURCE}, d3d12.RESOURCE_STATE_COMMON)
	d3d12_transition(list, e.cached_texture, {.COPY_DEST}, d3d12.RESOURCE_STATE_COMMON)
	if e.pending_release != 0 && e.session != nil do e.api.release(e.session, r.queue, e.pending_release)
	e.pending_release = output.token
	e.cached = output
	e.cached.texture = e.cached_texture
	return true
}

video_enhancements_health_tick :: proc(r: ^Renderer) {
	e := &r.enhancements
	if e.session == nil do return
	if e.diagnostics && video_now()-e.diagnostic_time >= 2*VIDEO_TICKS_PER_SECOND {
		e.diagnostic_time = video_now()
		totals := capture_health_totals(&r.health)
		fmt.eprintf("Video timing: capture=%.2f display=%.2f original=%.2f generated=%.2f worker=%.2fms missed=%d history=%d submitted=%d produced=%d capture_drops=%d FG=%v/%v delay=%.2fms\n", r.health.capture_fps, e.refresh_hz, e.original_fps, e.generated_fps, e.status.processing_ms, e.status.missed, e.status.history, e.status.submitted, e.status.produced, totals.busy_drops, e.status.fg_state, e.status.fg_reason, f64(e.status.delay)/VIDEO_TICKS_PER_MS)
	}
	// A capture stall pauses processing; it restarts once frames resume.
	if r.health.capture_stalled && !e.stalled {
		video_enhancements_pause(r, .Reset)
		e.stalled = true
	} else if !r.health.capture_stalled && e.stalled {
		e.stalled = false
		renderer_request_redraw(r)
	}
}

// Effect states that still submit frames. Frame generation keeps measuring the
// source cadence while Not_Needed, since a lower rate may make it needed.
VIDEO_SR_WORKING_STATES :: bit_set[Video_Effect_State]{.Active, .Starting}
VIDEO_FG_WORKING_STATES :: bit_set[Video_Effect_State]{.Active, .Starting, .Not_Needed}

// Window thread, after the render queue waits for the pinned frame. The
// add-on's copy runs on the render queue before the frame's own commands.
video_enhancements_submit :: proc(r: ^Renderer, sequence: u64, frame: ^Video_Slot) {
	e := &r.enhancements
	if e.session == nil || e.config.requested == 0 || sequence == e.submitted_sequence do return
	// Continue cadence discovery on a slow display: repeated HDMI frames may
	// establish a lower source rate that this display can double. Paused/failed
	// effects, however, must not keep doing GPU work until explicitly retried.
	sr_work := e.status.sr_state in VIDEO_SR_WORKING_STATES
	fg_work := e.status.fg_state in VIDEO_FG_WORKING_STATES
	if !sr_work && !fg_work do return
	info := Video_Frame{sequence = sequence, timestamp = frame.timestamp, arrival = frame.arrival,
		generation = e.generation, flipped = frame.flipped}
	if e.api.submit(e.session, r.queue, frame.texture, &info) != 0 do e.submitted_sequence = sequence
}

// One or two words for an enabled effect in the menu's right-hand column;
// video_enhancement_text gives the reason.
video_enhancement_short_text :: proc(state: Video_Effect_State) -> cstring {
	switch state {
	case .Off: return "Off"
	case .Starting: return "Starting"
	case .Active: return "On"
	case .Not_Needed: return "Not needed"
	case .Unavailable: return "Unavailable"
	case .Paused: return "Paused"
	}
	return "Unavailable"
}

video_enhancement_text :: proc(state: Video_Effect_State, reason: Video_Effect_Reason, frame_generation := false, generator := Frame_Generator.DLSS) -> cstring {
	vfg := frame_generation && FRAME_GENERATORS[generator].generator == VIDEO_GENERATOR_VFG
	switch state {
	case .Off: return "Off"
	case .Starting: return "Starting..."
	case .Active: return "Active"
	case .Not_Needed:
		return "Not needed - display refresh is below the 2x target" if reason == .Display else "Not needed - image is already large enough"
	case .Unavailable:
		if reason == .Adapter do return "Unavailable - select the NVIDIA GPU in Windows graphics settings"
		if reason == .SDK && vfg do return "Unavailable - NVIDIA VFG needs an RTX 40 series or newer GPU and a current driver"
		if reason == .Runtime && vfg do return "Unavailable - this enhancement add-on does not include NVIDIA VFG"
		if reason == .SDK && frame_generation do return "Unavailable - DLSS Frame Generation needs an RTX 40 series or newer GPU and a current driver"
		if reason == .SDK do return "Unavailable - NVIDIA SDK does not support this device or driver"
		return "Unavailable - install the NVIDIA enhancement add-on"
	case .Paused:
		if reason == .Reset do return "Paused - waiting for capture to resume"
		if reason == .Late do return "Paused - processing cannot keep up; toggle off/on to retry"
		return "Paused - processing failed; toggle off/on to retry"
	}
	return "Unavailable"
}

video_enhancements_presented :: proc(r: ^Renderer) {
	e := &r.enhancements
	if e.cached.token == 0 || e.cached.token == e.presented_token do return
	e.presented_token = e.cached.token
	if e.cached.generated != 0 {
		e.generated_presented += 1
	} else {
		e.original_presented += 1
	}
	now := video_now()
	if e.rate_start == 0 do e.rate_start = now
	if now-e.rate_start >= VIDEO_TICKS_PER_SECOND/2 {
		e.original_fps = f64(e.original_presented-e.rate_original)*VIDEO_TICKS_PER_SECOND/f64(now-e.rate_start)
		e.generated_fps = f64(e.generated_presented-e.rate_generated)*VIDEO_TICKS_PER_SECOND/f64(now-e.rate_start)
		e.rate_original, e.rate_generated, e.rate_start = e.original_presented, e.generated_presented, now
	}
}
