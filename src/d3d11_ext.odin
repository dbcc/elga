package main

import win32 "core:sys/windows"
import d3d11 "vendor:directx/d3d11"
import dxgi "vendor:directx/dxgi"

// Odin's D3D11 bindings currently stop at ID3D11VideoContext. The Windows 8.1
// extension names the input and output DXGI color spaces explicitly, avoiding
// the legacy bitfield's driver-dependent matrix heuristics.
ID3D11VideoContext1_UUID := &win32.GUID{0xa7f026da, 0xa5f8, 0x4487, {0xa5, 0x64, 0x15, 0xe3, 0x43, 0x57, 0x65, 0x1e}}

ID3D11VideoContext1 :: struct #raw_union {
	#subtype ctx: d3d11.IVideoContext,
	using vtable: ^ID3D11VideoContext1_VTable,
}

ID3D11VideoContext1_VTable :: struct {
	using base: d3d11.IVideoContext_VTable,
	SubmitDecoderBuffers1: rawptr,
	GetDataForNewHardwareKey: rawptr,
	CheckCryptoSessionStatus: rawptr,
	DecoderEnableDownsampling: rawptr,
	DecoderUpdateDownsampling: rawptr,
	VideoProcessorSetOutputColorSpace1: proc "system" (this: ^ID3D11VideoContext1, processor: ^d3d11.IVideoProcessor, color_space: dxgi.COLOR_SPACE_TYPE),
	VideoProcessorSetOutputShaderUsage: rawptr,
	VideoProcessorGetOutputColorSpace1: rawptr,
	VideoProcessorGetOutputShaderUsage: rawptr,
	VideoProcessorSetStreamColorSpace1: proc "system" (this: ^ID3D11VideoContext1, processor: ^d3d11.IVideoProcessor, stream: u32, color_space: dxgi.COLOR_SPACE_TYPE),
	VideoProcessorSetStreamMirror: rawptr,
	VideoProcessorGetStreamColorSpace1: rawptr,
	VideoProcessorGetStreamMirror: rawptr,
	VideoProcessorGetBehaviorHints: rawptr,
}

// Odin's D3D11 package currently stops at ID3D11Device. Preserve the inherited
// vtable layout and expose only D3D11.1 shared-handle opening.
ID3D11Device1_UUID := &win32.GUID{0xa04bfb29, 0x08ef, 0x43d6, {0xa4, 0x9c, 0xa9, 0xbd, 0xbd, 0xcb, 0xe6, 0x86}}

ID3D11Device1 :: struct #raw_union {
	#subtype device: d3d11.IDevice,
	using vtable: ^ID3D11Device1_VTable,
}

ID3D11Device1_VTable :: struct {
	using base: d3d11.IDevice_VTable,
	// ID3D11Device1
	GetImmediateContext1: rawptr,
	CreateDeferredContext1: rawptr,
	CreateBlendState1: rawptr,
	CreateRasterizerState1: rawptr,
	CreateDeviceContextState: rawptr,
	OpenSharedResource1: proc "system" (this: ^ID3D11Device1, handle: win32.HANDLE, riid: ^win32.GUID, resource: ^rawptr) -> win32.HRESULT,
}

// Media Foundation and the capture callback share an immediate context.
ID3D10Multithread_UUID := &win32.GUID{0x9b7e4e00, 0x342c, 0x4106, {0xa1, 0x9f, 0x4f, 0x27, 0x04, 0xf6, 0x89, 0xf0}}

ID3D10Multithread :: struct #raw_union {
	#subtype unknown: win32.IUnknown,
	using vtable: ^ID3D10Multithread_VTable,
}

ID3D10Multithread_VTable :: struct {
	using base: win32.IUnknown_VTable,
	Enter: rawptr,
	Leave: rawptr,
	SetMultithreadProtected: proc "system" (this: ^ID3D10Multithread, protect: win32.BOOL) -> win32.BOOL,
	GetMultithreadProtected: rawptr,
}

// D3D11.4 shared fences. Capture stays on D3D11 because Media Foundation needs
// it; the D3D12 renderer waits on the capture fence before reading a frame.
// Vtable orders follow d3d11_1.h through d3d11_4.h (Windows SDK 10.0.26100).
ID3D11Device5_UUID := &win32.GUID{0x8ffde202, 0xa0e7, 0x45df, {0x9e, 0x01, 0xe8, 0x37, 0x80, 0x1b, 0x5e, 0xa0}}

ID3D11Device5 :: struct #raw_union {
	#subtype device: d3d11.IDevice,
	using vtable: ^ID3D11Device5_VTable,
}

ID3D11Device5_VTable :: struct {
	using base: d3d11.IDevice_VTable,
	// ID3D11Device1
	GetImmediateContext1, CreateDeferredContext1, CreateBlendState1, CreateRasterizerState1: rawptr,
	CreateDeviceContextState, OpenSharedResource1, OpenSharedResourceByName: rawptr,
	// ID3D11Device2
	GetImmediateContext2, CreateDeferredContext2, GetResourceTiling, CheckMultisampleQualityLevels1: rawptr,
	// ID3D11Device3
	CreateTexture2D1, CreateTexture3D1, CreateRasterizerState2, CreateShaderResourceView1: rawptr,
	CreateUnorderedAccessView1, CreateRenderTargetView1, CreateQuery1, GetImmediateContext3: rawptr,
	CreateDeferredContext3, WriteToSubresource, ReadFromSubresource: rawptr,
	// ID3D11Device4
	RegisterDeviceRemovedEvent, UnregisterDeviceRemoved: rawptr,
	// ID3D11Device5
	OpenSharedFence: rawptr,
	CreateFence: proc "system" (this: ^ID3D11Device5, initial_value: u64, flags: u32, riid: ^win32.GUID, fence: ^rawptr) -> win32.HRESULT,
}

D3D11_FENCE_FLAG_SHARED :: 0x2

ID3D11Fence_UUID := &win32.GUID{0xaffde9d1, 0x1df7, 0x4bb7, {0x8a, 0x34, 0x0f, 0x46, 0x25, 0x1d, 0xab, 0x80}}

ID3D11Fence :: struct #raw_union {
	#subtype child: d3d11.IDeviceChild,
	using vtable: ^ID3D11Fence_VTable,
}

ID3D11Fence_VTable :: struct {
	using base: d3d11.IDeviceChild_VTable,
	CreateSharedHandle: proc "system" (this: ^ID3D11Fence, attributes: ^win32.SECURITY_ATTRIBUTES, access: u32, name: win32.LPCWSTR, handle: ^win32.HANDLE) -> win32.HRESULT,
	GetCompletedValue: proc "system" (this: ^ID3D11Fence) -> u64,
	SetEventOnCompletion: proc "system" (this: ^ID3D11Fence, value: u64, event: win32.HANDLE) -> win32.HRESULT,
}

ID3D11DeviceContext4_UUID := &win32.GUID{0x917600da, 0xf58c, 0x4c33, {0x98, 0xd8, 0x3e, 0x15, 0xb3, 0x90, 0xfa, 0x24}}

ID3D11DeviceContext4 :: struct #raw_union {
	#subtype ctx: d3d11.IDeviceContext,
	using vtable: ^ID3D11DeviceContext4_VTable,
}

ID3D11DeviceContext4_VTable :: struct {
	using base: d3d11.IDeviceContext_VTable,
	// ID3D11DeviceContext1
	CopySubresourceRegion1, UpdateSubresource1, DiscardResource, DiscardView: rawptr,
	VSSetConstantBuffers1, HSSetConstantBuffers1, DSSetConstantBuffers1, GSSetConstantBuffers1: rawptr,
	PSSetConstantBuffers1, CSSetConstantBuffers1, VSGetConstantBuffers1, HSGetConstantBuffers1: rawptr,
	DSGetConstantBuffers1, GSGetConstantBuffers1, PSGetConstantBuffers1, CSGetConstantBuffers1: rawptr,
	SwapDeviceContextState, ClearView, DiscardView1: rawptr,
	// ID3D11DeviceContext2
	UpdateTileMappings, CopyTileMappings, CopyTiles, UpdateTiles, ResizeTilePool: rawptr,
	TiledResourceBarrier, IsAnnotationEnabled, SetMarkerInt, BeginEventInt, EndEvent: rawptr,
	// ID3D11DeviceContext3
	Flush1, SetHardwareProtectionState, GetHardwareProtectionState: rawptr,
	// ID3D11DeviceContext4
	Signal: proc "system" (this: ^ID3D11DeviceContext4, fence: ^ID3D11Fence, value: u64) -> win32.HRESULT,
	Wait: proc "system" (this: ^ID3D11DeviceContext4, fence: ^ID3D11Fence, value: u64) -> win32.HRESULT,
}
