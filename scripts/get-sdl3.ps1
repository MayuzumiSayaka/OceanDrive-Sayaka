# Fetches the official Windows x64 SDL3 runtime (SDL3.dll) for PlayStation / non-XInput controllers.
#
#   .\scripts\get-sdl3.ps1                 into target\sdl3-runtime\D3D12
#   .\scripts\get-sdl3.ps1 -Dir <folder>   into <folder>\D3D12
param(
    [string]$Dir,
    [string]$Version = '3.4.0'
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
if (-not $Dir) { $Dir = Join-Path $repo 'target\sdl3-runtime' }
$target = Join-Path $Dir 'D3D12'
New-Item -ItemType Directory -Force $target | Out-Null

$url = "https://github.com/libsdl-org/SDL/releases/download/release-$Version/SDL3-$Version-win32-x64.zip"
$archive = Join-Path ([IO.Path]::GetTempPath()) "SDL3-$Version-win32-x64.zip"
Write-Host "SDL3 runtime $Version from GitHub releases"
Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $archive
try {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($archive)
    try {
        $dllEntry = $zip.Entries | Where-Object { $_.Name -eq 'SDL3.dll' } | Select-Object -First 1
        if (-not $dllEntry) { throw "the archive has no SDL3.dll" }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($dllEntry, (Join-Path $target 'SDL3.dll'), $true)
        $licenseEntry = $zip.Entries | Where-Object { $_.Name -match '^(LICENSE|COPYING).*\.txt$' } | Select-Object -First 1
        if ($licenseEntry) {
            [IO.Compression.ZipFileExtensions]::ExtractToFile($licenseEntry, (Join-Path $target 'SDL3-LICENSE.txt'), $true)
        }
    } finally { $zip.Dispose() }
} finally { Remove-Item $archive -ErrorAction SilentlyContinue }

$dll = Join-Path $target 'SDL3.dll'
Write-Host ('  {0}  {1:N1} MB, version {2}' -f $dll, ((Get-Item $dll).Length / 1MB),
    (Get-Item $dll).VersionInfo.FileVersion)
