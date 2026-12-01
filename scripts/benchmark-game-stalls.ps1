param(
    [string]$LauncherPath,
    [ValidateRange(5, 600)][int]$Seconds = 300,
    [ValidateRange(5, 1800)][int]$WaitSeconds = 600,
    [string]$AnalyzeLog,
    [string]$RecoverCapture,
    [int]$TargetProcessId,
    [string]$CapturedLog,
    [string]$OutputDirectory
)
$ErrorActionPreference = 'Stop'

function Get-StallFileHash([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    $hash = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-', '').ToLowerInvariant() }
    finally { $hash.Dispose(); $stream.Dispose() }
}

function Read-StallLog([string]$Path, [datetime]$From = [datetime]::MinValue) {
    $rows = @()
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    $reader = New-Object IO.StreamReader($stream)
    try {
    while ($null -ne ($raw = $reader.ReadLine())) {
        $line = [regex]::Replace($raw, '\x1b\[[0-9;]*[A-Za-z]', '')
        if ($line -notmatch '^(\d{4}-\d\d-\d\dT[^ ]+)') { continue }
        $utc = [datetime]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()
        if ($utc -lt $From) { continue }
        $row = @{ utc = $utc.ToString('o') }
        if ($line -match 'frame times: (\d+) frames, median ([\d.]+) ms, p95 ([\d.]+)') {
            $row.kind = 'frames'; $row.frames = [int]$Matches[1]; $row.median_ms = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture); $row.p95_ms = [double]::Parse($Matches[3], [Globalization.CultureInfo]::InvariantCulture)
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
        } elseif ($line -match 'texture blocks: (\d+) of (\d+) MB .*?, (\d+) MB held by textures, (\d+) MB free in them and (\d+) MB resting before reuse; (\d+) blocks empty') {
            $row.kind = 'texture_pool'
            foreach ($pair in @(@('blocks', 1), @('block_mib', 2), @('held_mib', 3), @('free_mib', 4), @('resting_mib', 5), @('empty_blocks', 6))) { $row[$pair[0]] = [long]$Matches[$pair[1]] }
        } else { continue }
        $rows += [pscustomobject]$row
    }
    } finally { $reader.Dispose() }
    return $rows
}

function Write-StallReport($Samples, $Rows, [string]$Directory, [string]$RuntimeHash) {
    New-Item -ItemType Directory -Force -Path $Directory | Out-Null
    $findings = @()
    foreach ($row in $Rows) {
        $time = [datetime]::Parse($row.utc)
        $nearest = $Samples | Where-Object { $delta = ($time - [datetime]::Parse($_.utc)).TotalSeconds; $delta -ge 0 -and $delta -le 3 } | Select-Object -Last 1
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
    $focusRows = @(foreach ($frame in @($Rows | Where-Object kind -eq 'frames')) {
        $frameTime = [datetime]::Parse($frame.utc)
        $nearest = $Samples | Where-Object { $delta = ($frameTime - [datetime]::Parse($_.utc)).TotalSeconds; $delta -ge 0 -and $delta -le 3 } | Select-Object -Last 1
        [pscustomobject]@{ focus = if ($null -eq $nearest) { 'unknown' } elseif ($nearest.foreground) { 'foreground' } else { 'background' }; median_ms = $frame.median_ms }
    })
    $focusSummary = @($focusRows | Group-Object focus | ForEach-Object { [pscustomobject]@{ focus = $_.Name; windows = $_.Count; mean_window_median_ms = ($_.Group | Measure-Object median_ms -Average).Average; worst_window_median_ms = ($_.Group | Measure-Object median_ms -Maximum).Maximum } })
    $report = @{ schema = 1; runtime_sha256 = $RuntimeHash; logical_processors = [Environment]::ProcessorCount; findings = $findings; phase_summary = $phaseSummary; focus_summary = $focusSummary; samples = @($Samples); log_rows = @($Rows); limitations = 'Elapsed minus thread CPU includes blocking and descheduling; it does not identify a function stack. Nested phases must not be added together. Sampling and phase accounting add some overhead.' }
    [IO.File]::WriteAllText((Join-Path $Directory 'report.json'), ($report | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding($false)))
    $text = @('Ocean Drive stall benchmark', '', 'Interpret these as evidence and investigation targets, not automatic root-cause verdicts.', '') + $findings
    $text += @('', 'Phases (mean milliseconds per rendered frame; nested):')
    foreach ($phase in $phaseSummary) { $text += ('{0} ({4}): wall {1:N2}, CPU {2:N2}, longest operation {3:N2}' -f $phase.phase,$phase.mean_wall_ms,$phase.mean_cpu_ms,$phase.longest_ms,$phase.focus) }
    foreach ($focus in $focusSummary) { $text += ('{0}: {1} timing windows, mean window median {2:N2} ms, worst {3:N2} ms' -f $focus.focus,$focus.windows,$focus.mean_window_median_ms,$focus.worst_window_median_ms) }
    [IO.File]::WriteAllLines((Join-Path $Directory 'summary.txt'), [string[]]$text, (New-Object Text.UTF8Encoding($false)))
    $text | ForEach-Object { Write-Host $_ }
    Write-Host "Report: $(Join-Path $Directory 'report.json')"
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
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $env:LOCALAPPDATA ('OceanDrive\benchmarks\stall-' + [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss-fff')) }
if ($AnalyzeLog) {
    $savedSamples = @(); $savedHash = ''; $from = [datetime]::MinValue
    if ($RecoverCapture) {
        $metadata = Get-Content -LiteralPath (Join-Path $RecoverCapture 'capture.json') -Raw | ConvertFrom-Json
        $savedSamples = @(Get-Content -LiteralPath (Join-Path $RecoverCapture 'samples.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        $savedHash = $metadata.runtime_sha256; $from = [datetime]::Parse($metadata.start_utc).ToUniversalTime()
    }
    Write-StallReport $savedSamples @(Read-StallLog $AnalyzeLog $from) $OutputDirectory $savedHash
    return
}
if ($RecoverCapture) { throw 'RecoverCapture requires AnalyzeLog.' }
Initialize-StallNative
$began = [datetime]::UtcNow
if ($TargetProcessId -and $LauncherPath) { throw 'Choose either an existing target or a launcher.' }
$existing = @()
if ($LauncherPath) {
    $existing = @(Get-CimInstance Win32_Process -Filter "Name='victory.exe'" | Where-Object { $_.CommandLine -match '\srun\s' -and $_.ExecutablePath -eq (Join-Path (Split-Path $LauncherPath -Parent) 'victory.exe') })
    if ($existing.Count -gt 1) { throw 'More than one matching game is running.' }
    if (-not $existing.Count) { Start-Process -FilePath $LauncherPath -ArgumentList '--stall-benchmark','--play' | Out-Null }
}
Write-Host 'Waiting for gameplay to start; shader preparation is excluded.'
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
$runtimeHash = Get-StallFileHash $game.Path
$captureStart = [datetime]::UtcNow
$lastTime = $captureStart; $lastCpu = $game.TotalProcessorTime.TotalMilliseconds
$lastSystem = [OceanStallNative]::Times(); $lastThreads = Get-StallThreads $game
$samples = @(); $smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$capture = [ordered]@{ schema = 1; runtime_sha256 = $runtimeHash; process_id = $game.Id; start_utc = $captureStart.ToString('o'); requested_seconds = $Seconds }
$captureFile = Join-Path $OutputDirectory 'capture.json'
[IO.File]::WriteAllText($captureFile, ($capture | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
$sampleFile = Join-Path $OutputDirectory 'samples.jsonl'
$sampleStream = [IO.File]::Open($sampleFile, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
$sampleWriter = New-Object IO.StreamWriter($sampleStream, (New-Object Text.UTF8Encoding($false)))
$sampleWriter.AutoFlush = $true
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
} finally {
    $sampleWriter.Dispose()
    $capture.end_utc = [datetime]::UtcNow.ToString('o')
    $capture.samples = $samples.Count
    [IO.File]::WriteAllText($captureFile, ($capture | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
}
$log = if ($CapturedLog) { Get-Item -LiteralPath $CapturedLog } else { Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'OceanDrive\logs') -Filter 'ocean-drive-*.log' | Where-Object { $_.LastWriteTimeUtc -ge $began } | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1 }
if (-not $log) { throw 'No game log was written for this capture.' }
$rows = @(Read-StallLog $log.FullName $captureStart)
Write-StallReport $samples $rows $OutputDirectory $runtimeHash
Write-Host 'Capture finished. The game is left running.'
