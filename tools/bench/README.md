# OceanDrive Fast Benchmark, Live Shader Hot-Reload & Visual Verification Harness

Iterate on HLSL shader optimizations in **~1–3 seconds** without rebooting GTA VI, and test `victory-shader` compiler changes in **~30–45 seconds** with scene-only pipeline warming.

## Components

1. **Scene-Only Pipeline Warming (`VICTORY_PREWARM_MODE`)**
   - `VICTORY_PREWARM_MODE=off` (or `lazy`): skip pre-queuing the 95,413 historical pipelines on boot; compile pipelines on demand as the scene binds them.
   - `VICTORY_PREWARM_MODE=file:<path>`: pre-queue only the 32-hex pipeline keys or 16-hex shader hashes listed in `<path>`.
   - `VICTORY_RECORD_USED_PIPELINES=<path>`: periodically dumps all pipeline keys actually executed during the session.

2. **Live Dev-Bench HTTP Controller (`VICTORY_DEV_BENCH=127.0.0.1:17777`)**
   - Completely inactive with zero runtime overhead when unset.
   - `GET /status` — current frame, draws/frame, `in_world`, loaded/refused replacements, used pipeline count.
   - `POST /reload` — re-reads `VICTORY_SHADER_REPLACE`, re-translates changed shaders, rebuilds only affected live PSOs, and swaps them atomically at the next frame boundary.
   - `POST /measure` — runs warmup + clean uninstrumented FPS window (`cardzones` OFF) + optional `cardzones` GPU breakdown window (`cardzones` ON).
   - `POST /capture` — deterministic full-resolution backbuffer PNG capture.
   - `POST /dump-pipelines` — writes used pipeline keys to disk for `VICTORY_PREWARM_MODE=file:<path>`.

3. **Automated Visual Verifier (`tools/bench/verify_frame.py`)**
   - Global metrics: PSNR, MAE, RMSE, `% pixels > 8` and `> 24`.
   - `64x64` tiled local metrics: worst-tile MAE, NaN black-blotch cluster detection, and chromatic/rainbow spike detection.
   - Outputs an amplified diff heatmap PNG with red bounding boxes around failing tiles.

4. **One-Command CLI (`tools/bench/harness.py`)**
   ```powershell
   # 1. Boot once with lazy prewarm + dev-bench enabled
   python tools/bench/harness.py launch-session --prewarm off --port 17777

   # 2. Park at your benchmark scene and capture golden PNG + baseline + used_pipelines.txt
   python tools/bench/harness.py capture-golden --out C:\tmp\bench-golden

   # 3. Iterate on a shader in ~2 seconds (compiles, hot-reloads, verifies visually, measures, auto-reverts on FAIL)
   python tools/bench/harness.py test-shader shaders/replace/<hash>.pixel.hlsl --golden C:\tmp\bench-golden

   # 4. Test a batch and live-bisect on visual failure
   python tools/bench/harness.py test-batch shaders/replace/*.hlsl --golden C:\tmp\bench-golden --bisect

   # 5. Inspect heaviest GPU passes
   python tools/bench/harness.py profile-top --top 30
   ```
