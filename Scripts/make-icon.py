"""Build the macOS application icon for Skiagrafia.

Skiagrafia is the Greek for outlining -- drawing a thing by its shadow. The
icon says exactly that: one real silhouette this pipeline cut out of a
photograph, with the same shape repeated behind it in flat colour, receding.
The foreground shape is the picture; the ones behind it are the trace.

The source is a layer the application itself produced, not an illustration
made elsewhere. Run this only to regenerate `Scripts/artwork/AppIcon.iconset`
and `Resources/AppIcon.icns`; the build copies the .icns and does not run it.

    python3 Scripts/make-icon.py <layer.tiff> <out.icns>
"""

from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw

# Drawn large and reduced: the corner radius and the silhouette edges are
# curves, and PIL fills neither with anti-aliasing of its own.
SUPERSAMPLE = 4
SIDE = 1024

GROUND_TOP = (24, 27, 34)
GROUND_BOTTOM = (12, 13, 17)
# The receding traces, front to back. Sampled from the corpus this app was
# built for: the reds of a letterpress collage, cooling as they fall away.
TRACES = [
    ((214, 64, 42), 0.92),
    ((150, 46, 38), 0.62),
    ((92, 38, 44), 0.38),
    ((54, 34, 46), 0.22),
]
# How far each trace steps, as a fraction of the icon side.
STEP = 0.052


def rounded_mask(side: int, radius_fraction: float = 0.2237) -> Image.Image:
    """macOS's squircle, close enough at icon sizes: a large-radius square."""
    mask = Image.new("L", (side, side), 0)
    draw = ImageDraw.Draw(mask)
    draw.rounded_rectangle(
        (0, 0, side - 1, side - 1), radius=int(side * radius_fraction), fill=255
    )
    return mask


def ground(side: int) -> Image.Image:
    top = np.array(GROUND_TOP, dtype=np.float32)
    bottom = np.array(GROUND_BOTTOM, dtype=np.float32)
    ramp = np.linspace(0, 1, side, dtype=np.float32)[:, None, None]
    pixels = top[None, None, :] * (1 - ramp) + bottom[None, None, :] * ramp
    return Image.fromarray(
        np.repeat(pixels.astype(np.uint8), side, axis=1), mode="RGB"
    ).convert("RGBA")


def silhouette(shape: Image.Image, colour: tuple[int, int, int], opacity: float) -> Image.Image:
    """The shape's alpha, filled flat. A trace carries no detail of its own."""
    alpha = np.array(shape)[..., 3].astype(np.float32) * opacity
    flat = np.zeros((*alpha.shape, 4), dtype=np.uint8)
    flat[..., 0], flat[..., 1], flat[..., 2] = colour
    flat[..., 3] = alpha.astype(np.uint8)
    return Image.fromarray(flat)


def build(layer_path: Path) -> Image.Image:
    side = SIDE * SUPERSAMPLE
    source = Image.open(layer_path).convert("RGBA")
    alpha = np.array(source)[..., 3]
    ys, xs = np.nonzero(alpha)
    shape = source.crop((xs.min(), ys.min(), xs.max() + 1, ys.max() + 1))

    # The stack must fit with its traces, so the foreground shape is sized
    # against what is left after the steps, not against the whole plate.
    steps = len(TRACES)
    margin = 0.105
    usable = 1.0 - 2 * margin - STEP * steps
    height = int(side * usable)
    width = max(1, int(shape.width * height / shape.height))
    shape = shape.resize((width, height), Image.Resampling.LANCZOS)

    canvas = ground(side)
    # The stack leans up and left, so the whole group -- not the front shape
    # -- is what sits in the middle of the plate.
    left = (side - width) // 2 + int(side * STEP * steps / 2)
    top = (side - height) // 2 + int(side * STEP * steps / 2)
    step = int(side * STEP)

    # Back to front, so the nearest trace overlaps the one behind it.
    for index, (colour, opacity) in reversed(list(enumerate(TRACES, start=1))):
        canvas.alpha_composite(
            silhouette(shape, colour, opacity), (left - step * index, top - step * index)
        )
    canvas.alpha_composite(shape, (left, top))

    canvas.putalpha(rounded_mask(side))
    return canvas.resize((SIDE, SIDE), Image.Resampling.LANCZOS)


def write_icns(icon: Image.Image, destination: Path) -> None:
    with tempfile.TemporaryDirectory() as temporary:
        iconset = Path(temporary) / "AppIcon.iconset"
        iconset.mkdir()
        for size in (16, 32, 128, 256, 512):
            icon.resize((size, size), Image.Resampling.LANCZOS).save(
                iconset / f"icon_{size}x{size}.png"
            )
            icon.resize((size * 2, size * 2), Image.Resampling.LANCZOS).save(
                iconset / f"icon_{size}x{size}@2x.png"
            )
        destination.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            ["iconutil", "--convert", "icns", "--output", str(destination), str(iconset)],
            check=True,
        )


if __name__ == "__main__":
    layer = Path(sys.argv[1])
    output = Path(sys.argv[2])
    art = build(layer)
    art.save(output.with_suffix(".png"))
    write_icns(art, output)
    print(f"wrote {output} and {output.with_suffix('.png')}")
