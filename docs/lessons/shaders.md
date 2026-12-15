# Shader & translator lessons

Lessons learned from shader translator (`victory-shader`) changes, DXIL optimization passes, and native HLSL replacements (`shaders/replace/`).

See [`README.md`](./README.md) for the workflow, entry template, and asset policy rules.

---

## 2026-12-06 — Excluding `LEGACY_PLAIN` and `FAST_MATH` from `HOST_FLOAT_DEFAULT` (`17cb545`, `6499e55`)

- **Symptom:** Characters, vehicles, and world surfaces showed dark/black NaN blotches and washed-out/blown-out exposure and tone mapping.
- **Root cause:** `HOST_FLOAT_DEFAULT` in `crates/victory-shader/src/emit/mod.rs` enabled `rdna::LEGACY_PLAIN` (dropping zero/NaN guards on legacy multiplies and `med3`) and `rdna::FAST_MATH` (`fast` on all float ops). Expressions like `0 * inf` evaluated to `NaN` instead of `0`, propagating black spots into lighting and auto-exposure.
- **Fix & invariant:** Restrict `HOST_FLOAT_DEFAULT` to `rdna::MAX_MIN | rdna::LEGACY | rdna::MED3 | rdna::ZERO_SIGN` and keep `strict_fp_insts` and `mul_legacy` NaN/signed-zero guards intact in `crates/victory-shader/src/emit/`.
- **Verification:** `cargo test -p victory-shader` (318 passed) and `VICTORY_CAPTURE` visual verification confirmed clean shading and exposure.
- **Avoid:** Enabling `LEGACY_PLAIN` or global `FAST_MATH` by default, or stripping `mul_legacy` / `strict_fp_insts` guards without full NaN/exposure verification.

---

## 2026-12-08 — Dead `Select` nodes in `Module::narrow_guarded_selects` (`17566dd`)

- **Symptom:** Fire, explosions, and muzzle-flash particle billboards rendered as solid opaque orange/peach rectangles in the HDR scene target (`8f84b28482aaeca9`, `7967b3e8df4315ab`).
- **Root cause:** `Module::narrow_guarded_selects` in `crates/victory-shader/src/emit/bitcode/opt.rs` walked dead `Select` instructions left behind before `drop_dead()` and used stale `uses[u] == 1` counts to rewrite live instruction operands, corrupting volume/flipbook alpha channel extraction.
- **Fix & invariant:** Seed `dead_q` with initially-dead instructions (`uses[id] == 0`), run `drop_dead_uses(...)` before the reverse pass, and skip any `Select` with `uses[s_id] == 0`.
- **Verification:** Added regression test `narrow_guarded_selects_skips_dead_selects` in `victory-shader` and verified clean particle blending in-game.
- **Avoid:** Mutating live IR operands in `opt.rs` passes based on `uses` counts without pruning dead instructions first.

---

## 2026-11-25 — Wave32 dead-lane guard pruning in `resource::Tracer`

- **Symptom:** Dual-source alpha particle and transmissive eye shaders (`ptfx_PS_Transmission_aba1527f`) produced black squares and corrupted blending; `CS_AlphTransmissionPrefilterMip_610a2fad` was dropped under Wave32 `without_early_outs`.
- **Root cause:** `resource::Tracer::descriptor()` and `live()` in `crates/victory-shader/src/resource.rs` omitted per-instruction `lanes.guards[b][i]` when pruning dead join edges, dropping the prefilter dispatch and leaving the transmission buffer zeroed.
- **Fix & invariant:** Enforce per-instruction `lanes.guards[b][i]` during join-edge pruning so guarded accesses on live paths are preserved. Keep `VICTORY_WAVE_WIDE` off due to loop-widening TDR risk.
- **Verification:** `victory-shader` unit suite (281 passed, including `a_guarded_access_excludes_dead_lane_edges_at_a_join`) and `translate --validate --pipelines` across 154 VFX/particle/eye shaders.
- **Avoid:** Pruning CFG edges in `resource::Tracer` without checking per-instruction lane guards, or enabling `VICTORY_WAVE_WIDE` by default.

---

## 2026-11-25 — Restricting typed integer branching to `d16` formats

- **Symptom:** Applying `bufferLoad.i32` / `bufferStore.i32` integer branching to non-`d16` typed buffer loads caused shader regressions.
- **Root cause:** Only `d16` typed loads/stores require the integer-view lowering path (`VIEW_INTEGER` / `VIEW_SIGNED`); general typed loads rely on float format semantics.
- **Fix & invariant:** Restrict typed integer branching strictly to `buffer_load_format_d16_*` and `buffer_store_format_d16_*`.
- **Verification:** Restored clean shading while keeping translator cache compatibility (`made=0`).
- **Avoid:** Broadening typed integer lowering beyond `d16` instructions without validating every affected pipeline.

---

## 2026-12-04 to 2026-12-09 — Reverted `victory-shader` IR and lowering experiments

- **Symptom:** Several compiler/IR optimization experiments either produced visual corruption, failed validation, or regressed uninstrumented FPS after full PSO warmup.
- **Root cause & disposition:**
  - `VICTORY_SHADER_OPT=127` (4-dword scalar buffer loads): no gain and visual glitches.
  - `OCEAN_LDS_UNORDERED`: only changed 6 DXILs and regressed replay frame time (`40.74 -> 45.58 ms`).
  - `nonUniformIndex` handle hoisting in `opt.rs`: regressed live gameplay FPS (`32.6-35.9 fps` baseline).
  - Running `drop_dead()` inside `Module::optimise`'s inner loop: unnecessary/regressive; run `drop_dead()` only at the end of `optimise`.
  - Ping-pong exchange, `ballot_by_bool`, loop-limit elision, and speculative dynamic `setMeshOutputCounts` lowering rewrites in `lower.rs`: regressed clean uninstrumented FPS (`49.5 -> 47.8 fps` aerial) or broke shaders.
- **Fix & invariant:** Reverted all of the above from `crates/victory-shader/`. Keep only verified wins (`HOST_FLOAT_DEFAULT` safe mask, `strict_fp_insts`, branchless `listed_shift` in `406926b`, Phase A1 safe peepholes in `73a5cfd`, `narrow_guarded_selects` fix in `17566dd`).
- **Verification:** Clean uninstrumented FPS benchmarks and `cargo test -p victory-shader`.
- **Avoid:** Keeping `victory-shader` IR passes based solely on unit tests or instrumented `VICTORY_CARD_TIMES` runs—always verify visuals and uninstrumented FPS after cache warmup, since `victory-shader` edits invalidate the ~95k PSO cache.

---

## 2026-12-09 to 2026-12-10 — Foliage & grass HLSL replacement defects (`foliage_mesh_common.hlsli`, `adc5c689`, `89a62261`, `a6a6702e`)

- **Symptom:** Grass jumped around, potted plants/yucca props exploded into giant stretched green triangles when viewed from medium/LOD distance, and palm fronds collapsed into bare sticks (`89a62261`).
- **Root cause:**
  - **Coupled packed meshlets (`447d23b`):** Under `packShift != 0` (LOD1/LOD2 distance switches), `subV`/`subP` and `packV`/`packP` were coupled instead of resolved independently, and `packCount` underflowed (`9d71ad2`).
  - **Unclamped heap slots & address wrap (`88780ab`):** 13+ table texture slots and dynamic buffer/tile/volume slots were read without bounds clamping or `NonUniformResourceIndex`, and 32-bit raw buffer offsets could wrap.
  - **NaNs & wind mismatch:** Unguarded `0/0` in `baseBend` (`a6a6702e`), negative-base `pow(...)` in grass gust math, and skinned wind projection bugs produced NaN vertices.
  - **`groupshared` hoisting regression:** Hoisting trunk pose into `groupshared` regressed foliage GPU time by `+52%` (`1.21 -> 1.85 ms`) and introduced a `sameTrunkPose` local-space rotation bug (reusing `savedTrunkD` when `pR0`/`pR1` rotated around `R2`).
- **Fix & invariant:**
  - Resolve `subP`/`subV` meshlets and `packV`/`packP` independently under `packShift`, and guard `packCount` against underflow (`447d23b`, `9d71ad2`).
  - Clamp all table texture slots (`table_tex_slot` -> `NULL_VIEW_SLOT`) and dynamic slots (`dynamic_slot` -> `TITLE_VIEW_LIMIT` / `VIEW_TITLE_LIMIT`) with `NonUniformResourceIndex` and `safe_addr` (`88780ab`).
  - Guard `baseBend` divisors and `pow` bases against zero/negative inputs.
  - Removed broken `adc5c689b0552cc2` / `89a622617919c92a` variants when distance LOD tests failed until verified clean at all distances.
- **Verification:** Offline DXC compile + live inspection at both close range and LOD trigger distances.
- **Avoid:** Testing foliage mesh shaders only at close range (misses `windFade` and `packShift` LOD1/LOD2 bugs) or leaving descriptor table/dynamic slot indices unclamped.

---

## 2026-12-09 to 2026-12-10 — HLSL replacement (`shaders/replace/`) semantic, lighting, and night/motion pitfalls

- **Symptom:** Multiple native HLSL replacements passed unit/DXC checks (and even static daytime porch captures) yet caused severe in-game corruption under specific lighting, time-of-day, or motion conditions.
- **Root cause & specific shader lessons:**
  - **Stripping `precise` (`36f04a4ed0ad1d9b`, `02737aba304c298a`):** Caused chromatic spikes and failing tiles in daylight DXR/compute passes. Never strip `precise` from translated ray/lighting math.
  - **Deferred lighting & SSS (`tiled_deferred_lighting.hlsli` — `48e74d16`, `1702071f`):** `sssM_scale` using `sss2x` caused `log2(<0) = NaN`, blacking out lit billboards; `lightType == 1` spotlight sign/`conePerp`/`L_diff` and `lightType == 2` `ptShS` broke specular highlights, porch balusters, and rainbow railings.
  - **Vehicle/decal shader (`19acd330`):** Wrong `layerIdxBuf` offsets drove dirt coverage `sCov -> 1.0` (erasing truck paint/livery); reading `baseAO` from `1.0 - tMaskSample.w` (`SV_Target5.w`) instead of `tMaskSample.z` blacked out painted metallic cab/aluminum trim; mismatched `ISG1` masks/registers caused PSO creation refusal.
  - **Night, cloud, froxel, and motion regressions (`v0.9.27` -> `v0.9.28`):** Five newly added `shaders/replace/` compute overrides (`776d835da5ffa646` `CS_Gather_Classified_18` via `gather_classified.hlsli`, `e71c92f2a86c8760` & `6697dff15287e544` via `volumetric_froxel_march.hlsli`, `888af37a584acf98` deferred shadow compaction, and `47608b6c13152cd1`) passed static daytime porch A/B checks (`44-46 dB`) yet caused blocky/noisy night sky & clouds, blocky distant building/street lights, popping trees, and weird fast-motion shadows in real gameplay (`776d835d` also earlier hit inverted `cb1048.x < 1.0f` loop guard, swapped `uav36`/`uav40`, missing `cb635` light-space transform, and wrong `tex705` sampler). Removed all 7 `.hlsl`/`.hlsli` files from tracked `shaders/replace/` in `v0.9.28` (pruned via `PruneStaleShaderReplacements`) so `victory.exe` falls back to verified translator output while investigating mismatches against translated DXIL offline.
  - **Previously rejected/reverted HLSL replacements (do not re-add without full `.ll` DXIL parity + day/night/motion verification):**
    - `55679a0547649d0b`: deleted palm trees and potted plants.
    - `5dc3b25986622949`: turned ocean water dark/desaturated.
    - `1cd9bc634417a981`: white aerial overexposure blowout.
    - `bad01f53f53248e5` & `8f9eb68d0c6dd5cf`: diagonal scene smear/streaks.
    - `43e24028d4a1faef`: dark-blue building tint.
    - `e3bcc5316b65b7b0`: pink railing smear and yellow arm cast.
    - `a53a7977fe762268`: yellow/black shoulder blocks and truck cutout.
    - `577248728544d74b`: global sky/chromatic corruption.
    - `398971d1222d8f95`: character tile artifacts.
    - `c7feccae4e01e454`: sky tile corruption.
    - `4cde906781d9b043`: chromatic spikes and GPU device-removed TDR on live reload.
    - `731a39171b568298`: 4% candidate flicker + 100% chromatic spike.
    - `bc6ca78d5425c179`: high tile MAE diffs.
    - `6318f669e4f17d65`: 94.3% near-black frame corruption.
    - `trace_shadow_rays.hlsli` group: `8x8` blocky shadow artifacts.
    - `7ec122fc` (RTShadow): changed shadow pixels (`PSNR=33.70 dB`, `+0.46 ms`).
    - `3b471c122be79b3e`, `d4f7cbbbf181e452`, `adc5c689b0552cc2`, `89a622617919c92a`: visual corruption or GPU regression.
- **Fix & invariant:** Keep `shaders/replace/` restricted to verified replacements (`2018b94` clean baseline + verified wins). Every HLSL replacement must pass DXIL `.ll` signature/UAV/CB/sampler audit (`0` allocas, matching `ISG1`/`OSG1`, `NonUniformResourceIndex` on dynamic indexing, NaN guards) AND visual verification across daytime, nighttime, motion, and distance LODs.
- **Verification:** Live `VICTORY_DEV_BENCH` A/B checks plus manual day/night/motion/close-vs-far checks before shipping.
- **Avoid:** Merging batch HLSL replacements based only on `dxc` compilation or a single static daytime screenshot.

---

## 2026-12-10 — Default `FAST_MUL_LEGACY` and `FAST_FP` caused HDR NaN/Inf bloom squares

- **Symptom:** Players indoors and near reflective glass/water reported bright pink/magenta specular fireflies and large dark-magenta/black bloom squares spreading across the screen even after `v0.9.28`.
- **Root cause:** Since `6499e55` (`v0.9.24`), `parse_shader_opt` in `crates/victory-shader/src/emit/mod.rs` enabled `FAST_MUL_LEGACY` (`256`) and `FAST_FP` (`512`) by default. Both relied on `may_be_non_finite(..., 2|3)` in `bitcode.rs`, which stops at shallow depth and returns `false` for buffer/texture loads, `sqrt`, `FMad`, and longer arithmetic chains — dropping `v_mul_legacy_f32` (`0 * Inf/NaN -> 0`) and `med3` NaN guards and emitting LLVM `fast` (`nnan ninf`) flags, letting `NaN`/`±Inf` poison HDR render targets and bloom downsampling.
- **Fix & invariant:** Changed `parse_shader_opt` to default to `bitcode::opt::ALL` (keeping `FAST_MUL_LEGACY` and `FAST_FP` strictly opt-in via `VICTORY_SHADER_OPT`). Preserves strict FP/NaN safety across all translated shaders without sacrificing safe `bitcode::opt::ALL` passes.
- **Verification:** `cargo test -p victory-shader --lib` (`77 passed; 0 failed`).
- **Avoid:** Enabling `FAST_MUL_LEGACY` or LLVM `fast` (`nnan`/`ninf`) globally based on bounded-depth static `may_be_non_finite` heuristics.

---

## 2026-12-10 — Live A/B on `v0.9.29` isolated red glare & missing props to post-`v0.9.22` `shaders/replace/` (`v0.9.30`)

- **Symptom:** Even on `v0.9.29` (with `FAST_MUL_LEGACY` and `FAST_FP` disabled), live captures still showed bright red silhouette bloom flares on sunlit edges, sky tile squares, and missing prop geometry (terracotta plant pots missing beneath flower bushes).
- **Root cause:** Live `POST /reload` A/B capture (`base.png` at `161` replacements vs `no_sr.png` at `0` replacements on the same `v0.9.29` `victory.exe`) proved that all red column/mirror bloom flares disappeared and missing terracotta pots returned as soon as `shaders/replace/` was disabled.
- **Fix & invariant:** Rolled `shaders/replace/` cleanly back to the verified `v0.9.22` (`95df637`) baseline in `v0.9.30`, keeping all `victory-gpu` architecture gains, safe `victory-shader` DXIL passes, and launcher stale-shader pruning. Re-adding any post-`v0.9.22` replacement requires per-shader `.ll` parity audit + full visual verification across day/night/motion/props.
- **Verification:** `git diff 95df637 -- shaders/replace/` verified empty; launcher auto-prunes removed `.dxil` files on update.
- **Avoid:** Carrying unverified or partially audited `shaders/replace/` overrides in Stable releases.

---

## 2026-12-13 — Local RT shadow `8x8` square edges (`+ 608u` / `tl_1_288` poolTex1 encoding)

- **Symptom:** With `VICTORY_RT_LOCAL_SHADOWS >= medium` (including vehicle headlights when mounting a car) and DLSS OFF, local RT shadow penumbras showed blocky `8x8` staircase squares on pillars, characters, vehicle doors/mirrors, and ground shadows, while thin shadows nearly vanished.
- **Root cause:** The deferred lighting pixel shader (`48e74d16cbfa45e3`) decodes local shadow pool `poolTex1` strictly as 8-bit linear `0..255` (when `(cbv[128].z & 1u) == 0u`) or `4:4` nibble-packed (when `(cbv[128].z & 1u) == 1u`), never `2:6` packed. The 5 `CS_TraceShadowRays_*` replacements (`96ccb14ef981fd85`, `002e93a6cc2aa355`, `0e64f14fae060d04`, `dbdbf36298727135`, `07c93bfb77fecebb`) and 2 shadow denoisers (`b1eb5db361c10621`, `c07823591d4c66c0`) were writing `2:6` packed (`(min(3, count) << 6) | round(63 * sqrt(v))`) to **both** `poolTex0` (`+ 576u` / `tl_1_128`, also sampled next frame as temporal history `+ 224u`) and `poolTex1` (`+ 608u` / `tl_1_288`). Shadowed edge-tile pixels (`v = 0, count = 3`) encoded as `192` (`~0.753`), erasing edge shadows inside allocated `8x8` tiles.
- **Fix & invariant:** Added `od_pack_local_shadow_u8` / `od_pack_local_shadow_f01` in all 7 replacement shaders so **only** `poolTex1` (`+ 608u` in tracers, `tl_1_288` in denoisers) writes 8-bit linear `0..255` or `4:4` nibble-packed values matching `(pair_flag & 1u)`, while keeping `poolTex0` (`+ 576u`) and `tl_1_128` / `+ 224u` reads strictly `2:6` packed.
- **Verification:** `cargo build --profile dist -p victory --offline` compiled all 7 `.dxil` replacements cleanly; live 4K RT runs (`VICTORY_RT_LOCAL_SHADOWS=ultra` and `medium`, `usable=111`, `refused=0`) confirmed smooth door/mirror/pillar/ground shadows, zero `8x8` squares, and `38.16 FPS` median / `26.204 ms` (`fps_1pct_low=33.38`).
- **Avoid:** Switching `+ 576u` (`poolTex0`) to linear (breaks `2:6` mod-64 decoding in denoiser and `+ 224u` temporal history, causing a bright `8 px` penumbra bar), or altering `_1077.._1079` (`b1eb5db3`) / `_1078.._1080` (`c0782359`), which double as pixel coordinates on the `!_925` / `!_926` path.

---

## 2026-12-14 — Headlight checkerboard stipple & moving-light 9-tap denoiser clipping (`559d9f01`, `4e816e1e`, `b1eb5db3`, `c0782359`)

- **Symptom:** Fine checkerboard / vertical striping and washed penumbras in dynamic car headlights under `VICTORY_RT_LOCAL_SHADOWS=ultra` (`(cbv[128].z & 1u) == 0u`).
- **Root cause:**
  1. `559d9f0184e15fe3` (`CS_TraceShadowRays_Checkerboard`) wrote its reconstructed checkerboard neighbor (`_5997`) to `_5952` and immediately overwrote `_5952` with `_5276`, leaving `_5952 ^ 1u` (50% of every tile) unwritten, lacked `GroupMemoryBarrier()` between `_67[]` LDS writes and reads, and skipped `+ 352u` (`poolTex1`) when `_5279 == 0u`.
  2. `4e816e1ef600ddcf` (`TraceShadowRays_Fullres`) skipped `+ 352u` (`poolTex1`) when `_6296 == 0u`.
  3. `b1eb5db361c10621` and `c07823591d4c66c0` summed 9 lanes (`_4913` / `_4915`, `class == 0 && radius > 10`) without multiplying by `1/9`, clipping soft moving-light penumbras above `1/9` to `1.0`.
- **Fix & invariant:** Write reconstructed checkerboard pixels to `_5952 ^ 1u` with `GroupMemoryBarrier()` before `_67[]` reads and mirror `poolTex1` (`+ 352u`) in both `559d9f01` and `4e816e1e` when linear mode is active; multiply `_5347`/`_5349` by `1/9` in both denoisers.
- **Verification:** Offline DXC compilation via `cargo build --profile dist -p victory --offline` and `cargo test -p victory-gpu --lib shader_replace --offline` passed cleanly; live visual verification deferred to user test per user request.
- **Avoid:** Summing 9 neighbors into `[0..9]` before converting `[0..1]` shadow intensity, or overwriting traced pixel `_5952` with the reconstructed checkerboard neighbor instead of `_5952 ^ 1u`.
