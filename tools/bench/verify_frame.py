#!/usr/bin/env python3
"""Automated visual regression & NaN/artifact verifier for OceanDrive.

Compares a candidate PNG against a locked golden reference PNG using both
global metrics (PSNR, MAE, RMSE, % changed) and 64x64 tiled local metrics
(worst-tile MAE, NaN black-blotch clusters, and chromatic/rainbow spikes).

Exits 0 on PASS, 1 on FAIL, and prints a structured JSON report to stdout.
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image, ImageDraw


def load_rgb(path: Path) -> np.ndarray:
    with Image.open(path) as img:
        return np.asarray(img.convert("RGB"), dtype=np.float32)


def build_mask(
    height: int,
    width: int,
    mask_path: Path | None,
    ignore_hud: bool,
) -> np.ndarray:
    mask = np.ones((height, width), dtype=bool)
    if mask_path is not None:
        with Image.open(mask_path) as m_img:
            m_arr = np.asarray(m_img.convert("L"))
            if m_arr.shape != (height, width):
                raise ValueError(
                    f"Mask shape {m_arr.shape} does not match frame {(height, width)}"
                )
            mask &= m_arr > 0
    if ignore_hud:
        # Ignore common HUD corners (minimap bottom-left, tips top-left/right, prompts bottom-right)
        h_top = int(height * 0.08)
        h_bot = int(height * 0.78)
        w_left = int(width * 0.22)
        w_right = int(width * 0.82)
        mask[:h_top, :] = False
        mask[h_bot:, :w_left] = False
        mask[h_bot:, w_right:] = False
    return mask


def verify_frames(
    golden_path: Path,
    candidate_path: Path,
    diff_out: Path | None = None,
    mask_path: Path | None = None,
    ignore_hud: bool = False,
    tile_size: int = 64,
    max_global_mae: float = 3.5,
    min_psnr: float = 34.0,
    max_pct_gt24: float = 1.5,
    max_tile_mae: float = 14.0,
    max_black_blotch_pct: float = 2.0,
    max_chroma_spike_pct: float = 3.0,
) -> dict[str, Any]:
    golden = load_rgb(golden_path)
    candidate = load_rgb(candidate_path)
    if golden.shape != candidate.shape:
        raise ValueError(
            f"Resolution mismatch: golden={golden.shape} vs candidate={candidate.shape}"
        )

    height, width, _ = golden.shape
    mask = build_mask(height, width, mask_path, ignore_hud)
    valid_pixels = int(mask.sum())
    if valid_pixels == 0:
        raise ValueError("Mask excludes all pixels")

    signed_diff = candidate - golden  # (H, W, 3)
    abs_diff = np.abs(signed_diff)
    max_chan_diff = abs_diff.max(axis=2)  # (H, W)

    # Global metrics over masked pixels
    masked_abs = abs_diff[mask]
    global_mae = float(masked_abs.mean())
    global_mse = float((masked_abs ** 2).mean())
    global_rmse = math.sqrt(global_mse)
    global_psnr = (
        99.99 if global_mse <= 1e-12 else float(20.0 * math.log10(255.0 / global_rmse))
    )

    masked_max_diff = max_chan_diff[mask]
    pct_gt8 = float((masked_max_diff > 8.0).mean() * 100.0)
    pct_gt24 = float((masked_max_diff > 24.0).mean() * 100.0)

    # Luminance (Rec.709) for black-blotch (NaN) detection
    g_lum = 0.2126 * golden[:, :, 0] + 0.7152 * golden[:, :, 1] + 0.0722 * golden[:, :, 2]
    c_lum = 0.2126 * candidate[:, :, 0] + 0.7152 * candidate[:, :, 1] + 0.0722 * candidate[:, :, 2]
    black_drop = (g_lum >= 30.0) & (c_lum <= 5.0) & mask

    # Chromatic / rainbow spike detection: large channel imbalance delta
    chan_imbalance = signed_diff.max(axis=2) - signed_diff.min(axis=2)
    chroma_spike = (chan_imbalance > 40.0) & (max_chan_diff > 28.0) & mask

    # Tiled local analysis
    tiles: list[dict[str, Any]] = []
    failing_tiles: list[dict[str, Any]] = []
    reasons: list[str] = []

    for ty in range(0, height, tile_size):
        y1 = min(ty + tile_size, height)
        for tx in range(0, width, tile_size):
            x1 = min(tx + tile_size, width)
            t_mask = mask[ty:y1, tx:x1]
            t_count = int(t_mask.sum())
            if t_count < 64:
                continue
            t_abs = abs_diff[ty:y1, tx:x1][t_mask]
            t_mae = float(t_abs.mean())
            t_max = float(max_chan_diff[ty:y1, tx:x1][t_mask].max())
            t_pct_changed = float((max_chan_diff[ty:y1, tx:x1][t_mask] > 8.0).mean() * 100.0)
            t_black_pct = float(black_drop[ty:y1, tx:x1].sum() * 100.0 / t_count)
            t_chroma_pct = float(chroma_spike[ty:y1, tx:x1].sum() * 100.0 / t_count)

            tile_info = {
                "x": tx,
                "y": ty,
                "w": x1 - tx,
                "h": y1 - ty,
                "tile_mae": round(t_mae, 3),
                "tile_max_diff": round(t_max, 2),
                "pct_changed": round(t_pct_changed, 2),
                "black_blotch_pct": round(t_black_pct, 2),
                "chroma_spike_pct": round(t_chroma_pct, 2),
            }
            tiles.append(tile_info)

            tile_fail_reasons: list[str] = []
            if t_black_pct >= max_black_blotch_pct:
                tile_fail_reasons.append(f"black-blotch {t_black_pct:.1f}%")
            if t_chroma_pct >= max_chroma_spike_pct:
                tile_fail_reasons.append(f"chromatic-spike {t_chroma_pct:.1f}%")
            if t_mae > max_tile_mae:
                tile_fail_reasons.append(f"tile-mae {t_mae:.2f}>{max_tile_mae:.2f}")
            if tile_fail_reasons:
                tile_info["reasons"] = tile_fail_reasons
                failing_tiles.append(tile_info)

    tiles.sort(key=lambda t: (t["black_blotch_pct"] * 10.0 + t["chroma_spike_pct"] * 5.0 + t["tile_mae"]), reverse=True)
    top5_tiles = tiles[:5]

    if global_mae > max_global_mae:
        reasons.append(f"global MAE {global_mae:.3f} > {max_global_mae:.3f}")
    if global_psnr < min_psnr:
        reasons.append(f"global PSNR {global_psnr:.2f} dB < {min_psnr:.2f} dB")
    if pct_gt24 > max_pct_gt24:
        reasons.append(f"pixels >24 delta {pct_gt24:.2f}% > {max_pct_gt24:.2f}%")
    for ft in failing_tiles[:5]:
        reasons.append(f"tile ({ft['x']}, {ft['y']}) {', '.join(ft['reasons'])}")
    if len(failing_tiles) > 5:
        reasons.append(f"... and {len(failing_tiles) - 5} more failing tiles")

    verdict = "PASS" if not reasons else "FAIL"

    if diff_out is not None:
        diff_out.parent.mkdir(parents=True, exist_ok=True)
        amp = np.clip(abs_diff * 4.0, 0.0, 255.0).astype(np.uint8)
        amp[~mask] = (amp[~mask] // 4)
        diff_img = Image.fromarray(amp, mode="RGB")
        if failing_tiles:
            draw = ImageDraw.Draw(diff_img)
            for ft in failing_tiles:
                draw.rectangle(
                    [ft["x"], ft["y"], ft["x"] + ft["w"] - 1, ft["y"] + ft["h"] - 1],
                    outline=(255, 0, 0),
                    width=3,
                )
        diff_img.save(diff_out)

    return {
        "verdict": verdict,
        "golden": str(golden_path),
        "candidate": str(candidate_path),
        "resolution": [width, height],
        "global": {
            "psnr_db": round(global_psnr, 3),
            "mae": round(global_mae, 4),
            "rmse": round(global_rmse, 4),
            "pct_gt8": round(pct_gt8, 3),
            "pct_gt24": round(pct_gt24, 3),
        },
        "failing_tile_count": len(failing_tiles),
        "top_worst_tiles": top5_tiles,
        "reasons": reasons,
        "diff_out": str(diff_out) if diff_out is not None else None,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="OceanDrive visual regression & NaN verifier")
    parser.add_argument("--golden", required=True, type=Path, help="Golden reference PNG")
    parser.add_argument("--candidate", required=True, type=Path, help="Candidate PNG")
    parser.add_argument("--diff-out", type=Path, default=None, help="Output amplified diff heatmap PNG")
    parser.add_argument("--mask", type=Path, default=None, help="Optional grayscale mask PNG (white=compare)")
    parser.add_argument("--ignore-hud", action="store_true", help="Ignore standard HUD corner regions")
    parser.add_argument("--tile-size", type=int, default=64, help="Tile grid size in pixels (default: 64)")
    parser.add_argument("--max-global-mae", type=float, default=3.5)
    parser.add_argument("--min-psnr", type=float, default=34.0)
    parser.add_argument("--max-pct-gt24", type=float, default=1.5)
    parser.add_argument("--max-tile-mae", type=float, default=14.0)
    parser.add_argument("--max-black-blotch-pct", type=float, default=2.0)
    parser.add_argument("--max-chroma-spike-pct", type=float, default=3.0)
    args = parser.parse_args()

    result = verify_frames(
        golden_path=args.golden,
        candidate_path=args.candidate,
        diff_out=args.diff_out,
        mask_path=args.mask,
        ignore_hud=args.ignore_hud,
        tile_size=args.tile_size,
        max_global_mae=args.max_global_mae,
        min_psnr=args.min_psnr,
        max_pct_gt24=args.max_pct_gt24,
        max_tile_mae=args.max_tile_mae,
        max_black_blotch_pct=args.max_black_blotch_pct,
        max_chroma_spike_pct=args.max_chroma_spike_pct,
    )
    print(json.dumps(result, indent=2))
    return 0 if result["verdict"] == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
