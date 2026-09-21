"""Build the splash key art for Skiagrafia.

Like the icon, it has one job: say what the program does.

It reads left to right. On the left is a photograph, whole and untouched. In
the middle the objects in it begin to lift away, each carrying the outline
the pipeline traced around it. On the right they have come free altogether
and are flat masks, which is what the program actually writes to disk.

Everything is real: `keyart-source.png` is the photograph, and every shape
lifted off it is a layer this pipeline produced from that photograph. The
picture is the program's own output, and the process it shows is the one it
performs.

    python3 Scripts/make-keyart.py <run-directory> <source.png> <out.png>
"""

from __future__ import annotations

import glob
import sys

import numpy as np
from PIL import Image, ImageFilter

W, H = 2048, 807
GROUND = (16, 18, 23)
OUTLINE = (255, 255, 255)


def solid(alpha: np.ndarray) -> np.ndarray:
    """A hard, hole-free silhouette from a soft matte."""
    hard = (alpha > 96).astype(np.uint8) * 255
    closed = Image.fromarray(hard).filter(ImageFilter.MaxFilter(5))
    return np.array(closed.filter(ImageFilter.MinFilter(5)))


def outlined(tile: Image.Image, width: int = 5) -> Image.Image:
    """The tile with the traced edge drawn around it."""
    alpha = solid(np.array(tile)[..., 3])
    grown = np.array(Image.fromarray(alpha).filter(ImageFilter.MaxFilter(width * 2 + 1)))
    edge = np.clip(grown.astype(np.int16) - alpha.astype(np.int16), 0, 255).astype(np.uint8)
    ring = np.zeros((*edge.shape, 4), dtype=np.uint8)
    ring[..., 0], ring[..., 1], ring[..., 2] = OUTLINE
    ring[..., 3] = edge
    out = Image.fromarray(ring)
    out.alpha_composite(tile)
    return out


def shadow(tile: Image.Image) -> Image.Image:
    """A soft drop for one layer, so it reads as standing off the ground."""
    alpha = solid(np.array(tile)[..., 3])
    dark = np.zeros((*alpha.shape, 4), dtype=np.uint8)
    dark[..., 3] = alpha
    return Image.fromarray(dark).filter(ImageFilter.GaussianBlur(9))


def fade(image: Image.Image, opacity: float) -> Image.Image:
    pixels = np.array(image).astype(np.float32)
    pixels[..., 3] *= opacity
    return Image.fromarray(pixels.astype(np.uint8))


def main() -> None:
    run, source_path, out = sys.argv[1], sys.argv[2], sys.argv[3]

    layers = []
    for path in sorted(glob.glob(f"{run}/*_object-*.tiff")):
        if "all-objects" in path:
            continue
        image = Image.open(path).convert("RGBA")
        alpha = np.array(image)[..., 3]
        ys, xs = np.nonzero(alpha)
        if len(xs) < 4000:
            continue
        tile = image.crop((xs.min(), ys.min(), xs.max() + 1, ys.max() + 1))
        if tile.height < 120 or tile.width < 60:
            continue
        layers.append((tile.height, tile))
    layers.sort(key=lambda item: item[0], reverse=True)
    tiles = [tile for _h, tile in layers]
    print(f"{len(tiles)} usable layers")

    canvas = Image.new("RGBA", (W, H), (*GROUND, 255))

    # The photograph, whole, filling the left. It is what everything to the
    # right came out of, so it is shown intact and at full strength.
    photo = Image.open(source_path).convert("RGBA")
    scale = H / photo.height
    photo = photo.resize((round(photo.width * scale), H), Image.Resampling.LANCZOS)
    canvas.alpha_composite(photo, (0, 0))

    # It falls away to the right, so the separated pieces have ground to
    # stand on rather than sitting on top of the picture they came from.
    veil = np.zeros((H, W, 4), dtype=np.float32)
    xs = np.linspace(0, 1, W)[None, :]
    veil[..., :3] = np.array(GROUND, dtype=np.float32)
    veil[..., 3] = 255 * np.clip((xs - 0.17) / 0.30, 0, 1) ** 0.85
    canvas.alpha_composite(Image.fromarray(veil.astype(np.uint8)))

    # The middle rank: still photographic, but lifted and traced.
    def place(tile: Image.Image, height: int, centre: tuple[int, int], image: Image.Image) -> None:
        ratio = height / tile.height
        drawn = image.resize(
            (max(1, round(image.width * ratio)), height), Image.Resampling.LANCZOS
        )
        canvas.alpha_composite(drawn, (centre[0] - drawn.width // 2, centre[1] - height // 2))

    lifting = tiles[:3]
    for index, tile in enumerate(lifting):
        place(tile, 268, (int(W * 0.395) + index * 138, int(H * 0.40) + index * 96), outlined(tile))

    # The right rank: the same objects, free of the photograph and standing
    # apart with their own shadows.
    #
    # In colour, not as flat silhouettes. A mask is how the pipeline holds an
    # object internally; what it hands back is a layer with its own pixels and
    # its own transparency, and that is the thing worth showing. Drawn flat
    # and blue they read as damage rather than as output.
    freed = tiles[3:11]
    columns, rows = 4, 2
    left = int(W * 0.615)
    span = (W - left - 90) // columns
    for index, tile in enumerate(freed[: columns * rows]):
        column, row = index % columns, index // columns
        centre = (left + column * span + span // 2, int(H * 0.30) + row * 330)
        place(tile, 196, (centre[0] + 9, centre[1] + 11), fade(shadow(tile), 0.55))
        place(tile, 196, centre, tile)

    # The corner the lockup stands in, darkened so white type stays legible
    # over the photograph without dimming the whole picture.
    scrim = np.zeros((H, W, 4), dtype=np.float32)
    ys = np.linspace(0, 1, H)[:, None]
    xs2 = np.linspace(0, 1, W)[None, :]
    down = np.clip((ys - 0.42) / 0.58, 0, 1) ** 1.2
    leftward = np.clip(1.25 - xs2 * 2.6, 0.0, 1.0)
    scrim[..., 3] = 255 * np.clip(down * leftward, 0, 1) * 0.95
    canvas.alpha_composite(Image.fromarray(scrim.astype(np.uint8)))

    # The studio mark, composited rather than laid out: as a view beside the
    # type it was given a zero-width proposal and drew nothing at all. 26pt
    # from the left and 22pt from the bottom of a 660pt-wide splash, which is
    # what SplashView's markInset and markBottom must agree with.
    mark = Image.open("Sources/SkiagrafiaMac/Resources/TVDLogo.png").convert("RGBA")
    scale = W / 660.0
    height = int(51 * scale)
    width = max(1, round(mark.width * height / mark.height))
    canvas.alpha_composite(
        mark.resize((width, height), Image.Resampling.LANCZOS),
        (int(26 * scale), H - int(22 * scale) - height),
    )

    canvas.convert("RGB").save(out, quality=95)
    print(f"wrote {out} {canvas.size}")


if __name__ == "__main__":
    main()
