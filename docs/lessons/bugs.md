# Bug & regression lessons

Lessons learned from investigating and fixing runtime, GPU, memory, sync, PSO, descriptor, upscaler, replay, input, and launcher bugs and reverted experiments in OceanDrive.

See [`README.md`](./README.md) for the workflow, entry template, and asset policy rules.

---

## 2026-12-02 — Per-draw `OpenExistingHeapFromAddress1` stalls (`shared.rs`, `root_pages.rs`)

- **Symptom:** Frame rate dropped from ~30 FPS to ~9 FPS due to 500–2,479 ms stalls inside `translate` workers (`DISPATCH_MESH`, `PREPARED_INDIRECT_DRAW`).
- **Root cause:** `SectionImport::capture_source` in `crates/victory-gpu/src/shared.rs` imported interior sub-ranges (`View::Borrowed`) of `xmem`'s multi-GiB `SEC_RESERVE` `MapViewOfFile` window, and `crates/victory-gpu/src/root_pages.rs` imported variable multi-MiB spans via `ID3D12Device13::OpenExistingHeapFromAddress1` 24–228 times/sec during command translation.
- **Fix & invariant:** Gate `View::Borrowed` behind opt-in `VICTORY_SHARED_SECTION_WINDOW=1` (default off) and map exact-sized standalone `View::Independent` windows instead. Never call `OpenExistingHeapFromAddress1` per draw or on interior sub-ranges of huge `SEC_RESERVE` mappings.
- **Verification:** `victory-gpu` unit tests and live FPS benchmark (`~9 FPS -> 30.75 FPS`, `0` multi-second translate stalls).
- **Avoid:** Calling D3D12 heap import APIs in hot draw/command-translation paths or on uncommitted/multi-GiB `SEC_RESERVE` views.

---

## 2026-12-03 — Live PCIe reads (`VICTORY_GPU_SYNC_LOW_HEAP`) & unsafe CPU-sync shortcuts

- **Symptom:** World objects flew/teleported erratically, intermittent `DXGI_ERROR_DEVICE_HUNG` occurred, and other shortcuts caused torn draws or crashes.
- **Root cause:** `VICTORY_GPU_SYNC_LOW_HEAP` read live title memory over PCIe in a compute shader while the CPU actively mutated vertex/transform buffers without a snapshot. Separately, parallelizing `HostList::prelude` recording in `host.rs` reordered prelude writes relative to commands (causing flying objects), and `update_spans` 32-span bitmask, `direct_ready` SRV cache, and early `guard_ahead` before flight settlement all broke invariants.
- **Fix & invariant:** Keep `VICTORY_GPU_SYNC_LOW_HEAP` off by default, keep `HostList::prelude` sequential, keep `update_spans` on the `take_while` path, and keep `guard_ahead` post-flight. GPU sync/diff passes must operate only on CPU-snapshotted or fenced memory, never live CPU-mutated title memory.
- **Verification:** Live gameplay verification confirmed flying objects disappeared completely once `VICTORY_GPU_SYNC_LOW_HEAP` and parallel prelude were reverted.
- **Avoid:** Repeating `VICTORY_GPU_SYNC_LOW_HEAP`, parallel `HostList::prelude`, `update_spans` 32-span bitmask, `direct_ready` SRV cache, or early `guard_ahead` before flight settlement.

---

## 2026-12-09 — Unannounced `heapfeed` gap bridging (`e1b7b19`)

- **Symptom:** Stale CPU memory overwrote valid GPU buffer snapshots.
- **Root cause:** `crates/victory-gpu/src/heapfeed.rs` bridged gaps across unannounced CPU memory ranges during upload coalescing, reading stale host pages inside holes.
- **Fix & invariant:** Disable unannounced gap bridging in `heapfeed.rs`. Only upload explicitly recorded/announced dirty spans.
- **Verification:** `cargo test -p victory-gpu heapfeed` and live visual verification.
- **Avoid:** Merging disjoint upload spans across unannounced holes unless those intermediate ranges are guaranteed snapshot-current.

---

## 2026-12-02 to 2026-12-09 — ReBAR scratch, pool sizing, and submission overhead regressions

- **Symptom:** Severe stalls (`23.8 s` cumulative), `25–28 ms/frame` allocation misses, or net FPS regressions.
- **Root cause & disposition:**
  - **`OCEAN_SCRATCH_CARD` (`host.rs`):** Enabling ReBAR `D3D12_HEAP_TYPE_GPU_UPLOAD` scratch by default caused 163,000 `MakeResident`/`Map` stalls (23.8 s) because `SPARE_CARD_MOST = 192 MiB` thrashed across 12 thin recording threads and write-combined PCIe reads/writes lost to L3 write-back cache. Keep off by default (`=1` opt-in).
  - **Idle upload pool shrink (`host/send.rs`):** Shrinking the idle upload pool to `64 MiB` caused ~6 `CreateCommittedResource` misses/frame (`25–28 ms/frame`). Keep `256 MiB / 8 MiB min`.
  - **`VICTORY_CARD_BUFFERS_MIN_KB=4096`:** Regressed gameplay FPS to `18.5–20.0 fps`; keep small card buffers at `4 KB`.
  - **`VICTORY_REFRESH_ADMISSION=1`:** Regressed CPU prep by `+4 ms` because `Batch::admit_refreshes` runs serially on 1 thread. Keep off by default.
  - **`d3d12-kick` FIFO thread (`host.rs`):** Added thread-handoff latency without beating direct submission. Reverted.
- **Fix & invariant:** Reverted all five regressions; keep `BufferSweep::restore_extents()` on `BTreeMap` min/max tracking rather than walking 14k+ slots per frame.
- **Verification:** `bench_dense_city_frame`, `bench_replay_submit_trace`, and live gameplay logs.
- **Avoid:** Reducing upload pool headroom blindly, serializing per-range refresh admission on the submit thread, or adding extra queue handoff threads without measuring end-to-end latency.

---

## 2026-12-05 — Over-widened `in_place` `defer_refresh` spans & `RESIDENT_SEQ` contention (`0161199`)

- **Symptom:** `16.2–16.8 ms` `shared_writes_blocked` / `title memory read` settle stalls per frame.
- **Root cause:** `defer_refresh` in `crates/victory-gpu/src/host.rs` widened `in_place` buffer reads to full `shadow.span()` (4–12 MiB) instead of the exact accessed `(address, address + len)` range, while upload buffer allocations incremented `RESIDENT_SEQ` unnecessarily.
- **Fix & invariant:** Record exact `(address, address + len)` ranges in `defer_refresh` and split `resident_only` so upload allocations do not bump `RESIDENT_SEQ`.
- **Verification:** `host` and `descriptor::host` unit tests passed and live `shared_writes_blocked` stalls dropped sharply.
- **Avoid:** Widening `in_place` buffer reads to whole shadow spans or bumping residency sequence counters on transient upload allocations.

---

## 2026-12-05 to 2026-12-09 — Async compute queue close failure & cross-queue regressions (`a767aee`, `fae684e`)

- **Symptom:** Enabling `OCEAN_ASYNC_COMPUTE=1` crashed on world entry with `a host command list did not close (0x80004005): a command recorded into it was invalid`; later tuning with `VICTORY_SUBRENDER_WORKERS=5` regressed FPS (`32.0 -> 26.3–27.5 FPS`).
- **Root cause:**
  - `HostList::twins_to_depth` in `crates/victory-gpu/src/host.rs` emitted `D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE` (`0x80`) and a graphics `twin_copy` onto a `D3D12_COMMAND_LIST_TYPE_COMPUTE` command list, which D3D12 forbids.
  - Splitting work across async compute multiplied `ExecuteCommandLists` (`9 -> 34` calls) and introduced `21.8–28.8 ms` of cross-queue `WAIT_OTHER` stalls and thread starvation.
- **Fix & invariant:** Keep `OCEAN_ASYNC_COMPUTE` off by default (`fae684e`, `a767aee`) and keep the default 8-worker single-queue path. Compute command lists must never receive graphics-only resource states (`PIXEL_SHADER_RESOURCE`) or graphics `twin_copy` commands.
- **Verification:** Live gameplay comparison (`32.19 vs 26.31 FPS`) and `host.rs` close checks.
- **Avoid:** Recording `PIXEL_SHADER_RESOURCE` transitions or graphics copies on `COMPUTE` lists, or enabling cross-queue splitting without net wall-clock FPS gains.

---

## 2026-12-05 to 2026-12-09 — Indirect-clamp barriers & global barrier coalescing (`24b8170`, `18a2bec`)

- **Symptom:** Unsynchronized indirect argument reads (`indirect` test failures) and `0x80070057` command-list close failures after experimental barrier coalescing.
- **Root cause:** `record_validated_clamp` in `crates/victory-gpu/src/indirect.rs` did not flush `UNORDERED_ACCESS -> INDIRECT_ARGUMENT` immediately after dispatching the clamp shader before `ExecuteIndirect`. Separately, experimental `pending_global` barrier coalescing in `crates/victory-gpu/src/list.rs` broke command-list state (`0x80070057`).
- **Fix & invariant:** Flush `UNORDERED_ACCESS -> INDIRECT_ARGUMENT` immediately in `record_validated_clamp` (`24b8170`), scope indirect UAV barriers to the actual argument/count/budget buffers (`18a2bec`), and always call `list.flush_barriers()` before `CopyTextureRegion`, `ResolveSubresource`, `CopyBufferRegion`, and `ExecuteIndirect`. Reverted `pending_global` coalescing in `list.rs`.
- **Verification:** `cargo test -p victory-gpu --lib indirect::` (30–31 passed) and live gameplay stability.
- **Avoid:** Leaving deferred UAV barriers unflushed across copy/resolve/indirect calls, or batching global barriers across incompatible state transitions.

---

## 2026-12-06 — `formatviews::cast_at` breaking `R9G9B9E5_SHAREDEXP` sky/GI views (`e9f1171`)

- **Symptom:** Pitch-black sky, crushed black shadows, and blown-out highlights in gameplay.
- **Root cause:** Bisected to `969e9e3`: `formatviews::cast_at` in `crates/victory-gpu/src/descriptor/host.rs` redirected placed `R9G9B9E5_SHAREDEXP` SRVs (sky, sky light cache, light probes, GI bounce lighting) onto `R32_UINT` resources even when pooled/non-castable. `descriptor::host::fits()` rejected the cross-family format mismatch and fell back to null/black SRVs. `formatviews::create_committed_castable` in `resource.rs` also mapped non-UAV initial states to `COMMON`.
- **Fix & invariant:** Removed those active `formatviews` call sites so placed alias textures use the `alias_of` + `texture::alias` path (`e9f1171`).
- **Verification:** `VICTORY_CAPTURE` PNGs (`frame-14174.png`, `frame-14862.png`) confirmed normal blue sky, GI bounce lighting, and exposure.
- **Avoid:** Redirecting `R9G9B9E5_SHAREDEXP` SRVs onto cross-family `R32_UINT` resources that `fits()` rejects.

---

## 2026-12-07 — Placed SRV-only `_SRGB` texture creation (`cb5ad34`)

- **Symptom:** Square/quad texture and lighting artifacts on placed resources.
- **Root cause:** SRV-only placed textures (`flags == 0`) in sRGB-capable families (`R8G8B8A8`, `B8G8R8A8`, `B8G8R8X8`, `BC1`, `BC2`, `BC3`, `BC7`) were not created as `_TYPELESS` on the host, breaking same-family `_SRGB` SRV creation; `texevents::find` also needed to populate `words[0]`.
- **Fix & invariant:** Added `srgb_typeless` and `placed_resource_desc` in `crates/victory-gpu/src/resource.rs` so SRV-only sRGB-capable placed textures are created as `_TYPELESS` in `placed_host_desc` and `placed_host_texture`, and populated `words[0]` in `crates/victory-gpu/src/texevents.rs`.
- **Verification:** Committed `cb5ad34` and verified placed texture SRVs.
- **Avoid:** Creating SRV-only placed host textures in sRGB-capable families with concrete non-typeless formats.

---

## 2026-12-07 to 2026-12-09 — Descriptor `direct_table`, `remake`, `BoundKey`, slot leaks, and AMD heap cap

- **Symptom:** Multiple descriptor bugs across sessions: transient particle/CBV corruption (`ccf1522`), stale bind reuse (`87313ef`), blacked-out textures after `descriptor::remake`, dropped draws from exhausted 262k dynamic descriptor slots, and dark/black world on AMD GPUs (`RX 7700 XT` / `RX 9070 XT`).
- **Root cause & fixes:**
  - **`direct_table` scope (`ccf1522`, `draw.rs`):** `State::try_direct_tables` must return `None` unless every bound table is `Described::Persistent(_)` and no CBV resolves to `Constants::At`; otherwise transient particle tables and per-list dynamic slots overwrite the global `direct_table` buffer mid-frame.
  - **`BoundKey` invalidation (`87313ef`, `draw.rs`):** `BoundKey` omitted `quad_mask`, reusing stale binds across quad-mask changes. Track `quad_mask` in `BoundKey`.
  - **`descriptor::remake` black textures (`descriptor.rs`, `host.rs`):** Incomplete queueing/draining in `with_host_or_pending` and `descriptor::remake(..., By::Drain)` left textures black; ensure pending remakes queue and drain properly.
  - **262k dynamic descriptor pool exhaustion (`host.rs`, `draw.rs`):** Completed submissions kept `Detached._state` dynamic descriptor slots pinned across `bury_lag()` (`16` submissions). Added `Detached::release_tables()` immediately upon GPU completion plus a `settle_for_fence()` retry in `draw.rs`, and defaulted `VICTORY_INDIRECT_REST=0` in `indirect.rs` so one oversized indirect record never zeroes subsequent draws.
  - **AMD 2M descriptor heap vs 1M shader bounds (`descriptor/host.rs`):** AMD D3D12 exposes `2,097,152` views, but shaders/tables index within `1,000,000` (`PORTABLE_VIEWS`). Cap shader-visible view heaps to `PORTABLE_VIEWS = 1,000,000`.
- **Verification:** `cargo test -p victory-gpu`, `translate --validate`, and live visual checks.
- **Avoid:** Binding transient/dynamic tables through `direct_table`, omitting state axes like `quad_mask` from `BoundKey`, deferring dynamic descriptor table release past GPU completion, or exceeding `PORTABLE_VIEWS` on shader-visible heaps.

---

## 2026-12-06 to 2026-12-07 — Async PSO compilation & `Pending::quad_of` stalls (`99e5f8e`, `33b072a`, `257441a`, `87313ef`)

- **Symptom:** Making non-lasting or `graphics_no_depth` PSOs asynchronous (or clearing `HOLD` at the main menu) turned the world black or gray/washed-out with broken colors (`dropped without a host pipeline`). Meanwhile, quad-masked foliage/mesh PSOs still caused up to 7.3 s synchronous hitches.
- **Root cause:**
  - Fullscreen lighting, sky, GI, LUT, and color-grading passes have no depth test (`graphics_no_depth`); skipping their first draw while compiling asynchronously drops critical persistent lighting state. Clearing `HOLD` at the main menu happens before world-load lighting passes run.
  - `Pending::quad_of(base)` in `crates/victory-gpu/src/pipeline/make.rs` sets `graphics: None` and stores `GraphicsState` on `self.base`. `is_async_geometry()` did not inspect `self.base`, forcing every quad-masked geometry PSO onto synchronous compilation. Also `GraphicsState::is_depth_tested_geometry()` initially required `NumRenderTargets > 0`, blocking depth-only/shadow PSOs from async compilation.
- **Fix & invariant:** Keep `compute`, `lasting` (bake), and `graphics_no_depth` pipelines synchronous. Allow depth-tested geometry (`DepthEnable && depth_format != UNKNOWN`, including `NumRenderTargets == 0` depth-only/shadow maps) and `Pending::quad_of(base)` (following `self.base`) to compile asynchronously in `is_async_geometry()`.
- **Verification:** `ocean-drive-20261207-184429.log` (`0` dropped draws, no mid-gameplay `graphics_no_depth` stalls, clean colors).
- **Avoid:** Compiling `graphics_no_depth` passes asynchronously or forgetting `Pending::base` when classifying `quad_of` pipelines.

---

## 2026-12-06 — Duplicate Streamline Reflex/PCL markers causing DLSS-FG `DXGI_ERROR_DEVICE_HUNG` (`da46611`)

- **Symptom:** Enabling `VICTORY_DLSS=1` + `VICTORY_FRAMEGEN=1` caused Streamline `waitCPUFence` 500 ms timeouts, `dlfg.cpp` CPU pacer frame skips, and `0x887A0006` (`DXGI_ERROR_DEVICE_HUNG`).
- **Root cause:** `crates/victory-gpu/src/streamline.rs` already emitted Streamline PCL markers with its own frame counter, while `crates/victory-gpu/src/reflex.rs` defaulted to `Mode::On` and called `slReflexSleep` + `slPCLSetMarker` with a conflicting frame counter.
- **Fix & invariant:** Do not emit duplicate/conflicting `slReflexSleep` or `slPCLSetMarker` calls from `reflex.rs` when `streamline.rs` owns the PCL frame counter (`da46611`).
- **Verification:** `reflex::` (1/1) and `streamline::` (21/21) tests passed and DLSS Frame Generation ran without `waitCPUFence` timeouts.
- **Avoid:** Calling Streamline Reflex/PCL marker APIs from two independent modules with separate frame counters.

---

## 2026-12-06 to 2026-12-09 — Series S `FFX_FSR4` black viewport & `0.5x` default scale (`0dd3c55`, `d521399`)

- **Symptom:** On Series S with `VICTORY_DLSS=0`, the 3D viewport was completely black while the Scaleform HUD rendered and audio worked. Separately, default upscaler scale silently rendered at `0.5x` (540p at 1080p) while the HUD labeled fallback TAAU `"Native"`.
- **Root cause:**
  - `dlss()` in `apps/victory/src/run.rs` returned early when `!dlss::wanted()` or `!ready`, skipping the `frame_upscaler_pick_mode` detour in `hooks.rs`. Series S then selected mode `7` (`FFX_FSR4`), failed shader compilation (`no DXIL part`), and dropped 20 dispatches/frame.
  - `ASKED_SCALE` in `crates/victory-gpu/src/dlss.rs` (`0x3F00_0000` = `0.5f32`) and `unwrap_or(0.5)` in `crates/victory-hle/src/settings.rs` defaulted the internal render scale to `0.5x`.
- **Fix & invariant:** Always install `upscaler_fallback` (`hooks.rs` / `run.rs`) even when DLSS/FSR is off (`0dd3c55`). Set default upscaler scale to `1.0` and label the console fallback `"Game TAAU"`, not `"Native"` (`d521399`).
- **Verification:** Series S launch rendered the 3D world cleanly with `VICTORY_DLSS=0`.
- **Avoid:** Skipping `frame_upscaler_pick_mode` detours when `VICTORY_DLSS=0`, or silently defaulting render scale below `1.0`.

---

## 2026-12-04 — `VICTORY_RECORD` `list_close` crash on Windows 11 (`replay/record.rs`)

- **Symptom:** Launching with `VICTORY_RECORD` crashed before world load (`write to PAGE_EXECUTE_READ` in `D3D12Core.dll`).
- **Root cause:** In `crates/victory-gpu/src/replay/record.rs`, `list_close` read `of(this)` *after* calling `Close()`. `D3D12Core.dll`'s `Close()` swaps the command list's vtable pointer to a closed-list vtable in `PAGE_EXECUTE_READ` memory, causing `of(this)` to read garbage and attempt a write/lock on read-execute memory.
- **Fix & invariant:** Capture `table` and `of(this)` *before* calling `Close()`, then re-install the shim with `hook::again`.
- **Verification:** `VICTORY_RECORD` captured full dense-city `frame.bin` (`capture-28`) cleanly.
- **Avoid:** Reading shimmed COM state via `of(this)` after calling `Close()` without saving the pointer beforehand.

---

## 2026-12-04 to 2026-12-07 — Native KBM, RAGE bindings, and controller input bugs

- **Symptom:** Mouse look ignored, stopped after 1 ms, lagged on 20 ms hold, or snapped diagonals to 45°; keybinds (`Q` weapon wheel, `Tab`+`X`/`LMB` heal, `Shift`/Mouse 4 sprint, `F` loot, `H` focus, `WASD+IJKL` hotwiring) failed; PlayStation controllers didn't work; `Controller` mode still allowed KBM look.
- **Root cause & fixes:**
  - **RAGE `Descriptor` packing (`title_bindings.rs`):** Packing multiple bindings into one `Descriptor` (`records.count > 1`) creates a simultaneous AND chord rather than OR alternatives. Emit separate `Descriptor` entries per binding.
  - **Per-frame multi-poll & `dt` jitter (`action_keys.rs`, `gameinput.rs`):** `deliver_host_keys()` is called multiple times per frame (~1 ms and 15 ms gaps), so immediate zeroing dropped mouse input before the frame read it, 20 ms hold caused drift/lag, routing through the 8 ms poll thread added latency, and per-axis deadzone (`0.16`) distorted diagonals toward 45°. Feed `WM_INPUT` directly with `dt` normalization and a radial (not per-axis) deadzone.
  - **Pad-only engine channels (`gameinput.rs`):** Sprint (`LEFT_STICK`), hotwiring dual sticks (`left_x/y`, `right_x/y`), weapon wheel selection + heal (`X` in `native_action_pad`), shooting (`right_trigger`), looting (`F -> Y`), and focus (`H -> LEFT_STICK | RIGHT_STICK`) bypass device 0 in the console build and must drive `PadState` directly (`bef5112`, `393134e`, `f149fcf`).
  - **Controller mode & SDL3 (`sdl.rs`, `package-ocean-drive.ps1`, `Launcher.cs`):** Bundle `D3D12\SDL3.dll` (and fall back to `<exe_dir>\D3D12\SDL3.dll` in `sdl.rs`) for DualShock/DualSense support; disable KBM/mouselook when `Controller` mode is active (`2ca97a5`). Strip UTF-8 BOM in keybind files (`action_keys.rs`), and keep per-keystroke delivery logs at `TRACE` instead of `INFO` (`10abbbc`) to avoid log-churn stutters.
- **Verification:** `victory-loader` and `victory-hle` `gameinput` unit tests (`native_action_pad_maps_h_to_both_sticks_for_focus_mode`, etc.) and in-game KBM/controller testing.
- **Avoid:** Combining alternative bindings in one RAGE `Descriptor`, applying per-axis square deadzones to mouse look, zeroing mouse axes between sub-frame polls, logging per-keystroke at `INFO`, or shipping without `SDL3.dll`.

---

## 2026-12-06 to 2026-12-10 — Cache, Launcher, Updater, and Packaging traps

- **Symptom:** Users hit broken visuals after updating over old folders (`v0.9.27`), broken auto-updates (`v0.9.19`/`v0.9.24`), `cache\images` `os error 183` startup crashes, `Pe32` wrong-exe errors, broken `recomplauncher.json` folders, and leaked build paths.
- **Root cause & invariants:**
  - **Stale `shader-replace/` files (`5d7e8c5`, `Updates.cs`, `Launcher.cs`):** `victory`'s `shaders/` and `pipelines/` caches auto-invalidate by source/bytecode hash (`shader_cache.rs`, `blobs.rs`), but removed `.dxil` files left behind in `shader-replace/` (or an old root `shader-replace\` shadowing `D3D12\shader-replace\`) still load and re-introduce fixed bugs. `Updates.PruneStaleShaderReplacements` now prunes against `SHA256SUMS.txt` on update and launch.
  - **Hardcoded updater allowlist (`efdaa9f`, `Updates.cs`):** Hardcoding allowed file/folder names in the updater broke releases whenever new files were added. Validate updates via signature, `SHA256SUMS.txt`, and path-traversal checks instead.
  - **Release channel migration (`d5d74cf`):** Older launchers without channel selection only poll `stable.json`, so setting `stable.json` below a newer shipped version prevents those installs from seeing updates on `beta.json`.
  - **`subdir()` `AlreadyExists` (`config.rs`):** `cache\images` creation crashed (`os error 183`) if a stale non-directory file or broken reparse point existed; handle `AlreadyExists` / remove stale non-dir entries and retry `create_dir_all`.
  - **Shader cache key isolation (`Launcher.cs`):** Add non-shader UI/prompt env vars (e.g., `VICTORY_PROMPT_STYLE`, `VICTORY_KEY_PROMPTS`) to `NotOfShaders` so toggling UI options doesn't trigger a full shader re-translation.
  - **Path leaks & manifest schema:** Never embed `CARGO_MANIFEST_DIR` paths in binaries (`88b17e0`, `crates/victory-core/src/policy.rs`); in `recomplauncher.json`, `folders.*` entries must be objects (`[{ "path": "..." }]`), not bare strings (`ad01fcb`).
- **Verification:** `cargo xtask policy`, ZIP release validation, and launcher update/launch tests.
- **Avoid:** Overwriting release folders without pruning stale `shader-replace/` files, hardcoding file allowlists in `Updates.cs`, or omitting UI-only env vars from `NotOfShaders`.

---

## 2026-12-10 — Vehicle context detection, radio/wheel conflicts, auto-center, and dive binding

- **Symptom:** Cars and planes misdetected as boats; `W`/`S` pitched aircraft while throttling; vehicle camera snapped back immediately after mouse look; `Q` triggered `RB` (vehicle attack / drink) while opening the vehicle radio menu or driving; `Space` triggered dive (`INPUT_DIVE`) instead of surfacing (`INPUT_DIVE_ASCEND`).
- **Root cause & fixes:**
  - **Context precedence (`action_keys.rs`):** Boat actions can report `entry + 0x41` enabled while in cars or planes. Check active `Fly` and `Car` actions strictly before the loose `entry + 0x41` boat fallback, and keep `VEHICLE_ANY`/`FLY_ACTIVE` across `Context::Menu` so opening the radio/weapon wheel preserves vehicle state.
  - **Background context polling (`action_keys.rs`):** Reading `ActionTable` on the 8 ms `gameinput: poll` thread causes 125 Hz `ReadProcessMemory` churn and `STATE` mutex contention, and gating it on WASD leaves vehicle state stale upon entering a vehicle. Poll `update_vehicle_context` lock-free every 50 ms on the `"game action bindings"` thread even when `TITLE_MOD` is active.
  - **Radio vs weapon wheel `RB` conflict (`gameinput.rs`):** `Q` is bound to both `radio` and `item_wheel`/`cover`. Checking `radial_wheel_active()` alone turns `Q` into `RB` as soon as the radio menu opens; gate `RB` on `!driving || c.wheel` and treat `driving && radial_wheel && !c.wheel` as the radio menu (routing `W`/`S` to `right_y` instead of `left_y`).
  - **Shared LMB / `Fly` suppressions (`gameinput.rs`, `mouselook.rs`, `mnk.rs`):** Track `shared_click` per-key in `native_pad_controls` so holding separate `X` + `C` keys doesn't suppress `X`; suppress `X`/`B` and `left_y` in `Fly`; share `mnk::scroll_pulse()` for scope/binocular zoom while aiming; hook `camFollowAutoCenter::Update` in `mouselook.rs` with a 3 s mouse-idle timer.
  - **Dive binding (`Launcher.cs`):** Remove `INPUT_DIVE` from `jump` (`0x20`) and bump `DefaultCatalog` to `8` so `WithActionCatalog()` binds `INPUT_DIVE` to `RB` (`Q`) while `Space` remains `INPUT_DIVE_ASCEND`.
- **Verification:** `cargo test -p victory-hle`, `cargo check -p victory`, and `scripts/build-launcher.ps1`.
- **Avoid:** Polling `ActionTable` via `ReadProcessMemory` on the 8 ms `gameinput` poll thread, treating `fire && melee` across distinct keys as a single shared click, or hardcoding `vk == 0x20` filters in `parse_keys` instead of fixing `Launcher.cs` presets.

---

## 2026-12-10 — `VICTORY_SEND_AS_PREPARED=off` and pre-list coalescing in `Host::submit` regress 4K FPS (`host.rs`)

- **Symptom:** Against clean `v0.9.32` baseline (`37.08 FPS` median / `26.97 ms`, `1% low = 32.00 FPS`, `gfx_q = 26.25 ms`, `between_lists = 2.56 ms`), both `VICTORY_SEND_AS_PREPARED=off` (`m1a`: `36.49 FPS` / `27.41 ms`, `1% low = 23.72 FPS`, `between_lists = 3.13 ms`) and coalescing `object_send` / `texture_send` / `small_send` / `card_before` into the main graphics `lists` batch (`m1b`: `35.87 FPS` / `27.88 ms`, `1% low = 26.81 FPS`, `gfx_q = 27.75 ms`, `between_lists = 4.06 ms`, `ExecuteCommandLists = 8.07 ms`) regressed frame time and 1% lows.
- **Root cause:** `VICTORY_SEND_AS_PREPARED=LIVE` overlaps GPU execution of early title lists with CPU recording of later passes. Deferring `small_send` / `texture_send` / `card_before` into the main batch delays their kickoff behind `card_before` + title prep, increases `QUEUE_ORDER` serialization wait when held across `send_groups`, and adds explicit `-> COMMON` barrier transitions in place of cheap cross-submission implicit decay.
- **Fix & invariant:** Keep `VICTORY_SEND_AS_PREPARED=LIVE` and leave pre-submission sends executing eagerly as their work completes (`host.rs` reverted to `4118eee`).
- **Verification:** Clean 300-frame + `cardzones` 4K Ultra RT benchmarks in `tools/bench/harness.py` (`/measure`).
- **Avoid:** Disabling `VICTORY_SEND_AS_PREPARED` or coalescing `object_send`/`texture_send`/`small_send`/`card_before` behind the main graphics `send_groups` batch.

---

## 2026-12-10 — Asynchronous `rehydrated` static world BLAS compaction (`rt.rs`) saved 91 MB VRAM with ~0 ms 4K GPU gain

- **Symptom:** Compacting `1,559` static `rehydrated` slab BLASes (`ALLOW_COMPACTION` + async `CopyRaytracingAccelerationStructure(..., COMPACT)`) freed `91 MB` of VRAM and passed visual verification (`black_blotch_pct == 0.0`, `chroma_spike_pct == 0.0`, `refused_count == 0`), but delivered `0.00 ms` pure GPU improvement on RTX 5080 (`m2c`: `37.03 FPS` / `27.01 ms` median, `1% low = 20.73 FPS`, `gfx_q = 24.93 ms` vs `m2a-warm` `9ab93c2` at `~13.3k` draws: `36.94 FPS` / `27.07 ms` median, `1% low = 24.90 FPS`, `gfx_q = 24.89 ms`, `rt_builds = 0.79 ms` vs `0.70 ms`).
- **Root cause:** On RTX 5080 (Blackwell), active RT traversal working sets already fit in L2/GDDR7 (`91 MB` compacted across 1,559 static bottom-level slabs does not relieve the primary shader ALU/VGPR/barrier bottlenecks), while extra `COMPACT` copies and `Lease::take` turnover added frame-pacing jitter (`1% low` dropped during streaming).
- **Fix & invariant:** Reverted `crates/victory-gpu/src/rt.rs` back to `9ab93c2`. Do not keep flat/zero-ROI compaction complexity when active RT passes are compute/shader/barrier bound rather than BLAS footprint bound.
- **Verification:** `m2c` 4K Ultra RT benchmark (`300` clean frames + `21` `cardzones` frames, `session.log` confirming `compacted=1559 saved_mb=91`), dock screenshot inspection.
- **Avoid:** Adding async BLAS compaction passes on `rehydrated` structures unless GPU counters show BVH L2/VRAM bandwidth saturation.

---

## 2026-12-10 — Milestone 4D depth-twin `Global` barrier `ACCESS_UNORDERED_ACCESS` substitution fails D3D12 `Close()` (`barriers.rs`)

- **Symptom:** Replacing depth-stencil/RT access bits in depth-twin `Global` barriers (`barriers.rs:897-905`) with `ACCESS_UNORDERED_ACCESS` via `twin_global_access` passed `107/107` `victory-gpu` unit tests, **but** failed on the first world frames in `m4d` (`victory.exe` exited with `2289696773`, `session.log`: `a host command list did not close (The parameter is incorrect. (0x80070057))`).
- **Root cause:** `twin_global_access` swapped `access` to `ACCESS_UNORDERED_ACCESS` when `layout != LAYOUT_UNORDERED_ACCESS` (e.g., `LAYOUT_DEPTH_STENCIL_WRITE`) while keeping the caller's `r.sync` (`SYNC_DEPTH_STENCIL` / `SYNC_RENDER_TARGET`). D3D12 Enhanced Barriers validation forbids pairing `D3D12_BARRIER_SYNC_DEPTH_STENCIL` with `D3D12_BARRIER_ACCESS_UNORDERED_ACCESS`. `Read::host_access()` (`barriers.rs:858-871`) intentionally widens entries that fail `Global::global_takes()` to `[ACCESS_COMMON, ACCESS_COMMON]` for this exact D3D12 constraint while preserving exact `r.sync`.
- **Fix & invariant:** Reverted `crates/victory-gpu/src/barriers.rs` and `crates/victory-gpu/src/host.rs` back to `58d4718`. Never pair `SYNC_DEPTH_STENCIL` or `SYNC_RENDER_TARGET` with `ACCESS_UNORDERED_ACCESS` in a `D3D12_GLOBAL_BARRIER`.
- **Verification:** `m4d` runtime log (`E_INVALIDARG 0x80070057` on `list.Close()`), followed by clean `58d4718` `dist` build.
- **Avoid:** Substituting `ACCESS_UNORDERED_ACCESS` onto `Global` barriers whose `sync` retains `SYNC_DEPTH_STENCIL` or `SYNC_RENDER_TARGET`.

---

## 2026-12-10 — Combined PSO `compute_queued` lane, busy-spin pacing, and `dstorage` worker cap caused black capture and worse 1% lows (`opt-mA`)

- **Symptom:** Against `opt-baseline` (`f120411`, `40.43 FPS` median, `26.79 FPS` 1% low, `between_lists = 2.67 ms`, spotless sunset frame), bundling a dedicated `compute_queued` PSO lane + `notify_done()` in `pipeline/make.rs`, 150 µs spin in `queue::watch_values`, 1.5 ms busy-spin in `frame.rs`, and `(cores/2).clamp(2, 8)` `THREAD_PRIORITY_BELOW_NORMAL` + HoL bypass in `dstorage.rs` caused a completely black timed `opt-mA` capture (`frame 2531`, 0 non-zero pixels, `17%` GPU utilization, `1721 ms` frame / `5130 ms` longest stall), worse median/1% lows (`38.23 FPS` median, `24.30 FPS` 1% low), worse `between_lists` (`2.82 ms`, `3.389 ms` in `session.log`), and nearly doubled initial pipeline stalls (`470–545 ms` -> `665–920 ms` including `graphics_no_depth`).
- **Root cause:** Prioritizing compute PSOs ahead of graphics compiles starved `graphics_no_depth`/`graphics_depth` pipelines during scene load, throttling DirectStorage workers at `BELOW_NORMAL` delayed initial world streaming past the timed capture window, and busy-spinning on pacing/frame threads contended for CPU cores needed by shader compile and submission threads.
- **Fix & invariant:** Reverted `crates/victory-gpu/src/pipeline/make.rs`, `crates/victory-gpu/src/queue.rs`, `crates/victory-gpu/src/frame.rs`, and `crates/victory-hle/src/modules/dstorage.rs` back to `f120411`. Never bundle speculative worker caps, busy-spin loops, and pipeline queue prioritization together or starve graphics PSO compilation behind compute PSOs.
- **Verification:** `opt-mA` vs `opt-baseline` 4K Ultra RT benchmark (`frame.png` pixel check, `session.log`, `nvidia-smi`).
- **Avoid:** Capping `dstorage` streaming concurrency at `BELOW_NORMAL`, adding millisecond-scale busy-spin loops on pacing threads, or draining a `compute_queued` PSO lane ahead of `graphics_no_depth` / `graphics_depth` during load.

---

## 2026-12-10 — Milestone B (`card_clock` gating, `drain_held` coalescing, `list::cut` `close_title`, and `CopyBatch` cluster batching) regressed 1% lows and `between_lists` (`opt-mB`)

- **Symptom:** Against `opt-baseline` (`f120411`, `40.43 FPS` median, `40.76 FPS` avg, `26.79 FPS` 1% low, `between_lists = 2.67 ms` / `2.903 ms` over 118 cardzone frames), Milestone B (`opt-mB`) produced spotless sunset visuals (`frame.png`), but was flat on median (`40.52 FPS`) and regressed `avg` (`37.50 FPS`), `1% low` (`15.13 FPS`), and `between_lists` (`3.35 ms` / `3.275 ms` over 96 cardzone frames, including `behind a wait for the copy queue` `0.259 ms` vs `0.228 ms` and `a submission not yet sent` `2.063 ms` vs `1.710 ms`).
- **Root cause:** Deferring Cluster 1's `heap_send` behind `pieces_send` (and `sparse::send` / `copies_behind_tiles`) and `small_send` inside `CopyBatch` delayed when the copy queue kicked off heap DMA relative to submission prep, increasing copy-queue wait time; keeping cut lists parked via `list::cut` `close_title()` + `drain_held` coalescing did not reduce stretch counts (`~99.8` vs `~99.4`) and added close/latency variance.
- **Fix & invariant:** Reverted `crates/victory-gpu/src/host.rs`, `crates/victory-gpu/src/queue.rs`, and `crates/victory-gpu/src/list.rs` back to `f120411`. Keep `heap_send` executing on its own `copy_list` ahead of `pieces_send` so copy-queue work starts as early as possible.
- **Verification:** `opt-mB` vs `opt-baseline` 4K Ultra RT benchmark (`measure.json`, `session.log`, `frame.png` via `read_file`).
- **Avoid:** Batching `heap_send` behind `pieces_send`/`small_send` into a single deferred `CopyBatch`, or bundling four runtime submission changes together when any single deferral can worsen copy-wait overlap.

---

## 2026-12-10 — `VICTORY_SEND_AS_PREPARED_PARTS=2` A/B test regressed 4K FPS and 1% lows vs default `parts=3` (`opt-mC-parts2`)

- **Symptom:** Against clean `opt-baseline` (`f120411`, `VICTORY_SEND_AS_PREPARED_PARTS=3`: `40.43 FPS` median / `24.73 ms`, `40.76 FPS` avg, `26.79 FPS` 1% low, `gfx_q = 25.27 ms`, `between_lists = 2.67 ms`, `10,073` draws), running clean `f120411` with `VICTORY_SEND_AS_PREPARED_PARTS=2` (`opt-mC-parts2`, spotless sunset `frame.png`) dropped to `37.87 FPS` median (`26.41 ms`), `37.94 FPS` avg (`26.36 ms`), `17.67 FPS` 1% low, `gfx_q = 25.86 ms`, and `between_lists = 2.71 ms` (`11,722` draws).
- **Root cause:** Splitting `sendprep` into only 2 parts reduces early GPU/CPU overlap per submission and leaves larger batches waiting behind late preparation.
- **Fix & invariant:** Keep the default `VICTORY_SEND_AS_PREPARED_PARTS = 3` in `crates/victory-gpu/src/host/sendprep.rs`.
- **Verification:** Clean `f120411` runtime A/B benchmark (`opt-mC-parts2` vs `opt-baseline`, `measure.json`, `frame.png` via `read_file`).
- **Avoid:** Lowering `VICTORY_SEND_AS_PREPARED_PARTS` from `3` to `2`.

---

## 2026-12-10 — Recording-time merging of consecutive same-thread title command lists is blocked by per-list submission preludes (`host.rs:9220-9275`, `list.rs`)

- **Finding:** Auditing `host.rs:9220-9275` (`Host::execute_late_group`) alongside `opt-baseline` `cardzones` (`118` frames) confirms that `Host` injects per-list preludes (`prelude_fills`, folded barriers, buffer refreshes, `layouts_submitted()`, and `write_mark` fence-group splits) *between* consecutive title lists at submission time, while true intra-submission gaps between lists on the GPU queue account for `< 0.1 ms`. Nearly all of `between_lists` (`2.903 ms` in `opt-baseline`, `3.020 ms` in `opt-step2-lds-pw`) comes from inter-submission waits (`1.60–1.71 ms` `a submission not yet sent`, `0.51–0.74 ms` `a submission sent and not begun` / `copy queue`, and `~0.46 ms` `VICTORY_CARD_TIMES` timestamp readbacks).
- **Invariant:** Do not share one host `ID3D12GraphicsCommandList` across multiple title `List` recordings; keep `VICTORY_SEND_AS_PREPARED=1` (`parts=3`) and eager `heap_send` intact.

---

## 2026-12-10 — `VICTORY_DIRECT_TABLES=0` (`DATA_STATIC_WHILE_SET_AT_EXECUTE`) gave no GPU win and worsened PSO compile stalls (`opt-step4-dt0`)

- **Symptom:** Against `opt-step4-base` (`8fcedac`, `VICTORY_DIRECT_TABLES=1`: `36.72 FPS` median, `35.50 FPS` avg, `18.55 FPS` 1% low, `gfx_q = 25.675 ms` at `9,792` draws), `VICTORY_DIRECT_TABLES=0` (`table_lists` chunks with `DATA_STATIC_WHILE_SET_AT_EXECUTE`) triggered `164` driver PSO compiles on run 1 (`opt-step4-dt0`: `avg = 5.62 FPS`, `1% low = 1.81 FPS`) and **still** hit late PSO stalls (`1258 ms`, `between_lists = 15.997 ms`, `avg = 13.10 FPS`, `1% low = 0.79 FPS`) on run 2 (`opt-step4-dt0-warm`, `39.15 FPS` median / `25.167 ms` `gfx_q` at `9,377` draws), while top compute/pixel passes stayed flat (`915ed81e` `0.984 -> 1.021 ms`, `8bbcbda6` `0.679 -> 0.754 ms`, `pixel 1cd9bc63` `0.282 -> 0.288 ms`).
- **Root cause:** Blackwell already caches persistent `SLOT_TABLES` reads effectively with `DATA_VOLATILE`, while forcing per-draw `table_lists` scratch chunks adds CPU descriptor/buffer overhead and invalidates/re-creates root-signature PSOs.
- **Fix & invariant:** Keep `VICTORY_DIRECT_TABLES=1` (`direct_tables_enabled()`) on by default in `crates/victory-gpu/src/draw.rs`.
- **Verification:** Clean `8fcedac` prewarmed A/B runs (`opt-step4-base`, `opt-step4-dt0`, `opt-step4-dt0-warm`, `measure.json`, `frame.png` via `read_file`).
- **Avoid:** Disabling `VICTORY_DIRECT_TABLES` to chase `DATA_STATIC_WHILE_SET_AT_EXECUTE` on Blackwell.

---

## 2026-12-11 — Real `D3D12_COMMAND_LIST_TYPE_COMPUTE` queue (`VICTORY_ASYNC_COMPUTE_QUEUE=1`) works cleanly but trails 8-worker single-queue (`opt-step3`)

- **Symptom:** Tested whether offloading title async compute onto a true hardware compute queue improves 4K Ultra RT FPS over default 8-worker single-queue (`opt-step3-base`: `39.32 FPS` median / `25.43 ms`, `gfx_q = 23.93 ms`, `between_lists = 2.04 ms`; warmed `opt-step3-base-warm`: `42.27 FPS` median / `23.66 ms`, `40.36 FPS` avg, `gfx_q = 22.32 ms`, `between_lists = 2.17 ms` at `14,057` draws).
  - Dual-`DIRECT` queue (`VICTORY_SUBRENDER_WORKERS=5`, `opt-step3-w5-direct`): `38.40 FPS` median (`26.04 ms`), `37.13 FPS` avg, `gfx_q = 20.91 ms`, `comp_q = 2.02 ms`, `between_lists = 6.33 ms`, `write-end cuts 0 -> 28`, `wait cuts 1 -> 8`.
  - Real `D3D12_COMMAND_LIST_TYPE_COMPUTE` (`VICTORY_SUBRENDER_WORKERS=5` + `VICTORY_ASYNC_COMPUTE_QUEUE=1`, warmed `opt-step3-w5-async-warm`): `40.85 FPS` median (`24.48 ms`), `40.37 FPS` avg, `27.17 FPS` 1% low, `gfx_q = 21.18 ms`, `comp_q = 2.59 ms`, `between_lists = 4.62 ms`, zero list-close errors and spotless visuals (`frame.png`).
- **Root cause:** Separating `allocators::COMPUTE`, `HostList::list_kind`, `SMALL_LISTS` by kind, omitting `PIXEL_SHADER_RESOURCE` in `HostList::card_constants`, skipping `HostList::twin_out` fullscreen plane passes on compute lists, and sanitizing graphics-only enhanced barrier bits (`barriers::sanitize_compute`) eliminates `0x80004005` close failures and cuts `between_lists` from `6.33 ms` down to `4.62 ms` (`+2.45 FPS` over `w5-direct`). However, GTA VI's async compute switch only moves `~2.0–2.6 ms` (`comp_q`) while keeping heavy ~14 ms compute on the graphics queue, and enabling it requires `VICTORY_SUBRENDER_WORKERS=5` (`5` vs `8` recording threads) plus `8 -> 26` `ExecuteCommandLists`/frame (`between_lists +2.45 ms` and `13.1 + 4.2 ms` cross-queue `WAIT_OTHER`), canceling out the `gfx_q` savings vs 8-worker single-queue (`40.85` vs `42.27 FPS` median).
- **Fix & invariant:** Reverted the `VICTORY_ASYNC_COMPUTE_QUEUE=1` prototype in `crates/victory-gpu/src/{queues,allocators,host,list,barriers}.rs` back to `f6a13e2` and kept the default 8-worker single-queue path.
- **Verification:** `cargo test -p victory-gpu --lib --offline` (115 passed, 0 failed, 2 ignored) and Key West dusk 4K Ultra RT benchmarks (`opt-step3-base`, `opt-step3-w5-direct`, `opt-step3-w5-async`, `opt-step3-w5-async-warm`, `opt-step3-base-warm`).
- **Avoid:** Enabling `VICTORY_SUBRENDER_WORKERS=5` / dual-queue splitting unless the bulk ~14 ms of sync compute can overlap graphics without multiplying submissions and `WAIT_OTHER` stalls.

---

## 2026-12-12 — Step 2 barrier/bind counters & scoped `D3D12_BARRIER_TYPE_BUFFER` A/B (`exp3a`)

- **Finding (`VICTORY_PERF_COUNTERS=1`):** At 4K Ultra RT Key West, per-frame structural counters showed `barriers(calls=881.3, global_calls=530.0, globals_emitted=705.2, redundant=0.0)`, `buf_records(total=1842.8, fed=61.8, shadow=1776.1, unmade=4.8)`, `binds(reuse=0.0, partial=60.5, root_gfx=864.2, root_cs=1328.5, pso_gfx=2549.9, pso_cs=1858.2)`, `indirect(total=7246.2, rect_expand=91.0, bound_split=9.0)`, and `copies(heapfeed_sends=13.7, heapfeed_regions=8522.9, aligned4=8522.9)`.
- **Symptom (`exp3a`):** Resolving the `1,776` dedicated-shadow buffer records/frame via a lock-free `OPENED`-generation thread-local `Weak<Shadow>` cache into scoped whole-buffer `D3D12_BARRIER_TYPE_BUFFER` entries (`barriers.rs`, `shadow.rs`, `host.rs`) rendered cleanly (`115/115` tests, `0` refused), but yielded no GPU speedup on RTX 5080 in warmed paired A/B (`exp3a_on_warm`: `42.81 FPS` median, `42.50 FPS` avg, `30.91 FPS` 1% low, `gfx_q = 22.650 ms`, `between_lists = 2.922 ms` at `11,964` draws vs `exp3a_off` `VICTORY_BUFFER_BARRIERS=0`: `42.90 FPS` median, `42.87 FPS` avg, `36.70 FPS` 1% low, `gfx_q = 22.409 ms`, `between_lists = 2.133 ms` at `9,022` draws).
- **Root cause:** On Blackwell, Enhanced `D3D12_GLOBAL_BARRIER`s with explicit stage `SyncBefore`/`SyncAfter` masks already fence at stage granularity with minimal false stalls, while resolving 1,776 COM pointers/frame and calling `list.keep(&res)` + `Batch` tracking increases CPU/`between_lists` cost and 1% low variance. (Also observed: `--prewarm` finishes pipeline creation before the world fade-in spinner finishes, so benchmark capture harnesses must gate on captured `mean_rgb >= 15.0`, not only `used_pipelines`.)
- **Fix & invariant:** Reverted Step 3A (`barriers.rs`, `host.rs`, `shadow.rs`, `resource.rs`, `draw.rs`) back to `f7b1858`. Keep `D3D12_GLOBAL_BARRIER` translation for `BufferRecord`s and avoid adding `per-list drained_globals` tracking (`redundant=0.0/frame`).

---

## 2026-12-12 — Step 3B root-constant bucket canonicalization regressed shader execution by ~20% (`exp3b`)

- **Symptom:** Padding `D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS` (`Num32BitValues`) up to multiples of 8 dwords (`VICTORY_CANON_ROOTSIG=1` in `pipeline/host.rs`) rendered cleanly (`PSNR=33.96 dB`, `0` refused), but regressed clean FPS and GPU time sharply vs paired control (`exp3b_on_warm`: `34.91 FPS` median, `29.03 FPS` avg, `4.39 FPS` 1% low, `gfx_q = 29.000 ms` at `9,632` draws vs `exp3b_off` `VICTORY_CANON_ROOTSIG=0`: `40.13 FPS` median, `39.27 FPS` avg, `18.13 FPS` 1% low, `gfx_q = 23.300 ms` at `8,480` draws). Nearly every individual shader timed ~19–30% slower (`df11dcd0` `0.413 -> 0.504 ms`, `34fb51b8` `0.370 -> 0.480 ms`, `d4f7cbbb` `0.438 -> 0.536 ms`).
- **Root cause:** On NVIDIA RTX (Blackwell), declaring larger `Num32BitValues` root-constant slots increases hardware root/launch-descriptor allocation per draw and dispatch even when the extra trailing dwords are not written or read by the shader, hurting occupancy and constant prefetching across ~4,000+ PSO switches/frame.
- **Fix & invariant:** Reverted `canonicalize_constant_buckets` from `crates/victory-gpu/src/pipeline/host.rs`. Never pad `Num32BitValues` beyond each shader's exact `user_data_dwords()`.
- **Verification:** Paired same-binary A/B runs (`exp3b_off`, `exp3b_on_cold`, `exp3b_on_warm`, `measure.json`, `frame.png` via `read_file`).

---

## 2026-12-12 — Step 3C hardware VRS (`RSSetShadingRate`) & Phase 2 Tier 2 Adaptive/World VRS on RTX 5080 (`exp3c`, `p2_vrs`)

- **Finding:** Querying `D3D12_FEATURE_DATA_D3D12_OPTIONS6` confirms RTX 5080 exposes `VariableShadingRateTier = 2`, `ShadingRateImageTileSize = 16`, `AdditionalShadingRatesSupported = true`.
- **Same-binary A/B matrix (`p2_vrs_*`, prewarmed 4K Ultra RT):**
  - `p2_vrs_off` (`off`, `12,149` draws): `37.90 FPS` median (`26.38 ms`), `37.64 FPS` avg, `28.11 FPS` 1% low, `gfx_q = 25.769 ms`, `between_lists = 2.280 ms` (`pixel d4f7cbbb` `0.494`, `19acd330` `0.439`, `d9fcb8a4` `0.390`, `47ec4323` `0.390`, `48e74d16` `0.361`, `6318f669` `0.332`).
  - `p2_vrs_adaptive` (`adaptive`, Tier 2 `16x16` SRI, `world` scope, `10,128` draws): `39.54 FPS` median (`25.29 ms`), `33.41 FPS` 1% low, `gfx_q = 24.321 ms` (`-1.448 ms`), `PSNR = 35.2` (clean image).
  - `p2_vrs_adaptive_max` (`adaptive-max`, Tier 2 `16x16` SRI up to `4x4`, `world` scope, `9,978` draws): `40.46 FPS` median (`24.72 ms`), `40.32 FPS` avg, `24.50 FPS` 1% low, `gfx_q = 24.111 ms` (`-1.658 ms`), `between_lists = 2.887 ms`.
  - `p2_vrs_2x2_world` (`2x2` + `VICTORY_VRS_SCOPE=world`, `9,939` draws): **`42.69 FPS` median (`23.43 ms`)**, **`42.09 FPS` avg**, **`33.82 FPS` 1% low**, **`gfx_q = 22.181 ms` (`-3.588 ms`)**, `between_lists = 2.456 ms` (`d4f7cbbb` `0.494 -> 0.224 ms`, `48e74d16` `0.361 -> 0.147 ms`, `6318f669` `0.332 -> 0.074 ms`, `1702071f` `0.185 -> 0.091 ms`) with clean sharp visuals (`frame.png` via `read_file`).
- **Implementation & invariant:** Implemented Tier 2 `16x16` SRI compute generation (`crates/victory-gpu/src/vrs.rs`) from the presented backbuffer + `hdr_color_pass` classification in `pipeline/host.rs` (`targets >= 2 || is_hdr_rt_format`), leaving single-target LDR UI/HUD and depth-only/shadow passes at `1x1` (gated behind `VICTORY_VRS` + `VICTORY_VRS_SCOPE`, currently default `off` awaiting promotion/Phase 2 work).
- **Bubble log note (`diag_bubble`):** Running `dist` with `RUST_LOG=info,victory_gpu::host=debug` prints `INFO` (`sendprep: groups_per_frame=3.34 sent_early_per_frame=1.89 ms_gained_per_frame=0.50`) but suppresses `host::late_line`'s `tracing::debug!` output (`between_lists = 3.313 ms`), so `WHY_*` settle counts need `VICTORY_LATE_INFO` or `victory-core` tracing filter inspection.
- **Phase 2B split-rate VRS & `late_line` / compute findings (`p2b_*`):**
  - `p2b_off_diag` (`off`, `9,000` draws): `39.56 FPS` median, `20.54 FPS` 1% low, `gfx_q = 24.546 ms`, `between_lists = 3.856 ms`. `late_line` showed `10.3–11.8` submissions/frame with **`0.0 settles` and `0.0 ms waiting for the card`** (0 blocking settles, ~0.6 ms present/wait-behind — meaning `a submission not yet sent` is GPU starvation waiting for CPU mid-frame list recording/prep across 10–12 submissions/frame!). Also `df11dcd0`, `888af37a`, `57724872` all run at `groups=[320, 180, 1]` via direct `dispatch`, while `#1` `915ed81e`, `8bbcbda6`, `6697dff1`, `3b471c12` run via `State::indirect` (`ExecuteIndirect`).
  - `p2b_vrs_split_hq` (`2x1` geom / `2x2` hdr, `12,207` draws): `gfx_q = 22.529 ms` (`-2.017 ms`), crisp visuals (`frame.png`).
  - `p2b_vrs_split` (`2x2` geom / `4x4` hdr, `8,416` draws): `41.20 FPS` median, `gfx_q = 21.883 ms` (`-2.663 ms`, `-0.94 ms` below `p2b_vrs_2x2_world` `22.819 ms` at `10,024` draws), `PSNR = 34.09 dB / 43 tiles`, though `4x4` introduces slight stair-stepping on glossy curved silhouettes vs smooth `2x2` (`p2b_vrs_2x2_world` `PSNR = 33.77 dB`). Kept `split`, `split-hq`, and `4x2` gated behind `VICTORY_VRS` in `vrs.rs` + `draw.rs`.

---

## 2026-12-12 — Priority #1 PCIe system-RAM spill audit (`p1_audit_base`) & Priority #2 `scatter.rs` / `heapfeed` slab batching (`p2_scatter`, `p2b_inline_scatter`, `p2b_slab_copy`)

- **Priority #1 finding (`VICTORY_MEM_AUDIT=1`):** Ruled out PCIe system-RAM spills on RTX 5080 (16 GB):
  - `GPUUploadHeapSupported = true`; `strides` (8 MiB), `shifts` (8 MiB), `direct_table` (2.4 MiB), and list scratch (`73 MiB`) all reside in `GPU_UPLOAD` VRAM.
  - Process VRAM usage was `10,534 MB` of `13,650 MB` DXGI budget (`2,262 MB` under `may_place` `12,797 MB` target), with `0` `card_for` / `may_place` denials, `0` placed buffer views outside the fed heap, `0 MB` in `SMALL[0]` / `MAPPED[2]`, and `0.0 MiB` touched per frame in sysmem buffers or sysmem windows (`224–367 MiB/frame` in VRAM).
- **Priority #2 `Host::submit` audit & `scatter.rs` regressions:**
  - `VICTORY_SUBMIT_AUDIT=1` (`p2_base_audit`: `10.1–11.5` submits, `93–96` lists/frame) showed `early_send = 3.1–3.5 ms` + `late_send_sparse = 1.7–3.6 ms` + `steps_preludes = 0.9–1.2 ms` (`copy_send = 2.7–3.4 ms` over `8,500` `CopyBufferRegion`s/frame).
  - Separate `submit_scatter_list` compute scatter (`p2_scatter`, `VICTORY_HEAP_SCATTER=1`) cut `gfx_q` (`23.085 -> 22.764 ms`) and copy-queue waits (`0.215 -> 0.127 ms`), **but** added `13.3` extra `ExecuteCommandLists` WDDM bubbles per frame and regressed `between_lists` (`2.832 -> 3.972 ms`, `+1.140 ms`).
  - Inline prelude `record_scatter_list` at `lists[0]` (`p2b_inline_scatter`, sharing the `send_groups` `ExecuteCommandLists`) stalled `20 s` (`victory-relay: CardWait`) and crashed at world entry (`frame=2375`, `0xC0000005` in `victory-image`) because `scatter` promoted `Shadow::fed` to `UNORDERED_ACCESS` and ended with only a legacy UAV barrier inside the same `ExecuteCommandLists` batch as subsequent title lists (unlike separate `ExecuteCommandLists` implicit `COMMON` decay).
- **Fix & invariant:** Reverted `scatter.rs` and temporary `VICTORY_SUBMIT_AUDIT` hooks cleanly; kept `heapfeed.rs` 2 MiB `UploadSlab` batch-slab packing (`p2b_slab_copy`, reducing ~8,500 per-block staging cuts/COM clones per frame to 1 cut per <=2 MiB slab; `early_send` dropped `3.2 -> 2.45 ms`, `120/120` tests passing, spotless `frame.png`).
- **Avoid:** Tuning `CARD_LEAST`/`CARD_MOST` for non-existent PCIe spills, issuing extra `ExecuteCommandLists` submissions for compute scatter, or mixing `UNORDERED_ACCESS` scatter dispatches into the same `ExecuteCommandLists` call as title lists on `Shadow::fed` without a `COMMON` transition.

---

## 2026-12-12 — Priority #4A same-binary Tier 2 VRS matrix (`adaptive-4x2`, `split-4x2`, `hybrid`, `4x2 world`) & Priority #2 `VICTORY_REFLEX` A/B

- **VRS same-binary A/B matrix (4K Native Ultra RT on RTX 5080, `R32_FLOAT`/`R16_FLOAT` included in `is_hdr_rt_format`):**
  - `p4_vrs_off`: `40.41 FPS` median (`24.75 ms`), `38.12 FPS` avg, `13.79 FPS` 1% low, `12,408` draws, `gfx_q = 22.296 ms`, `between_lists = 3.086 ms`, `top30_px = 4.908 ms`, `181.5 W` avg.
  - `p4_vrs_adaptive4x2` (`adaptive-4x2`, `1x1`/`2x2`/`4x2` SRI): `40.79 FPS` median (`24.52 ms`), `40.53 FPS` avg, `23.15 FPS` 1% low, `9,443` draws, `gfx_q = 22.219 ms`, `top30_px = 4.464 ms` — minimal pixel reduction because foliage/asphalt/tree detail exceeds `0.032`/`0.018` luminance-contrast thresholds across most tiles.
  - `p4_vrs_2x2_warm` (`2x2 world`): `42.19 FPS` median (`23.70 ms`), `41.56 FPS` avg, `22.40 FPS` 1% low, `12,447` draws, `gfx_q = 21.634 ms`, `top30_px = 3.933 ms`, `172.6 W` avg.
  - `p4_vrs_split4x2` (`2x2` geom / `4x2` hdr, `1x1` UI & depth-only): **`43.63 FPS` median (`22.92 ms`), `42.21 FPS` avg**, `19.30 FPS` 1% low, `10,041` draws, `gfx_q = 21.557 ms`, `top30_px = 4.069 ms`, `172.4 W` avg; clean `frame.png`.
  - `p4_vrs_hybrid` (`2x2` geom + `2x2`/`4x4` SRI on HDR): `42.69 FPS` median (`23.43 ms`), `41.80 FPS` avg, `18.11 FPS` 1% low, `9,226` draws, `gfx_q = 21.395 ms`, `top30_px = 3.890 ms`.
  - `p4_vrs_4x2_world` (`4x2 world`, `reflex=off`): `46.18 FPS` median (`21.66 ms`), `44.06 FPS` avg, `17.37 FPS` 1% low, `10,068` draws, `gfx_q = 21.324 ms`, `between_lists = 1.474 ms`, `top30_px = 3.900 ms`.
- **`VICTORY_REFLEX` A/B (`off` vs `on` vs `boost`):** Once warm, `p2_reflex_off_split4x2_warm` (`43.73 FPS` median, `41.78 FPS` avg, `18.75 FPS` 1% low, `gfx_q = 22.329 ms`, `between_lists = 3.680 ms`) vs `p4_vrs_split4x2` (`43.63 FPS`, `42.21 FPS` avg, `2.773 ms`) was flat; `between_lists` variance (`1.47–3.68 ms`) tracks scene traffic/workload rather than `NvAPI_D3D_Sleep`. Cold-run PSO compiles (`4.85 s` at `frame 3073`) explained lower un-warmed `avg` in first-run captures.
- **Fix & invariant:** Promoted `split-4x2` (`2x2` geom / `4x2` HDR, Tier 1 fallback `2x2`/`2x2`, UI/depth `1x1`, opt-out `VICTORY_VRS=off`) as the default in `crates/victory-gpu/src/vrs.rs`; logged activation in `vrs::mode()` and left `VICTORY_REFLEX` default unchanged.
- **Avoid:** Tuning pixel-only shading rates further as a standalone silver bullet — all pixel passes combined represent `~3.9–4.9 ms` out of `~21.3–22.3 ms` `gfx_q`, while unreplaced `compute` passes (`~12–14 ms`) dominate the remaining frame time.

---

## 2026-12-12 — Priority #4B RT build flags (`VICTORY_RT_FAST_TRACE=0`) & RayQuery OMM/SER check (`p4b_rt_fast_build`)

- **Finding:** Paired A/B on committed `dist` binary (`p4b_rt_fast_build`, `VICTORY_RT_FAST_TRACE=0`: `42.66 FPS` median, `41.84 FPS` avg, `gfx_q = 21.939 ms`, `rt_builds = 0.444 ms`, `6d7fe774 = 0.113 ms`, clean `frame.png`) showed no gain over default `VICTORY_RT_FAST_TRACE=1` (`final_default_warm`: `43.22 FPS` median, `42.25 FPS` avg, `gfx_q = 21.285 ms`, `rt_builds = 0.449 ms`, `6d7fe774 = 0.113 ms`). Separately, the 59 RT replacements in `shaders/replace/` execute inline compute `RayQuery` (totaling `0.113 ms` across top-40 passes), not DXR `DispatchRays` pipelines where Shader Execution Reordering (SER) applies, and static opacity micromap baking was out of scope.
- **Fix & invariant:** Keep `VICTORY_RT_FAST_TRACE=1` as the default in `crates/victory-gpu/src/rt.rs`.
- **Avoid:** Switching `PREFER_FAST_TRACE` to `PREFER_FAST_BUILD` on RTX 5080 for `rt_builds` (~0.45 ms).

---

## 2026-12-13 — DLSS Balanced FPS drop & dark squares (`dlss.rs`, `sampler.rs`, `shader_replace.rs`)

- **Symptom:** Balanced DLSS delivered lower-than-expected FPS and produced dark square tiles on characters/lit surfaces (`DLSS` Preset K).
- **Root causes:**
  1. Skipping `2dc364df5d3278b8` / `940c2635dc1312f4` in `shader_replace.rs` fell back to the unoptimized ~3,021-instruction translated DXIL instead of the full-resolution Wave32 HLSL replacements from `778a0d9`.
  2. Feeding the title's FidelityFX reactive mask (`0xD8`) directly into NGX `DLSS.Input.Bias.Current.Color.Mask` under Transformer Preset K produced dark square artifacts on lit surfaces because FSR's mask encoding is not interchangeable with NGX `Bias.Current.Color.Mask`.
  3. Overriding `MaxAnisotropy = 16` and applying negative `MipLODBias` indiscriminately to `CLAMP` samplers quadrupled texture-fetch bandwidth on 4x samplers and biased non-material atlas/shadow/GI/screen-space lookups.
- **Fix & invariant:** Restored `shaders/replace/2dc364df5d3278b8.compute.hlsl` and `940c2635dc1312f4.compute.hlsl` from `778a0d9` (removing the `HALF_RES_GI` skip in `crates/victory-gpu/src/shader_replace.rs`); made `VICTORY_DLSS_REACTIVE` opt-in (`false` by default in `crates/victory-gpu/src/dlss.rs`); restricted DLSS negative `MipLODBias` strictly to wrapping (`D3D12_TEXTURE_ADDRESS_MODE_WRAP`), mipmapped (`max_lod > 1.0`, `mip == 2`) anisotropic non-comparison samplers clamped to `[-1.0, 0.0]` while preserving `self.anisotropy` in `crates/victory-gpu/src/sampler.rs`.
- **Verification:** `cargo test -p victory-gpu --lib --offline` (`123 passed; 0 failed; 2 ignored`), `scripts/build-launcher.ps1`, and `cargo build --profile dist -p victory --bin victory --offline`.
- **Avoid:** Feeding FSR reactive masks directly to NGX `DLSS.Input.Bias.Current.Color.Mask` by default, forcing `16x` anisotropy or negative mip bias on `CLAMP` samplers, or skipping `shaders/replace/` files when a full-resolution optimized replacement already exists.

---

## 2026-12-13 — Radeon Wave32 two-wave RT shadow reductions, PSO SEH safeguard, and remap sync (`amdgen.rs`, `pso_seh.c`, `shaders/replace/`)

- **Symptoms:** Under Wave32 `[WaveSize(32)] [numthreads(64, 1, 1)]` execution, `07c93bfb77fecebb` and `4e816e1ef600ddcf` split each 8x8 tile across two 32-lane waves without combining reductions across both halves, dividing single-wave sums by 64 (`0.015625f`) and checking tile uniformity / sample allocation per half-tile (causing half-tile noise columns and blocky/striped RT shadows); driver shader-compiler read access violations inside `amdxc64.dll` terminated the process during PSO creation; uncoordinated copy-queue remaps on Radeon risked aliasing hazards.
- **Root causes & fixes:**
  1. Combined both Wave32 halves across the 64-lane group via `groupshared` scratch + `GroupMemoryBarrierWithGroupSync()` whenever `WaveGetLaneCount() == 32u` in `shaders/replace/07c93bfb77fecebb.compute.hlsl` and `shaders/replace/4e816e1ef600ddcf.compute.hlsl`, and wrapped diverging material heap indices in `NonUniformResourceIndex(...)` in `shaders/replace/43fc2af1f70920f1.pixel.hlsl`.
  2. Added MSVC SEH read-AV trampoline (`crates/victory-gpu/src/pipeline/pso_seh.c`, `seh.rs`, `VICTORY_PSO_SEH`) around all D3D12 PSO creation calls in `pipeline/host.rs` to log faulting driver modules and return a clean pipeline creation error instead of crashing.
  3. Unified high-performance DXGI adapter selection + AMD capability propagation across `victory-shader/src/emit/host.rs`, `victory-gpu/src/host.rs`, and `apps/victory/src/translate.rs`, gated `b37565055f2f7d3b` by Radeon generation (`VICTORY_AMD_CAR_GLASS`), and added `VICTORY_AMD_REMAP_SYNC` copy-idle wait + barrier sync in `watch.rs` and `texture.rs`.
- **Verification:** Offline `cargo test -p victory-shader -p victory-gpu -p victory-hle --lib --offline` (including live SEH read-AV trampoline recovery test, generation/remap gating tests, and `dxc` compilation check).
- **Avoid:** Assuming `WaveActive*` intrinsics span all 64 lanes of `[numthreads(64,1,1)]` under `[WaveSize(32)]` without an explicit 2-wave LDS combine before dividing by 64 (`0.015625f`).
