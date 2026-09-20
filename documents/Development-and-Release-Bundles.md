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

## Not completed by this repository

No release packaging action is simulated by the development build. In
particular, this repository does not contain:

- a relocatable embedded Python runtime and its fully signed native packages;
- bundled MLX/SAM assets or model checkpoints;
- a Developer ID Application certificate, hardened-runtime entitlements, or
  a signing identity;
- notarization credentials, a notarization submission, or a stapled ticket;
- a completed sandbox authorization validation for the external helper.

A real release bundle must supply those assets and credentials, sign every
nested executable/native library with the appropriate Developer ID identity,
enable the required hardened-runtime configuration, pass offline validation,
then submit and staple notarization. Until that work exists, the correct
release state is “development-only ad-hoc build”, not “signed and notarized”.
