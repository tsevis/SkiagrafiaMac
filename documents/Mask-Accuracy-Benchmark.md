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

**No ground truth, 4 Macs, first scan label** (128k, g4cube, imac_07_both,
IIsi_with_mon): solid masks took fragments from 143 to 31. Verify objects
dropped one "monitor" on IIsi_with_mon, which was the screen alone (a tiger
picture on it), kept the real monitor, and rejected nothing else.

**iPhone product photo**: solid masks took hole pixels from 1,175 to 0.

## Not yet measured

- BiRefNet as an edge refiner. Its modeling code calls torchvision's
  `deform_conv2d`, which has no MPS kernel, so the offline comparison stopped
  there. Running it needs `PYTORCH_ENABLE_MPS_FALLBACK=1` or the CPU, and
  `einops` and `kornia`, which the core's environment lacks.
- Ten images separate only large differences; the research notes estimate
  100 to 200 images for 1 to 2 IoU points.
