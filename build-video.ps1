[CmdletBinding()]
param(
    [string] $DlssSdk = '',
    [string] $OpticalFlowSdk = '',
    # NVIDIA Video Effects SDK 1.3.0 VideoFX root with nvvfxvideoframegeneration
    # installed. Adds Video Frame Generation; needs cuda.h (CUDA_PATH).
    [string] $VfxSdk = '',
    [ValidateSet('Release','Debug')] [string] $Configuration = 'Release',
    [UInt64] $NgxAppId = 0,
    [switch] $Package,
    [switch] $ValidateHardware
)
$ErrorActionPreference = 'Stop'
if ($ValidateHardware -and !$Package) { throw '-ValidateHardware requires -Package and both NVIDIA SDKs.' }
if ($ValidateHardware -and (!$DlssSdk -or !$OpticalFlowSdk)) { throw 'Hardware validation exercises DLSS Super Resolution and Frame Generation; supply both SDKs.' }
if ($DlssSdk -and !$OpticalFlowSdk) { throw 'DLSS needs optical-flow motion vectors; -DlssSdk requires -OpticalFlowSdk.' }
$backendBuild = Join-Path $PSScriptRoot 'build/video'
$cmakeArgs = @('-S', (Join-Path $PSScriptRoot 'native/video'), '-B', $backendBuild, '-A', 'x64',
    "-DDLSS_SDK=$DlssSdk", "-DOPTICAL_FLOW_SDK=$OpticalFlowSdk", "-DVFX_SDK=$VfxSdk", "-DELGA_NGX_APP_ID=$NgxAppId")
& cmake @cmakeArgs
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& cmake --build $backendBuild --config $Configuration
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& ctest --test-dir $backendBuild -C $Configuration --output-on-failure
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
if ($Package) {
    # Optical flow ships with the driver; its SDK supplies only a header.
    if (!$DlssSdk) { throw 'Packaging requires the DLSS SDK. SDK-free builds only test the transport.' }
    # Fresh staging avoids leaving stale DLLs from an earlier SDK in a package.
    $packagePath = Join-Path $PSScriptRoot ('build/video-package-' + [Guid]::NewGuid().ToString('N') + '/enhancements/nvidia')
    New-Item -ItemType Directory -Force $packagePath | Out-Null
    Copy-Item -LiteralPath (Join-Path $backendBuild "$Configuration/elga-video.dll") -Destination $packagePath
    function Test-SameFile([string] $a, [string] $b) {
        (Get-FileHash -LiteralPath $a).Hash -eq (Get-FileHash -LiteralPath $b).Hash
    }
    function Assert-NvidiaSigned([string] $path) {
        $signature = Get-AuthenticodeSignature -LiteralPath $path
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'NVIDIA') {
            throw "Unverified NVIDIA runtime: $path"
        }
    }
    # Directory filters apply below the SDK root only, so an SDK kept under a
    # folder such as C:\dev is not excluded entirely.
    $sdkPath = (Resolve-Path -LiteralPath $DlssSdk).ProviderPath.TrimEnd('\', '/')
    # Only the x64 release runtimes; never test DLLs, DLSS's watermarked
    # development runtimes, an entire SDK, or files from PATH.
    # nvngx_dlssd.dll (Ray Reconstruction) is not used.
    $runtimeFiles = Get-ChildItem -LiteralPath $sdkPath -Recurse -File | Where-Object {
        $_.Name -match '^(nvngx_dlss|nvngx_dlssg)\.dll$' -and
        $_.FullName.Substring($sdkPath.Length) -notmatch '[\\/](dev|debug|win32|arm64|[^\\/]*(aarch64|arm64ec))[\\/]'
    }
    foreach ($runtimeFile in $runtimeFiles) {
        Assert-NvidiaSigned $runtimeFile.FullName
        $destination = Join-Path $packagePath $runtimeFile.Name
        if (Test-Path -LiteralPath $destination) {
            if (!(Test-SameFile $destination $runtimeFile.FullName)) { throw "Conflicting runtime versions: $($runtimeFile.Name)" }
        } else { Copy-Item -LiteralPath $runtimeFile.FullName -Destination $destination }
    }
    # The package is flat. A different notice with an already used name keeps
    # its SDK-relative folder in its name instead of replacing the first one.
    Get-ChildItem -LiteralPath $sdkPath -File -Recurse | Where-Object { $_.Name -match '(?i)(license|notice)' -and $_.Extension -in '.pdf','.txt','.md' } |
        ForEach-Object {
            $destination = Join-Path $packagePath $_.Name
            if (Test-Path -LiteralPath $destination) {
                if (Test-SameFile $destination $_.FullName) { return }
                $relative = (Split-Path $sdkPath -Leaf) + $_.FullName.Substring($sdkPath.Length)
                $destination = Join-Path $packagePath ($relative -replace '[\\/:]', '_')
            }
            Copy-Item -LiteralPath $_.FullName -Destination $destination
        }
    foreach ($name in 'nvngx_dlss.dll', 'nvngx_dlssg.dll') {
        if (!(Test-Path -LiteralPath (Join-Path $packagePath $name))) { throw "DLSS redistributable $name was not found" }
    }
    if ($VfxSdk) {
        # VFG runtime in the SDK's layout (see native/video/vfg.h), with NVIDIA's
        # license terms. Redistribution is conditional; read them before sharing.
        $vfxRoot = (Resolve-Path -LiteralPath $VfxSdk).ProviderPath
        $feature = Join-Path $vfxRoot 'features/nvvfxvideoframegeneration'
        $vfxFiles = @(
            @{ From = (Join-Path $vfxRoot 'bin/NVVideoEffects.dll'); To = 'vfx/bin' },
            @{ From = (Join-Path $vfxRoot 'bin/NVCVImage.dll'); To = 'vfx/bin' },
            @{ From = (Join-Path $vfxRoot 'bin/cudart64_12.dll'); To = 'vfx/bin' },
            @{ From = (Join-Path $feature 'bin/nvVFXVideoFrameGeneration.dll'); To = 'vfx/features/nvvfxvideoframegeneration/bin' }
        )
        foreach ($file in $vfxFiles) {
            Assert-NvidiaSigned $file.From
            $destination = Join-Path $packagePath $file.To
            New-Item -ItemType Directory -Force $destination | Out-Null
            Copy-Item -LiteralPath $file.From -Destination $destination
        }
        $licenseDestination = Join-Path $packagePath 'vfx/license'
        New-Item -ItemType Directory -Force $licenseDestination | Out-Null
        Get-ChildItem -LiteralPath (Join-Path $feature 'license') -File | Copy-Item -Destination $licenseDestination
    }
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'native/video/sdk-versions.json') -Destination $packagePath
    # Keep project notices separate from similarly named SDK licenses.
    $elgaNotices = Join-Path $packagePath 'licenses/elga'
    New-Item -ItemType Directory -Force $elgaNotices | Out-Null
    foreach ($notice in 'LICENSE', 'THIRD_PARTY_NOTICES.md') {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $notice) -Destination $elgaNotices
    }
    Get-ChildItem -LiteralPath $packagePath -File -Recurse | Get-FileHash -Algorithm SHA256 |
        Select-Object @{Name='file';Expression={$_.Path.Substring($packagePath.Length + 1).Replace([IO.Path]::DirectorySeparatorChar, '/')}}, Hash |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $packagePath 'manifest.json') -Encoding utf8
    Write-Host "Optional runtime folder: $packagePath"
    if ($ValidateHardware) {
        # A package with VFG must pass its VFG cases, not skip them.
        $env:ELGA_EXPECT_VFG = if ($VfxSdk) { '1' } else { $null }
        try { & (Join-Path $backendBuild "$Configuration/video-nvidia-test.exe") (Join-Path $packagePath 'elga-video.dll') }
        finally { Remove-Item Env:ELGA_EXPECT_VFG -ErrorAction SilentlyContinue }
        if ($LASTEXITCODE -ne 0) { throw 'NVIDIA hardware validation failed; do not install this package.' }
    }
}
