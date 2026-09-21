"""Build a plain placeholder icon for Skiagrafia.

Deliberately unambitious. Three attempts at an icon that illustrated what the
program does were all worse than nothing: at icon sizes the picture became
noise, and a clever idea nobody can read is not a clever idea. This holds the
place until the studio draws the real one.

A flat plate and one letterform, nothing else. Sigma for skiagrafia --
σκιαγραφία, the Greek for outlining -- set large enough to read at 16 points
and inset enough not to touch the corners.

To replace it with real artwork, drop a 1024x1024 PNG in as
`Resources/AppIcon.png` and run `write_icns` on it, or simply replace
`Resources/AppIcon.icns` directly: the build copies that file and does not
run this script.

    python3 Scripts/make-icon.py <out.icns>
"""

from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

SIDE = 1024
SUPERSAMPLE = 2

#: Graphite, slightly warm. Dark enough that white type carries, plain enough
#: that it reads as a placeholder rather than as a decision.
PLATE_TOP = (58, 60, 66)
PLATE_BOTTOM = (38, 39, 44)
MARK = (247, 247, 249)

FONT_CANDIDATES = (
    "/System/Library/Fonts/HelveticaNeue.ttc",
    "/System/Library/Fonts/Helvetica.ttc",
    "/Library/Fonts/Arial Unicode.ttf",
)


def plate(side: int) -> Image.Image:
    """A flat plate with a very slight vertical grade, in macOS's squircle."""
    top, bottom = PLATE_TOP, PLATE_BOTTOM
    rows = []
    for y in range(side):
        t = y / max(1, side - 1)
        rows.append([round(top[i] * (1 - t) + bottom[i] * t) for i in range(3)])
    image = Image.new("RGB", (side, side))
    draw = ImageDraw.Draw(image)
    for y, colour in enumerate(rows):
        draw.line([(0, y), (side, y)], fill=tuple(colour))

    rounded = image.convert("RGBA")
    mask = Image.new("L", (side, side), 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        (0, 0, side - 1, side - 1), radius=int(side * 0.2237), fill=255
    )
    rounded.putalpha(mask)
    return rounded


def load_font(size: int) -> ImageFont.FreeTypeFont:
    for candidate in FONT_CANDIDATES:
        if Path(candidate).is_file():
            try:
                return ImageFont.truetype(candidate, size)
            except OSError:
                continue
    # Better a legible default than no icon at all.
    return ImageFont.load_default(size)


def build() -> Image.Image:
    side = SIDE * SUPERSAMPLE
    canvas = plate(side)
    draw = ImageDraw.Draw(canvas)

    # Sized against the plate rather than guessed, and positioned from the
    # glyph's own measured box: a letter centred on its line box sits low,
    # because the box hangs space below the baseline that Sigma does not use.
    font = load_font(int(side * 0.62))
    box = draw.textbbox((0, 0), "Σ", font=font)
    width, height = box[2] - box[0], box[3] - box[1]
    draw.text(
        ((side - width) / 2 - box[0], (side - height) / 2 - box[1]),
        "Σ",
        font=font,
        fill=MARK,
    )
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
    art = build()
    output = Path(sys.argv[1])
    art.save(output.with_suffix(".png"))
    write_icns(art, output)
    print(f"wrote {output} and {output.with_suffix('.png')}")
