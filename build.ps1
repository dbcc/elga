[CmdletBinding()]
param(
    [ValidateSet("Release", "Debug")]
    [string] $Configuration = "Release"
)

$ErrorActionPreference = "Stop"

$odinCommand = Get-Command odin -ErrorAction SilentlyContinue
$odinPath = if ($null -ne $odinCommand) {
    $odinCommand.Source
} else {
    Join-Path $env:ProgramFiles "Odin\odin.exe"
}

if (-not (Test-Path -LiteralPath $odinPath -PathType Leaf)) {
    throw "Odin was not found. Add odin.exe to PATH or install it in '$odinPath'."
}

$odinRoot = (& $odinPath root).TrimEnd('\', '/')
if ($LASTEXITCODE -ne 0 -or !$odinRoot) { throw "Cannot locate the Odin installation." }
$sourcePath = Join-Path $PSScriptRoot "src"
$outputDirectory = Join-Path $PSScriptRoot "build"
$outputPath = Join-Path $outputDirectory "elga-camera.exe"
$debugSymbolsPath = [System.IO.Path]::ChangeExtension($outputPath, ".pdb")
$odinArguments = @(
    "build"
    $sourcePath
    "-out:$outputPath"
    "-subsystem:windows"
    "-vet"
    "-strict-style"
)

if ($Configuration -eq "Release") {
    if (Test-Path -LiteralPath $debugSymbolsPath) {
        Remove-Item -LiteralPath $debugSymbolsPath -Force
    }
    # Keep useful relative source locations without publishing machine paths.
    $odinArguments += @("-o:speed", "-path-prefix-map:$PSScriptRoot=.", "-path-prefix-map:$odinRoot=odin")
} else {
    $odinArguments += "-debug"
}

New-Item -ItemType Directory -Force $outputDirectory | Out-Null
& $odinPath @odinArguments
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

foreach ($notice in 'LICENSE', 'THIRD_PARTY_NOTICES.md') {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $notice) -Destination $outputDirectory -Force
}
# The Windows curl package statically links additional libraries. Ship
# the notices from the same toolchain that supplied the linked objects.
$curlNotices = Join-Path $outputDirectory "licenses/curl"
New-Item -ItemType Directory -Force $curlNotices | Out-Null
Get-ChildItem -LiteralPath (Join-Path $odinRoot "vendor/curl") -File -Filter 'LICENSE*' |
    Copy-Item -Destination $curlNotices -Force
Copy-Item -LiteralPath (Join-Path $odinRoot 'LICENSE') -Destination (Join-Path $outputDirectory 'licenses/Odin.txt') -Force

Write-Host "Built $outputPath ($Configuration)"
