# Architecture

```
 user's files (outside repo)             VIctory
 ───────────────────────────             ─────────────────────────────────────────
 game assets ──────────────────────────► victory-pipeline + victory-game
                                         (victory-formats, victory-shader)
                                                    │
                                                    ▼
                                         cache_dir: converted data
                                                    │
 game executable ─► victory-loader ────► title code (native x86-64)
                    prepare, map, bind      │ imports
                                            ▼
                                         victory-hle ── host Windows (shared APIs)
                                            │ D3D12.X
                                            ▼
                                         victory-gpu ─► host D3D12
                                            │ shaders at pipeline creation
                                            ▼
                                         victory-shader ◄─► cache_dir
```

Shaders are translated when the title creates a pipeline, from the bytes it
passes, wherever it loaded them from (executable, archive, memory).
Converting them ahead of time from files is only a warm-up.

## Direct Windows rendering milestone

Compile recurring Xbox graphics command preparation into reusable Windows
D3D12 work. Preserve resource ordering and validate descriptor contents
against the existing renderer before using the new path in a release.

Use a scripted outdoor drive from a fixed checkpoint, with frame generation
disabled and identical graphics and cache settings. Compare submission time,
median and p95 frame time, and local and shared GPU memory against the current
Ocean Drive package. The target is a driving p95 at or below 33.3 ms with
correct vehicle and character rendering. Keep a smaller graphics replay for
diagnosing the first draw that differs, and package the validated path for
normal launches.

A diagnostics build can measure the same present-to-present range in both
runs with `VICTORY_BENCH_FRAMES=first..last`. Use the same numbers in
`VICTORY_CAPTURE_FRAMES` to check the scene at both ends. The matched
benchmark line reports median, p95, draw and submission counts, and the CPU
preparation work accounted for between those presents. Check both captures
and require `complete=true` before comparing the numbers.
For a stationary scene, `VICTORY_AB=5,VICTORY_NATIVE_SEND_SCATTER`
alternates the upload path in one run. Compare only phases with matching
capture content and similar draw counts.

### Findings from other ports

[SpartanPort](https://github.com/FelipePrado0/SpartanPort) runs the PS4
remaster's x86-64 code in a custom runtime, translates graphics through the
shadPS4 Vulkan backend, and loads saved shaders in the background.
[AnyPS5](https://github.com/boykopovar/AnyPS5/blob/main/docs/dev/ARCHITECTURE.md)
can relink a PS5 image into a Windows executable, with separate system
libraries and a Vulkan graphics backend. Ocean Drive already runs the Xbox
title's x86-64 code directly and can prepare D3D12 pipelines ahead of time.
Compare warm-cache runs to isolate the cost of its recurring graphics work.

[Vilocity](https://github.com/voidopcode/vilocity) documents late writes to
shared texture pages and stale textures left in reused descriptor slots.
Check the vehicle and character frames for both mechanisms. Compare
`VICTORY_RECHECK_ALIASED_TEXTURES=0` and `1` while keeping the existing
texture budget and compare frame time and late reuploads alongside the
captures. A late reupload confirms the stale-data mechanism for that slot.
Use the frame capture to identify which material actually changed.

[VIctyx](https://github.com/advantyx/VIctyx) reports lower shared GPU memory
on a 7900 XTX from a combination of card-local buffer backing, CPU-side
backing and a shared prelude pool. Ocean Drive already pools preludes and
chunks large submission uploads. Compare the remaining backing changes on
NVIDIA one at a time and track private commit, local and shared GPU memory,
queue waits and frame-time tails. Keep the host headroom guard for runs
that could exhaust physical or commit memory before the driving route.
[Vice-Tay](https://github.com/TaynanGT/Vice-Tay#measurements) reports
rendered and generated frames separately and has a 4 GiB window preset
for a 16 GiB NVIDIA card. Compare a measured card budget before testing
that preset. A window moved onto the GPU can still retain a CPU copy.

## Crates

| Crate | Role |
|-------|------|
| `victory-core` | config, asset-policy guard, logging |
| `victory-pe` | read-only PE32+ and import-library analysis |
| `victory-loader` | prepare, map, bind and start the title image |
| `victory-hle` | console API implementations, host pass-through policy |
| `victory-gpu` | D3D12.X objects, command lists and GPU memory → host D3D12 |
| `victory-shader` | Xbox shader containers → host shaders |
| `victory-formats` | the GPU's texture layouts (sizes, tiling, detiling), BCPack, audio codecs |
| `victory-pipeline` | converter trait, content-addressed cache |
| `victory-game` | the title-specific formats, build identities, hooks |
| `apps/victory` | command-line front end |
| `xtask` | asset-policy check, git hooks |
| `tests/fixtures/hle-probe` | a stand-in "title" (our own code) for loader tests |

Everything except `victory-game` is platform-level and can be tested with
any Xbox Series title.

## Import resolution

For every `dll!function` the title imports, in order:

1. our implementation in `victory-hle::modules` (always wins);
2. the host's own function, if `HostPolicy` allows that DLL;
3. an export of a DLL the title ships beside its executable, mapped like
   the executable (only DLLs neither of the above serves);
4. a generated stub that names the import when called (`--unimplemented
   trap` breaks into the debugger and aborts; `zero` logs once and returns 0).

`LoadLibrary*` of a console-only DLL we implement (e.g. `xgameruntime.dll`)
returns a pseudo handle; `GetProcAddress` on it finds our functions.
`LoadLibrary*` of a title DLL returns its mapped image, mapping it first if
nothing imports it. By name, as by import, a title gets only host DLLs
`HostPolicy` passes through, and `GetProcAddress` on one returns our
override where import binding would.
`QueryApiImpl` hands out our runtime objects by provider and interface id
(`victory-hle::modules::xgameruntime` lists the areas); online areas answer
as an offline console. Game saves are files under `VICTORY_DATA_DIR`.

Title storage is a drive on the console, and titles build paths on that.
`victory-hle::modules::files` binds every path-taking title import
(kernel32 and the C/C++ runtime) and rewrites paths on a virtual drive to
the host folder behind it; persistent local storage is one such drive over
a folder under `VICTORY_DATA_DIR`. Other paths reach the host unchanged.

An exe's code reaches its static TLS as slot 0; mapped as a DLL it gets
another slot, so the loader redirects those loads (`victory-loader::tls`).
`victory run --execute` installs a crash reporter that names faults as
`module+rva` and unwinds the faulting thread's stack
(`victory-loader::crash`).

`victory census` shows this classification without running anything (it
does not map title DLLs; `victory run` without `--execute` does).

## Shaders

`victory_shader::ir::build` turns a native program into SSA, one
instruction per machine instruction. `victory_shader::structure` then
removes EXEC: lane masks become per-lane booleans, wave-wide mask tests
become per-lane branches, and vector instructions keep a guard only where
a lane can reach them with its EXEC bit clear. `victory_shader::resource`
traces each descriptor and scalar memory address to the root parameter it
comes from (table, heap, root descriptor or constant). A descriptor a
waterfall loop reads from the first lane (`v_readfirstlane_b32`) is traced
to the per-lane load or choice that gives each lane its own (a mask's
`v_cndmask_b32`, or an if/else whose arms each set it: traced on the paths
the lanes take, from structurisation), and accessed with a non-uniform heap
index in one pass. `victory translate`
runs every shader it finds (containers, SGD5 files) through these and
lists what they cannot handle yet.
