package main

import "core:fmt"
import win32 "core:sys/windows"
import d3d12 "vendor:directx/d3d12"
import dxgi "vendor:directx/dxgi"

// Bounds every CPU wait on the render queue. A healthy GPU finishes queued
// frames far sooner; a hung one is then handled as a lost device.
RENDER_IDLE_TIMEOUT_MS :: 2000

d3d12_transition :: proc(list: ^d3d12.IGraphicsCommandList, resource: ^d3d12.IResource, before, after: d3d12.RESOURCE_STATES) {
	if resource == nil || before == after do return
	barrier := d3d12.RESOURCE_BARRIER{Type = .TRANSITION}
	barrier.Transition = {pResource = resource, Subresource = d3d12.RESOURCE_BARRIER_ALL_SUBRESOURCES, StateBefore = before, StateAfter = after}
	list.ResourceBarrier(list, 1, &barrier)
}

d3d12_texture_desc :: proc(width, height: u32, format: dxgi.FORMAT, flags: d3d12.RESOURCE_FLAGS = {}) -> d3d12.RESOURCE_DESC {
	return {
		Dimension = .TEXTURE2D, Width = u64(width), Height = height, DepthOrArraySize = 1, MipLevels = 1,
		Format = format, SampleDesc = {Count = 1}, Layout = .UNKNOWN, Flags = flags,
	}
}

d3d12_buffer_desc :: proc(size: u64) -> d3d12.RESOURCE_DESC {
	return {
		Dimension = .BUFFER, Width = size, Height = 1, DepthOrArraySize = 1, MipLevels = 1,
		Format = .UNKNOWN, SampleDesc = {Count = 1}, Layout = .ROW_MAJOR,
	}
}

renderer_srv_cpu :: proc(r: ^Renderer, index: u32) -> d3d12.CPU_DESCRIPTOR_HANDLE {
	handle: d3d12.CPU_DESCRIPTOR_HANDLE
	r.srv_heap.GetCPUDescriptorHandleForHeapStart(r.srv_heap, &handle)
	handle.ptr += uint(index*r.srv_size)
	return handle
}

renderer_srv_gpu :: proc(r: ^Renderer, index: u32) -> d3d12.GPU_DESCRIPTOR_HANDLE {
	handle: d3d12.GPU_DESCRIPTOR_HANDLE
	r.srv_heap.GetGPUDescriptorHandleForHeapStart(r.srv_heap, &handle)
	handle.ptr += u64(index*r.srv_size)
	return handle
}

renderer_rtv :: proc(r: ^Renderer, index: u32) -> d3d12.CPU_DESCRIPTOR_HANDLE {
	handle: d3d12.CPU_DESCRIPTOR_HANDLE
	r.rtv_heap.GetCPUDescriptorHandleForHeapStart(r.rtv_heap, &handle)
	handle.ptr += uint(index*r.rtv_size)
	return handle
}

renderer_create_texture_srv :: proc(r: ^Renderer, resource: ^d3d12.IResource, format: dxgi.FORMAT, index: u32) {
	desc := d3d12.SHADER_RESOURCE_VIEW_DESC{Format = format, ViewDimension = .TEXTURE2D, Shader4ComponentMapping = d3d12.DEFAULT_SHADER_4_COMPONENT_MAPPING}
	desc.Texture2D = {MipLevels = 1}
	r.device.CreateShaderResourceView(r.device, resource, &desc, renderer_srv_cpu(r, index))
}

// Signals the render fence after all work already submitted to the render
// queue. Returns the value to wait for, or 0 when the signal failed.
renderer_signal :: proc(r: ^Renderer) -> u64 {
	if r.queue == nil || r.frame_fence == nil do return 0
	value := r.frame_fence_value + 1
	if failed(r.queue.Signal(r.queue, r.frame_fence, value)) do return 0
	r.frame_fence_value = value
	return value
}

renderer_fence_done :: proc(r: ^Renderer, value: u64) -> bool {
	return r.frame_fence == nil || r.frame_fence.GetCompletedValue(r.frame_fence) >= value
}

// Blocks until the render queue has finished all submitted work. Used only
// before resources the GPU may still read are released or resized.
renderer_wait_idle :: proc(r: ^Renderer) -> bool {
	if r.queue == nil || r.frame_fence == nil do return true
	value := renderer_signal(r)
	if value == 0 do return false
	if renderer_fence_done(r, value) do return true
	if r.fence_event == nil || failed(r.frame_fence.SetEventOnCompletion(r.frame_fence, value, r.fence_event)) do return false
	if win32.WaitForSingleObject(r.fence_event, RENDER_IDLE_TIMEOUT_MS) != win32.WAIT_OBJECT_0 {
		fmt.eprintln("Render queue did not finish in time")
		return false
	}
	renderer_collect_retired(r)
	return true
}

// Releases an object once the render queue has finished every command list
// already recorded, including the one currently being recorded.
renderer_retire :: proc(r: ^Renderer, object: ^win32.IUnknown) {
	if object == nil do return
	if r.queue == nil {
		object.Release(object)
		return
	}
	for &entry in r.retired {
		if entry.object == nil {
			entry = {object, r.frame_fence_value + 1}
			return
		}
	}
	// The table only overflows if the queue stopped retiring work; wait it out.
	renderer_wait_idle(r)
	object.Release(object)
}

renderer_collect_retired :: proc(r: ^Renderer, force := false) {
	for &entry in r.retired {
		if entry.object != nil && (force || renderer_fence_done(r, entry.fence)) {
			entry.object.Release(entry.object)
			entry = {}
		}
	}
}

// With ELGA_D3D12_DEBUG=1, prints and clears the debug layer's stored errors
// and warnings, returning how many there were. 0 without the debug layer.
renderer_debug_messages :: proc(r: ^Renderer) -> int {
	if r.device == nil do return 0
	queue: ^d3d12.IInfoQueue
	if failed(r.device.QueryInterface(r.device, d3d12.IInfoQueue_UUID, cast(^rawptr)&queue)) do return 0
	defer com_release(queue)
	count := 0
	buffer: [4096]u8
	for index in 0..<queue.GetNumStoredMessages(queue) {
		length: d3d12.SIZE_T
		if failed(queue.GetMessageA(queue, index, nil, &length)) || length > len(buffer) do continue
		message := cast(^d3d12.MESSAGE)&buffer[0]
		if failed(queue.GetMessageA(queue, index, message, &length)) do continue
		if message.Severity > .WARNING do continue
		count += 1
		fmt.eprintf("D3D12 %v: %s\n", message.Severity, message.pDescription)
	}
	queue.ClearStoredMessages(queue)
	return count
}
