# Offline submission benchmark

Run from PowerShell; the game and its files are not needed:

```powershell
& .\scripts\benchmark-submission.ps1
```

The script builds the current optimized CPU test executable, runs the resource
refresh, texture lifetime, write journal and asynchronous queue correctness
groups, then exercises the production journal, shadow refresh and worker
scheduler with 2,048 resources. Separate processes compare individual and
batched journal lookups, so cached environment settings cannot contaminate
the comparison. Every output byte is checked against an independent history
of fixture writes. Four warm-up frames precede 32 timed frames for unchanged,
sparse-write and heavier-write workloads; reports contain median and p95
preparation time, not estimated FPS.

Existing correctness cases cover overlapping aliases, writes through alternate
views, remaps, source holes, refused queries, private allocations, partial-page
writes, resources held until completion and concurrent journal/completion work.
An empty test selection or missing benchmark workload fails the run. Test
assertions and byte comparisons are outside the game executable.

Reports default to `%LOCALAPPDATA%\OceanDrive\benchmarks\submission-latest.json`.
They include the commit, a hash of the suite and core source, processor count,
build profile, correctness summaries and six timing records. Save a baseline
with `-OutputPath`, then compare another run with `-Baseline`. Median regressions
over 15% fail the script; `-MaxRegressionPercent` changes that threshold. Use
the same machine, worker settings and background load for timing comparisons.
Normal scheduling noise can exceed that threshold, so investigate a reported
regression before treating it as a code regression.

`-QueryExperiment` additionally compares serial and parallel native write-watch
queries on a 174 MiB allocation, verifying returned dirty-part masks and query
coverage. This experiment is test-only: sparse-write queries regressed on the
development machine and the runtime keeps its existing serial query path.

This is a CPU resource-preparation suite, not a complete graphics replay. It
does not reproduce the title's full command stream, driver stalls, GPU queue
timing, image correctness, VRAM pressure, frame generation or gameplay FPS.
Those require graphics workloads and occasional game validation.

The suite also compares incremental versus once-per-list read-range unions at
256, 1,024 and 4,096 disjoint buffers. The incremental path repeatedly sorts the
growing union; the runtime now batches this work at the same list boundary.
An independent byte-coverage test preserves overlapping ranges and dependencies
at every boundary. On the development machine the 4,096-range synthetic case
took 67.5 ms incrementally versus 0.060 ms batched; this is not a measured game
FPS gain. The growth records are saved separately from the preparation baseline
metrics and are not currently included in the baseline regression gate.

## Live stall capture

`benchmark-game-stalls.ps1 -LauncherPath <OceanDrive.exe>` launches with the
saved settings and the opt-in `--stall-benchmark` mode, then captures five minutes
after the actual `run` process starts. Shader preparation processes are not
sampled. Keep the game foreground and reproduce the slow scene. The game stays
open after capture. Benchmark launches disable frame generation for that run
and record the effective upscaling state and scale in the runtime log.
Saved settings, input and scheduling priorities are unchanged. The report
computes rendered FPS from summed present intervals when the runtime confirms
frame generation is off. Tail fields describe individual windows, including
the worst window p95 and p99, plus counts above 50 and 100 ms. Recovery uses
the original capture bounds even if the game kept logging afterward.
Reports include process working-set and private-memory peaks, game-side DXGI
local/nonlocal samples, and physical-section and storage-staging counters.
Shared allocations can appear in more than one category, so compare them
individually. These additions await the final validation batch.

The optimized runtime retains all four recent memory changes. Ordinary play
leaves internal stall accounting disabled. Benchmark mode records elapsed and
thread CPU time for submission, presentation setup/recording/API calls,
frame-meter/logging work, translated-list waits and queue signals. Additional
phases identify shared-read cut planning, card cut planning, the
complete host-submit call and post-submit bookkeeping. Parent and
child phases overlap: do not add their totals. Thread CPU accounting is coarse
for very short operations; interval totals are more useful. Elapsed minus CPU
time includes both blocking and descheduling, rather than proving a lock wait.
Additional copy-path scopes distinguish title copies/moves, mapping acquisition
and queued upload fills. Upload-cache and texture-pool log rows record retained
storage and fragmentation alongside the per-second memory samples.

The memory sweep publishes GPU pressure at 90% of the Windows-reported budget,
with recovery below 85%. Under pressure it releases idle submission and snapshot
storage and empty texture blocks, retaining one spare staging/PC block. New
texture allocations prefer fuller blocks so emptier ones can drain; explicit
`VICTORY_POOL_PACK=0/1` still overrides that allocation policy. Active textures,
upload completion ownership and texture quarantine intervals are retained.
Idle-texture eviction counts physical usage under that pressure instead of
subtracting holes that cannot be returned while a block still has live pieces.
The captured-budget regression uses 13,186 MiB resident, 955 MiB in holes and a
13,807 MiB budget: the former credit selected ten-minute retention, while the
physical accounting selects the existing five-second idle policy. This tests
the policy decision, not the amount of VRAM that will actually become free.

The external sampler records actual intervals, foreground PID comparisons,
system and process CPU, the twelve busiest thread IDs, RAM and paging counters,
and NVIDIA utilization, VRAM, clock and power readings when available. Collection
latency is recorded; Windows counters and NVIDIA queries can make samples more
than one second apart. It does not install a profiler or require elevation.

Timestamped data, focus-separated frame/phase summaries and investigation hints
are saved under `%LOCALAPPDATA%\OceanDrive\benchmarks\stall-<UTC timestamp>\`.
Each sample is flushed immediately to `samples.jsonl`, with capture metadata in
`capture.json`, before final report generation. Live logs are opened with read,
write and delete sharing, so an open launcher log writer does not block analysis.
`report.json` includes existing resource-preparation and list-translation timing
lines for correlation. `summary.txt` highlights large wall/CPU gaps, expensive
meter work, single-core saturation and memory pressure without treating those
signals as automatic root-cause verdicts. Background phase timing is excluded
from automatic stall findings. Unknown-focus logs remain labeled unknown.

`-AnalyzeLog <log>` analyzes an existing run without starting the game; old logs
cannot recover missing internal phases or historical foreground state.
Add `-RecoverCapture <capture directory>` to rebuild a report from saved samples
after a final report failure, without collecting another gameplay run.
`-TargetProcessId` and `-CapturedLog` allow sampler validation against an existing
process. They are not needed for normal game capture. This is a live diagnostic
workload, not deterministic replay or a substitute for function-stack profiling.

The capture uses .NET SHA-256 rather than depending on the `Get-FileHash`
command. Re-running the launcher capture attaches to a matching game that is
already running instead of starting another copy.

### Matched gameplay comparison

Start each build in stall benchmark mode and enter the same scene before
attaching. Use the same route, actual game settings, planned duration and
cache state. Tag a capture with the workload name and cache state:

For the native performance candidate, launch `OceanDrive.exe --play
--stall-benchmark --native-performance --texture-package <folder>
--geometry-package <folder>`. Use completed, local conversion directories.
These flags apply to that launch and leave saved graphics settings alone.
The executable must match the supported Series build. The launcher disables
DLSS and FSR frame generation for benchmark runs. Leave external frame
generation off for both captures.

```powershell
& .\scripts\benchmark-game-stalls.ps1 -TargetProcessId $gameProcessId -CapturedLog $gameLog -Seconds 120 -Workload 'driving-route-1' -CacheState warm -SettingsPath "$env:LOCALAPPDATA\OceanDrive\launcher.ini"
```

The report retains the runtime SHA-256, settings hash, OS/processor/graphics
driver identity, and effective presentation mode. The workload and cache
state are operator labels. Frame intervals bracketed by foreground samples
produce route-wide median, p95 and p99, rendered FPS and hitch counts per
minute. Older runtime logs without raw intervals still produce window
summaries. With frame generation enabled, the report leaves route FPS unset.

```powershell
& .\scripts\benchmark-game-stalls.ps1 -Baseline $baselineReport -Candidate $candidateReport
```

Comparison requires matching workload, cache state, settings hash, capture
duration, machine identity and effective upscaling. Each capture must finish
with at least 90% timing coverage on one foreground presentation stream.
The comparison reports each RAM and DXGI memory category and foreground CPU
phase separately. It lists measurements missing from either capture and rejects
comparing the same capture against itself. Texture
and mesh readiness means carry their matched-event counts. These are
streaming milestones, and do not establish when the related pixels first
appeared on screen. The implementation awaits the final validation batch.
Benchmark launches also log first requests and compiler timings. Reports
separate work before the route from work during foreground gameplay. A cold
request means the pipeline was pending at first use. It can still finish in
time for that draw.
The mesh timing probe records its first matched draw for a host buffer. A
draw before the relevant storage write or while the readiness lock is busy
can retry on the next frame.

### Materialization and mapping attribution

The opt-in live capture keeps `mapping_wait` as the combined legacy phase and
also reports `materialize_source`, `materialize_destination`, `mapping_acquire`,
`alias_resolve`, `read_drain` and `copy_bytes`. Mapping writers report
`remap_acquire` and `remap_hold`; the latter includes their lifetime, not merely
the call that obtains the writer. These are nested scopes, so their times must
not be added to parent phases or to concurrent threads as a frame total.

Copies whose source and destination both have retained port-owned private
reservations bypass unrelated global remapping. Ownership, rather than a
per-copy memory query, establishes their fixed backing. Native title allocations
and section/soft mappings still acquire the mapping lease. The offline regression
holds a mapping writer on another thread and requires the owned copy to finish
with all bytes correct before that writer is released.

### Command playback attribution

The launcher option `--translate-timing` enables per-opcode counts, aggregate
worker wall time and the longest command in each frame-log interval. It is
off by default. Timers accumulate in worker-local chunk storage before merging;
they do not write one log line or shared counter for every command. The
`translate` phase in `--stall-benchmark` separately records chunk wall and CPU
time. These worker totals overlap across threads and with submission phases;
they are not serial frame durations. Per-command timing adds overhead, so use
it to locate work, then compare FPS with it disabled.
