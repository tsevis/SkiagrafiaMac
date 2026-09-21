"""Build the macOS application icon for Skiagrafia.

The icon has one job: say what the program does, at 16 points.

What it does is separate an object from a photograph. So the icon is one
object, cut down the middle: the left half is the photograph it came from,
the right half is the mask this pipeline produced from it, flat and hard
edged. The seam between them is the moment of separation.

Both halves are real. `Icon-photograph.png` is the source image and
`Icon-subject.tiff` is the layer the app wrote from it; neither is drawn by
hand. Run this only to regenerate `Resources/AppIcon.icns`; the build copies
the result and does not run the generator.

    python3 Scripts/make-icon.py <photograph> <layer> <out.icns>
"""

from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

SIDE = 1024
SUPERSAMPLE = 2

GROUND_TOP = (31, 34, 41)
GROUND_BOTTOM = (16, 17, 21)
#: The mask half. The blue the pipeline's own SVG uses for a traced object.
MASK = (74, 144, 217)
#: The cut edge, bright enough to read as a deliberate line at small sizes.
SEAM = (255, 255, 255)


def rounded_mask(side: int, radius_fraction: float = 0.2237) -> Image.Image:
    mask = Image.new("L", (side, side), 0)
    ImageDraw.Draw(mask).rounded_rectangle(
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


def subject(photograph: Path, layer: Path, height: int) -> tuple[Image.Image, Image.Image]:
    """The object as it was photographed, and as the pipeline masked it."""
    cut = Image.open(layer).convert("RGBA")
    alpha = np.array(cut)[..., 3]
    ys, xs = np.nonzero(alpha)
    box = (xs.min(), ys.min(), xs.max() + 1, ys.max() + 1)

    photo = Image.open(photograph).convert("RGBA").crop(box)
    cut = cut.crop(box)
    width = max(1, round(cut.width * height / cut.height))
    scaled = (width, height)
    return (
        photo.resize(scaled, Image.Resampling.LANCZOS),
        cut.resize(scaled, Image.Resampling.LANCZOS),
    )


def solid(shape: Image.Image) -> np.ndarray:
    """The object's alpha as a hard, hole-free silhouette.

    A matte carries soft edges and interior speckle -- true to the pipeline,
    and wrong for an icon: at 16 points the speckle reads as noise and the
    soft edge as blur. A mask drawn as a mask has one hard edge.
    """
    alpha = np.array(shape)[..., 3]
    hard = (alpha > 96).astype(np.uint8) * 255
    closed = Image.fromarray(hard).filter(ImageFilter.MaxFilter(5))
    closed = closed.filter(ImageFilter.MinFilter(5))

    # Interior holes are filled. A matte may exclude a screen or a vent that
    # became its own child layer, and a mask drawn with holes in it reads at
    # icon sizes as damage rather than as a mask. Flood from the border: what
    # the background cannot reach is inside the object.
    binary = np.array(closed) > 127
    outside = np.zeros_like(binary)
    frontier = [(0, x) for x in range(binary.shape[1])]
    frontier += [(binary.shape[0] - 1, x) for x in range(binary.shape[1])]
    frontier += [(y, 0) for y in range(binary.shape[0])]
    frontier += [(y, binary.shape[1] - 1) for y in range(binary.shape[0])]
    stack = [(y, x) for y, x in frontier if not binary[y, x]]
    for y, x in stack:
        outside[y, x] = True
    while stack:
        y, x = stack.pop()
        for dy, dx in ((1, 0), (-1, 0), (0, 1), (0, -1)):
            ny, nx = y + dy, x + dx
            if 0 <= ny < binary.shape[0] and 0 <= nx < binary.shape[1]:
                if not binary[ny, nx] and not outside[ny, nx]:
                    outside[ny, nx] = True
                    stack.append((ny, nx))
    return np.where(outside, 0, 255).astype(np.uint8)


def flat(shape: Image.Image, colour: tuple[int, int, int]) -> Image.Image:
    """The shape's silhouette filled flat."""
    alpha = solid(shape)
    filled = np.zeros((*alpha.shape, 4), dtype=np.uint8)
    filled[..., 0], filled[..., 1], filled[..., 2] = colour
    filled[..., 3] = alpha
    return Image.fromarray(filled)


def build(photograph: Path, layer: Path) -> Image.Image:
    side = SIDE * SUPERSAMPLE
    # Large in the plate on purpose: at 16 points the only thing that has to
    # survive is "one object, half of it flat colour", and a small subject on
    # a wide margin loses that before anything else.
    height = int(side * 0.80)
    photo, cut = subject(photograph, layer, height)
    width = photo.width

    canvas = ground(side)
    left = (side - width) // 2
    top = (side - height) // 2
    object_alpha = solid(cut)

    # The photograph, clipped to the object: the left half of the seam.
    seam_x = width // 2
    photo_pixels = np.array(photo)
    photo_pixels[..., 3] = object_alpha
    photo_pixels[:, seam_x:, 3] = 0
    canvas.alpha_composite(Image.fromarray(photo_pixels), (left, top))

    # The mask, flat and hard: the right half.
    mask_half = np.array(flat(cut, MASK))
    mask_half[:, :seam_x, 3] = 0
    canvas.alpha_composite(Image.fromarray(mask_half), (left, top))

    # The cut itself, drawn as a line down the seam inside the object only.
    seam = np.zeros((height, width, 4), dtype=np.uint8)
    thickness = max(3, side // 170)
    seam[:, max(0, seam_x - thickness // 2):seam_x + thickness, :3] = SEAM
    seam[:, max(0, seam_x - thickness // 2):seam_x + thickness, 3] = object_alpha[
        :, max(0, seam_x - thickness // 2):seam_x + thickness
    ]
    canvas.alpha_composite(Image.fromarray(seam), (left, top))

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
    art = build(Path(sys.argv[1]), Path(sys.argv[2]))
    output = Path(sys.argv[3])
    art.save(output.with_suffix(".png"))
    write_icns(art, output)
    print(f"wrote {output} and {output.with_suffix('.png')}")
