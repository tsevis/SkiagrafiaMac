# Development and Release Bundle Boundaries

## What `Scripts/build-app.sh` builds today

The script creates `.build/Skiagrafia.app`, copies these development adapter
files into `Contents/Resources/Engine`, and ad-hoc signs the result:

- `run-development-engine.sh`
- `skiagrafia_engine.py`
- `mlx_sam3_worker.py`

At runtime, the app finds `run-development-engine.sh` automatically unless a
developer deliberately supplies `SKIAGRAFIA_ENGINE_HELPER` or the optional
Settings override. The launcher searches upward from the development bundle
for the sibling local `skiagrafia` checkout, then executes that checkout's
already existing `.venv/bin/python`. It does not create or sync an environment,
or include that checkout, Python, MLX, SAM 3 source, model checkpoints, VLMs,
or model downloads.

The bundle is therefore a **development integration artifact**, not a
redistributable app. If the sibling checkout, its pre-existing Python 3.13
environment, or required local models are absent, preflight reports the real
blocking component. MLX SAM 3 uses that same local core runtime by default and
requires its `mlx` dependency, the local MLX source, and its checkpoint. A
Settings path may override the runtime only when it already exists locally. It
never silently changes to SAM 2.1.

## Folder authorization and batch recovery

The app records macOS security-scoped bookmarks for only two user-selected
folders: the most recent batch input and an explicitly opened existing batch.
It resolves a bookmark before restoring it and discards unusable/stale data.
Access stays active in the batch model while the folder is in use. Batch
processing itself continues to use the helper's isolated staged inputs and its
durable manifest; bookmarks do not make arbitrary paths in a manifest trusted.

This is safe persistence for local selections. It has not been qualified as a
sandboxed nested-helper authorization design. A future sandboxed build must
verify that the signed helper receives the appropriate scoped access for every
source read and batch-resume path on supported macOS versions.

## Signed and notarized disk image

`Scripts/notarize-dmg.sh` turns the release build into a distributable disk
image. It runs `Scripts/build-app.sh release`, re-signs every Mach-O in
`.build/Skiagrafia.app` bottom-up with the Developer ID Application identity,
hardened runtime and a secure timestamp (never `--deep`), builds
`.build/Skiagrafia-<version>.dmg` from a 755 staging folder with an
`Applications` link, signs the image, submits it to the Apple notary service,
staples the ticket, and asks Gatekeeper about both the image and the app inside
it. `--sign-only` stops before the submission.

Credentials stay in the keychain: the signing identity's private key and the
`crewlistr-notary` notarytool profile. The script holds neither.

## Not completed by this repository

Only the native app shell is signed and notarized. The disk image still
carries the development adapter described above, so a notarized app is not a
self-contained one. This repository does not yet contain:

- a relocatable embedded Python runtime and its fully signed native packages;
- bundled MLX/SAM assets or model checkpoints;
- a sandboxed engine helper, its entitlements, or a completed sandbox
  authorization validation for it.

Until those exist, a notarized build still needs the sibling `skiagrafia`
checkout, its Python environment and local models on the machine that runs it,
and preflight reports whichever of them is missing.
