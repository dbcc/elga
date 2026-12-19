[CmdletBinding()]
param([string[]] $Path)

# Scan binary contents without printing embedded filenames or usernames.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if (!$Path) {
    $Path = @(
        (Join-Path $root 'vendor/odin-imgui/imgui_windows_x64.lib')
        (Join-Path $root 'build/elga-camera.exe')
    )
}

$checkout = [regex]::Escape($root.Replace('\', '/') + '/')
$private = [regex]::new(
    "(?:[a-z]:/(?:users|documents and settings)/|/(?:appdata|\.claude|\.codex)/|$checkout)",
    [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
)
$failures = @()
foreach ($item in $Path) {
    $file = Get-Item -LiteralPath $item
    $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
    if (!$bytes.Length) { throw "Empty file: $($file.Name)" }
    # Static archives can contain wide strings at either byte alignment.
    $views = @(
        [Text.Encoding]::UTF8.GetString($bytes)
        [Text.Encoding]::Unicode.GetString($bytes)
        [Text.Encoding]::Unicode.GetString($bytes, 1, $bytes.Length - 1)
    )
    foreach ($text in $views) {
        if ($private.IsMatch($text.Replace('\', '/'))) {
            $failures += $file.Name
            break
        }
    }
}
if ($failures.Count) {
    throw "Embedded user profile or checkout path in $($failures -join ', '). Rebuild before distribution."
}
Write-Output "No embedded user profile or checkout paths found in $($Path.Count) files."
