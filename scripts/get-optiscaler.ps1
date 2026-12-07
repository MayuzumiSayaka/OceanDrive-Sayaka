# Fetches the open-source OptiScaler + dlssg-to-fsr3 bundle (MIT license) so
# older RTX 20/30-series GPUs can use Frame Generation via dlssg-to-fsr3 / OptiScaler.
#
#   .\scripts\get-optiscaler.ps1                 into target\optiscaler\streamline\unlocker
#   .\scripts\get-optiscaler.ps1 -Dir <folder>   into <folder>\streamline\unlocker
param(
    [string]$Dir,
    [string]$Version = '0.9.5'
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
if (-not $Dir) { $Dir = Join-Path $repo 'target\optiscaler' }
$target = Join-Path $Dir 'streamline\unlocker'
New-Item -ItemType Directory -Force $target | Out-Null

$url = "https://github.com/optiscaler/OptiScaler/releases/download/v$Version/Optiscaler_$Version-final.20261116.7z"
$archive = Join-Path ([IO.Path]::GetTempPath()) "Optiscaler_$Version.7z"
$stage = Join-Path ([IO.Path]::GetTempPath()) "optiscaler-extract-$PID"
Write-Host "OptiScaler + dlssg-to-fsr3 ($Version) from GitHub releases"
Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $archive
try {
    New-Item -ItemType Directory -Force $stage | Out-Null
    & tar.exe -xf $archive -C $stage
    if ($LASTEXITCODE -ne 0) { throw "tar.exe failed extracting $archive (exit $LASTEXITCODE)" }
    foreach ($name in 'dlssg_to_fsr3_amd_is_better.dll', 'OptiScaler.dll', 'OptiScaler.ini', 'amd_fidelityfx_dx12.dll', 'amd_fidelityfx_framegeneration_dx12.dll', 'amd_fidelityfx_upscaler_dx12.dll') {
        $f = Get-ChildItem -LiteralPath $stage -Recurse -File -Filter $name | Select-Object -First 1
        if (-not $f -and $name -ne 'OptiScaler.ini') { throw "the archive has no $name" }
        if ($f) {
            Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $target $name) -Force
        }
    }
    $licenses = Get-ChildItem -LiteralPath $stage -Recurse -File | Where-Object { $_.FullName -match '\\Licenses\\' -or $_.Name -match '^(LICENSE|LICENCE|COPYING)' }
    foreach ($lic in $licenses) {
        Copy-Item -LiteralPath $lic.FullName -Destination (Join-Path $target $lic.Name) -Force
    }
} finally {
    Remove-Item $archive -Force -ErrorAction SilentlyContinue
    Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
}

Get-ChildItem -LiteralPath $target -File | Select-Object Name, Length
