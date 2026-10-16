"""Measure mask quality across processing configurations, headlessly.

Drives the installed engine through its JSON protocol (no app window), runs
every image under every configuration, and reports per-configuration totals.

Without ground truth it measures defects that need none: enclosed holes,
the deepest outline pocket relative to the object, stray fragments, layer
counts, warnings and wall time. With ``--ground-truth DIR`` holding
``DIR/<image stem>/<anything>.png`` object masks, it also reports IoU and
Boundary IoU (Cheng et al., 2021) of each ground-truth object against its
best-matching layer, and min(IoU, Boundary IoU) as that paper recommends. A
lone ``silhouette.png`` is compared with the union of every parent layer.

Run it with the core's virtual environment (numpy, OpenCV, Pillow):

    ../skiagrafia/.venv/bin/python Scripts/mask_benchmark.py IMAGE... \\
        --label phone --out /tmp/bench

This is a measuring tool, not a test: it is slow and needs the local models.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
import uuid
from pathlib import Path
from urllib.parse import quote, unquote, urlparse

import cv2
import numpy as np
from PIL import Image

DEFAULT_ENGINE = "/Applications/Skiagrafia.app/Contents/Resources/Engine/run-development-engine.sh"
DEFAULT_CORE = Path(__file__).resolve().parents[2] / "skiagrafia"
#: Every configuration states every quality option, so a change of default in
#: the core's preferences cannot silently change what "baseline" means.
_OFF = {"solidMasks": False, "verifyObjects": False, "refineEdges": False}
CONFIGURATIONS = {
    "baseline": _OFF,
    "solid": {**_OFF, "solidMasks": True},
    "solid+verify": {**_OFF, "solidMasks": True, "verifyObjects": True},
    "edges": {**_OFF, "refineEdges": True},
    "solid+edges": {**_OFF, "solidMasks": True, "refineEdges": True},
}
#: Boundary IoU band width, as a share of the image diagonal (the paper's 2%).
BOUNDARY_FRACTION = 0.02
TERMINAL_KINDS = {"completed", "failed", "cancelled"}


def file_url(path: Path) -> str:
    return "file://" + quote(str(path.resolve()))


def run_engine(engine: str, core: Path, method: str, params: dict) -> list[dict]:
    """One protocol request; returns every event the engine emitted."""
    env = {**os.environ, "SKIAGRAFIA_LEGACY_SOURCE": str(core)}
    request = {"version": "1", "id": str(uuid.uuid4()), "method": method, "params": params}
    proc = subprocess.Popen(
        [engine], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL, text=True, env=env,
    )
    assert proc.stdin is not None and proc.stdout is not None
    proc.stdin.write(json.dumps(request) + "\n")
    proc.stdin.flush()
    events = []
    for line in proc.stdout:
        event = json.loads(line)
        events.append(event)
        if event.get("kind") in TERMINAL_KINDS:
            break
    proc.stdin.close()
    proc.wait(timeout=120)
    return events


def scan_labels(engine: str, core: Path, image: Path, first_only: bool) -> list[str]:
    events = run_engine(engine, core, "scan", {"sourceURL": file_url(image)})
    labels = [c["label"] for c in events[-1].get("candidates") or []]
    return labels[:1] if first_only else labels


def load_mask(path: Path) -> np.ndarray:
    """A binary mask from a layer PNG (alpha) or a ground-truth PNG (luminance)."""
    image = Image.open(path)
    channel = image.getchannel("A") if "A" in image.getbands() else image.convert("L")
    return (np.asarray(channel) > 127).astype(np.uint8)


def hole_pixels(mask: np.ndarray) -> int:
    outside = np.pad(mask, 1).copy()
    cv2.floodFill(outside, None, (0, 0), 1)
    return int((1 - outside[1:-1, 1:-1]).sum())


def deepest_pocket(mask: np.ndarray) -> float:
    """Deepest convexity defect of the largest outline, as a share of its short side."""
    contours, _ = cv2.findContours(mask, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_NONE)
    if not contours:
        return 0.0
    contour = max(contours, key=cv2.contourArea)
    if len(contour) < 4:
        return 0.0
    try:
        defects = cv2.convexityDefects(contour, cv2.convexHull(contour, returnPoints=False))
    except cv2.error:
        return 0.0  # a self-intersecting outline; OpenCV cannot measure it
    if defects is None:
        return 0.0
    short_side = max(1, min(cv2.boundingRect(contour)[2:]))
    return float(defects.reshape(-1, 4)[:, 3].max()) / 256.0 / short_side


def fragments(mask: np.ndarray) -> int:
    count, _ = cv2.connectedComponents(mask, connectivity=8)
    return max(0, count - 2)


def boundary_band(mask: np.ndarray, width: int) -> np.ndarray:
    kernel = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (3, 3))
    eroded = cv2.erode(np.pad(mask, 1), kernel, iterations=width)[1:-1, 1:-1]
    return mask & (1 - eroded)


def iou(a: np.ndarray, b: np.ndarray) -> float:
    union = int((a | b).sum())
    return float((a & b).sum()) / union if union else 1.0


def boundary_iou(a: np.ndarray, b: np.ndarray) -> float:
    width = max(1, round(BOUNDARY_FRACTION * float(np.hypot(*a.shape))))
    return iou(boundary_band(a, width), boundary_band(b, width))


def score(found: np.ndarray, truth: np.ndarray, name: str) -> dict:
    region, boundary = iou(found, truth), boundary_iou(found, truth)
    return {"object": name, "iou": region, "boundaryIou": boundary,
            "minIou": min(region, boundary)}


def ground_truth_scores(
    layer_masks: list[np.ndarray], parent_masks: list[np.ndarray], truth_dir: Path
) -> list[dict]:
    """Each truth mask against its best layer; a lone ``silhouette.png`` against
    the union of every parent layer, since one cut-out covers the whole object."""
    silhouette = truth_dir / "silhouette.png"
    if silhouette.is_file():
        truth = load_mask(silhouette)
        found = np.zeros_like(truth)
        for mask in parent_masks:
            if mask.shape == truth.shape:
                found |= mask
        return [score(found, truth, "silhouette")]
    scores = []
    for truth_path in sorted(truth_dir.glob("*.png")):
        truth = load_mask(truth_path)
        candidates = [m for m in layer_masks if m.shape == truth.shape]
        if not candidates:
            scores.append({"object": truth_path.stem, "iou": 0.0, "boundaryIou": 0.0})
            continue
        best = max(candidates, key=lambda m: iou(m, truth))
        scores.append(score(best, truth, truth_path.stem))
    return scores


def measure_run(events: list[dict], truth_dir: Path | None) -> dict:
    final = events[-1]
    record: dict = {"kind": final.get("kind"), "message": final.get("message")}
    layers = final.get("layers") or []
    record["parents"] = sum(1 for layer in layers if layer.get("role") == "parent")
    record["children"] = sum(1 for layer in layers if layer.get("role") == "child")
    record["warnings"] = [e["message"] for e in events if e.get("kind") == "warning"]
    output_url = (final.get("outputs") or {}).get("outputDirectory")
    masks, parents = [], []
    if output_url:
        output_dir = Path(unquote(urlparse(output_url).path))
        paths = sorted(output_dir.glob("*_mask.png"))
        masks = [load_mask(p) for p in paths]
        parents = [m for p, m in zip(paths, masks, strict=True) if "-part-" not in p.name]
    record["holePixels"] = sum(hole_pixels(m) for m in masks)
    # Parents only: a part may be thin or truly concave, which says nothing.
    record["deepestPocket"] = max((deepest_pocket(m) for m in parents), default=0.0)
    record["fragments"] = sum(fragments(m) for m in masks)
    if truth_dir is not None and truth_dir.is_dir():
        record["groundTruth"] = ground_truth_scores(masks, parents, truth_dir)
    return record


def summarise(results: list[dict]) -> str:
    header = (
        "| configuration | images ok | parents | children | hole px | deepest parent pocket "
        "| fragments | warnings | seconds | mean min(IoU,BIoU) |"
    )
    rows = [header,
            "|---|---|---|---|---|---|---|---|---|---|"]
    for name in CONFIGURATIONS:
        runs = [r for r in results if r["configuration"] == name]
        if not runs:
            continue
        ok = [r for r in runs if r["kind"] == "completed"]
        truth = [s["minIou"] for r in ok for s in r.get("groundTruth", []) if "minIou" in s]
        truth_cell = f"{np.mean(truth):.3f}" if truth else "n/a"
        rows.append(
            f"| {name} | {len(ok)}/{len(runs)} | {sum(r['parents'] for r in ok)} "
            f"| {sum(r['children'] for r in ok)} | {sum(r['holePixels'] for r in ok)} "
            f"| {max((r['deepestPocket'] for r in ok), default=0):.1%} "
            f"| {sum(r['fragments'] for r in ok)} | {sum(len(r['warnings']) for r in ok)} "
            f"| {sum(r['seconds'] for r in runs):.0f} | {truth_cell} |"
        )
    return "\n".join(rows)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("images", nargs="+", type=Path)
    parser.add_argument("--out", type=Path, required=True, help="Where runs and results go")
    parser.add_argument("--label", action="append",
                        help="Confirmed label for every image; repeatable (default: from a scan)")
    parser.add_argument("--all-labels", action="store_true",
                        help="Confirm every scan suggestion instead of only the first")
    parser.add_argument("--configurations", nargs="+", default=list(CONFIGURATIONS),
                        choices=list(CONFIGURATIONS))
    parser.add_argument("--ground-truth", type=Path, help="DIR/<image stem>/*.png object masks")
    parser.add_argument("--engine", default=DEFAULT_ENGINE)
    parser.add_argument("--core", type=Path, default=DEFAULT_CORE)
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    missing = [str(p) for p in args.images if not p.is_file()]
    if missing:
        print(f"Images not found: {', '.join(missing)}", file=sys.stderr)
        return 2
    results = []
    for image in args.images:
        labels = args.label or scan_labels(args.engine, args.core, image, not args.all_labels)
        if not labels:
            print(f"{image.name}: scan suggested nothing; skipped", file=sys.stderr)
            continue
        truth_dir = args.ground_truth / image.stem if args.ground_truth else None
        for name in args.configurations:
            run_dir = args.out / image.stem / name
            run_dir.mkdir(parents=True, exist_ok=True)
            started = time.monotonic()
            events = run_engine(args.engine, args.core, "process", {
                "sourceURL": file_url(image), "confirmedLabels": labels,
                "outputDirectory": file_url(run_dir),
                "processingOptions": CONFIGURATIONS[name],
            })
            record = measure_run(events, truth_dir)
            record.update(image=image.name, labels=labels, configuration=name,
                          seconds=time.monotonic() - started)
            results.append(record)
            print(f"{image.name} [{name}] {record['kind']}: {record['parents']} parents, "
                  f"{record['holePixels']} hole px, {record['seconds']:.0f}s", flush=True)
    (args.out / "results.json").write_text(json.dumps(results, indent=2))
    table = summarise(results)
    (args.out / "summary.md").write_text(table + "\n")
    print(table)
    return 0


if __name__ == "__main__":
    sys.exit(main())
