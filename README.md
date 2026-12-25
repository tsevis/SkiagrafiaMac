# Skiagrafia for macOS

The local native macOS application for Skiagrafia.

The app uses SwiftUI for its user experience and talks to a locally bundled
engine helper through a versioned JSON Lines protocol. It does not depend on
GitHub or a hosted service at runtime. Existing local Ollama or llama.cpp
installations remain optional engine backends.

How to use it: the [user manual](documents/MANUAL.md).

## Installing a release build

Current version: **0.1.4**, released 25 December 2026. Download
[`Skiagrafia-0.1.4.dmg`](https://github.com/tsevis/SkiagrafiaMac/releases/download/v0.1.4/Skiagrafia-0.1.4.dmg)
from the [v0.1.4 release](https://github.com/tsevis/SkiagrafiaMac/releases/tag/v0.1.4),
which also lists its SHA-256 and the core version to pair it with.

The disk image holds the native app only. It is signed with a Developer ID and
notarized by Apple, but it does **not** contain Python, the ML pipeline or
any model. It drives a local checkout of the Python core, which you install
separately. Without that checkout the app opens but cannot scan or process.

**Requirements**

- A Mac with Apple Silicon (the binary is arm64 only) and macOS 14 or later.
- [`uv`](https://docs.astral.sh/uv/), to create the core's Python 3.13
  environment.
- A local VLM backend for scanning: Ollama, or llama.cpp's `llama-server`.

**1. Install the Python core and its models**

```bash
git clone https://github.com/tsevis/skiagrafia.git ~/skiagrafia
cd ~/skiagrafia
uv sync --locked --group dev
./run.sh
```

Running the core's own app once opens its setup wizard, which downloads the
missing segmentation weights (GroundingDINO, SAM 2.1, VitMatte) and checks
the VLM backend. MLX SAM 3 is optional; the core's README describes where
its files go. Quit the core's app when the wizard reports everything ready.

**2. Install the app**

Open `Skiagrafia-<version>.dmg` and drag `Skiagrafia.app` onto
`Applications`. It opens like any notarized app; macOS asks once to confirm
an app downloaded from the internet.

A build made from this checkout with `Scripts/make-dmg.sh` is only ad-hoc
signed (`Scripts/notarize-dmg.sh` makes the signed, notarized image instead;
it needs the Developer ID identity and notary profile in the keychain). On another Mac, allow it under
**System Settings → Privacy & Security → Open Anyway**, or clear the
download quarantine:

```bash
xattr -dr com.apple.quarantine /Applications/Skiagrafia.app
```

**3. Tell the app where the core is**

A copy in `/Applications` cannot find the core by itself (a build inside
this checkout finds its sibling folder automatically). Point it at your
checkout:

```bash
defaults write local.tsevis.skiagrafia legacySourcePath ~/skiagrafia
```

If your models live outside the core's default models directory, set that
too:

```bash
defaults write local.tsevis.skiagrafia modelsDirectory /path/to/models
```

**4. Check it**

Launch the app. Its startup check lists every component (Python runtime,
core, VLM, model library, MLX SAM 3) and keeps **Process** disabled until
they are ready, naming what is missing. The app never edits the core's
`~/.config/skiagrafia/preferences.json`; backend choices made in its Settings
window apply only to the app.

## Development

```bash
swift build
swift test
swift run SkiagrafiaMac
Scripts/build-app.sh
open .build/Skiagrafia.app
```

The adapter has its own Python tests, which run on the sibling checkout's
environment for the same reason the type check below does:

```bash
cd Engine && python3 -m pytest tests/
```

The engine adapter is type-checked against the local core it calls. The
checker comes from the sibling checkout's existing environment, the same one
the helper itself runs on, rather than from a separate global install:

```bash
cd Engine && ../../skiagrafia/.venv/bin/pyright
```

`Engine/pyrightconfig.json` puts that checkout on the import path, because it
is where the adapter resolves the core at run time. The check therefore needs
the sibling checkout and its locked environment present, which is the same
condition `run-development-engine.sh` already has.

`Scripts/build-app.sh` ad-hoc signs the finished local development bundle after
assembling it, copies the development JSON-Lines helper into
`Contents/Resources/Engine`, and verifies that ad-hoc signature so macOS
LaunchServices can run the rebuilt `.app`. The built `.app` finds that helper
automatically; a helper path in Settings is only an optional local override.
This is not a bundled Python runtime, Developer ID signature, or notarized
distribution build; `Scripts/notarize-dmg.sh` produces the Developer ID
signed, notarized disk image that is published as a release.

The current Single Image slice provides image import and drag-and-drop, a live
semantic scan/review step, confirmed-label processing, actual local mask
overlays, layer previews, manual SAM box prompts, and export status. When the
imported image sits beside the conventional local `skiagrafia_guide.toml`, the
workspace adopts that Domain Guide for both scanning and processing and says so
on screen, because a guide changes what the pipeline proposes and produces.
Scan candidates now carry the child parts the local core identified, and a run
can choose whether to produce SVG, TIFF, or both. The preflight also reports
the Domain Guide presets the local core ships; choosing one supplies that
vocabulary in place of a folder's own guide and fills the selection request
with the preset's wording, which remains editable. Output quality, semantic
effort, child-part discovery and fine-path preservation can be chosen per run
in either workflow; anything left on “From preferences” follows the Python
application's settings, which this app never edits. A development-only headless
adapter calls the existing local Python pipeline and writes its generated SVG,
TIFF, and transparent PNG mask previews to a per-run local Application Support
export directory. Before invoking the legacy pipeline it copies the selected
image into an internal run staging folder, so legacy source- or
working-directory-derived outputs cannot be written beside the user's image or
into the sibling Python checkout. It does not use fake segmentation data.

The Batch workspace is also local-only: choose a folder, explicitly include or
skip each discovered image, add human-confirmed labels, and start processing.
A batch template saved in the Python application can be adopted to propose the
labels, request and settings it recorded; it never decides which images are
included, and anything it asks for that this app does not apply is listed on
screen rather than dropped quietly.
An optional human-written selection request (for example, “only the leftmost
red bag; exclude captions”) guides local semantic interpretation but never
confirms a label or manufactures a mask; the reviewed labels and per-image
Triage remain authoritative and the request is frozen in a new batch manifest.
For an ambiguous included image, its Triage menu can exclude one global label
only for that source; excluding every label records an honest skipped job and
does not manufacture masks or exports. This mirrors the current local Python
curator workflow while retaining the decision in the native batch manifest.
The same Triage menu can select the actual leftmost, rightmost, largest, or
smallest detected instance for a label on one image; this is passed to the
existing Python orchestrator after it detects real instances.
If the chosen folder contains the Python project's conventional
`skiagrafia_guide.toml` Domain Guide, the native helper snapshots that local
guide into the isolated batch and passes it to the real pipeline; a resumed
batch never silently reads a subsequently changed guide file.
The helper copies only that reviewed selection into an isolated batch staging directory,
processes jobs sequentially with the real local pipeline, and writes durable
per-job status and actual SVG/TIFF metadata under the batch output directory.
Quitting the app stops the helper, and the image in progress returns to
pending. Interrupted pending jobs can be resumed; missing completed outputs are never
presented as valid and are queued for processing again. A failed input remains
visible as failed while the remaining inputs continue, and can be retried
explicitly without re-running completed jobs. The Batch view calculates its
throughput and ETA only after an image actually finishes, using local elapsed
time; each completed job can reveal only its validated local output directory.
Up to eight native batch output folders started by the app are retained as recent
entries; opening an existing folder to resume it never changes that list.
Forgetting one removes only that local reference, never any generated output.

At launch the workspace performs a read-only local engine preflight. It shows
the configured/effective segmentation backend and reports compatibility errors
before Process is enabled; it never silently falls back to another backend.
It also separates the semantic VLM route from segmentation: managed-local mode
checks its existing `llama-server` and model/projector pairs without starting a
model; Ollama and externally managed llama.cpp are checked only for a valid
loopback endpoint and are not contacted during preflight.
The Settings window can select `Automatic`, `SAM 2.1`, or `MLX SAM 3` for
segmentation, and `Automatic`, `Ollama`, `llama.cpp`, or `Managed local` for
the semantic VLM route, for the development helper only. Both selections apply
to this app's helper launch and do not edit the sibling Python checkout or
`~/.config/skiagrafia/preferences.json`. `Automatic` means whatever that file
already says. Check Local Engine reports on the route actually in use, not the
one saved in that file.

`swift run` does not assemble an `.app` resource bundle, so set
`SKIAGRAFIA_ENGINE_HELPER` only when running that command directly. The built
development app needs no manual helper-path configuration. For this checkout,
the direct SwiftPM invocation is:

```bash
export SKIAGRAFIA_ENGINE_HELPER="$PWD/Engine/run-development-engine.sh"
swift run SkiagrafiaMac
```

The development adapter reads the sibling local `skiagrafia` checkout, or the
path given by `SKIAGRAFIA_LEGACY_SOURCE`. Its bundled launcher searches upward
from the development `.app` for that sibling checkout and executes that
checkout's existing `.venv/bin/python` directly; it does not install Python,
sync packages, perform source-control, or access a network on its own.

The app retains security-scoped bookmarks for the last batch input folder and
for one explicitly opened external batch folder. This lets a user restore a
previously authorized local folder without trusting arbitrary saved paths.
The app keeps the authorization active while its batch model needs it. The
development build is not sandboxed, so this is forward-compatible authorization
plumbing rather than a claim of sandboxed-helper release support. See
[`documents/Development-and-Release-Bundles.md`](documents/Development-and-Release-Bundles.md)
for the exact packaging boundary.

The sibling checkout's existing Python 3.13 environment is also the default
MLX SAM 3 runtime. When Automatic resolves to MLX or MLX SAM 3 is selected, the
adapter launches a strict local worker from that runtime and returns only its
actual MLX masks. It never substitutes SAM 2.1 for MLX detection or manual
geometric box prompts. Check Local Engine verifies Python, `mlx`, `sam3`, the local source, and
its checkpoint; an optional Settings path (or `SKIAGRAFIA_MLX_PYTHON`) can
override that runtime only when it already exists locally. For a local
development check using SAM 2.1 instead, select `SAM 2.1` in Settings or set
`SKIAGRAFIA_ENGINE_SEGMENTATION_BACKEND=sam2` for that launch.

When MLX SAM 3 returns several real proposals for a manual box, the adapter
selects the one with the highest mask-to-prompt IoU (then model confidence).
An empty result or a mask with no intersection with the drawn box remains an
explicit processing error; it is never turned into a rectangular substitute.

## License

[MIT](LICENSE), except the Tsevis logo and the artwork (the splash image and
everything in `Scripts/artwork`), which are not licensed for reuse: remove or
replace them in modified versions. The Python core and the models are
separate and have their own licences; see the
[core's README](https://github.com/tsevis/skiagrafia#readme).
