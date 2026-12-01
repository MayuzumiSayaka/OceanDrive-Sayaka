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
