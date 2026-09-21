"""Key art for Skiagrafia, drawn from the program's own output.

Skiagrafia means outlining -- drawing a thing by its shadow. The picture is
the separation itself: real layers this pipeline produced from one photograph,
lifted off the plate and set down again with air between them.

Nothing here is illustrated. Every silhouette is a mask the app wrote.
"""
from __future__ import annotations

import glob
import sys

import numpy as np
from PIL import Image

RUN, OUT = sys.argv[1], sys.argv[2]
W, H = 2048, 807
GROUND = (16, 18, 23)

layers = []
for path in sorted(glob.glob(f"{RUN}/*_object-*.tiff")):
    if "all-objects" in path:
        continue
    image = Image.open(path).convert("RGBA")
    alpha = np.array(image)[..., 3]
    ys, xs = np.nonzero(alpha)
    if len(xs) < 1500:
        continue
    box = (xs.min(), ys.min(), xs.max() + 1, ys.max() + 1)
    tile = image.crop(box)
    # Prefer tall, solid shapes: letters read, specks do not.
    if tile.height < 60 or tile.width < 24:
        continue
    layers.append((tile.height, tile))

layers.sort(key=lambda item: item[0], reverse=True)
print(f"{len(layers)} usable layers")


def band(canvas, tiles, height, baseline, opacity, overlap, phase):
    """One rank of silhouettes, scaled to a common height and overlapping."""
    x = phase
    index = 0
    while x < W + height and tiles:
        tile = tiles[index % len(tiles)]
        index += 1
        ratio = height / tile.height
        drawn = tile.resize(
            (max(1, int(tile.width * ratio)), height), Image.Resampling.LANCZOS
        )
        if opacity < 1:
            faded = np.array(drawn).astype(np.float32)
            faded[..., 3] *= opacity
            drawn = Image.fromarray(faded.astype(np.uint8))
        canvas.alpha_composite(drawn, (int(x), int(baseline - height)))
        x += drawn.width * overlap


canvas = Image.new("RGBA", (W, H), (*GROUND, 255))
tall = [tile for _h, tile in layers]

# Four receding ranks. Far ones are smaller, dimmer and higher up; the front
# rank is large enough to be read as type rather than as texture.
band(canvas, tall[16:], 118, 236, 0.20, 0.96, -50)
band(canvas, tall[9:], 196, 380, 0.36, 0.94, -140)
band(canvas, tall[4:], 308, 570, 0.60, 0.92, -230)
# The front rank is held to the right half: the lockup needs quiet ground on
# the left, and a frieze that runs edge to edge leaves nowhere to stand.
band(canvas, tall[:7], 452, 800, 1.00, 0.88, 780)

# A light cool wash so the far ranks sit back, not a curtain over everything.
wash = np.zeros((H, W, 4), dtype=np.float32)
for y in range(H):
    t = 1.0 - y / H
    wash[y, :, :3] = np.array(GROUND, dtype=np.float32)
    wash[y, :, 3] = 255 * (t ** 2.2) * 0.45
canvas.alpha_composite(Image.fromarray(wash.astype(np.uint8)))

# A scrim only where the lockup sits, bottom-left.
# A corner scrim, heaviest where the lockup sits and gone by mid-frame, so
# white type stays legible without dimming the picture.
scrim = np.zeros((H, W, 4), dtype=np.float32)
ys = np.linspace(0, 1, H)[:, None]
xs = np.linspace(0, 1, W)[None, :]
down = np.clip((ys - 0.34) / 0.66, 0, 1) ** 1.25
left = np.clip(1.18 - xs * 2.1, 0.0, 1.0)
scrim[..., 3] = 255 * np.clip(down * (0.34 + 0.66 * left), 0, 1) * 0.94
canvas.alpha_composite(Image.fromarray(scrim.astype(np.uint8)))

canvas.convert("RGB").save(OUT, quality=95)
print("wrote", OUT, canvas.size)
