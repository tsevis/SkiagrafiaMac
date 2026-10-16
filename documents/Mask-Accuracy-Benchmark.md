# Mask accuracy benchmark

`Scripts/mask_benchmark.py` runs images through the installed engine headlessly
(the JSON protocol, no app window) under several processing configurations and
reports defects that need no ground truth: hole pixels, the deepest outline
pocket of a whole object, stray fragments, layer counts, warnings and time.
Given ground-truth masks it also reports IoU, Boundary IoU (Cheng et al. 2021,
band 2% of the image diagonal) and min(IoU, BIoU).

```bash
../skiagrafia/.venv/bin/python Scripts/mask_benchmark.py IMAGE... --out DIR \
    [--label phone | --all-labels] [--configurations baseline solid solid+verify] \
    [--ground-truth GT_DIR]
```

`GT_DIR/<image stem>/silhouette.png` is compared with the union of every parent
layer; any other `*.png` there is matched to its best single layer.

## Ground truth available on disk

The EveryMac set (`/Volumes/A4 BASIC/01 EXPERIMENTS/2026/APPLE50/EVERY MAC JPG`)
has 37 cut-out PNGs whose alpha covers between 5% and 95% of the frame. Flattened
onto white, the alpha is a whole-object ground truth. They are small (about
200 px on the short side) and their alpha is hard (no soft edge pixels).

## Measurements, 2026-10-16

Engine at skiagrafia `main` after the verify-objects merge; Qwen3-VL-8B for
scan, MLX SAM 3; Apple Silicon (chip not recorded).

**Ground truth, 10 EveryMac cut-outs, all scan labels confirmed** (140, se,
aniversary, 210, lisa, IIvx, 2400, pg3s, IIcx, p550):

| configuration | mean min(IoU, BIoU) | fragments | hole px (all layers) | seconds |
|---|---|---|---|---|
| baseline | 0.387 | 235 | 57,188 | 280 |
| solid masks | 0.432 | 94 | 52,073 | 275 |

Solid masks raised IoU and Boundary IoU on all ten images. Boundary IoU is the
weak side: 0.18 to 0.78 per image at baseline. `aniversary.png` scores IoU 0.53
and BIoU 0.01 under both configurations and needs a look.

**Ground truth, all 37 EveryMac cut-outs, all scan labels**: solid masks scored
higher than baseline on all 36 images where both runs completed; mean
min(IoU, BIoU) 0.389 → 0.443, paired difference +0.054 (bootstrap 95% CI
0.043 to 0.065). The 37th (165.png) failed under solid masks on a
self-intersecting outline; fixed since.

**Refine edges (BiRefNet, band merge)**: offline on the ten-image set, mean
Boundary IoU 0.387 → 0.455, better on nine of ten (aniversary.png got worse).
On top of solid masks it adds nothing further (0.453). End to end through the
engine on 140, se and 210 it reproduced the offline numbers exactly (BIoU
0.505→0.608, 0.685→0.793, 0.629→0.773) at 12 to 20 s more per image: about
7 s to load BiRefNet, then 0.8 s per object on MPS.

On all 37 cut-outs, paired (the core's refiner applied to the same baseline
masks, so the labels are identical): mean Boundary IoU 0.391 → 0.462, IoU
0.896 → 0.911, paired difference in min(IoU, BIoU) +0.071 (bootstrap 95% CI
0.058 to 0.084). Better on 35, worse on 2 (aniversary 0.013 → 0.008, blueg3
0.441 → 0.417). The part count differs between runs because the vision
model proposes different part names each time, with or without it.

**No ground truth, 4 Macs, first scan label** (128k, g4cube, imac_07_both,
IIsi_with_mon): solid masks took fragments from 143 to 31. Verify objects
dropped one "monitor" on IIsi_with_mon, which was the screen alone (a tiger
picture on it), kept the real monitor, and rejected nothing else.

**iPhone product photo**: solid masks took hole pixels from 1,175 to 0.

## Ground truth that is not the object

Two cut-outs have alpha that is not just the object:

- `aniversary.png`: the alpha covers the grey oval backdrop behind the
  Twentieth Anniversary Mac, not the computer. The pipeline cuts the computer,
  speaker and keyboard correctly; nearly all of its "missed" pixels are the
  backdrop. Excluded from the set.
- `blueg3.png`: the alpha includes the shadow on the floor, which no object
  cut includes. Kept, but it caps that image's score. Its top edge is white
  on a white background, where edge refinement takes in slightly too much
  (Boundary IoU 0.441 → 0.417), a real weakness.

Without `aniversary.png`: solid masks +0.055 min(IoU, BIoU) on 35 paired
images (0.400 → 0.455, 95% CI 0.045 to 0.066), better on all 35; edge
refinement +0.073 on 36 (0.402 → 0.475, 95% CI 0.060 to 0.086), better on
35, worse on blueg3.

## What the numbers above measure: the mask, not the TIFF (2026-10-16)

Every figure above compares the binary layer mask (`*_mask.png`). That mask
is what VTracer traces into the SVG (`core/orchestrator.py`, `trace(layer.mask)`).
The TIFF a person receives carries VitMatte's alpha instead, computed from a
trimap around that mask, and it behaves differently:

| on 36 cut-outs (no aniversary), baseline | mean min(IoU, BIoU) |
|---|---|
| binary mask (SVG) | 0.402 |
| TIFF alpha > 127 | 0.511 |

Paired on the delivered TIFF alpha:

- solid masks: −0.003 (95% CI −0.007 to +0.001), better on 14 of 35, worse
  on 19; parent-layer hole pixels 23,390 → 22,332. No gain on the TIFF.
- edge refinement, six images (140, se, 210, lisa, IIcx, 9150), explicit
  settings: +0.0002 (95% CI −0.040 to +0.031); identical mean 0.678. It does
  remove holes from the TIFF: parent-layer hole pixels 8,752 → 2.

So both options improve the SVG outline; the TIFF's accuracy is VitMatte's.

## One pixel inside

On those six images the mask's missed pixels sit mostly one pixel inside the
true edge. Growing the mask by one pixel: SAM 0.524 → 0.714, edge-refined
0.636 → 0.693; two pixels is worse (0.613, 0.519). Every ground-truth image
here is a ~200 px cut-out with hard alpha, so the offset may belong to how
those were cut or to upscaling tiny images, not to the pipeline. Not applied
until it is measured on ground truth at ordinary resolution.

The `baseline` configuration used to send no options, which became "solid
masks and edge refinement on" when those turned default. Configurations now
state every option explicitly.

## Not yet measured

- Ten images separate only large differences; the research notes estimate
  100 to 200 images for 1 to 2 IoU points.
