param(
    [string]$Baseline,
    [string]$OutputPath,
    [ValidateRange(0, 1000)][double]$MaxRegressionPercent = 15,
    [ValidateRange(1, 128)][int]$Jobs = 8,
    [switch]$QueryExperiment
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
if (-not $OutputPath) { $OutputPath = Join-Path $env:LOCALAPPDATA 'OceanDrive\benchmarks\submission-latest.json' }
$names = @('CARGO_ENCODED_RUSTFLAGS', 'VICTORY_JOURNAL_BATCHES', 'VICTORY_JOURNAL_PREFILTER', 'VICTORY_LIGHT_REFRESH')
$saved = @{}
foreach ($name in $names) { $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
Push-Location $repo
try {
    $env:CARGO_ENCODED_RUSTFLAGS = @("--remap-path-prefix=$($env:USERPROFILE)=~", "--remap-path-prefix=$repo=.", '-C', 'target-cpu=x86-64-v3') -join [char]31
    $env:VICTORY_LIGHT_REFRESH = '1'
    $build = @(& cargo test --offline --locked --release -p victory-gpu --lib --no-run --message-format=json --jobs $Jobs)
    if ($LASTEXITCODE -ne 0) { throw 'Benchmark compilation failed.' }
    $artifacts = @($build | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.reason -eq 'compiler-artifact' -and $_.target.name -eq 'victory_gpu' -and $_.executable })
    $binary = $artifacts[-1].executable
    if (-not $binary) { throw 'No benchmark executable found.' }
    $checks = @()
    foreach ($filter in @('host::refresh_tests::', 'host::batch::', 'watch::tests::', 'queue::behind::tests::', 'watch::query::tests::', 'host::late_tests::batched_shared_reads_preserve_every_list_boundary', 'residency::tests::', 'pool::tests::packing_leaves_the_emptier_block_to_drain', 'pool::tests::budget_tick_reclaims_idle_blocks_without_reusing_live_or_resting_pieces', 'resource::tests::fragmented_free_space_cannot_hide_physical_pressure', 'pipeline::make::tests::late_recording_thread_cannot_reopen_a_newer_frames_wait_budget', 'pool::tests::draining_blocks_are_not_refilled_even_by_the_unripe_fallback', 'descriptor::host::tests::relocation_reaches_every_heap_and_keeps_unrelated_slots_asleep', 'host::send::tests::cached_layouts_match_offsets_limits_and_buffer_order_without_caching_payloads', 'resource::tests::cached_console_layouts_match_full_descriptors_and_keep_xor_changes_private', 'descriptor::tests::', 'watch::mapping_tests::')) {
        $result = @(& $binary $filter --test-threads=1 2>&1)
        $code = $LASTEXITCODE
        $summary = @($result | Where-Object { "$_" -match '^test result:' })
        if ($code -ne 0 -or -not $summary -or "$($summary[-1])" -notmatch 'ok\. ([1-9][0-9]*) passed') {
            $result | ForEach-Object { Write-Host $_ }
            throw "Correctness checks failed or selected no tests: $filter"
        }
        Write-Host "$filter $($summary[-1])"
        $checks += @{ group = $filter; summary = "$($summary[-1])" }
    }
    $metrics = @()
    foreach ($mode in @('individual', 'batched')) {
        $value = if ($mode -eq 'batched') { '1' } else { '0' }
        $env:VICTORY_JOURNAL_BATCHES = $value
        $env:VICTORY_JOURNAL_PREFILTER = $value
        $result = @(& $binary 'host::preparation_bench::bench_submission_preparation' --exact --ignored --nocapture --test-threads=1 2>&1)
        if ($LASTEXITCODE -ne 0) { $result | ForEach-Object { Write-Host $_ }; throw "Preparation benchmark failed: $mode" }
        $found = 0
        foreach ($line in $result) {
            if ("$line" -match 'OD_BENCH preparation stride=(\d+) ranges=(\d+) bytes=(\d+) p50_us=([\d.]+) p95_us=([\d.]+)') {
                $found++
                $metrics += @{ mode = $mode; stride = [int]$Matches[1]; ranges = [int]$Matches[2]; bytes = [long]$Matches[3]; p50_us = [double]::Parse($Matches[4], [Globalization.CultureInfo]::InvariantCulture); p95_us = [double]::Parse($Matches[5], [Globalization.CultureInfo]::InvariantCulture) }
                Write-Host "$mode : $line"
            }
        }
        if ($found -ne 3) { throw "Expected three measured workloads for $mode; found $found." }
    }
    $growth = @()
    $result = @(& $binary 'host::late_tests::bench_shared_read_union_growth' --exact --ignored --nocapture --test-threads=1 2>&1)
    if ($LASTEXITCODE -ne 0) { $result | ForEach-Object { Write-Host $_ }; throw 'Shared dependency growth benchmark failed.' }
    foreach ($line in $result) {
        if ("$line" -match 'OD_BENCH shared_read_union buffers=(\d+) individual_us=([\d.]+) batched_us=([\d.]+)') {
            $growth += @{ buffers = [int]$Matches[1]; individual_us = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture); batched_us = [double]::Parse($Matches[3], [Globalization.CultureInfo]::InvariantCulture) }
            Write-Host $line
        }
    }
    if ($growth.Count -ne 3) { throw 'Expected three dependency growth workloads.' }
    if ($QueryExperiment) {
        & $binary 'watch::query::tests::bench_submission_write_watch' --exact --ignored --nocapture --test-threads=1
        if ($LASTEXITCODE -ne 0) { throw 'Write-watch experiment failed correctness checks.' }
    }
    $revision = (& git rev-parse HEAD).Trim()
    $files = @('crates/victory-gpu/src/host.rs', 'crates/victory-gpu/src/shadow.rs', 'crates/victory-gpu/src/watch.rs', 'crates/victory-gpu/src/residency.rs', 'crates/victory-gpu/src/resource.rs', 'crates/victory-gpu/src/pool.rs', 'crates/victory-gpu/src/host/send.rs', 'crates/victory-gpu/src/host/preparation_bench.rs', 'crates/victory-gpu/src/watch/query.rs', 'scripts/benchmark-submission.ps1')
    $fingerprint = ($files | ForEach-Object { "$_ $((Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash)" }) -join "`n"
    $hasher = [Security.Cryptography.SHA256]::Create()
    try { $suiteHash = [BitConverter]::ToString($hasher.ComputeHash([Text.Encoding]::UTF8.GetBytes($fingerprint))).Replace('-', '').ToLowerInvariant() } finally { $hasher.Dispose() }
    $report = @{ schema = 1; revision = $revision; suite_sha256 = $suiteHash; logical_processors = [Environment]::ProcessorCount; profile = 'release x86-64-v3; diagnostics disabled'; utc = [DateTime]::UtcNow.ToString('o'); scope = 'CPU submission resource preparation; no game, driver rendering or FPS measurement'; checks = $checks; metrics = $metrics; dependency_growth = $growth }
    $regressions = @()
    if ($Baseline) {
        $prior = Get-Content -LiteralPath $Baseline -Raw | ConvertFrom-Json
        if ($prior.schema -ne 1) { throw 'Unsupported baseline schema.' }
        if ($prior.logical_processors -ne $report.logical_processors -or $prior.profile -ne $report.profile) { throw 'Baseline processor count or build profile differs.' }
        foreach ($metric in $metrics) {
            $old = @($prior.metrics | Where-Object { $_.mode -eq $metric.mode -and $_.stride -eq $metric.stride -and $_.ranges -eq $metric.ranges -and $_.bytes -eq $metric.bytes })
            if ($old.Count -ne 1) { throw 'Baseline workload does not match this suite.' }
            if ($metric.p50_us -gt $old[0].p50_us * (1 + $MaxRegressionPercent / 100)) {
                $regressions += "$($metric.mode), stride $($metric.stride): $($old[0].p50_us) -> $($metric.p50_us) us"
            }
        }
    }
    $report.regressions = $regressions
    $absolute = [IO.Path]::GetFullPath($OutputPath)
    New-Item -ItemType Directory -Force -Path (Split-Path $absolute -Parent) | Out-Null
    [IO.File]::WriteAllText($absolute, ($report | ConvertTo-Json -Depth 8), (New-Object Text.UTF8Encoding($false)))
    Write-Host "Report: $absolute"
    if ($regressions.Count) { throw "Performance regression threshold exceeded: $($regressions -join '; ')" }
} finally {
    foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process') }
    Pop-Location
}
