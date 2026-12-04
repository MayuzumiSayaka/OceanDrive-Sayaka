# Ocean Drive — Technical Rewrite Roadmap to 60 FPS Native (`≤ 16.6 ms`)

> **Hardware Target**: Ryzen 9 9950X3D + RTX 5080 (16 GB VRAM)  
> **Baseline (`b581eef`, v0.1.20)**: ~21 FPS native (~47 ms frame time, 46.0 ms `victory-submit` CPU), ~52 GB RAM  
> **Current (`v0.1.22` WIP)**: ~26–28 FPS native (~36–37 ms frame time, 29.1 ms `victory-submit` CPU, 20.3 ms GPU wait)

---

## 0. Already Implemented (Verify & Commit for v0.1.22)
- [x] **CPU: `OCEAN_REFRESH_WITHIN`** (`crates/victory-gpu/src/host.rs`) — Skip covered sub-ranges within the same `title_writes` interval in `HostList::defer_refresh`.
- [x] **CPU: `watch::coalesce_ask_ranges`** (`crates/victory-gpu/src/watch.rs`) — Merge overlapping and ≤4 KiB page-adjacent ranges before `ask_ahead` / `ask_rest` (**2,783,884 → 333,198 ranges, -88.0%** on 30s `submit-trace.jsonl`).
- [x] **CPU: `shadow::coalesce_card_ranges_avoiding`** (`crates/victory-gpu/src/shadow.rs`) — Coalesce adjacent dirty card ranges (≤4 KiB gap) while avoiding in-flight GPU-written intervals (**1,084,000 → 6,000 ranges, -99.4%** on `shadow_id = 1`).
- [x] **CPU: `Shadow::take_all` & `Batch::prefilter_fresh` parallelization** (`crates/victory-gpu/src/shadow.rs`, `crates/victory-gpu/src/host.rs`) — Lowered `LONG` (1 MiB → 128 KiB) / `PART` (256 KiB → 64 KiB) and parallelized `prefilter_fresh` (>512 ranges) + skipped redundant `ask_ahead` under `watch::once()`.
- [x] **CPU: Submission joining (`joinable`)** (`crates/victory-gpu/src/host.rs`) — Allow `Step::Copy` lists to join when destinations don't overlap `ahead` reads or `shared_buffers`.
- [x] **GPU: `OCEAN_MERGE_BARRIERS`** (`crates/victory-gpu/src/host.rs`, `crates/victory-gpu/src/list.rs`, `crates/victory-gpu/src/draw.rs`) — Deferred `HostList` barrier queue with `Acquire` fast path and global UAV barrier deduplication (**-1,196 barriers / -23 ms GPU on `capture-28`**).
- [x] **GPU: `DOM_LOADS` (`VICTORY_SHADER_OPT=191`)** (`crates/victory-shader/src/emit/bitcode/opt.rs`) — Enable cross-block dominated SRV load reuse by default (verified 1,346/1,382 pipelines, 28.8 dB PSNR on `capture-28`).
- [x] **RAM: `OCEAN_STREAM_RETIRE`, `OCEAN_PARK_COMPACT_WASTE`, `OCEAN_WINDOW_BUFFER_END`** (`crates/victory-gpu/src/stream_retire.rs`, `resource.rs`, `pool.rs`, `shadow.rs`, `crates/victory-hle/src/modules/xmem.rs`).
- [x] **Tooling**: Uncapped FPS in `launcher/Launcher.cs`, fixed `VICTORY_RECORD` `list_close` / `VirtualProtect` crash (`replay/record.rs`, `replay/hook.rs`), added `bench_dense_city_frame` & `bench_replay_submit_trace`.
- [x] **Clean up unused warnings** in `crates/victory-gpu/src/host/refresh_trace.rs` (`record_card_record`, `record_step`) or remove temporary trace hooks before release.
- [x] **Commit & publish v0.1.22** to `oceanport.site`.

---

## 1. CPU — Unified Memory & Submission Rewrite (`29.1 ms → < 10 ms`)

- [x] **In-place shared heaps for CPU-written buffers** (`refreshes` 8.3 ms + `GetWriteWatch` 4.9 ms → ~2 ms)
  - **Files**: `crates/victory-gpu/src/stream_retire.rs`, `crates/victory-gpu/src/shadow.rs`, `crates/victory-gpu/src/shared.rs`
  - **Changes**:
    - [x] Expose `stream_retire::pool_class(addr: usize) -> PoolClass` from the 64 KiB page ledger.
    - [x] In `shared.rs` (`shared_raw_for`) / `Shadow::loose`, default raw `OpenExistingHeapFromAddress` aliasing ON for `PoolClass::WriteCombined | PoolClass::Coherent` pages (`VICTORY_SHARED_RAW_BUFFERS=0` override preserved).
    - [x] Let `HostList::defer_refresh` (`host.rs`) short-circuit `shadow.in_place()` straight to `SharedBufferRead::note`, bypassing `GetWriteWatch`, `Shadow::update_free`, `plan_stale`, and `send::take`.

- [ ] **Eliminate `shadow_id = 1` 69 MB/frame double CPU copy** (`copies in card memory` 4.6 ms → < 1 ms)
  - **Files**: `crates/victory-gpu/src/shadow.rs`, `crates/victory-gpu/src/host/send.rs`
  - **Changes**:
    - [ ] In `Shadow::take`, write dirty 4 KiB pages directly into a persistent, fence-reclaimed upload ring (`D3D12_HEAP_TYPE_UPLOAD` or `GPU_UPLOAD` ring) instead of a host-RAM mirror + second `memcpy` in `send::take_with_limit`.
    - [ ] Record `(dst_offset, ring_offset, len)` directly into `CardSide::dirty` and emit `CopyBufferRegion` from the ring in `Own::record`, removing `3.09 ms` of CPU fill and `0.31 ms` of `UploadLayout` packing.

- [ ] **Offload `after sending` & `card_steps` planning** (`2.4 ms + 1.9 ms` → < 1 ms)
  - **Files**: `crates/victory-gpu/src/host.rs`, `crates/victory-gpu/src/host/card_steps.rs`
  - **Changes**:
    - [x] In `execute_late` (`host.rs:7560-7613`), pre-coalesce `reads`/`written` before acquiring `line()` and add an already-sorted fast path in `join_ranges`.
    - [x] In `card_steps::plan` (`c196ea0`, v0.1.35), track `taken_count` directly and scan only `copy_indices` when `written` is empty instead of scanning all `Does::Fill` steps per round.
    - [ ] Cache planned copy/fill steps per closed `HostList` (invalidated on `reset` or `defer_refresh`) and overlap planning with `watch::ask_first`.

- [x] **Descriptor heap sync rewrite** (`9.3 ms` background / `0.6 ms` submit stall → < 2 ms)
  - **Files**: `crates/victory-gpu/src/descriptor/host.rs`, `crates/victory-gpu/src/watch.rs`
  - **Changes**:
    - [x] **Direct dynamic CBVs**: Call `CreateConstantBufferView` directly at the target slot (`self.cpu(index)`) in the shader-visible descriptor heap (`OCEAN_DIRECT_DYNAMIC_CBV=0` opt-out) instead of staging in a CPU heap + `CopyDescriptorsSimple`.
    - [x] **Lock-free guard snapshots (`FAST_PUBLISH`)**: Atomic `PROTECTED` / `PUBLISHED` / `BESIDE` bitsets in `watch.rs` (`guards_any`, `guarded`, `published`) let `descriptor/host.rs` and `Batch::prefilter_fresh` read clean blocks without acquiring the `GUARDS` mutex.

- [x] **Texture refresh & `GetWriteWatch` tuning**
  - **Files**: `crates/victory-gpu/src/watch.rs`, `crates/victory-gpu/src/texture.rs`, `crates/victory-gpu/src/host.rs`
  - **Changes**:
    - [x] Skip `GetWriteWatch` on watched spans with zero dirty bits / already-settled pages (`watch.rs:610` `!published(start, end)`), coalesce `ask_rest` contiguous 64 KiB page runs (`16562c4`, v0.1.33), and parallelize across `ask_ahead` threads (`wide_each`).
    - [x] Cut `copies and fills` (`2.9 ms`) by enabling `join_copies()` (`VICTORY_JOIN_COPIES=0` opt-out) for adjacent `Step::Copy` coalescing alongside `fill_scratch` snapshot reuse (`host.rs`).

---

## 2. GPU — D3D12 Command Stream & Sync (`~45 ms → < 16 ms` on RTX 5080)

- [ ] **Batch indirect argument clamps & merge clamp barriers** (`--skip-clamps` measured **-5.67 ms** on `capture-28`: `42.24 → 36.57 ms` across 205 passes)
  - **Files**: `crates/victory-gpu/src/indirect.rs`, `crates/victory-gpu/src/host.rs`, `crates/victory-gpu/src/draw.rs`
  - **Changes**:
    - [x] Update `record_validated_clamp` (`indirect.rs:507`) to take `&HostList` instead of `&ID3D12GraphicsCommandList`, routing `&first[skip..]` and `&second[skip..]` through `list.push_barriers` / `list.flush_barriers`.
    - [ ] Extend `indirect::batch` to coalesce indirect argument clamps across non-conflicting draws within the same command list into a single batched `Dispatch` *(note: `--batch-clamps 2` regressed PSNR `28.8 → 28.3 dB` and GPU replay `44.79 → 52.29 ms` on `capture-28`, so default remains `1`)*.

- [x] **Skip zero-diff `CARD_COMPARE` / `CARD_HASH` passes** (`0.98 ms`, 424 dispatches → < 0.2 ms)
  - **Files**: `crates/victory-gpu/src/host.rs`, `crates/victory-gpu/src/shadow.rs`
  - **Changes**:
    - [x] `OCEAN_CARD_COMPARE_SKIP` (`4fc16d3`, v0.1.30; `a492f91`, v0.1.34): Track consecutive zero-diff `card_zero_streak` per shadow (`CARD_SKIP_AFTER = 16`, `CARD_RECHECK_EVERY = 32`), filter skipped shadows out early in `Host::card_take` and `card_record` to skip zero-diff compare dispatches, `CARD_WORK` locking, and false `Why::Card` cross-queue stalls.

- [x] **True Async Compute Queue (`OCEAN_ASYNC_COMPUTE=1`)** (`1f870fb`, `7adff7f`, `92af193`, `fdd27e7`, v0.1.31–v0.1.32)
  - **Files**: `crates/victory-gpu/src/host.rs`, `crates/victory-gpu/src/host/two_queues.rs`, `crates/victory-gpu/src/list.rs`, `crates/victory-gpu/src/draw.rs`, `launcher/Launcher.cs`
  - **Changes**:
    - [x] Create a dedicated `D3D12_COMMAND_LIST_TYPE_COMPUTE` `ID3D12CommandQueue` + fence alongside `self.queue` (`DIRECT`).
    - [x] Record title compute command lists (`D3D12_COMMAND_LIST_TYPE_COMPUTE`) using a `IDLE_COMPUTE` pool + compute `HostList` (`direct_handoff` drawing-state barrier separation, `COMPUTE_SHADER_RESOURCE`) instead of `DIRECT`.
    - [x] Enable `two_queues.rs` placement + segment splitting in `Host::execute_on_queues()` with real cross-queue `Signal` / `Wait` fences and dual-fence `relay_worker` / `Host::settle`.

- [x] **Narrow remaining GPU barriers**
  - **Files**: `crates/victory-gpu/src/host.rs`, `crates/victory-gpu/src/list.rs`
  - **Changes**:
    - [x] Replace global `UAV_BARRIER` (`pResource = None`) in `card_record` with per-resource UAV barriers over unique compared shadow/before buffers (`OCEAN_NARROW_BARRIERS`, default ON).

---

## 3. GPU — `victory-shader` DXIL / NVIDIA Wave32 Codegen (`32.09 ms` in Top 5 Shaders)

- [ ] **Eliminate Wave64 LDS emulation for `group=64` compute shaders**
  - **Files**: `crates/victory-shader/src/emit/lower.rs`
  - **Changes**:
    - [ ] At `emit/lower.rs:1790-1910`, relax the `WAVE64-WHY [LDS in a group over 32, an LDS read and write in one lane-branch region]` fallback via static alias/lane-range analysis on `ds_read_*` / `ds_write_*`: if LDS indices depend only on `tid & 31` (or halves `0..31` and `32..63` are disjoint), lower directly to **native 32-lane Wave32** without LDS exchange buffers or extra `GroupMemoryBarrierWithGroupSync` barriers.

- [ ] **Audit & optimize the top 5 slowest shaders on `capture-28`** (`C:\OceanCaptures\retranslated\`)
  - **Targets**:
    - [ ] Mesh+Pixel `[8f690b0f5dbbce02, 271a87c54ac648a5]` (**11.08 ms**, 309 draws)
    - [ ] Compute `32aa8384586e0f12` (**5.80 ms**, 1 dispatch)
    - [ ] Compute `8e614708143ef917` (**5.44 ms**, 1 dispatch)
    - [ ] Compute `80a0178d3a9d8d12` (**5.16 ms**, 1 dispatch)
    - [ ] Compute `41aa4d3d51094531` (**4.61 ms**, 2 dispatches)
  - **Changes**:
    - [ ] Strip redundant per-iteration `loop_limit` counter increments on statically bounded loops (`emit/lower.rs` `LOOP_LIMIT`).
    - [ ] Reduce live VGPR register pressure (`emit/bitcode/opt.rs`) to eliminate local-memory spills on NVIDIA Wave32.
    - [x] Pre-compile / warm known pipeline cache (`victory-gpu/src/pipeline/known.rs` via `VICTORY_PIPELINE_BOOK=1` and `victory warm`) to prevent 500 ms first-bind stutters.
    - [x] Cache Wave64-in-Wave32 `first_lane_has` half-occupancy predicates per `(cur_ir, raw_guard)` in `v_readfirstlane_b32` (`0ea8124`, v0.1.36: **`42.24 → 41.39 ms`** on `capture-28`, `28.8 dB` PSNR).

---

## 4. RAM Reduction (`~52 GB` target)
- [ ] Benchmark long-run total RAM with `OCEAN_STREAM_RETIRE`, `OCEAN_PARK_COMPACT_WASTE`, and `OCEAN_WINDOW_BUFFER_END` active.
- [x] Bound/trim `texture alias copy scratch` (`texture::trim_read_cache` in `texture.rs:644`) and submission upload pools (`send::trim_idle` in `host/send.rs:276`) under host memory pressure.

---

## 5. Verification Gates (Required for Every Change)
- [x] **CPU offline**: `cargo test --release -p victory-gpu bench_dense_city_frame -- --ignored --nocapture` (`total_p50_us=1676.8`, `total_p95_us=1955.6`) and `bench_replay_submit_trace` (`88.0%` ask / `99.4%` card reduction, 0 mismatches).
- [x] **GPU offline**: `.\target\diag\victory.exe replay C:\OceanCaptures\capture-28 --loops 3 --skip-shader 17af85f170e66f30 --skip-shader 477b52e73ddeb6f2 --skip-shader 8b437ab61d8008fe --merge-barriers --compare --shaders C:\OceanCaptures\retranslated --shaders-b C:\OceanCaptures\retranslated-dom` (`52.45 ms` median, `--merge-barriers` joined 991 barriers, `28.8 dB` PSNR, `1346/1382` pipelines compiled, `0` refused).
- [ ] **Live gameplay**: Zero visual glitches, zero texture degradation, zero `DXGI_ERROR_DEVICE_HUNG`, and confirmed `preparing per frame` + `frame_times` gains in `%LOCALAPPDATA%\OceanDrive\logs\`.
