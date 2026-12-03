param(
    [string]$LauncherPath,
    [ValidateRange(5, 1800)][int]$Seconds = 300,
    [ValidateRange(5, 1800)][int]$WaitSeconds = 600,
    [string]$AnalyzeLog,
    [string]$RecoverCapture,
    [int]$TargetProcessId,
    [string]$CapturedLog,
    [string]$OutputDirectory,
    [string]$Workload,
    [ValidateSet('cold', 'warm')][string]$CacheState,
    [string]$SettingsPath,
    [string]$Baseline,
    [string]$Candidate,
    [switch]$RequireAssetMatch,
    [string]$NativeAssets
)
$ErrorActionPreference = 'Stop'

function Get-StallFileHash([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    $hash = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-', '').ToLowerInvariant() }
    finally { $hash.Dispose(); $stream.Dispose() }
}

function Read-StallLog([string]$Path, [datetime]$From = [datetime]::MinValue, [datetime]$Through = [datetime]::MaxValue) {
    $rows = New-Object 'System.Collections.Generic.List[object]'
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    $reader = New-Object IO.StreamReader($stream)
    try {
    while ($null -ne ($raw = $reader.ReadLine())) {
        $line = [regex]::Replace($raw, '\x1b\[[0-9;]*[A-Za-z]', '')
        if ($line -notmatch '^(\d{4}-\d\d-\d\dT[^ ]+)') { continue }
        $utc = [datetime]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()
        if ($utc -gt $Through -or ($utc -lt $From -and $line -notmatch 'benchmark (?:presentation|native|title|asset index) configuration|pipeline first (?:request)|pipeline first-use build|benchmark offline pipeline blobs|until the title.s CPU touches them \(VICTORY_SOFT_VIEWS\)|single-allocation geometry mode')) { continue }
        $row = @{ utc = $utc.ToString('o') }
        if ($line -match 'benchmark frame intervals.*?meter_id=(\d+) end_us=(\d+) intervals_us="?([0-9,]+)"?') {
            $row.kind = 'frame_intervals'
            $row.meter_id = [long]$Matches[1]
            $row.end_us = [long]$Matches[2]
            $row.intervals_us = @($Matches[3].Split(',') | ForEach-Object { [long]$_ })
        } elseif ($line -match 'frame times: (\d+) frames, median ([\d.]+) ms, p95 ([\d.]+), p99 ([\d.]+), longest ([\d.]+); (\d+) over 50 ms, (\d+) over 100 ms(?:; elapsed ([\d.]+) ms)?') {
            $row.kind = 'frames'; $row.frames = [int]$Matches[1]; $row.over_50_ms = [int]$Matches[6]; $row.over_100_ms = [int]$Matches[7]
            foreach ($pair in @(@('median_ms', 2), @('p95_ms', 3), @('p99_ms', 4), @('longest_ms', 5), @('elapsed_ms', 8))) {
                if ($Matches.ContainsKey($pair[1])) { $row[$pair[0]] = [double]::Parse($Matches[$pair[1]], [Globalization.CultureInfo]::InvariantCulture) }
            }
        } elseif ($line -match 'frame times: (\d+) frames, median ([\d.]+) ms, p95 ([\d.]+)') {
            $row.kind = 'frames'; $row.frames = [int]$Matches[1]
            $row.median_ms = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture)
            $row.p95_ms = [double]::Parse($Matches[3], [Globalization.CultureInfo]::InvariantCulture)
        } elseif ($line -match 'benchmark presentation configuration.*?framegen=(true|false) dlss=(true|false) fsr=(true|false) scale=([\d.]+)') {
            $row.kind = 'presentation'; $row.framegen = $Matches[1] -eq 'true'; $row.dlss = $Matches[2] -eq 'true'; $row.fsr = $Matches[3] -eq 'true'; $row.scale = [double]::Parse($Matches[4], [Globalization.CultureInfo]::InvariantCulture)
        } elseif ($line -match 'benchmark native configuration') {
            $row.kind = 'native_configuration'
            foreach ($field in [regex]::Matches($line, '\b([a-z_]+)=(true|false)(?=\s|$)')) {
                $row[$field.Groups[1].Value] = $field.Groups[2].Value -eq 'true'
            }
            if ($line -match '\bnative_entry_points=(\d+)(?=\s|$)') { $row.native_entry_points = [long]$Matches[1] }
        } elseif ($line -match 'benchmark title configuration') {
            $row.kind = 'title_configuration'
            foreach ($field in [regex]::Matches($line, '\b(title_build|console_profile|mode)="?([A-Za-z0-9_-]+)"?(?=\s|$)')) {
                $row[$field.Groups[1].Value] = $field.Groups[2].Value
            }
            foreach ($field in [regex]::Matches($line, '\b((?:output|scene)_(?:width|height))=(\d+)(?=\s|$)')) {
                $row[$field.Groups[1].Value] = [int]$field.Groups[2].Value
            }
        } elseif ($line -match 'benchmark asset index configuration') {
            $row.kind = 'asset_configuration'
            foreach ($field in [regex]::Matches($line, '\b(textures|geometry|geometry_payloads|geometry_mixed)="?([0-9a-f]{64}|off|unavailable)"?(?=\s|$)')) {
                $row[$field.Groups[1].Value] = $field.Groups[2].Value
            }
        } elseif ($line -match 'until the title.s CPU touches them \(VICTORY_SOFT_VIEWS\)') {
            $row.kind = 'soft_configuration'
            foreach ($field in [regex]::Matches($line, '\b(pool|copies|deferred_commit|deferred_texture|deferred_geometry)=(true|false)(?=\s|$)')) {
                $row[$field.Groups[1].Value] = $field.Groups[2].Value -eq 'true'
            }
        } elseif ($line -match 'single-allocation geometry mode') {
            $row.kind = 'geometry_configuration'
            foreach ($field in [regex]::Matches($line, '\b(synchronous|asynchronous|enabled|requested)=(true|false)(?=\s|$)')) {
                $row[$field.Groups[1].Value] = $field.Groups[2].Value -eq 'true'
            }
        } elseif ($line -match 'pipeline first request.*?frame=(\d+) ready=(true|false)') {
            $row.kind = 'pipeline_request'; $row.frame = [long]$Matches[1]; $row.ready = $Matches[2] -eq 'true'
        } elseif ($line -match 'pipeline first-use build.*?queue_ms=([\d.eE+\-]+) build_ms=([\d.eE+\-]+) frame=(\d+) ready=(true|false)') {
            $row.kind = 'pipeline_build'; $row.frame = [long]$Matches[3]; $row.ready = $Matches[4] -eq 'true'
            $row.queue_ms = [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture)
            $row.build_ms = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture)
        } elseif ($line -match 'benchmark offline pipeline blobs') {
            $row.kind = 'pipeline_blob'
            foreach ($field in [regex]::Matches($line, '\b(accepted|rejected|accepted_bytes|active_bytes)=(\d+)(?=\s|$)')) {
                $row[$field.Groups[1].Value] = [long]$field.Groups[2].Value
            }
        } elseif ($line -match 'video memory as the system counts it,.*?the card.s own: budget (\d+) MB, in use (\d+) MB.*?shared with the card: budget (\d+) MB, in use (\d+) MB') {
            $row.kind = 'dxgi_memory'; $row.local_budget_mib = [long]$Matches[1]; $row.local_used_mib = [long]$Matches[2]; $row.nonlocal_budget_mib = [long]$Matches[3]; $row.nonlocal_used_mib = [long]$Matches[4]
        } elseif ($line -match 'graphics resource allocations used Windows zero pages.*?zero_fill_avoided_bytes=(\d+)') {
            $row.kind = 'resource_initialization'; $row.zero_fill_avoided_bytes = [long]$Matches[1]
        } elseif ($line -match 'benchmark memory ownership') {
            $row.kind = 'ownership_memory'
            foreach ($field in [regex]::Matches($line, '\b([a-z_]+_bytes)=(\d+)(?=\s|$)')) {
                $row[$field.Groups[1].Value] = [long]$field.Groups[2].Value
            }
        } elseif ($line -match 'dstorage: last ' -or $line -match 'streamed assets since the last frame log') {
            $row.kind = if ($line -match 'dstorage: last ') { 'storage_memory' } else { 'streaming' }
            foreach ($field in [regex]::Matches($line, '\b((?:staging|storage_interval|physical|soft_zero_read|soft_texture_package|package_restore|package_window|geometry|decoded|matched|texture|mesh|native|archive_restore|combined|packed)_[a-z0-9_]+)=([\d.]+)(?=\s|$)')) {
                $row[$field.Groups[1].Value] = [double]::Parse($field.Groups[2].Value, [Globalization.CultureInfo]::InvariantCulture)
            }
            if ($row.kind -eq 'storage_memory' -and -not $row.storage_interval_ms -and $line -match 'dstorage: last ([\d.]+) s') {
                $row.storage_interval_ms = 1000 * [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture)
            }
            if ($row.kind -eq 'storage_memory' -and -not $row.ContainsKey('physical_deferred_asset_bytes') -and $row.ContainsKey('physical_deferred_texture_bytes')) {
                $row.physical_deferred_asset_bytes = $row.physical_deferred_texture_bytes
            }
        } elseif ($line -match 'stall benchmark phase="?([a-z_]+)"? calls_per_frame=([\d.]+) wall_ms=([\d.]+) cpu_ms=([\d.]+) longest_ms=([\d.]+)') {
            $row.kind = 'phase'; $row.phase = $Matches[1]
            foreach ($pair in @(@('calls', 2), @('wall_ms', 3), @('cpu_ms', 4), @('longest_ms', 5))) { $row[$pair[0]] = [double]::Parse($Matches[$pair[1]], [Globalization.CultureInfo]::InvariantCulture) }
        } elseif ($line -match "nothing of ours queued ([\d.]+) ms .*card about ([\d.]+)% busy.* ([\d.]+) ms of that while") {
            $row.kind = 'gpu_queue'; $row.idle_ms = [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture); $row.busy_percent = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture); $row.idle_during_preparation_ms = [double]::Parse($Matches[3], [Globalization.CultureInfo]::InvariantCulture)
        } elseif ($line -match "preparing per frame, the submitting thread: ([\d.]+) ms.*?: ([\d.]+) asking the write watch.*? ([\d.]+) in the lists' steps \(refreshes ([\d.]+) in .*? ([\d.]+) for copies in the card's memory") {
            $row.kind = 'preparation'
            foreach ($pair in @(@('total_ms', 1), @('write_watch_ms', 2), @('list_steps_ms', 3), @('refresh_ms', 4), @('card_copies_ms', 5))) { $row[$pair[0]] = [double]::Parse($Matches[$pair[1]], [Globalization.CultureInfo]::InvariantCulture) }
        } elseif ($line -match 'list calls translated by threads of ours per frame .*?: ([\d.]+) in ([\d.]+) ms \(all threads\)') {
            $row.kind = 'list_translation'; $row.calls = [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture); $row.summed_elapsed_ms = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture)
        } elseif ($line -match 'submission upload memory: ([\d.]+) MiB live, ([\d.]+) MiB idle') {
            $row.kind = 'upload_cache'; $row.live_mib = [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture); $row.idle_mib = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture)
        } elseif ($line -match 'texture blocks: (\d+) of (\d+) MB .*?, (\d+) MB held by textures, (\d+) MB free in them(?: \(\d+ MB unavailable while draining\))? and (\d+) MB resting before reuse; (\d+) blocks empty') {
            $row.kind = 'texture_pool'
            foreach ($pair in @(@('blocks', 1), @('block_mib', 2), @('held_mib', 3), @('free_mib', 4), @('resting_mib', 5), @('empty_blocks', 6))) { $row[$pair[0]] = [long]$Matches[$pair[1]] }
        } else { continue }
        $rows.Add([pscustomobject]$row)
    }
    } finally { $reader.Dispose() }
    return $rows
}

function Get-StallForegroundSpans($Samples) {
    $spans = New-Object 'System.Collections.Generic.List[object]'
    for ($i = 1; $i -lt $Samples.Count; $i++) {
        $left = $Samples[$i - 1]; $right = $Samples[$i]
        if (-not ($left.foreground -and $right.foreground)) { continue }
        $from = [datetime]::Parse($left.utc).ToUniversalTime().Ticks
        $end = [datetime]::Parse($right.utc).ToUniversalTime().Ticks
        if ($end -le $from -or $end - $from -gt 3 * [TimeSpan]::TicksPerSecond) { continue }
        if ($spans.Count -gt 0 -and $spans[$spans.Count - 1].end -eq $from) {
            $spans[$spans.Count - 1].end = $end
        } else {
            $spans.Add(@{ from = $from; end = $end })
        }
    }
    return $spans
}

function Measure-StallRoute($Spans, $Rows, $Capture, $Presentation) {
    if (-not $Capture -or -not $Capture.end_utc -or -not $Presentation -or $Presentation.framegen) { return $null }
    $origin = ([datetime]'1970-01-01T00:00:00Z').ToUniversalTime().Ticks
    $meters = @($Rows | Where-Object kind -eq 'frame_intervals' | Group-Object meter_id)
    if ($meters.Count -ne 1) { return $null }
    $intervals = New-Object 'System.Collections.Generic.List[System.Int64]'
    $span = 0; $covered = 0L; $over50 = 0; $over100 = 0; $previousEnd = 0L
    foreach ($row in $meters[0].Group) {
        if ($row.end_us -le $previousEnd) { return $null }
        $previousEnd = $row.end_us
        $ticks = $origin + 10L * ([long]$row.end_us - [long](($row.intervals_us | Measure-Object -Sum).Sum))
        foreach ($us in $row.intervals_us) {
            $end = $ticks + 10L * $us
            while ($span -lt $spans.Count -and $spans[$span].end -lt $end) { $span++ }
            if ($span -ge $spans.Count) { break }
            if ($ticks -ge $spans[$span].from) {
                $intervals.Add($us)
                $covered += $us
                if ($us -gt 50000) { $over50++ }
                if ($us -gt 100000) { $over100++ }
            }
            $ticks = $end
        }
    }
    if ($intervals.Count -eq 0 -or $covered -le 0) { return $null }
    $ordered = $intervals.ToArray()
    [Array]::Sort($ordered)
    $seconds = $covered / 1e6
    $duration = ([datetime]::Parse($Capture.end_utc) - [datetime]::Parse($Capture.start_utc)).TotalSeconds
    return [pscustomobject]@{
        frames = $ordered.Length
        coverage = if ($duration -gt 0) { [math]::Min(1, $seconds / $duration) } else { 0 }
        foreground_seconds = $seconds
        rendered_fps = $ordered.Length / $seconds
        median_ms = $ordered[[int][math]::Ceiling($ordered.Length * 0.5) - 1] / 1000
        p95_ms = $ordered[[int][math]::Ceiling($ordered.Length * 0.95) - 1] / 1000
        p99_ms = $ordered[[int][math]::Ceiling($ordered.Length * 0.99) - 1] / 1000
        longest_ms = $ordered[-1] / 1000
        over_50_ms_per_minute = 60 * $over50 / $seconds
        over_100_ms_per_minute = 60 * $over100 / $seconds
    }
}

function Measure-StallStorage($Rows, $Spans) {
    $totals = [ordered]@{}
    $durations = @{}
    $fields = @('physical_restore_wait_ms', 'physical_restore_io_ms', 'physical_restored_texture_bytes',
        'physical_replaced_texture_bytes', 'archive_restore_calls', 'archive_restore_committed_bytes',
        'package_restore_batched_bytes', 'package_window_refusals', 'soft_texture_package_read_bytes',
        'geometry_soft_read_bytes', 'geometry_deferred_bytes', 'decoded_soft_read_bytes', 'staging_waits', 'staging_bytes_released_early',
        'packed_no_match_probes_avoided', 'packed_file_reads_avoided', 'packed_combined_decodes_avoided',
        'geometry_no_match_probes_avoided', 'combined_intermediate_capacity_avoided')
    $span = 0
    foreach ($row in @($Rows | Where-Object kind -eq 'storage_memory' | Sort-Object utc)) {
        if ($row.storage_interval_ms -le 0) { continue }
        $end = [datetime]::Parse($row.utc).ToUniversalTime().Ticks
        $start = $end - [long]($row.storage_interval_ms * [TimeSpan]::TicksPerMillisecond)
        while ($span -lt $Spans.Count -and $Spans[$span].end -lt $end) { $span++ }
        if ($span -ge $Spans.Count) { break }
        if ($start -lt $Spans[$span].from) { continue }
        foreach ($field in $fields) {
            if ($null -eq $row.$field) { continue }
            $totals[$field] += $row.$field
            $durations[$field] += $row.storage_interval_ms / 1000.0
        }
    }
    $metrics = [ordered]@{}
    foreach ($field in $totals.Keys) {
        $metrics[$field + '_per_second'] = $totals[$field] / $durations[$field]
        $metrics[$field + '_covered_seconds'] = $durations[$field]
    }
    return $metrics
}

function Measure-StallStreaming($Rows) {
    $metrics = [ordered]@{}
    $weights = [ordered]@{
        texture_request_to_fence_ms = 'texture_fence_matched'
        texture_split_first_request_to_fence_ms = 'texture_split_fence_matched'
        texture_ready_to_descriptor_ms = 'texture_visible'
        texture_split_last_ready_to_descriptor_ms = 'texture_split_visible'
        mesh_ready_to_first_binding_ms = 'matched_mesh_bindings'
        mesh_split_last_ready_to_first_binding_ms = 'mesh_split_matched'
        mesh_ready_to_recorded_draw_ms = 'matched_mesh_draws'
        mesh_request_to_recorded_draw_ms = 'matched_mesh_draws'
        mesh_split_last_ready_to_recorded_draw_ms = 'mesh_split_draw_matched'
        mesh_split_first_request_to_recorded_draw_ms = 'mesh_split_draw_matched'
    }
    $windows = @($Rows | Where-Object { $_.kind -eq 'streaming' -and $_.focus -eq 'foreground' })
    foreach ($field in $weights.Keys) {
        $weight = $weights[$field]
        $sum = 0.0; $count = 0.0
        foreach ($window in $windows) {
            if ($window.$weight -gt 0 -and $null -ne $window.$field) {
                $sum += $window.$weight * $window.$field
                $count += $window.$weight
            }
        }
        if ($count -gt 0) {
            $metrics[$field] = $sum / $count
            $metrics[$weight] = $count
        }
    }
    return $metrics
}

function Add-StallMemorySeries($Summary, $Timeline, [string]$Name, [string]$Field, $All, $Foreground, $Capture) {
    $values = @($All | Where-Object { $null -ne $_.$Field })
    $Summary[$Name + '_peak_' + $Field] = if ($values.Count) { ($values | Measure-Object $Field -Maximum).Maximum } else { $null }
    $values = @($Foreground | Where-Object { $null -ne $_.$Field })
    $Summary[$Name + '_foreground_peak_' + $Field] = if ($values.Count) { ($values | Measure-Object $Field -Maximum).Maximum } else { $null }
    if (-not $Capture -or -not $Capture.end_utc -or $values.Count -lt 3) { return }
    $start = [datetime]::Parse($Capture.start_utc).ToUniversalTime()
    $end = [datetime]::Parse($Capture.end_utc).ToUniversalTime()
    $length = ($end - $start).TotalSeconds
    if ($length -lt 60) { return }
    $windowSeconds = $Capture.requested_seconds / 5.0
    if ($windowSeconds -le 0) { return }
    $windows = @(0..4 | ForEach-Object { ,(New-Object 'System.Collections.Generic.List[System.Double]') })
    foreach ($value in $values) {
        $at = [datetime]::Parse($value.utc).ToUniversalTime()
        $seconds = ($at - $start).TotalSeconds
        if ($seconds -ge 0 -and $seconds -lt $Capture.requested_seconds) {
            $index = [int][math]::Floor($seconds / $windowSeconds)
            $windows[$index].Add([double]($value.$Field))
        }
    }
    $medians = @($null, $null, $null, $null, $null)
    for ($index = 0; $index -lt $windows.Count; $index++) {
        if ($windows[$index].Count -lt 3) { continue }
        $sorted = $windows[$index].ToArray()
        [Array]::Sort($sorted)
        $medians[$index] = ($sorted[[int][math]::Floor(($sorted.Length - 1) / 2)] + $sorted[[int][math]::Floor($sorted.Length / 2)]) / 2
    }
    $Timeline[$Name + '_' + $Field] = [ordered]@{
        window_seconds = $windowSeconds
        samples = @($windows | ForEach-Object { $_.Count })
        medians = $medians
    }
    if ($null -ne $medians[0] -and $null -ne $medians[4]) {
        $Summary[$Name + '_foreground_tail_minus_head_' + $Field] = $medians[4] - $medians[0]
    }
}

function Write-StallReport($Samples, $Rows, [string]$Directory, [string]$RuntimeHash, $Capture) {
    New-Item -ItemType Directory -Force -Path $Directory | Out-Null
    $findings = @()
    $sampleTimes = @(foreach ($sample in $Samples) { [datetime]::Parse($sample.utc).ToUniversalTime() })
    $nextSample = 0
    foreach ($row in @($Rows | Sort-Object utc)) {
        $time = [datetime]::Parse($row.utc).ToUniversalTime()
        while ($nextSample -lt $sampleTimes.Count -and $sampleTimes[$nextSample] -le $time) { $nextSample++ }
        $nearest = if ($nextSample -gt 0 -and ($time - $sampleTimes[$nextSample - 1]).TotalSeconds -le 3) { $Samples[$nextSample - 1] } else { $null }
        $focus = if ($null -eq $nearest) { 'unknown' } elseif ($nearest.foreground) { 'foreground' } else { 'background' }
        $row | Add-Member -NotePropertyName focus -NotePropertyValue $focus -Force
    }
    $phaseSummary = @($Rows | Where-Object kind -eq 'phase' | Group-Object phase,focus | ForEach-Object {
        [pscustomobject]@{ phase = $_.Group[0].phase; focus = $_.Group[0].focus; mean_wall_ms = ($_.Group | Measure-Object wall_ms -Average).Average; mean_cpu_ms = ($_.Group | Measure-Object cpu_ms -Average).Average; longest_ms = ($_.Group | Measure-Object longest_ms -Maximum).Maximum }
    })
    if (-not $phaseSummary.Count) { $findings += 'No internal phase timings: this log cannot locate the unmeasured submission/presentation gap. Use the benchmark launcher build.' }
    foreach ($phase in @($phaseSummary | Where-Object focus -ne 'background')) {
        if ($phase.mean_cpu_ms -gt 10 -and $phase.mean_cpu_ms -ge $phase.mean_wall_ms * 0.7) { $findings += "$($phase.phase): CPU work dominates this phase; investigate its algorithms and workload growth." }
        if ($phase.mean_wall_ms -gt 10 -and $phase.mean_cpu_ms -lt $phase.mean_wall_ms * 0.5) { $findings += "$($phase.phase): elapsed time substantially exceeds CPU time; investigate blocking, scheduling and driver waits in this phase." }
        if ($phase.phase -eq 'meter' -and $phase.mean_wall_ms -gt 2) { $findings += 'Frame-meter/logging work is significant on the submission thread.' }
    }
    $background = @($Samples | Where-Object { -not $_.foreground }).Count
    if ($background) { $findings += "$background samples were taken with the game in the background; compare foreground intervals separately." }
    if (@($Samples | Where-Object { $_.available_ram_mib -lt 4096 -and $_.pages_input_per_sec -gt 100 }).Count) { $findings += 'Low available RAM coincided with paging activity. This is system-wide evidence, not proof the game caused every page-in.' }
    if (@($Samples | Where-Object { $_.gpu -and $_.gpu.used_mib -gt $_.gpu.total_mib * 0.93 }).Count) { $findings += 'GPU memory usage exceeded 93% of physical VRAM; inspect residency pressure alongside queue gaps.' }
    if (@($Samples | Where-Object { @($_.top_threads | Where-Object one_core_percent -ge 85).Count }).Count) { $findings += 'At least one thread reached 85% of one core; total-machine CPU percentage can hide a serial bottleneck.' }
    $queues = @($Rows | Where-Object kind -eq 'gpu_queue')
    if ($queues.Count) {
        $idle = ($queues | Measure-Object idle_ms -Average).Average
        $preparing = ($queues | Measure-Object idle_during_preparation_ms -Average).Average
        if ($idle -gt 20 -and $preparing -lt $idle * 0.5) { $findings += 'Most queue-idle time lies outside measured preparation. Inspect presentation, title scheduling and pacing, not only refresh costs.' }
    }
    $presentationRows = @($Rows | Where-Object kind -eq 'presentation' | Sort-Object utc)
    if ($Capture -and $Capture.start_utc) {
        $start = ([datetime]$Capture.start_utc).ToUniversalTime()
        $initial = $presentationRows | Where-Object { ([datetime]$_.utc).ToUniversalTime() -lt $start } | Select-Object -Last 1
        $presentationRows = @($initial | Where-Object { $_ }) + @($presentationRows | Where-Object { ([datetime]$_.utc).ToUniversalTime() -ge $start })
    }
    $presentation = $presentationRows | Select-Object -Last 1
    if (@($presentationRows | Select-Object framegen,dlss,fsr,scale -Unique).Count -gt 1) {
        $findings += 'Presentation settings changed in this log. A matched route requires one effective mode.'
        $presentation = $null
    }
    $focusSummary = @($Rows | Where-Object kind -eq 'frames' | Group-Object focus | ForEach-Object {
        $windows = $_.Group
        $timed = @($windows | Where-Object { $null -ne $_.elapsed_ms })
        $tail = @($windows | Where-Object { $null -ne $_.p99_ms })
        $elapsed = ($timed | Measure-Object elapsed_ms -Sum).Sum
        $frames = ($windows | Measure-Object frames -Sum).Sum
        [pscustomobject]@{
            focus = $_.Name; windows = $_.Count; frames = $frames
            rendered_fps = if ($presentation -and -not $presentation.framegen -and $timed.Count -eq $_.Count -and $elapsed -gt 0) { 1000 * $frames / $elapsed } else { $null }
            mean_window_median_ms = ($windows | Measure-Object median_ms -Average).Average
            worst_window_median_ms = ($windows | Measure-Object median_ms -Maximum).Maximum
            worst_window_p95_ms = ($windows | Measure-Object p95_ms -Maximum).Maximum
            worst_window_p99_ms = if ($tail.Count) { ($tail | Measure-Object p99_ms -Maximum).Maximum } else { $null }
            longest_ms = if ($tail.Count) { ($tail | Measure-Object longest_ms -Maximum).Maximum } else { $null }
            over_50_ms = if ($tail.Count -eq $_.Count) { ($tail | Measure-Object over_50_ms -Sum).Sum } else { $null }
            over_100_ms = if ($tail.Count -eq $_.Count) { ($tail | Measure-Object over_100_ms -Sum).Sum } else { $null }
        }
    })
    $memory = [ordered]@{}
    $memoryTimeline = [ordered]@{}
    $foregroundSamples = @($Samples | Where-Object foreground)
    foreach ($field in @('working_mib', 'private_mib')) {
        Add-StallMemorySeries $memory $memoryTimeline 'process' $field $Samples $foregroundSamples $Capture
    }
    $categories = [ordered]@{
        dxgi_memory = @('local_used_mib', 'nonlocal_used_mib')
        storage_memory = @('physical_section_bytes', 'physical_touched_bytes', 'physical_deferred_asset_bytes',
            'physical_deferred_texture_only_bytes', 'physical_deferred_geometry_bytes', 'physical_deferred_decoded_bytes',
            'staging_bytes', 'staging_peak_bytes')
        upload_cache = @('live_mib', 'idle_mib')
        texture_pool = @('held_mib', 'free_mib', 'resting_mib')
        pipeline_blob = @('active_bytes')
        ownership_memory = @('mirror_span_bytes', 'device_copy_bytes', 'mapped_copy_bytes', 'comparison_bytes',
            'texture_heap_bytes', 'texture_heap_free_bytes', 'texture_heap_draining_free_bytes', 'texture_heap_quarantine_bytes',
            'upload_pool_bytes', 'upload_pool_free_bytes', 'texture_resource_bytes', 'texture_staging_live_bytes',
            'submit_upload_live_bytes', 'submit_upload_idle_bytes', 'alias_scratch_active_bytes', 'alias_scratch_idle_bytes',
            'geometry_upload_bytes', 'texture_read_idle_bytes', 'texture_read_active_bytes', 'converted_source_retained_bytes',
            'converted_source_reserved_bytes', 'detile_plan_bytes', 'streamed_staging_reserved_bytes')
    }
    foreach ($source in $categories.Keys) {
        $series = @($Rows | Where-Object kind -eq $source)
        $foreground = @($series | Where-Object focus -eq 'foreground')
        foreach ($field in $categories[$source]) {
            Add-StallMemorySeries $memory $memoryTimeline $source $field $series $foreground $Capture
        }
    }
    $retired = @($Rows | Where-Object { $_.kind -eq 'storage_memory' -and $null -ne $_.physical_retired_bytes })
    $memory['storage_memory_peak_physical_retired_bytes'] = if ($retired.Count) { ($retired | Measure-Object physical_retired_bytes -Maximum).Maximum } else { $null }
    $foregroundSpans = @(Get-StallForegroundSpans $Samples)
    $route = Measure-StallRoute $foregroundSpans $Rows $Capture $presentation
    $streaming = Measure-StallStreaming $Rows
    $report = @{ schema = 3; runtime_sha256 = $RuntimeHash; logical_processors = [Environment]::ProcessorCount; capture = $Capture; presentation = $presentation; findings = $findings; phase_summary = $phaseSummary; focus_summary = $focusSummary; route_summary = $route; memory_summary = $memory; streaming_summary = $streaming; samples = @($Samples); log_rows = @($Rows); limitations = 'Route percentiles use raw intervals bracketed by foreground samples. Window percentiles describe individual windows. Category peaks can overlap. Elapsed minus thread CPU includes blocking and descheduling. Nested phases overlap. Sampling and phase accounting add some overhead.' }
    $report['native_configuration'] = $Rows | Where-Object kind -eq 'native_configuration' | Select-Object -Last 1
    $report['title_configuration'] = $Rows | Where-Object kind -eq 'title_configuration' | Select-Object -Last 1
    $report['asset_configuration'] = $Rows | Where-Object kind -eq 'asset_configuration' | Select-Object -Last 1
    $report['memory_timeline'] = $memoryTimeline
    $report['soft_configuration'] = $Rows | Where-Object kind -eq 'soft_configuration' | Select-Object -Last 1
    $report['geometry_configuration'] = $Rows | Where-Object kind -eq 'geometry_configuration' | Select-Object -Last 1
    $report['storage_summary'] = Measure-StallStorage $Rows $foregroundSpans
    $pipelines = [ordered]@{}
    $pipelineRows = @($Rows | Where-Object { $_.kind -eq 'pipeline_request' -or $_.kind -eq 'pipeline_build' })
    if ($Capture -and $Capture.start_utc -and $pipelineRows.Count) {
        $start = ([datetime]$Capture.start_utc).ToUniversalTime()
        $beforeRoute = @($pipelineRows | Where-Object { ([datetime]$_.utc).ToUniversalTime() -lt $start })
        $onRoute = @($pipelineRows | Where-Object { $_.focus -eq 'foreground' -and ([datetime]$_.utc).ToUniversalTime() -ge $start })
        foreach ($phase in @('before_route', 'foreground_route')) {
            $phaseRows = if ($phase -eq 'before_route') { $beforeRoute } else { $onRoute }
            $requests = @($phaseRows | Where-Object kind -eq 'pipeline_request')
            $builds = @($phaseRows | Where-Object kind -eq 'pipeline_build')
            $pipelines["${phase}_pipeline_requests"] = $requests.Count
            $pipelines["${phase}_pipeline_cold_requests"] = @($requests | Where-Object { -not $_.ready }).Count
            $pipelines["${phase}_pipeline_builds"] = $builds.Count
            $pipelines["${phase}_pipeline_failed_builds"] = @($builds | Where-Object { -not $_.ready }).Count
            $pipelines["${phase}_pipeline_mean_build_ms"] = if ($builds.Count) { ($builds | Measure-Object build_ms -Average).Average } else { $null }
            $pipelines["${phase}_pipeline_mean_queue_ms"] = if ($builds.Count) { ($builds | Measure-Object queue_ms -Average).Average } else { $null }
        }
    }
    $blobRows = @($Rows | Where-Object kind -eq 'pipeline_blob' | Sort-Object utc)
    if ($Capture -and $Capture.start_utc -and $blobRows.Count) {
        $start = ([datetime]$Capture.start_utc).ToUniversalTime()
        $beforeRoute = @($blobRows | Where-Object { ([datetime]$_.utc).ToUniversalTime() -lt $start })
        $onRoute = @()
        $previous = $null
        foreach ($row in $blobRows) {
            $end = ([datetime]$row.utc).ToUniversalTime().Ticks
            if ($null -ne $previous -and $previous -ge $start.Ticks -and @($foregroundSpans | Where-Object { $_.from -le $previous -and $_.end -ge $end }).Count) {
                $onRoute += $row
            }
            $previous = $end
        }
        foreach ($phase in @('before_route', 'foreground_route')) {
            $phaseRows = if ($phase -eq 'before_route') { $beforeRoute } else { $onRoute }
            $pipelines["${phase}_pipeline_blob_windows"] = @($phaseRows).Count
            foreach ($field in @('accepted', 'rejected', 'accepted_bytes')) {
                $pipelines["${phase}_pipeline_blobs_${field}"] = if ($phaseRows) { ($phaseRows | Measure-Object $field -Sum).Sum } else { $null }
            }
        }
    }
    $report['pipeline_summary'] = $pipelines
    [IO.File]::WriteAllText((Join-Path $Directory 'report.json'), ($report | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding($false)))
    $text = @('Ocean Drive stall benchmark', '', 'Interpret these as evidence and investigation targets, not automatic root-cause verdicts.', '') + $findings
    $text += @('', 'Phases (mean milliseconds per rendered frame; nested):')
    foreach ($phase in $phaseSummary) { $text += ('{0} ({4}): wall {1:N2}, CPU {2:N2}, longest operation {3:N2}' -f $phase.phase,$phase.mean_wall_ms,$phase.mean_cpu_ms,$phase.longest_ms,$phase.focus) }
    foreach ($focus in $focusSummary) {
        $text += ('{0}: {1} timing windows, mean window median {2:N2} ms, worst window p95 {3:N2} ms' -f $focus.focus,$focus.windows,$focus.mean_window_median_ms,$focus.worst_window_p95_ms)
        if ($null -ne $focus.rendered_fps) { $text += ('  Rendered FPS {0:N2}, longest {1:N2} ms, {2} intervals over 100 ms' -f $focus.rendered_fps,$focus.longest_ms,$focus.over_100_ms) }
    }
    if ($route) {
        $text += ('Foreground route: {0:N2} FPS, median {1:N2} ms, p95 {2:N2} ms, p99 {3:N2} ms, {4:P0} coverage' -f $route.rendered_fps,$route.median_ms,$route.p95_ms,$route.p99_ms,$route.coverage)
    }
    [IO.File]::WriteAllLines((Join-Path $Directory 'summary.txt'), [string[]]$text, (New-Object Text.UTF8Encoding($false)))
    $text | ForEach-Object { Write-Host $_ }
    Write-Host "Report: $(Join-Path $Directory 'report.json')"
}

function Compare-StallReports([string]$Left, [string]$Right, [string]$Directory, [bool]$MatchAssets = $false) {
    $before = Get-Content -LiteralPath $Left -Raw | ConvertFrom-Json
    $after = Get-Content -LiteralPath $Right -Raw | ConvertFrom-Json
    foreach ($report in @($before, $after)) {
        if ($report.schema -ne 3 -or -not $report.capture.workload -or -not $report.capture.cache_state -or
            -not $report.capture.complete -or -not $report.capture.settings_unchanged -or -not $report.capture.hardware -or
            $report.runtime_sha256 -notmatch '^[0-9a-f]{64}$' -or -not $report.route_summary -or
            $report.route_summary.coverage -lt 0.90 -or $report.presentation.framegen) {
            throw 'Each report needs a complete, tagged capture with frame generation off and at least 90% foreground timing coverage.'
        }
    }
    foreach ($field in @('workload', 'cache_state', 'settings_sha256', 'requested_seconds', 'hardware')) {
        if ($before.capture.$field -cne $after.capture.$field) { throw "Capture mismatch in $field." }
    }
    foreach ($field in @('framegen', 'dlss', 'fsr', 'scale')) {
        if ($before.presentation.$field -ne $after.presentation.$field) { throw "Presentation mismatch in $field." }
    }
    $configurationLimitations = @()
    if ($before.title_configuration.title_build -and $after.title_configuration.title_build) {
        foreach ($field in @('title_build', 'console_profile', 'output_width', 'output_height', 'scene_width', 'scene_height', 'mode')) {
            if ($before.title_configuration.$field -cne $after.title_configuration.$field) { throw "Title configuration mismatch in $field." }
        }
        if (-not $after.title_configuration.output_width -or -not $after.title_configuration.scene_width) {
            $configurationLimitations += 'The title selected its own dimensions. The prepared image did not provide absolute output and scene sizes.'
        }
    } else {
        $configurationLimitations += 'At least one capture lacks the title build, console profile or prepared resolution evidence.'
    }
    foreach ($field in @('textures', 'geometry')) {
        $leftIndex = $before.asset_configuration.$field
        $rightIndex = $after.asset_configuration.$field
        if (-not $leftIndex -or -not $rightIndex -or $leftIndex -eq 'unavailable' -or $rightIndex -eq 'unavailable') {
            if ($MatchAssets) { throw "Asset index identity is missing for $field." }
            $configurationLimitations += "At least one capture lacks a usable $field index fingerprint."
        } elseif ($leftIndex -cne $rightIndex) {
            if ($MatchAssets) { throw "Asset index mismatch for $field." }
            $configurationLimitations += "The $field index differs between captures."
        }
    }
    $leftPayloads = $before.asset_configuration.geometry_payloads
    $rightPayloads = $after.asset_configuration.geometry_payloads
    if (($leftPayloads -match '^[0-9a-f]{64}$' -or $rightPayloads -match '^[0-9a-f]{64}$') -and $leftPayloads -cne $rightPayloads) {
        if ($MatchAssets) { throw 'Packed geometry payload index mismatch or missing fingerprint.' }
        $configurationLimitations += 'The packed geometry payload index differs or is missing from one capture.'
    }
    $leftMixed = $before.asset_configuration.geometry_mixed
    $rightMixed = $after.asset_configuration.geometry_mixed
    if (($leftMixed -match '^[0-9a-f]{64}$' -or $rightMixed -match '^[0-9a-f]{64}$') -and $leftMixed -cne $rightMixed) {
        if ($MatchAssets) { throw 'Mixed geometry index mismatch or missing fingerprint.' }
        $configurationLimitations += 'The mixed geometry index differs or is missing from one capture.'
    }
    if ($before.capture.start_utc -ceq $after.capture.start_utc -and $before.capture.process_id -eq $after.capture.process_id) {
        throw 'Baseline and candidate refer to the same capture.'
    }
    $metrics = [ordered]@{}
    $unavailable = New-Object 'System.Collections.Generic.List[string]'
    $add = {
        param([string]$Name, $LeftValue, $RightValue)
        if ($null -eq $LeftValue -or $null -eq $RightValue) {
            $unavailable.Add($Name)
            return
        }
        $metrics[$Name] = [ordered]@{
            baseline = $LeftValue; candidate = $RightValue; delta = $RightValue - $LeftValue
            delta_percent = if ($LeftValue -ne 0 -and $Name -notlike '*_tail_minus_head_*') { 100 * ($RightValue - $LeftValue) / $LeftValue } else { $null }
        }
    }
    foreach ($group in @('route_summary', 'memory_summary', 'streaming_summary', 'storage_summary', 'pipeline_summary')) {
        $fields = @($before.$group.PSObject.Properties.Name) + @($after.$group.PSObject.Properties.Name)
        foreach ($field in @($fields | Sort-Object -Unique | Where-Object { $_ })) {
            & $add $field $before.$group.$field $after.$group.$field
        }
    }
    $matchedMemory = [ordered]@{}
    $memoryFields = @($before.memory_timeline.PSObject.Properties.Name) + @($after.memory_timeline.PSObject.Properties.Name)
    foreach ($field in @($memoryFields | Sort-Object -Unique | Where-Object { $_ })) {
        $leftSeries = $before.memory_timeline.$field
        $rightSeries = $after.memory_timeline.$field
        if (-not $leftSeries -or -not $rightSeries -or $leftSeries.window_seconds -ne $rightSeries.window_seconds) {
            $unavailable.Add("time_matched_${field}")
            continue
        }
        $windows = @(for ($index = 0; $index -lt 5; $index++) {
            $baselineValue = $leftSeries.medians[$index]
            $candidateValue = $rightSeries.medians[$index]
            [ordered]@{
                start_seconds = $index * $leftSeries.window_seconds
                end_seconds = ($index + 1) * $leftSeries.window_seconds
                baseline_samples = $leftSeries.samples[$index]
                candidate_samples = $rightSeries.samples[$index]
                baseline = $baselineValue
                candidate = $candidateValue
                delta = if ($null -ne $baselineValue -and $null -ne $candidateValue) { $candidateValue - $baselineValue } else { $null }
            }
        })
        $matchedMemory[$field] = $windows
    }
    $leftPhases = @{}; $rightPhases = @{}
    foreach ($phase in @($before.phase_summary | Where-Object focus -eq 'foreground')) { $leftPhases[$phase.phase] = $phase }
    foreach ($phase in @($after.phase_summary | Where-Object focus -eq 'foreground')) { $rightPhases[$phase.phase] = $phase }
    foreach ($phase in (@($leftPhases.Keys) + @($rightPhases.Keys) | Sort-Object -Unique)) {
        foreach ($field in @('mean_wall_ms', 'mean_cpu_ms', 'longest_ms')) {
            & $add "foreground_${phase}_${field}" $leftPhases[$phase].$field $rightPhases[$phase].$field
        }
    }
    $comparison = @{
        schema = 1; workload = $after.capture.workload; cache_state = $after.capture.cache_state
        baseline_sha256 = $before.runtime_sha256; candidate_sha256 = $after.runtime_sha256
        baseline_native_configuration = $before.native_configuration; candidate_native_configuration = $after.native_configuration
        baseline_soft_configuration = $before.soft_configuration; candidate_soft_configuration = $after.soft_configuration
        baseline_geometry_configuration = $before.geometry_configuration; candidate_geometry_configuration = $after.geometry_configuration
        baseline_title_configuration = $before.title_configuration; candidate_title_configuration = $after.title_configuration
        baseline_asset_configuration = $before.asset_configuration; candidate_asset_configuration = $after.asset_configuration
        configuration_limitations = $configurationLimitations
        metrics = $metrics; time_matched_memory = $matchedMemory; unavailable_metrics = $unavailable.ToArray()
    }
    New-Item -ItemType Directory -Force -Path $Directory | Out-Null
    $path = Join-Path $Directory 'comparison.json'
    $stream = [IO.File]::Open($path, [IO.FileMode]::CreateNew)
    $writer = New-Object IO.StreamWriter($stream, (New-Object Text.UTF8Encoding($false)))
    try { $writer.WriteLine(($comparison | ConvertTo-Json -Depth 8)) } finally { $writer.Dispose() }
    Write-Host ('Rendered FPS {0:N2} to {1:N2}, p95 {2:N2} to {3:N2} ms, p99 {4:N2} to {5:N2} ms' -f $metrics.rendered_fps.baseline,$metrics.rendered_fps.candidate,$metrics.p95_ms.baseline,$metrics.p95_ms.candidate,$metrics.p99_ms.baseline,$metrics.p99_ms.candidate)
    if ($unavailable.Count) { Write-Host "$($unavailable.Count) measurements lack comparable samples. See unavailable_metrics in the comparison." }
    Write-Host "Comparison: $path"
}

function Initialize-StallNative {
    if ('OceanStallNative' -as [type]) { return }
    Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class OceanStallNative {
 [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
 [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h,out uint p);
 [DllImport("kernel32.dll")] static extern bool GetSystemTimes(out long idle,out long kernel,out long user);
 public static uint Foreground() {uint p; GetWindowThreadProcessId(GetForegroundWindow(),out p); return p;}
 public static long[] Times() {long i,k,u; GetSystemTimes(out i,out k,out u); return new long[]{i,k,u};}
}
'@
}

function Get-StallThreads($Game) {
    $snapshot = @{}
    $Game.Refresh()
    foreach ($thread in $Game.Threads) {
        try { $snapshot[$thread.Id] = @{ cpu_ms = $thread.TotalProcessorTime.TotalMilliseconds; state = "$($thread.ThreadState)" } } catch { }
    }
    return $snapshot
}

if ($MyInvocation.InvocationName -eq '.') { return }
if ($Baseline -or $Candidate) {
    if (-not $Baseline -or -not $Candidate) { throw 'Pass both Baseline and Candidate reports.' }
    if (-not $OutputDirectory) { $OutputDirectory = Join-Path $env:LOCALAPPDATA ('OceanDrive\benchmarks\compare-' + [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss-fff')) }
    Compare-StallReports $Baseline $Candidate $OutputDirectory $RequireAssetMatch.IsPresent
    return
}
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $env:LOCALAPPDATA ('OceanDrive\benchmarks\stall-' + [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss-fff')) }
if ($AnalyzeLog) {
    $savedSamples = @(); $savedHash = ''; $metadata = $null
    $from = [datetime]::MinValue; $through = [datetime]::MaxValue
    if ($RecoverCapture) {
        $metadata = Get-Content -LiteralPath (Join-Path $RecoverCapture 'capture.json') -Raw | ConvertFrom-Json
        $savedSamples = @(Get-Content -LiteralPath (Join-Path $RecoverCapture 'samples.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        $savedHash = $metadata.runtime_sha256; $from = [datetime]::Parse($metadata.start_utc).ToUniversalTime()
        if ($metadata.end_utc) { $through = [datetime]::Parse($metadata.end_utc).ToUniversalTime() }
        elseif ($savedSamples.Count) { $through = [datetime]::Parse($savedSamples[-1].utc).ToUniversalTime() }
    }
    Write-StallReport $savedSamples @(Read-StallLog $AnalyzeLog $from $through) $OutputDirectory $savedHash $metadata
    return
}
if ($RecoverCapture) { throw 'RecoverCapture requires AnalyzeLog.' }
if ($NativeAssets -and -not $LauncherPath) { throw 'NativeAssets requires LauncherPath.' }
if (($Workload -or $CacheState -or $SettingsPath) -and -not ($Workload -and $CacheState)) {
    throw 'A matched capture needs Workload and CacheState.'
}
if ($Workload -and -not ($CapturedLog -or $TargetProcessId)) {
    throw 'Pass TargetProcessId or the exact CapturedLog for a matched capture.'
}
$settingsHash = $null
$hardware = $null
if ($Workload) {
    if (-not $SettingsPath) { $SettingsPath = Join-Path $env:LOCALAPPDATA 'OceanDrive\launcher.ini' }
    $settingsHash = Get-StallFileHash $SettingsPath
    $cpuNames = @(Get-CimInstance Win32_Processor | ForEach-Object { $_.Name } | Sort-Object)
    $gpus = @(Get-CimInstance Win32_VideoController | ForEach-Object { "$($_.Name) $($_.DriverVersion)" } | Sort-Object)
    $hardware = "$([Environment]::OSVersion.Version) / $([Environment]::ProcessorCount) / $($cpuNames -join ', ') / $($gpus -join ', ')"
}
Initialize-StallNative
$began = [datetime]::UtcNow
if ($TargetProcessId -and $LauncherPath) { throw 'Choose either an existing target or a launcher.' }
$existing = @()
if ($LauncherPath) {
    $existing = @(Get-CimInstance Win32_Process -Filter "Name='victory.exe'" | Where-Object { $_.CommandLine -match '\srun\s' -and $_.ExecutablePath -eq (Join-Path (Split-Path $LauncherPath -Parent) 'victory.exe') })
    if ($existing.Count -gt 1) { throw 'More than one matching game is running.' }
    if ($NativeAssets -and $existing.Count) { throw 'The candidate is already running. Capture it by process ID to use its current settings.' }
    if (-not $existing.Count) {
        $launchArgs = @('--stall-benchmark', '--play')
        if ($NativeAssets) {
            $root = (Resolve-Path -LiteralPath $NativeAssets).ProviderPath.TrimEnd('\', '/')
            $launchArgs += @('--native-assets', ('"' + $root + '"'))
        }
        Start-Process -FilePath $LauncherPath -ArgumentList $launchArgs | Out-Null
    }
}
Write-Host 'Waiting for the game process. Attach in the target scene for a matched gameplay capture.'
$game = $null
if ($existing.Count) { $game = Get-Process -Id $existing[0].ProcessId }
if ($TargetProcessId) { $game = Get-Process -Id $TargetProcessId -ErrorAction Stop }
while (-not $game -and ([datetime]::UtcNow - $began).TotalSeconds -lt $WaitSeconds) {
    $found = @(Get-CimInstance Win32_Process -Filter "Name='victory.exe'" | Where-Object { $_.CommandLine -match '\srun\s' -and (-not $LauncherPath -or $_.ExecutablePath -eq (Join-Path (Split-Path $LauncherPath -Parent) 'victory.exe')) })
    if ($found.Count -gt 1) { throw 'More than one matching game is running.' }
    if ($found.Count) { $game = Get-Process -Id $found[0].ProcessId; break }
    Start-Sleep -Seconds 1
}
if (-not $game) { throw 'No game process started before the capture timeout.' }
if ($Workload -and -not $CapturedLog) {
    # The launcher opens the per-run log immediately before starting victory.
    # Do not use a most-recently-modified log for a matched capture.
    $started = $game.StartTime.ToUniversalTime()
    $nearStart = @(Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'OceanDrive\logs') -Filter 'ocean-drive-*.log' |
        Where-Object { $_.CreationTimeUtc -ge $started.AddSeconds(-3) -and $_.CreationTimeUtc -le $started })
    if ($nearStart.Count -ne 1) { throw 'Could not identify a unique log at process start. Pass CapturedLog explicitly.' }
    $CapturedLog = $nearStart[0].FullName
}
$runtimeHash = Get-StallFileHash $game.Path
$captureStart = [datetime]::UtcNow
$lastTime = $captureStart; $lastCpu = $game.TotalProcessorTime.TotalMilliseconds
$lastSystem = [OceanStallNative]::Times(); $lastThreads = Get-StallThreads $game
$samples = @(); $smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$capture = [ordered]@{
    schema = 2; runtime_sha256 = $runtimeHash; process_id = $game.Id
    start_utc = $captureStart.ToString('o'); requested_seconds = $Seconds
    workload = $Workload; cache_state = $CacheState; settings_sha256 = $settingsHash; hardware = $hardware
    complete = $false; settings_unchanged = $false
}
$captureFile = Join-Path $OutputDirectory 'capture.json'
$sampleFile = Join-Path $OutputDirectory 'samples.jsonl'
$sampleStream = [IO.File]::Open($sampleFile, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
$sampleWriter = New-Object IO.StreamWriter($sampleStream, (New-Object Text.UTF8Encoding($false)))
$sampleWriter.AutoFlush = $true
[IO.File]::WriteAllText($captureFile, ($capture | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
Write-Host "Capturing for $Seconds seconds. Keep the game foreground and reproduce the slow scene."
Write-Host "Saving each sample immediately: $sampleFile"
try {
while (([datetime]::UtcNow - $captureStart).TotalSeconds -lt $Seconds) {
    Start-Sleep -Seconds 1
    $game.Refresh(); if ($game.HasExited) { break }
    $now = [datetime]::UtcNow; $elapsed = ($now - $lastTime).TotalSeconds
    $cpu = $game.TotalProcessorTime.TotalMilliseconds; $system = [OceanStallNative]::Times()
    $total = ($system[1] - $lastSystem[1]) + ($system[2] - $lastSystem[2])
    $threads = Get-StallThreads $game
    $top = @(foreach ($entry in $threads.GetEnumerator()) { if ($lastThreads.ContainsKey($entry.Key)) { [pscustomobject]@{ id = $entry.Key; one_core_percent = [math]::Round(($entry.Value.cpu_ms - $lastThreads[$entry.Key].cpu_ms) / $elapsed / 10, 2); state = $entry.Value.state } } }) | Sort-Object one_core_percent -Descending | Select-Object -First 12
    $row = [ordered]@{ utc = $now.ToString('o'); interval_seconds = $elapsed; foreground = ([OceanStallNative]::Foreground() -eq $game.Id); process_cpu_percent = ($cpu - $lastCpu) / $elapsed / 10 / [Environment]::ProcessorCount; system_cpu_percent = if ($total -gt 0) { 100 * (1 - ($system[0] - $lastSystem[0]) / $total) } else { $null }; working_mib = $game.WorkingSet64 / 1MB; private_mib = $game.PrivateMemorySize64 / 1MB; top_threads = @($top); available_ram_mib = $null; pages_input_per_sec = $null; page_reads_per_sec = $null; cpu_utility_percent = $null; gpu = $null }
    try {
        $counters = (Get-Counter '\Memory\Available MBytes','\Memory\Pages Input/sec','\Memory\Page Reads/sec','\Processor Information(_Total)\% Processor Utility').CounterSamples
        foreach ($counter in $counters) {
            switch -Wildcard ($counter.Path) {
                '*available mbytes' { $row.available_ram_mib = $counter.CookedValue }
                '*pages input/sec' { $row.pages_input_per_sec = $counter.CookedValue }
                '*page reads/sec' { $row.page_reads_per_sec = $counter.CookedValue }
                '*processor utility' { $row.cpu_utility_percent = $counter.CookedValue }
            }
        }
    } catch { $row.counter_error = $_.Exception.Message }
    if ($smi) {
        $gpuLine = @(& $smi.Source --query-gpu=utilization.gpu,memory.used,memory.total,clocks.gr,power.draw --format=csv,noheader,nounits 2>$null)
        if ($LASTEXITCODE -eq 0 -and $gpuLine.Count -eq 1) {
            $values = $gpuLine[0] -split ',\s*'
            try { $row.gpu = @{ busy_percent = [double]::Parse($values[0], [Globalization.CultureInfo]::InvariantCulture); used_mib = [double]::Parse($values[1], [Globalization.CultureInfo]::InvariantCulture); total_mib = [double]::Parse($values[2], [Globalization.CultureInfo]::InvariantCulture); graphics_mhz = $values[3]; watts = $values[4] } } catch { $row.gpu_error = 'GPU returned unsupported counter values.' }
        }
    }
    $row.collection_ms = ([datetime]::UtcNow - $now).TotalMilliseconds
    $samples += [pscustomobject]$row
    $sampleWriter.WriteLine(($row | ConvertTo-Json -Depth 8 -Compress))
    $lastTime = $now; $lastCpu = $cpu; $lastSystem = $system; $lastThreads = $threads
    if ($samples.Count % 15 -eq 0) { Write-Host "Captured $($samples.Count) samples." }
}
    $capture['complete'] = $samples.Count -gt 0 -and ([datetime]::UtcNow - $captureStart).TotalSeconds -ge $Seconds
} finally {
    $sampleWriter.Dispose()
    $capture['end_utc'] = [datetime]::UtcNow.ToString('o')
    $capture['samples'] = $samples.Count
    if ($settingsHash) {
        try { $capture['settings_unchanged'] = $settingsHash -ceq (Get-StallFileHash $SettingsPath) } catch { }
    }
    [IO.File]::WriteAllText($captureFile, ($capture | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
}
$log = if ($CapturedLog) { Get-Item -LiteralPath $CapturedLog } else { Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'OceanDrive\logs') -Filter 'ocean-drive-*.log' | Where-Object { $_.LastWriteTimeUtc -ge $began } | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1 }
if (-not $log) { throw 'No game log was written for this capture.' }
$rows = @(Read-StallLog $log.FullName $captureStart ([datetime]::Parse($capture.end_utc).ToUniversalTime()))
Write-StallReport $samples $rows $OutputDirectory $runtimeHash $capture
Write-Host 'Capture finished. The game is left running.'
