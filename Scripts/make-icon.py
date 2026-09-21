"""Build the macOS application icon for Skiagrafia.

The icon has one job: say what the program does, at 32 points.

What it does is take an object out of a photograph. So the icon is exactly
that: the photograph, with an object-shaped hole punched through it, and the
object itself lying beside the hole it came from. Nothing else -- no type, no
device, no second meaning.

Both parts are real. `Icon-photograph.png` is the source image and
`Icon-subject.tiff` is the layer the app wrote from it.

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

#: What shows through the hole. Dark, so the cut reads as depth at any size.
VOID = (13, 14, 18)


def rounded_mask(side: int, radius_fraction: float = 0.2237) -> Image.Image:
    mask = Image.new("L", (side, side), 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        (0, 0, side - 1, side - 1), radius=int(side * radius_fraction), fill=255
    )
    return mask


def solid(alpha: np.ndarray) -> np.ndarray:
    """A hard, hole-free silhouette from a soft matte."""
    hard = (alpha > 96).astype(np.uint8) * 255
    closed = Image.fromarray(hard).filter(ImageFilter.MaxFilter(5))
    closed = closed.filter(ImageFilter.MinFilter(5))

    binary = np.array(closed) > 127
    outside = np.zeros_like(binary)
    stack = []
    for y in range(binary.shape[0]):
        for x in (0, binary.shape[1] - 1):
            if not binary[y, x] and not outside[y, x]:
                outside[y, x] = True
                stack.append((y, x))
    for x in range(binary.shape[1]):
        for y in (0, binary.shape[0] - 1):
            if not binary[y, x] and not outside[y, x]:
                outside[y, x] = True
                stack.append((y, x))
    while stack:
        y, x = stack.pop()
        for dy, dx in ((1, 0), (-1, 0), (0, 1), (0, -1)):
            ny, nx = y + dy, x + dx
            if 0 <= ny < binary.shape[0] and 0 <= nx < binary.shape[1]:
                if not binary[ny, nx] and not outside[ny, nx]:
                    outside[ny, nx] = True
                    stack.append((ny, nx))
    return np.where(outside, 0, 255).astype(np.uint8)


def build(photograph: Path, layer: Path) -> Image.Image:
    side = SIDE * SUPERSAMPLE
    cut = Image.open(layer).convert("RGBA")
    alpha_full = np.array(cut)[..., 3]
    ys, xs = np.nonzero(alpha_full)
    box = (xs.min(), ys.min(), xs.max() + 1, ys.max() + 1)
    piece = cut.crop(box)
    shape = solid(np.array(piece)[..., 3])

    # The object is drawn large: at 32 points the only thing that has to
    # survive is one shape and the hole beside it.
    target = int(side * 0.62)
    ratio = target / max(piece.width, piece.height)
    drawn = (max(1, round(piece.width * ratio)), max(1, round(piece.height * ratio)))
    piece = piece.resize(drawn, Image.Resampling.LANCZOS)
    shape_image = Image.fromarray(shape).resize(drawn, Image.Resampling.LANCZOS)

    # The photograph fills the plate, cropped around where the object was.
    photo = Image.open(photograph).convert("RGBA")
    scale = side / min(photo.width, photo.height)
    photo = photo.resize(
        (max(side, round(photo.width * scale)), max(side, round(photo.height * scale))),
        Image.Resampling.LANCZOS,
    )
    photo = photo.crop((0, 0, side, side))

    # Blurred and darkened. The photograph has to read as "a photograph" and
    # nothing more: in focus it competes with the two shapes that carry the
    # meaning, and at 32 points the whole plate turns to noise.
    photo = photo.filter(ImageFilter.GaussianBlur(side // 110))
    dimmed = np.array(photo).astype(np.float32)
    dimmed[..., :3] *= 0.62
    photo = Image.fromarray(dimmed.astype(np.uint8))

    # The hole, up and left; the object, down and right of it. The offset is
    # what says the one came out of the other.
    # Far enough apart to read as two things. Closer than this and the hole
    # and the object merge into one dark blob at small sizes.
    offset = int(side * 0.115)
    hole_at = ((side - drawn[0]) // 2 - offset, (side - drawn[1]) // 2 - offset)
    piece_at = ((side - drawn[0]) // 2 + offset, (side - drawn[1]) // 2 + offset)

    canvas = photo.copy()

    # Punch it: where the shape is, the photograph is replaced by the void.
    void = Image.new("RGBA", (side, side), (*VOID, 0))
    stamp = np.zeros((side, side), dtype=np.uint8)
    hx, hy = hole_at
    stamp[hy:hy + drawn[1], hx:hx + drawn[0]] = np.array(shape_image)
    void.putalpha(Image.fromarray(stamp))
    canvas.alpha_composite(void)

    # An inner shadow along the top edge of the hole, so it reads as a hole
    # rather than as a dark sticker laid on top.
    lip = Image.fromarray(stamp).filter(ImageFilter.GaussianBlur(side // 150))
    lip_pixels = np.array(lip).astype(np.int16)
    shifted = np.roll(lip_pixels, side // 90, axis=0)
    inner = np.clip(np.minimum(stamp.astype(np.int16), shifted) - 40, 0, 255).astype(np.uint8)
    shade = np.zeros((side, side, 4), dtype=np.uint8)
    shade[..., 3] = (inner * 0.55).astype(np.uint8)
    canvas.alpha_composite(Image.fromarray(shade))

    # The object's own drop, then the object.
    drop = Image.new("RGBA", (side, side), (0, 0, 0, 0))
    drop_stamp = np.zeros((side, side), dtype=np.uint8)
    px, py = piece_at
    drop_stamp[py:py + drawn[1], px:px + drawn[0]] = np.array(shape_image)
    drop.putalpha(Image.fromarray(drop_stamp))
    drop = drop.filter(ImageFilter.GaussianBlur(side // 70))
    faded = np.array(drop).astype(np.float32)
    faded[..., 3] *= 0.62
    canvas.alpha_composite(
        Image.fromarray(faded.astype(np.uint8)), (int(side * 0.012), int(side * 0.016))
    )

    hard_piece = np.array(piece)
    hard_piece[..., 3] = np.array(shape_image)
    # A few degrees, so it reads as lifted off rather than slid sideways.
    lifted = Image.fromarray(hard_piece).rotate(
        -7, resample=Image.Resampling.BICUBIC, expand=True
    )
    canvas.alpha_composite(
        lifted,
        (piece_at[0] - (lifted.width - drawn[0]) // 2,
         piece_at[1] - (lifted.height - drawn[1]) // 2),
    )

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
