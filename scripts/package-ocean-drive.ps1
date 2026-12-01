# Build a portable release from source plus an explicitly selected NVIDIA runtime.
param(
    [Parameter(Mandatory = $true)][string]$StreamlineDir,
    [string]$OutputDirectory,
    [string]$ReleaseName,
    [string]$SourceRevision,
    [string]$ReleaseVersion
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
if (-not $ReleaseVersion) {
    $ReleaseVersion = if (Test-Path -LiteralPath (Join-Path $repo 'BUILD-VERSION.txt')) {
        ([IO.File]::ReadAllText((Join-Path $repo 'BUILD-VERSION.txt'))).Trim()
    } else { '0.1.5' }
}
if (-not $ReleaseName) { $ReleaseName = "OceanDrive-$ReleaseVersion-by-SpaYco-windows-x64" }
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $repo 'target\releases' }
if ($ReleaseName -notmatch '^[A-Za-z0-9._-]+$') { throw 'ReleaseName must be a plain folder name.' }
$OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
$package = Join-Path $OutputDirectory $ReleaseName
$zip = "$package.zip"
if ((Test-Path -LiteralPath $package) -or (Test-Path -LiteralPath $zip)) { throw 'Release already exists; select a new ReleaseName or output directory.' }
$streamline = (Resolve-Path -LiteralPath $StreamlineDir).Path
$bin = Join-Path $streamline 'bin\x64'
if (-not (Test-Path -LiteralPath (Join-Path $bin 'sl.interposer.dll'))) {
    throw 'StreamlineDir must point to the SDK/runtime root containing bin\x64 and its license files.'
}
$dlls = @('sl.interposer.dll', 'sl.common.dll', 'sl.dlss.dll', 'sl.dlss_g.dll', 'sl.reflex.dll', 'sl.pcl.dll', 'nvngx_dlss.dll', 'nvngx_dlssg.dll')
foreach ($name in $dlls) {
    $file = Join-Path $bin $name
    if (-not (Test-Path -LiteralPath $file)) { throw "Missing NVIDIA runtime: $name" }
    if ((Get-AuthenticodeSignature -LiteralPath $file).Status -ne 'Valid') { throw "NVIDIA signature is not valid: $name" }
}
$licenses = @('license.txt', '3rd-party-licenses.md', 'bin\x64\nvngx_dlss.license.txt', 'bin\x64\reflex.license.txt')
foreach ($name in $licenses) {
    if (-not (Test-Path -LiteralPath (Join-Path $streamline $name))) { throw "Missing NVIDIA license: $name" }
}
Push-Location $repo
$oldFlags = $env:RUSTFLAGS
$oldEncodedFlags = $env:CARGO_ENCODED_RUSTFLAGS
try {
    & (Join-Path $PSScriptRoot 'build-launcher.ps1') -ReleaseVersion $ReleaseVersion
    $env:CARGO_ENCODED_RUSTFLAGS = @("--remap-path-prefix=$($env:USERPROFILE)=~", "--remap-path-prefix=$repo=.", "-C", "target-cpu=x86-64-v3") -join [char]31
    & cargo build --profile dist --locked -p victory --target-dir (Join-Path $repo 'target\dist')
    if ($LASTEXITCODE -ne 0) { throw 'The optimized runtime did not build.' }
    # Remapped compiler paths do not cover env!(CARGO_MANIFEST_DIR); scan the
    # actual product binaries before creating a public release. Vendor DLLs are
    # signed third-party files and are not rewritten.
    foreach ($relative in @('target\launcher\OceanDrive.exe', 'target\dist\dist\victory.exe')) {
        $bytes = [IO.File]::ReadAllBytes((Join-Path $repo $relative))
        foreach ($encoding in @([Text.Encoding]::ASCII, [Text.Encoding]::Unicode)) {
            $strings = $encoding.GetString($bytes)
            if ($strings -match '(?i)[a-z]:[\\/]+Users[\\/]+[^\\/\s\x00]+[\\/]|/(?:home|Users)/[^/\s\x00]+/') {
                throw "Private build path in $relative; release packaging stopped."
            }
        }
    }
    $agility = Join-Path $repo 'target\agility-runtime'
    $agilityDll = Join-Path $agility 'D3D12\D3D12Core.dll'
    if (-not (Test-Path -LiteralPath $agilityDll)) {
        & (Join-Path $PSScriptRoot 'get-d3d12.ps1') -Dir $agility
    }
    $signature = Get-AuthenticodeSignature -LiteralPath $agilityDll
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        throw 'The bundled Direct3D 12 runtime is not validly signed by Microsoft.'
    }
    $metadataText = & cargo metadata --locked --offline --format-version 1 --filter-platform x86_64-pc-windows-msvc
    if ($LASTEXITCODE -ne 0) { throw 'Dependency metadata failed.' }
    $metadata = $metadataText | ConvertFrom-Json
    if (Test-Path -LiteralPath (Join-Path $repo '.git')) {
        $files = @(& git ls-files)
        if ($LASTEXITCODE -ne 0) { throw 'Cannot list source files.' }
        $revision = & git rev-parse HEAD
    } else {
        $files = @(Get-Content -LiteralPath (Join-Path $repo 'SOURCE-MANIFEST.txt'))
        $revision = 'source-distribution'
    }
    if ($SourceRevision) {
        if ($SourceRevision -notmatch '^[a-fA-F0-9]{40,64}$') { throw 'SourceRevision must be a public source commit hash.' }
        $revision = $SourceRevision
    }
    # Validate source paths before copying; never walk the game, build or local cache tree.
    foreach ($relative in $files) {
        if ([IO.Path]::IsPathRooted($relative) -or $relative -match '(^|[\/])(\.\.|\.git|target|cache|caches|game|games|dump|dumps)([\/]|$)' -or $relative -eq 'victory.toml') {
            throw "Non-source path in source manifest: $relative"
        }
        $item = Get-Item -LiteralPath (Join-Path $repo $relative)
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Source links are not packaged: $relative" }
    }
    New-Item -ItemType Directory -Path $package -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $repo 'target\launcher\OceanDrive.exe'), (Join-Path $repo 'target\dist\dist\victory.exe') -Destination $package
    Copy-Item -LiteralPath (Join-Path $repo 'launcher\README.txt'), (Join-Path $repo 'LICENSE'), (Join-Path $repo 'CREDITS.txt') -Destination $package
    foreach ($relative in $files) {
        $dest = Join-Path $package (Join-Path 'source' $relative)
        New-Item -ItemType Directory -Path (Split-Path $dest -Parent) -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $repo $relative) -Destination $dest
    }
    $utf8 = New-Object Text.UTF8Encoding($false)
    [IO.File]::WriteAllText((Join-Path $package 'source\BUILD-VERSION.txt'), $ReleaseVersion, $utf8)
    [IO.File]::WriteAllLines((Join-Path $package 'source\SOURCE-MANIFEST.txt'), [string[]]@($files + 'BUILD-VERSION.txt'), $utf8)
    New-Item -ItemType Directory -Path (Join-Path $package 'streamline\bin\x64') -Force | Out-Null
    foreach ($name in $dlls) { Copy-Item -LiteralPath (Join-Path $bin $name) -Destination (Join-Path $package 'streamline\bin\x64') }
    foreach ($name in $licenses) { Copy-Item -LiteralPath (Join-Path $streamline $name) -Destination (Join-Path $package (Join-Path 'streamline' $name)) }
    New-Item -ItemType Directory -Path (Join-Path $package 'D3D12') -Force | Out-Null
    Copy-Item -LiteralPath $agilityDll, (Join-Path $agility 'D3D12\LICENSE.txt') -Destination (Join-Path $package 'D3D12')
    # Dependency copyright/license texts, not registry caches or build artifacts.
    $notices = New-Object Text.StringBuilder
    [void]$notices.AppendLine('Ocean Drive - Rust dependency notices')
    foreach ($dependency in ($metadata.packages | Where-Object { $_.source } | Sort-Object name, version)) {
        [void]$notices.AppendLine("`n=== $($dependency.name) $($dependency.version) ===")
        [void]$notices.AppendLine("License: $($dependency.license)")
        [void]$notices.AppendLine("Authors: $($dependency.authors -join ', ')")
        [void]$notices.AppendLine("Repository: $($dependency.repository)")
        $depDir = Split-Path $dependency.manifest_path -Parent
        $texts = @(Get-ChildItem -LiteralPath $depDir -File | Where-Object { $_.Name -match '^(LICENSE|LICENCE|COPYING|NOTICE|AUTHORS|COPYRIGHT)' })
        if ($dependency.license_file) {
            $texts += Get-Item -LiteralPath (Join-Path $depDir $dependency.license_file)
        }
        # Native allocator and decoder dependencies keep their notices in vendor directories.
        if ($dependency.name -eq 'libmimalloc-sys') {
            $texts += Get-ChildItem -LiteralPath $depDir -Recurse -File | Where-Object { $_.Name -match '^(LICENSE|COPYING|NOTICE)$' }
        }
        foreach ($text in ($texts | Sort-Object FullName -Unique)) {
            [void]$notices.AppendLine("--- $($text.Name) ---")
            [void]$notices.AppendLine([IO.File]::ReadAllText($text.FullName))
        }
    }
    [IO.File]::WriteAllText((Join-Path $package 'THIRD_PARTY_NOTICES.txt'), $notices.ToString(), $utf8)
    [IO.File]::WriteAllText((Join-Path $package 'BUILD.txt'), "Ocean Drive by SpaYco`nSource revision: $revision`nRuntime: optimized dist / x86-64-v3`nNVIDIA components retain their own licenses.`n", $utf8)
    $hashes = @(Get-ChildItem -LiteralPath $package -File -Recurse | Sort-Object FullName | ForEach-Object {
        $relative = $_.FullName.Substring($package.Length + 1).Replace('\', '/')
        '{0}  {1}' -f (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant(), $relative
    })
    [IO.File]::WriteAllLines((Join-Path $package 'SHA256SUMS.txt'), [string[]]$hashes, $utf8)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::CreateFromDirectory($package, $zip, [IO.Compression.CompressionLevel]::Optimal, $false)
    $archive = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
        foreach ($entry in $archive.Entries) {
            if ($entry.FullName -match '(^|/)(\.git|cache|caches|target|game|games|dump|dumps)/|\.(rpf|xvc|xvd|pdb|dxil|dds)$') {
                throw "Forbidden packaged path: $($entry.FullName)"
            }
        }
        "Validated $($archive.Entries.Count) ZIP entries."
    } finally { $archive.Dispose() }
    Get-Item -LiteralPath $zip | Select-Object FullName, Length
    Get-FileHash -LiteralPath $zip -Algorithm SHA256
} finally {
    $env:RUSTFLAGS = $oldFlags
    $env:CARGO_ENCODED_RUSTFLAGS = $oldEncodedFlags
    Pop-Location
}
