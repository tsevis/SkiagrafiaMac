# MLX SAM 3 returned no detections for 38% of a real corpus — resolved

**Status: solved.** The batch that produced 89 zero-layer results now returns
231 of 231 with no empty results, and the adapter gained no fallback. What
follows is the resolution first, then the original brief kept as the record of
what was measured before it was understood.

## The answer

SAM 3 scores a text prompt with two heads: a probability per object query, and
**one presence scalar for the whole image** saying whether the phrase describes
anything in it. The bundled processor multiplies them and thresholds the
product, so a low presence value discards every query at once — including
correct ones.

Measured across the 231-image corpus for the label `computer`: the best query
probability was 0.478–0.949 on the 89 failing images against 0.631–0.989 on the
142 that worked, which is the same range. Presence was 0.0015–0.1034 against
0.022–0.970. Rendering the best query's mask on a failing image shows accurate
segmentation sitting behind the veto.

The proof that the gate is global rather than per-detection: pasting
`g4cube.png` beside `128k.png` on one canvas lifts presence from 0.0026 to
0.9363, and the query over the *unchanged* cube pixels then scores 0.472
instead of 0.0021.

**The fix** keeps presence as the primary gate. Only when it rejects an entire
image for an operator-confirmed label does a bounded rescue keep the single
best-localised query, above a new `sam3_localization_confidence` preference
(0.65, below the weakest genuine subject measured at 0.702). A label the model
suggested rather than one the operator confirmed sets `requirePresence` and
keeps the strict rule — without that, this corpus accepts "printer" on
`g4cube` at 0.901 and "mouse" on `imac_dal` at 0.946. It lives in new core
modules `models/sam3_scoring.py` and `models/sam3_grounding.py`; the vendored
`mlx_sam3` tree is untouched because `mozaix` shares it.

No MLX version involvement, so the `mlx==0.31.2` pin is untouched.

## Where this brief was wrong

**It pointed at the wrong file.** The brief sent the reader to
`models/mlx_sam3.py` in the core. `Engine/mlx_sam3_worker.py` does not use it:
the worker had its own MLX path, so fixing the core alone would have changed
nothing in the batch. The worker now takes `--core-directory` and imports
`models.sam3_grounding`, so both front ends score identically, and
`PROTOCOL.md` records that as the one piece of the core's MLX route the
adapter deliberately shares.

**It treated 89 empty results as 89 failures.** 42 of them are iPods, iPhones,
an Apple TV and Shuffles — not computers, under a blanket confirmed label.
Seven fall below 0.65 on `computer` alone, `iphone_hand.png` weakest at 0.478.
GroundingDINO also calls those "computer" (`iphone_hand` 0.404, `ipod` 0.461,
`apple_tv` 0.454), so the new behaviour is not more permissive than the
fallback it replaces. The corpus was never 231 computers.

## Also ruled out, with measurements

4× upscaling, white-padding to 35–70% object scale, and grey, noise or blurred
backgrounds in place of the white cutout all left the result unchanged. The
head is not dead: "banana" scores 0.002–0.005 everywhere, so it does
discriminate. Prompt phrasing does not rescue it either — nine phrasings peak
at 0.062 on `g4cube`, although "computer tower" does rescue `g5` at 0.819, so
a synonym table would fix some images and not that one.

---

# The original brief, kept as the record

## The task as it was stated

Find out **why MLX SAM 3 finds nothing** in a large share of real product
photographs, and fix it so the native app does not need a fallback to produce
a result.

This is not a request to choose a fallback policy. A fallback is what hides
this problem today. The deliverable is a working MLX detection path.

## The two repositories

- `/Users/tsevis/AI/ClaudeCode/skiagrafia` — the Python core (v0.4.0, Python
  3.13). Owns the models, the pipeline and a Tkinter application. Its locked
  environment is `.venv`; run anything in it with
  `/Users/tsevis/AI/ClaudeCode/skiagrafia/.venv/bin/python`.
- `/Users/tsevis/AI/ClaudeCode/SkiagrafiaMac` — a native macOS app (SwiftUI)
  that calls that core through a JSON Lines helper in `Engine/`. See
  `Engine/PROTOCOL.md`.

**Another session may be working in `skiagrafia`.** Check `git status` before
touching it, and do not switch its branch or stash its work.

## What happens

A batch of 231 product photographs was processed through the native adapter
with the single confirmed label `computer`:

- Input: `/Users/tsevis/01CLIENTI/01 EXPERIMENTS/APPLE50/EVERY MAC JPG`
- Output: `/Users/tsevis/01CLIENTI/01 EXPERIMENTS/APPLE50/EVERY MAC SKIAGRAFIA`

Result: **231 complete, 0 failed, but 89 produced zero layers.** They did not
error; the pipeline ran and found nothing to mask.

## What has been established

`core.factory.build_detector()` returns `models.mlx_sam3.MLXSAM3`, which calls
MLX SAM 3 and, on an empty or failed result, falls back to
GroundingDINO + SAM 2.1 when `allow_fallback=True` (its default).

Running detection directly on the failing images:

| image | `allow_fallback=True` | `allow_fallback=False` | source |
|---|---|---|---|
| `g4cube.png` | 1 | **0** | groundingdino |
| `imac_dal.png` | 1 | **0** | groundingdino |
| `ibook_orange.png` | 1 | **0** | groundingdino |
| `g5.png` | 1 | **0** | groundingdino |
| `128k.png` | 2 | 2 | mlx-sam3 |
| `aIIplus.png` | 6 | 6 | mlx-sam3 |

So MLX SAM 3 returns **nothing** for the failing images while GroundingDINO
finds the subject with the same word. `MLXSAM3._failed` stays `False` and
`.warnings` stays empty: MLX did not raise, it simply returned no detections.

The native adapter's MLX bridge has no fallback by design — `PROTOCOL.md`
forbids an implicit SAM 2.1 substitution — so every image in that 89 came back
empty rather than silently segmented by a different engine. The adapter is
behaving as specified; the underlying detection is what is wrong.

### Reproduction

```bash
cd /Users/tsevis/AI/ClaudeCode/skiagrafia
.venv/bin/python - <<'PY'
import numpy as np
from PIL import Image
from core.factory import build_detector
from utils.preferences import load_preferences
src = "/Users/tsevis/01CLIENTI/01 EXPERIMENTS/APPLE50/EVERY MAC JPG"
det = build_detector(load_preferences())
for name in ("g4cube.png", "128k.png"):
    img = np.asarray(Image.open(f"{src}/{name}").convert("RGB"))
    print(name,
          len(det.detect_instances(img, "computer")),
          len(det.detect_instances(img, "computer", allow_fallback=False)))
PY
```

### Re-running the batch

The 231-image run went through the native adapter, not the Tkinter
application. To repeat it — send one JSON Lines request to the helper:

```bash
cd /Users/tsevis/AI/ClaudeCode/SkiagrafiaMac
python3 -c "
import json, pathlib, uuid
src = pathlib.Path('/Users/tsevis/01CLIENTI/01 EXPERIMENTS/APPLE50/EVERY MAC JPG')
images = sorted(p for p in src.iterdir() if p.suffix.lower() in {'.png', '.jpg', '.jpeg'})
out = pathlib.Path('/tmp/every-mac-pass2')   # a NEW directory, outside the input folder
print(json.dumps({'version':'1','id':str(uuid.uuid4()).upper(),'method':'batchStart','params':{
  'inputDirectoryURL': src.as_uri(),
  'sourceURLs': [p.as_uri() for p in images],
  'confirmedLabels': ['computer'],
  'outputDirectory': out.as_uri()}}))
" | Engine/run-development-engine.sh > /tmp/batch-run.jsonl 2>/tmp/batch-run.err
```

It takes roughly 13 seconds per image — about 50 minutes for the full set —
so run it detached and poll its manifest rather than waiting on the pipe:

```bash
python3 -c "
import json, pathlib
from collections import Counter
s = json.loads(pathlib.Path('/tmp/every-mac-pass2/native-batch-state.json').read_text())
c = Counter(j['status'] for j in s['jobs'])
empty = sum(1 for j in s['jobs'] if j['layerCount'] == 0)
print(dict(c), '| zero-layer:', empty)
"
```

`outputDirectory` must be a new directory outside the input folder; the helper
stages its own copies under `.engine-input/` and writes per-job results under
`jobs/<id>/`, so the source folder is never touched. The run that produced the
89 empty results is preserved at
`/Users/tsevis/01CLIENTI/01 EXPERIMENTS/APPLE50/EVERY MAC SKIAGRAFIA` —
compare against it rather than overwriting it.

### Already ruled out

- **Not the label.** `computer`, `laptop`, `monitor`, `computer tower`,
  `device`, `product` and `screen` all detect at least one instance on the
  failing images — through the fallback. The word is not the problem.
- **Not transparency.** Both groups contain RGB and RGBA files.
  `9600.png` (RGBA) fails; `IIcx.png` (RGBA) works.
- **Not image size alone.** `IIcx.png` at 192×189 works; `ibook_orange.png`
  at 150×198 fails. Both groups span roughly 150–450 px.

## Where to look

- `models/mlx_sam3.py` — `MLXSAM3._load()` and `detect_instances()`. Note
  `confidence_threshold` comes from the `sam3_confidence` preference, default
  `0.2`, and is passed to `Sam3Processor`.
- The bundled MLX SAM 3 source and weights under
  `<models_dir>/mlx_sam3`, resolved by `utils.preferences.get_models_dir()`.
  Its own preprocessing, normalisation and resizing are prime suspects.
- `core/orchestrator.py` — how detections become layers, if the loss turns out
  to be downstream of detection after all.

Hypotheses worth testing first, in rough order of cheapness:

1. **Confidence threshold.** Does MLX return proposals below `0.2`? Sweep the
   threshold on the failing images and see whether the subject appears with a
   low score, or whether nothing is proposed at all. That distinguishes a
   scoring problem from a detection problem.
2. **Preprocessing.** What exactly is handed to `Sam3Processor.set_image()`?
   Check the resize, padding, colour space and normalisation against what the
   model expects, especially for small images and near-white backgrounds.
3. **Text prompt path.** `set_text_prompt()` on a single generic noun — does
   the model respond differently to plural, article, or a more specific noun?
   If MLX needs different phrasing from GroundingDINO, the core should supply
   it rather than the user guessing.

## Definition of done

- A stated, evidenced explanation of why MLX returned nothing for these
  images. Not a guess; show the measurement that proves it.
- A fix in the core such that `detect_instances(..., allow_fallback=False)`
  finds the subject in the images that currently return zero.
- Re-run the 231-image batch through the native adapter. The target is that
  the number of zero-layer results drops to near zero **without** the adapter
  gaining a fallback.
- If some images genuinely have no detectable subject, say which and why;
  an honest smaller number is a result, a silent fallback is not.

## Working rules for this project

- The core's own gate is `scripts/verify.sh check` — pytest, ruff, pyright,
  compileall, pip check, pip-audit. Run it before claiming done.
- **Do not run the windowed tests without asking.** `verify.sh check` excludes
  them deliberately; they open real windows on the user's desktop. Do not
  launch either application to "verify" a change.
- Write test outputs outside both checkouts.
- Files stay under 800 lines; functions under 50. The core annotates
  everything and enforces ruff's `ANN`.
- No test that has not been observed failing first.
- Do not write a figure into a comment, commit message or document unless you
  measured that exact thing.
