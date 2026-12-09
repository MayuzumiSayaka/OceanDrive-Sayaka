#!/usr/bin/env python3
"""One-command optimization loop CLI for OceanDrive live dev-bench.

Subcommands:
  launch-session   Launch victory.exe parked in 4K Native Ultra RT with dev-bench enabled
  capture-golden   Capture golden PNG, baseline FPS/cardzones JSON, and used_pipelines.txt
  test-shader      Compile HLSL -> live hot-reload -> visual verify -> measure -> auto-revert on FAIL
  test-batch       Test a batch of HLSL shaders; optionally live-bisect on visual FAIL
  profile-top      Rank heaviest GPU passes with replacement status & HLSL metadata
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image, ImageFilter

# Allow importing sibling verify_frame.py
sys.path.insert(0, str(Path(__file__).resolve().parent))
import verify_frame  # noqa: E402

DEFAULT_WORK_DIR = Path(
    r"C:\Users\zizou\OneDrive\Documents\ChatGPT\Ocean Drive\releases\OceanDrive-cpu-opt-20261203"
)
DEFAULT_GAME_EXE = Path(
    r"C:\FG\GTA6.Xbox.v1.0.2.1-CYBERLEEK\game_scarlett_master.exe"
)
DEFAULT_DXC = Path(
    r"C:\Program Files (x86)\Windows Kits\10\bin\10.0.26100.0\x64\dxc.exe"
)
REPO_SHADERS_DIR = Path(__file__).resolve().parents[2] / "shaders" / "replace"

STAGE_TO_PROFILE = {
    "pixel": "ps_6_6",
    "vertex": "vs_6_6",
    "compute": "cs_6_6",
    "mesh": "ms_6_6",
}

STANDARD_4K_ULTRA_RT_ENV = {
    "VICTORY_RESOLUTION": "3840x2160",
    "VICTORY_DLSS": "0",
    "VICTORY_UPSCALER": "off",
    "VICTORY_FRAMEGEN": "0",
    "VICTORY_FSR_FRAMEGEN": "0",
    "VICTORY_FRAME_GENERATION": "off",
    "VICTORY_BVH_QUALITY": "ultra",
    "VICTORY_RT_DIRECTIONAL_SHADOWS": "ultra",
    "VICTORY_RT_LOCAL_SHADOWS": "ultra",
    "VICTORY_RT_LOD_LIGHT_SHADOWS": "on",
    "VICTORY_RT_DYNAMIC_SHADOWS": "on",
    "VICTORY_FRAME_RATE": "1000",
    "VICTORY_FRAME_INTERVAL_MS": "0",
    "VICTORY_DISPLAY": "borderless",
    "VICTORY_AMBIENT": "0.8",
    "VICTORY_HOST_MAX_WAVE": "32",
    "VICTORY_WAIT_PIPELINES": "1",
}


def api_call(port: int, method: str, path: str, payload: dict[str, Any] | None = None, timeout: float = 120.0) -> dict[str, Any]:
    url = f"http://127.0.0.1:{port}{path}"
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Content-Type": "application/json"} if data is not None else {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def parse_hlsl_identity(hlsl_path: Path) -> tuple[str, str, str]:
    """Returns (hash, stage, dxc_profile) from `<hash>.<stage>.hlsl`."""
    name = hlsl_path.name
    if not name.endswith(".hlsl"):
        raise ValueError(f"Expected .hlsl file, got: {name}")
    stem = name[:-5]
    parts = stem.split(".")
    if len(parts) < 2:
        raise ValueError(f"Expected <hash>.<stage>.hlsl, got: {name}")
    shader_hash, stage = parts[0].lower(), parts[1].lower()
    if stage not in STAGE_TO_PROFILE:
        raise ValueError(f"Unsupported stage '{stage}' in {name}")
    return shader_hash, stage, STAGE_TO_PROFILE[stage]


def compile_hlsl(dxc: Path, hlsl_path: Path, out_dxil: Path, profile: str) -> bytes:
    cmd = [
        str(dxc),
        "-nologo",
        "-T",
        profile,
        "-E",
        "main",
        "-HV",
        "2021",
        "-O3",
        "-Qstrip_reflect",
        "-Fo",
        str(out_dxil),
        str(hlsl_path),
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        raise RuntimeError(f"DXC failed for {hlsl_path.name}:\n{proc.stderr or proc.stdout}")
    return out_dxil.read_bytes()


def cmd_launch_session(args: argparse.Namespace) -> int:
    work_dir = Path(args.work_dir)
    victory_exe = work_dir / "victory.exe"
    if not victory_exe.is_file():
        print(f"ERROR: victory.exe not found at {victory_exe}", file=sys.stderr)
        return 1

    env = os.environ.copy()
    env.update(STANDARD_4K_ULTRA_RT_ENV)
    env["VICTORY_DEV_BENCH"] = f"127.0.0.1:{args.port}"
    env["VICTORY_SHADER_REPLACE"] = str(work_dir / "shader-replace")
    if args.prewarm:
        env["VICTORY_PREWARM_MODE"] = args.prewarm

    print(f"Launching {victory_exe} (port={args.port}, prewarm={args.prewarm})...")
    log_path = work_dir / "devbench-session.log"
    log_file = open(log_path, "wb")
    creationflags = 0
    if sys.platform == "win32":
        creationflags = subprocess.CREATE_NEW_PROCESS_GROUP | subprocess.DETACHED_PROCESS
    subprocess.Popen(
        [str(victory_exe), "run", "--execute", str(args.game_exe)],
        cwd=str(work_dir),
        env=env,
        stdout=log_file,
        stderr=subprocess.STDOUT,
        creationflags=creationflags,
        close_fds=True,
    )

    deadline = time.time() + args.timeout
    while time.time() < deadline:
        try:
            st = api_call(args.port, "GET", "/status", timeout=2.0)
            print(
                f"  frame={st['frame']} draws={st['draws']} in_world={st['in_world']} "
                f"replacements={st['loaded_replacements']} used_pipelines={st['used_pipelines']}"
            )
            if st.get("in_world"):
                print("Session ready in world!", flush=True)
                if args.keep_alive:
                    while True:
                        time.sleep(60.0)
                return 0
        except Exception:
            pass
        time.sleep(2.0)

    print("ERROR: timed out waiting for session to enter world (>500 draws/frame)", file=sys.stderr)
    return 1


def build_static_mask(frame_paths: list[Path], out_mask: Path, diff_thresh: float = 16.0) -> float:
    """Builds a grayscale motion mask (255=static compare, 0=moving region excluded)."""
    arrays = [verify_frame.load_rgb(p) for p in frame_paths]
    ref = arrays[0]
    moving = np.zeros(ref.shape[:2], dtype=bool)
    for other in arrays[1:]:
        max_diff = np.abs(other - ref).max(axis=2)
        moving |= max_diff > diff_thresh
    # Erode 1px denoiser speckles before dilating real motion clusters by 10px radius
    moving_u8 = np.where(moving, 255, 0).astype(np.uint8)
    dilated = (
        Image.fromarray(moving_u8, mode="L")
        .filter(ImageFilter.MinFilter(3))
        .filter(ImageFilter.MaxFilter(21))
    )
    mask_arr = 255 - np.asarray(dilated, dtype=np.uint8)
    Image.fromarray(mask_arr, mode="L").save(out_mask)
    kept_pct = float((mask_arr > 0).mean() * 100.0)
    return kept_pct


def cmd_capture_golden(args: argparse.Namespace) -> int:
    out_dir = Path(args.out).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    golden_png = out_dir / "golden.png"
    idle1_png = out_dir / "golden_idle1.png"
    idle2_png = out_dir / "golden_idle2.png"
    static_mask_png = out_dir / "static_mask.png"
    pipelines_txt = out_dir / "used_pipelines.txt"
    baseline_json = out_dir / "baseline.json"

    print(f"Capturing golden frame -> {golden_png}")
    cap = api_call(args.port, "POST", "/capture", {"path": str(golden_png)})
    print(f"  Captured frame {cap['frame']} ({cap['width']}x{cap['height']})")

    api_call(args.port, "POST", "/capture", {"path": str(idle1_png)})
    time.sleep(1.5)
    api_call(args.port, "POST", "/capture", {"path": str(idle2_png)})
    kept_pct = build_static_mask([golden_png, idle1_png, idle2_png], static_mask_png)
    self_chk = verify_frame.verify_frames(
        golden_path=golden_png,
        candidate_path=idle2_png,
        mask_path=static_mask_png,
        ignore_hud=True,
    )
    idle1_png.unlink(missing_ok=True)
    idle2_png.unlink(missing_ok=True)
    print(
        f"  Static mask saved ({kept_pct:.2f}% pixels kept); self-check={self_chk['verdict']} "
        f"(PSNR={self_chk['global']['psnr_db']} dB, failing_tiles={self_chk['failing_tile_count']})"
    )

    print(f"Dumping used pipelines -> {pipelines_txt}")
    dump = api_call(args.port, "POST", "/dump-pipelines", {"path": str(pipelines_txt)})
    print(f"  Dumped {dump['count']} used pipeline keys")

    print(
        f"Measuring baseline (warmup={args.warmup}, clean={args.clean}, card={args.card})..."
    )
    meas = api_call(
        args.port,
        "POST",
        "/measure",
        {
            "warmup_frames": args.warmup,
            "clean_frames": args.clean,
            "card_frames": args.card,
        },
        timeout=180.0,
    )
    baseline_json.write_text(json.dumps(meas, indent=2), encoding="utf-8")
    c = meas["clean"]
    cz = meas.get("cardzones") or {}
    print(
        f"Baseline saved: median={c['fps_median']:.2f} FPS ({c['median_ms']:.2f} ms), "
        f"1%low={c['fps_1pct_low']:.2f} FPS, draws={c['avg_draws']:.0f}, "
        f"gfx_q={cz.get('graphics_queue_ms', 0.0):.2f} ms"
    )
    return 0


def find_shader_ms(meas: dict[str, Any], shader_hash: str) -> float | None:
    cz = meas.get("cardzones")
    if not cz:
        return None
    total = 0.0
    found = False
    for p in cz.get("top_passes", []):
        if p.get("hash") == shader_hash or shader_hash in p.get("name", ""):
            total += float(p.get("ms", 0.0))
            found = True
    return total if found else None


def deploy_and_reload(
    work_dir: Path,
    port: int,
    dxc: Path,
    hlsl_files: list[Path],
) -> tuple[list[tuple[Path, bytes | None]], dict[str, Any]]:
    replace_dir = work_dir / "shader-replace"
    replace_dir.mkdir(parents=True, exist_ok=True)
    backups: list[tuple[Path, bytes | None]] = []
    hashes: list[str] = []

    with tempfile.TemporaryDirectory() as tmp:
        for hlsl in hlsl_files:
            shader_hash, stage, profile = parse_hlsl_identity(hlsl)
            out_dxil = Path(tmp) / f"{shader_hash}.{stage}.dxil"
            new_bytes = compile_hlsl(dxc, hlsl, out_dxil, profile)
            dest = replace_dir / f"{shader_hash}.{stage}.dxil"
            old_bytes = dest.read_bytes() if dest.is_file() else None
            backups.append((dest, old_bytes))
            old_len = len(old_bytes) if old_bytes is not None else 0
            print(
                f"  Compiled {hlsl.name}: {len(new_bytes)} bytes "
                f"(delta: {len(new_bytes) - old_len:+d} bytes)"
            )
            dest.write_bytes(new_bytes)
            hashes.append(shader_hash)

    reload_res = api_call(port, "POST", "/reload", {"hashes": hashes})
    return backups, reload_res


def revert_and_reload(port: int, backups: list[tuple[Path, bytes | None]]) -> dict[str, Any]:
    hashes = []
    for dest, old_bytes in backups:
        hashes.append(dest.name.split(".")[0])
        if old_bytes is None:
            if dest.exists():
                dest.unlink()
        else:
            dest.write_bytes(old_bytes)
    return api_call(port, "POST", "/reload", {"hashes": hashes})


def cmd_test_shader(args: argparse.Namespace) -> int:
    hlsl_path = Path(args.hlsl).resolve()
    golden_dir = Path(args.golden).resolve()
    golden_png = golden_dir / "golden.png"
    default_mask = golden_dir / "static_mask.png"
    mask_path = args.mask.resolve() if args.mask else (default_mask if default_mask.is_file() else None)
    baseline_json = golden_dir / "baseline.json"
    work_dir = Path(args.work_dir)
    shader_hash, stage, _ = parse_hlsl_identity(hlsl_path)

    baseline = json.loads(baseline_json.read_text(encoding="utf-8")) if baseline_json.is_file() else None

    print(f"Testing {hlsl_path.name} ({shader_hash}.{stage})...")
    backups, reload_res = deploy_and_reload(work_dir, args.port, Path(args.dxc), [hlsl_path])
    print(
        f"  Live reload: rebuilt_psos={reload_res['rebuilt_psos']}, "
        f"refused={reload_res['refused_count']}, elapsed={reload_res['elapsed_ms']} ms"
    )
    if reload_res.get("errors"):
        print(f"  Reload errors: {reload_res['errors']}", file=sys.stderr)

    # Let 2 frames settle, then capture
    time.sleep(0.25)
    cand_png = golden_dir / "last_candidate.png"
    diff_png = golden_dir / "last_diff.png"
    api_call(args.port, "POST", "/capture", {"path": str(cand_png)})

    v = verify_frame.verify_frames(
        golden_path=golden_png,
        candidate_path=cand_png,
        diff_out=diff_png,
        mask_path=mask_path,
        ignore_hud=args.ignore_hud,
    )
    print(
        f"  Visual verdict: {v['verdict']} (PSNR={v['global']['psnr_db']} dB, "
        f"MAE={v['global']['mae']}, failing_tiles={v['failing_tile_count']})"
    )

    if v["verdict"] != "PASS":
        print(f"  FAIL reasons: {v['reasons']}")
        print(f"  Diff heatmap saved: {diff_png}")
        print("  Auto-reverting shader and reloading live game...")
        rev = revert_and_reload(args.port, backups)
        print(f"  Reverted cleanly (rebuilt_psos={rev['rebuilt_psos']}, {rev['elapsed_ms']} ms)")
        return 1

    meas = api_call(
        args.port,
        "POST",
        "/measure",
        {
            "warmup_frames": args.warmup,
            "clean_frames": args.clean,
            "card_frames": args.card,
        },
        timeout=180.0,
    )

    after_c = meas["clean"]
    after_cz = meas.get("cardzones") or {}
    before_c = baseline["clean"] if baseline else {}
    before_cz = (baseline.get("cardzones") or {}) if baseline else {}
    before_sh = find_shader_ms(baseline, shader_hash) if baseline else None
    after_sh = find_shader_ms(meas, shader_hash)

    print("\n=== Before vs After ===")
    print(f"  visual_verdict:     {v['verdict']}")
    print(
        f"  shader_ms:          {before_sh if before_sh is not None else 'n/a'} -> "
        f"{after_sh if after_sh is not None else 'n/a'}"
    )
    print(
        f"  graphics_queue_ms:  {before_cz.get('graphics_queue_ms', 0.0):.2f} -> "
        f"{after_cz.get('graphics_queue_ms', 0.0):.2f}"
    )
    print(
        f"  clean_fps_median:   {before_c.get('fps_median', 0.0):.2f} -> "
        f"{after_c['fps_median']:.2f}"
    )
    print(
        f"  clean_fps_1pct_low: {before_c.get('fps_1pct_low', 0.0):.2f} -> "
        f"{after_c['fps_1pct_low']:.2f}"
    )

    if (
        args.auto_revert_on_regress
        and before_cz.get("graphics_queue_ms")
        and after_cz.get("graphics_queue_ms", 0.0) > before_cz["graphics_queue_ms"] + 0.15
    ):
        print("  GPU time regressed; auto-reverting...")
        revert_and_reload(args.port, backups)
        return 2

    return 0


def cmd_test_batch(args: argparse.Namespace) -> int:
    files = [Path(f).resolve() for f in args.hlsl]
    golden_dir = Path(args.golden).resolve()
    golden_png = golden_dir / "golden.png"
    default_mask = golden_dir / "static_mask.png"
    mask_path = args.mask.resolve() if args.mask else (default_mask if default_mask.is_file() else None)
    work_dir = Path(args.work_dir)
    dxc = Path(args.dxc)

    def check_subset(subset: list[Path]) -> bool:
        backups, _ = deploy_and_reload(work_dir, args.port, dxc, subset)
        time.sleep(0.25)
        cand_png = golden_dir / "batch_candidate.png"
        diff_png = golden_dir / "batch_diff.png"
        api_call(args.port, "POST", "/capture", {"path": str(cand_png)})
        v = verify_frame.verify_frames(
            golden_path=golden_png,
            candidate_path=cand_png,
            diff_out=diff_png,
            mask_path=mask_path,
            ignore_hud=args.ignore_hud,
        )
        print(
            f"    Verify: {v['verdict']} (PSNR={v['global']['psnr_db']} dB, "
            f"MAE={v['global']['mae']}, failing_tiles={v['failing_tile_count']})"
        )
        ok = v["verdict"] == "PASS"
        if not ok:
            print(f"    Reasons: {v['reasons']}")
            revert_and_reload(args.port, backups)
        return ok

    print(f"Testing batch of {len(files)} shaders...")
    if check_subset(files):
        print("Batch PASSED visual verification!")
        return 0

    print("Batch FAILED visual verification (auto-reverted).")
    if not args.bisect or len(files) <= 1:
        return 1

    print("Live-bisecting batch to pinpoint faulty shader...")
    lo, hi = 0, len(files)
    while hi - lo > 1:
        mid = (lo + hi) // 2
        left = files[lo:mid]
        print(f"  Bisecting [{lo}:{mid}] ({len(left)} shaders)...")
        if check_subset(left):
            # Left half is clean; revert left before testing right
            lo = mid
        else:
            hi = mid
    print(f"Pinpointed faulty shader: {files[lo]}")
    return 1


def cmd_profile_top(args: argparse.Namespace) -> int:
    work_dir = Path(args.work_dir)
    replace_dir = work_dir / "shader-replace"
    meas = api_call(
        args.port,
        "POST",
        "/measure",
        {"warmup_frames": 10, "clean_frames": 30, "card_frames": args.card},
        timeout=180.0,
    )
    cz = meas.get("cardzones") or {}
    passes = cz.get("top_passes", [])[: args.top]
    print(
        f"{'MS':>7} {'STR':>5} {'REPL':>4} {'LINES':>6} {'FLAGS':<14} {'HASH':<17} NAME"
    )
    print("-" * 90)
    for p in passes:
        h = p.get("hash", "")
        st = p.get("stage", "")
        replaced = bool(h and st and (replace_dir / f"{h}.{st}.dxil").is_file())
        lines = "-"
        flags = []
        if h and st:
            hlsl = REPO_SHADERS_DIR / f"{h}.{st}.hlsl"
            if hlsl.is_file():
                txt = hlsl.read_text(encoding="utf-8", errors="ignore")
                lines = str(txt.count("\n") + 1)
                if "RayQuery" in txt:
                    flags.append("RayQuery")
                if "u252" in txt:
                    flags.append("u252")
        print(
            f"{p['ms']:7.3f} {p['stretches']:5.1f} {'yes' if replaced else 'no':>4} "
            f"{lines:>6} {','.join(flags):<14} {h:<17} {p['name']}"
        )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="OceanDrive Fast Benchmark & Live Hot-Reload Harness")
    parser.add_argument("--port", type=int, default=17777, help="Dev-bench HTTP port (default: 17777)")
    parser.add_argument("--work-dir", type=Path, default=DEFAULT_WORK_DIR)
    parser.add_argument("--dxc", type=Path, default=DEFAULT_DXC)

    sub = parser.add_subparsers(dest="cmd", required=True)

    p_launch = sub.add_parser("launch-session", help="Launch victory.exe in dev-bench mode")
    p_launch.add_argument("--prewarm", default="off", help="VICTORY_PREWARM_MODE (off|lazy|file:<path>|full)")
    p_launch.add_argument("--game-exe", type=Path, default=DEFAULT_GAME_EXE)
    p_launch.add_argument("--timeout", type=int, default=300)
    p_launch.add_argument("--keep-alive", action="store_true", help="Keep launcher alive as a daemon")
    p_launch.set_defaults(func=cmd_launch_session)

    p_gold = sub.add_parser("capture-golden", help="Capture golden PNG, baseline metrics, and used pipelines")
    p_gold.add_argument("--out", required=True, type=Path)
    p_gold.add_argument("--warmup", type=int, default=30)
    p_gold.add_argument("--clean", type=int, default=120)
    p_gold.add_argument("--card", type=int, default=60)
    p_gold.set_defaults(func=cmd_capture_golden)

    p_test = sub.add_parser("test-shader", help="Compile, live hot-reload, verify, and measure one HLSL shader")
    p_test.add_argument("hlsl", type=Path)
    p_test.add_argument("--golden", required=True, type=Path)
    p_test.add_argument("--warmup", type=int, default=30)
    p_test.add_argument("--clean", type=int, default=120)
    p_test.add_argument("--card", type=int, default=60)
    p_test.add_argument("--mask", type=Path, default=None)
    p_test.add_argument("--ignore-hud", action="store_true")
    p_test.add_argument("--auto-revert-on-regress", action="store_true")
    p_test.set_defaults(func=cmd_test_shader)

    p_batch = sub.add_parser("test-batch", help="Test a batch of HLSL shaders with optional live bisect")
    p_batch.add_argument("hlsl", nargs="+", type=Path)
    p_batch.add_argument("--golden", required=True, type=Path)
    p_batch.add_argument("--mask", type=Path, default=None)
    p_batch.add_argument("--ignore-hud", action="store_true")
    p_batch.add_argument("--bisect", action="store_true")
    p_batch.set_defaults(func=cmd_test_batch)

    p_prof = sub.add_parser("profile-top", help="Print ranked table of heaviest GPU passes")
    p_prof.add_argument("--top", type=int, default=30)
    p_prof.add_argument("--card", type=int, default=60)
    p_prof.set_defaults(func=cmd_profile_top)

    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
