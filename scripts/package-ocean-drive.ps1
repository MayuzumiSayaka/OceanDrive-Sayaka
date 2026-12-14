# Build a portable release from source plus an explicitly selected NVIDIA runtime.
param(
    [Parameter(Mandatory = $true)][string]$StreamlineDir,
    [string]$OutputDirectory,
    [string]$ReleaseName,
    [string]$SourceRevision,
    [string]$ReleaseVersion,
    [switch]$LocalCandidate,
    [switch]$ValidateCandidate
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
function Get-PackageSha256([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    $hash = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-', '').ToLowerInvariant() }
    finally { $hash.Dispose(); $stream.Dispose() }
}
if (-not $ReleaseVersion) {
    $ReleaseVersion = if (Test-Path -LiteralPath (Join-Path $repo 'BUILD-VERSION.txt')) {
        ([IO.File]::ReadAllText((Join-Path $repo 'BUILD-VERSION.txt'))).Trim()
    } else { '0.1.5' }
}
if (-not $ReleaseName) {
    $ReleaseName = if ($LocalCandidate) { "OceanDrive-native-candidate-$(Get-Date -Format 'yyyyMMdd-HHmmss')" } else { "OceanDrive-$ReleaseVersion-by-SpaYco-windows-x64" }
}
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $repo 'target\releases' }
if ($ReleaseName -notmatch '^[A-Za-z0-9._-]+$') { throw 'ReleaseName must be a plain folder name.' }
$OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
$package = Join-Path $OutputDirectory $ReleaseName
$zip = "$package.zip"
if ((Test-Path -LiteralPath $package) -or (Test-Path -LiteralPath $zip)) { throw 'Release already exists; select a new ReleaseName or output directory.' }
if ($LocalCandidate -and $SourceRevision) { throw 'A local candidate records its base commit and working-tree hashes.' }
if ($ValidateCandidate -and -not $LocalCandidate) { throw 'ValidateCandidate requires LocalCandidate.' }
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
    if (Test-Path -LiteralPath (Join-Path $repo '.git')) {
        $files = @(& git -c core.quotepath=false ls-files)
        if ($LASTEXITCODE -ne 0) { throw 'Cannot list source files.' }
        $revision = & git rev-parse HEAD
        if ($LASTEXITCODE -ne 0) { throw 'Cannot identify the source revision.' }
        if ($LocalCandidate) {
            # Include new implementation files that the working-tree build
            # can already use. Keep untracked local files outside the source
            # roots out of the package, along with source-derived payloads.
            $new = @(& git -c core.quotepath=false ls-files --others --exclude-standard -- apps crates launcher scripts docs)
            if ($LASTEXITCODE -ne 0) { throw 'Cannot list new candidate source files.' }
            $files += @($new | Where-Object { $_ -match '\.(rs|toml|c|h|cpp|cs|ps1|py|md)$' })
            $files = @($files | Sort-Object -Unique)
        }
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
        if ([IO.Path]::IsPathRooted($relative) -or $relative -match '(^|[\\/])(\.\.|\.git|target|cache|caches|game|games|dump|dumps)([\\/]|$)' -or $relative -eq 'victory.toml') {
            throw "Non-source path in source manifest: $relative"
        }
        $item = Get-Item -LiteralPath (Join-Path $repo $relative)
        if ($item.PSIsContainer -or $item.LinkType) { throw "Source links and directories are not packaged: $relative" }
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            # The local OneDrive checkout uses Cloud Files placeholders. Only
            # accept the Windows Cloud tag family for a local snapshot.
            if (-not $LocalCandidate) { throw "Source reparse point is not packaged: $relative" }
            $tag = @(& fsutil.exe reparsepoint query $item.FullName 2>$null) | Select-Object -First 1
            if ($LASTEXITCODE -ne 0 -or $tag -notmatch '\b0x9000[0-9a-f]01a\b') {
                throw "Unsupported source reparse point: $relative"
            }
        }
    }
    $source = Join-Path $package 'source'
    $buildRepo = $repo
    $launcherTarget = Join-Path $repo 'target\launcher'
    $runtimeTarget = Join-Path $repo 'target\dist'
    $utf8 = New-Object Text.UTF8Encoding($false)
    $copySource = {
        foreach ($relative in $files) {
            $dest = Join-Path $source $relative
            New-Item -ItemType Directory -Path (Split-Path $dest -Parent) -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $repo $relative) -Destination $dest
        }
    }
    if ($LocalCandidate) {
        New-Item -ItemType Directory -Path $package | Out-Null
        & $copySource
        [IO.File]::WriteAllText((Join-Path $source 'BUILD-VERSION.txt'), $ReleaseVersion, $utf8)
        $buildRepo = $source
        $candidateTarget = Join-Path $repo (Join-Path 'target\local-candidates' $ReleaseName)
        $launcherTarget = Join-Path $candidateTarget 'launcher'
        $runtimeTarget = Join-Path $candidateTarget 'runtime'
    }
    Push-Location $buildRepo
    try {
        if ($ValidateCandidate) {
            $validationTarget = Join-Path $candidateTarget 'validation'
            & cargo test --workspace --all-features --locked --no-fail-fast --jobs 4 --target-dir $validationTarget -- --test-threads=1
            $rustTests = $LASTEXITCODE
            & python -B -m unittest discover -s scripts -p 'test_*.py'
            $pythonTests = $LASTEXITCODE
            if ($rustTests -ne 0 -or $pythonTests -ne 0) {
                throw "Candidate validation failed (Rust $rustTests, Python $pythonTests). Source snapshot retained at $buildRepo."
            }
        }
        & (Join-Path $buildRepo 'scripts\build-launcher.ps1') -ReleaseVersion $ReleaseVersion -BuildOutputDirectory $launcherTarget
        $env:CARGO_ENCODED_RUSTFLAGS = (@("--remap-path-prefix=$buildRepo=.", "--remap-path-prefix=$($env:USERPROFILE)=~", '-C', 'target-cpu=x86-64-v3') -join [char]0x1f)
        $buildJobs = @()
        if ($LocalCandidate) { $buildJobs = @('--jobs', '4') }
        & cargo build --profile dist --locked -p victory --target-dir $runtimeTarget @buildJobs
        if ($LASTEXITCODE -ne 0) { throw 'The optimized runtime did not build.' }
        $metadataText = & cargo metadata --locked --offline --format-version 1 --filter-platform x86_64-pc-windows-msvc
        if ($LASTEXITCODE -ne 0) { throw 'Dependency metadata failed.' }
        $metadata = $metadataText | ConvertFrom-Json
    } finally { Pop-Location }
    $executables = @((Join-Path $launcherTarget 'OceanDrive.exe'), (Join-Path $runtimeTarget 'dist\victory.exe'))
    # Remapped compiler paths do not cover env!(CARGO_MANIFEST_DIR); scan the
    # actual product binaries before creating a public release. Vendor DLLs are
    # signed third-party files and are not rewritten.
    foreach ($executable in $executables) {
        $bytes = [IO.File]::ReadAllBytes($executable)
        foreach ($encoding in @([Text.Encoding]::ASCII, [Text.Encoding]::Unicode)) {
            $strings = $encoding.GetString($bytes)
            if ($strings -match '(?i)[a-z]:[\\/]+Users[\\/]+[^\\/\s\x00]+[\\/]|/(?:home|Users)/[^/\s\x00]+/') {
                throw "Private build path in $(Split-Path $executable -Leaf); release packaging stopped."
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
    New-Item -ItemType Directory -Path $package -Force | Out-Null
    Copy-Item -LiteralPath $executables -Destination $package
    Copy-Item -LiteralPath (Join-Path $buildRepo 'launcher\README.txt'), (Join-Path $buildRepo 'LICENSE'), (Join-Path $buildRepo 'CREDITS.txt'), (Join-Path $buildRepo 'recomplauncher.json') -Destination $package
    if (-not $LocalCandidate) { & $copySource }
    [IO.File]::WriteAllText((Join-Path $package 'source\BUILD-VERSION.txt'), $ReleaseVersion, $utf8)
    [IO.File]::WriteAllLines((Join-Path $package 'source\SOURCE-MANIFEST.txt'), [string[]]@($files + 'BUILD-VERSION.txt' | Sort-Object -Unique), $utf8)
    New-Item -ItemType Directory -Path (Join-Path $package 'streamline\bin\x64') -Force | Out-Null
    foreach ($name in $dlls) { Copy-Item -LiteralPath (Join-Path $bin $name) -Destination (Join-Path $package 'streamline\bin\x64') }
    foreach ($name in $licenses) { Copy-Item -LiteralPath (Join-Path $streamline $name) -Destination (Join-Path $package (Join-Path 'streamline' $name)) }
    $unlocker = Join-Path $repo 'target\optiscaler'
    $unlockerDll = Join-Path $unlocker 'streamline\unlocker\dlssg_to_fsr3_amd_is_better.dll'
    $ffxFgDll = Join-Path $unlocker 'streamline\unlocker\amd_fidelityfx_framegeneration_dx12.dll'
    if (-not (Test-Path -LiteralPath $unlockerDll) -or -not (Test-Path -LiteralPath $ffxFgDll)) {
        & (Join-Path $PSScriptRoot 'get-optiscaler.ps1') -Dir $unlocker
    }
    $unlockerDst = Join-Path $package 'streamline\unlocker'
    New-Item -ItemType Directory -Path $unlockerDst -Force | Out-Null
    Get-ChildItem -LiteralPath (Join-Path $unlocker 'streamline\unlocker') -File | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination $unlockerDst -Force
    }
    $sdl3 = Join-Path $repo 'target\sdl3-runtime'
    $sdl3Dll = Join-Path $sdl3 'D3D12\SDL3.dll'
    if (-not (Test-Path -LiteralPath $sdl3Dll)) {
        & (Join-Path $PSScriptRoot 'get-sdl3.ps1') -Dir $sdl3
    }
    New-Item -ItemType Directory -Path (Join-Path $package 'D3D12') -Force | Out-Null
    Copy-Item -LiteralPath $agilityDll, (Join-Path $agility 'D3D12\LICENSE.txt'), $sdl3Dll -Destination (Join-Path $package 'D3D12')
    $sdl3License = Join-Path $sdl3 'D3D12\SDL3-LICENSE.txt'
    if (Test-Path -LiteralPath $sdl3License) {
        Copy-Item -LiteralPath $sdl3License -Destination (Join-Path $package 'D3D12')
    }
    $shaderSourceDir = Join-Path $buildRepo 'shaders\replace'
    $expectedShaderNames = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($srcFile in (Get-ChildItem -LiteralPath $shaderSourceDir -File)) {
        if ($srcFile.Name -match '^([0-9a-f]{16}\.(compute|pixel|vertex|mesh))\.(hlsl|views|interface)$') {
            $outExt = if ($matches[3] -eq 'hlsl') { 'dxil' } else { $matches[3] }
            [void]$expectedShaderNames.Add("$($matches[1]).$outExt")
        }
    }
    $shaderReplaceSrc = Join-Path $buildRepo 'target\shader-replace'
    if (-not (Test-Path -LiteralPath $shaderReplaceSrc -PathType Container)) {
        throw "Compiled shader-replace directory missing: $shaderReplaceSrc"
    }
    $shaderFiles = @(Get-ChildItem -LiteralPath $shaderReplaceSrc -File | Where-Object { $expectedShaderNames.Contains($_.Name) })
    if ($shaderFiles.Count -eq 0 -or $shaderFiles.Count -ne $expectedShaderNames.Count) {
        throw "Compiled replacement shaders mismatch in $shaderReplaceSrc (expected $($expectedShaderNames.Count), found $($shaderFiles.Count))"
    }
    $shaderReplaceDst = Join-Path $package 'D3D12\shader-replace'
    New-Item -ItemType Directory -Path $shaderReplaceDst -Force | Out-Null
    Copy-Item -LiteralPath $shaderFiles.FullName -Destination $shaderReplaceDst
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
    $sourceLabel = if ($LocalCandidate) { "Working-tree snapshot based on $revision. See SHA256SUMS.txt for the packaged source." } else { "Source revision: $revision" }
    [IO.File]::WriteAllText((Join-Path $package 'BUILD.txt'), "Ocean Drive by SpaYco`n$sourceLabel`nRuntime: optimized dist / x86-64-v3`nNVIDIA components retain their own licenses.`n", $utf8)
    $hashes = @(Get-ChildItem -LiteralPath $package -File -Recurse | Sort-Object FullName | ForEach-Object {
        $relative = $_.FullName.Substring($package.Length + 1).Replace('\', '/')
        '{0}  {1}' -f (Get-PackageSha256 $_.FullName), $relative
    })
    [IO.File]::WriteAllLines((Join-Path $package 'SHA256SUMS.txt'), [string[]]$hashes, $utf8)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::CreateFromDirectory($package, $zip, [IO.Compression.CompressionLevel]::Optimal, $false)
    $archive = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
        foreach ($entry in $archive.Entries) {
            if ($entry.FullName -match '(^|/)(\.git|cache|caches|target|game|games|dump|dumps)/|\.(rpf|xvc|xvd|pdb|dds)$') {
                throw "Forbidden packaged path: $($entry.FullName)"
            }
            if ($entry.FullName -match '\.dxil$' -and $entry.FullName -notmatch '^(?:D3D12/)?shader-replace/[0-9a-f]{16}\.(compute|pixel|vertex|mesh)\.dxil$') {
                throw "Forbidden packaged path: $($entry.FullName)"
            }
        }
        "Validated $($archive.Entries.Count) ZIP entries."
    } finally { $archive.Dispose() }
    Get-Item -LiteralPath $zip | Select-Object FullName, Length
    [pscustomobject]@{ Algorithm = 'SHA256'; Hash = (Get-PackageSha256 $zip); Path = $zip }
} finally {
    $env:RUSTFLAGS = $oldFlags
    $env:CARGO_ENCODED_RUSTFLAGS = $oldEncodedFlags
    Pop-Location
}
